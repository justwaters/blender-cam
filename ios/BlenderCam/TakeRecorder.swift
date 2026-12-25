import AVFoundation
import QuartzCore

/// A take on disk. The device keeps the real copy, and Blender builds its keyframes from it,
/// so a lost connection can't damage a recording.
struct StoredTake: Sendable, Equatable {
    struct Audio: Codable { var start: TimeInterval; var rate: Int }

    let id: String
    let folder: URL

    var motionFile: URL { folder.appending(path: "motion-\(Pose.size).bin") }
    /// Written by version 0.2, which recorded less with each pose.
    var oldMotionFile: URL { folder.appending(path: "motion.bin") }
    var audioFile: URL { folder.appending(path: "audio.pcm") }
    var headerFile: URL { folder.appending(path: "header.json") }
    var audioInfoFile: URL { folder.appending(path: "audio.json") }
    var deliveredFile: URL { folder.appending(path: "delivered") }

    static let root = URL.applicationSupportDirectory.appending(path: "Takes")

    init(id: String, root: URL = StoredTake.root) {
        self.id = id
        folder = root.appending(path: id)
    }

    /// Takes Blender hasn't confirmed, oldest first. Also clears out what's no longer needed.
    static func pending(root: URL = StoredTake.root) -> [StoredTake] {
        let files = FileManager.default
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        func created(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        return folders.sorted { created($0) < created($1) }.compactMap { folder in
            let take = StoredTake(id: folder.lastPathComponent, root: root)
            let delivered = files.fileExists(atPath: take.deliveredFile.path)
            let old = created(folder) < .now.addingTimeInterval(-7 * 86400)
            // Without a header Blender never started the take, so there's nothing to line it up with.
            if !files.fileExists(atPath: take.headerFile.path) || (delivered && old) {
                take.delete()
                return nil
            }
            return delivered ? nil : take
        }
    }

    func markDelivered() { try? Data().write(to: deliveredFile) }
    func delete() { try? FileManager.default.removeItem(at: folder) }
}

/// Writes motion and microphone sound for one take. Both use the same system clock as ARKit.
final class TakeRecorder: @unchecked Sendable {
    let take: StoredTake
    private let queue = DispatchQueue(label: "blendercam.recorder", qos: .userInitiated)
    private let motion: FileHandle
    private let audio: FileHandle
    private var audioInfo: StoredTake.Audio?
    private var samplesWritten = 0
    private var finished = false
    private var microphone: Microphone?

    init(id: String = UUID().uuidString.lowercased(), root: URL = StoredTake.root) throws {
        take = StoredTake(id: id, root: root)
        try FileManager.default.createDirectory(at: take.folder, withIntermediateDirectories: true)
        try Data().write(to: take.motionFile)
        try Data().write(to: take.audioFile)
        motion = try FileHandle(forWritingTo: take.motionFile)
        audio = try FileHandle(forWritingTo: take.audioFile)
    }

    func append(_ pose: Pose) {
        queue.async {
            if !self.finished { try? self.motion.write(contentsOf: pose.payload) }
        }
    }

    func setHeader(_ data: Data) throws { try data.write(to: take.headerFile, options: .atomic) }

    /// Blocks while the audio hardware starts, so call it off the main thread.
    func startMicrophone() throws {
        let microphone = Microphone { [weak self] samples, time, rate in
            self?.write(samples, at: time, rate: rate)
        }
        try microphone.start()
        queue.sync { self.microphone = microphone }
    }

    func write(_ samples: [Int16], at time: TimeInterval, rate: Int) {
        queue.async {
            guard !self.finished else { return }
            if self.audioInfo == nil {
                let info = StoredTake.Audio(start: time, rate: rate)
                self.audioInfo = info
                try? JSONEncoder().encode(info).write(to: self.take.audioInfoFile, options: .atomic)
            }
            guard let info = self.audioInfo, info.rate == rate else { return }
            // Fill interruptions with silence so that later sound stays in sync.
            let missing = Int((time - info.start) * Double(rate)) - self.samplesWritten
            if missing > rate / 20 {
                try? self.audio.write(contentsOf: Data(count: missing * 2))
                self.samplesWritten += missing
            }
            try? self.audio.write(contentsOf: samples.withUnsafeBytes { Data($0) })
            self.samplesWritten += samples.count
        }
    }

    func finish() {
        let microphone = queue.sync { let m = self.microphone; self.microphone = nil; return m }
        microphone?.stop()
        queue.sync {
            guard !finished else { return }
            finished = true
            try? motion.close()
            try? audio.close()
        }
    }
}

/// Microphone input as mono 16-bit samples, stamped with the time the first one was heard.
private final class Microphone: @unchecked Sendable {
    typealias Handler = @Sendable ([Int16], TimeInterval, Int) -> Void
    private let handler: Handler
    #if targetEnvironment(simulator)
    private var timer: DispatchSourceTimer?
    #else
    private let engine = AVAudioEngine()
    private var observers: [NSObjectProtocol] = []
    private let lock = NSLock()
    private var stopped = false
    #endif

    init(handler: @escaping Handler) { self.handler = handler }

    #if targetEnvironment(simulator)
    /// A test tone, so the simulator never listens to the Mac's microphone.
    func start() throws {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        let begun = CACurrentMediaTime(), handler = handler
        nonisolated(unsafe) var index = 0
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler {
            let samples = (0..<4800).map { Int16(8000 * sin(Double(index + $0) * 2 * .pi * 440 / 48000)) }
            handler(samples, begun + Double(index) / 48000, 48000)
            index += 4800
        }
        timer.resume()
        self.timer = timer
    }

    func stop() { timer?.cancel() }
    #else
    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        try listen()
        // The engine stops when the input changes, such as when headphones connect, and during calls.
        for name in [Notification.Name.AVAudioEngineConfigurationChange, AVAudioSession.interruptionNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard let self, type != AVAudioSession.InterruptionType.began.rawValue else { return }
                DispatchQueue.global(qos: .userInitiated).async { self.restart() }
            })
        }
    }

    private func listen() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CocoaError(.featureUnsupported) }
        let handler = handler
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, when in
            guard let channel = buffer.floatChannelData?[0], when.isHostTimeValid else { return }
            let samples = (0..<Int(buffer.frameLength)).map {
                Int16(max(-1, min(1, channel[$0 * buffer.stride])) * 32767)
            }
            handler(samples, AVAudioTime.seconds(forHostTime: when.hostTime), Int(buffer.format.sampleRate))
        }
        engine.prepare()
        try engine.start()
    }

    private func restart() {
        lock.withLock {
            guard !stopped else { return }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(true)
            try? listen()
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            observers.forEach(NotificationCenter.default.removeObserver)
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
    #endif
}

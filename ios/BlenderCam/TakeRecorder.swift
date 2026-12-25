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
    /// What the camera filmed in front of a green screen, and when each frame was taken.
    var footageFile: URL { folder.appending(path: "footage.mov") }
    var stampsFile: URL { folder.appending(path: "stamps.bin") }
    var footageInfoFile: URL { folder.appending(path: "footage.json") }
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

    func markDelivered() {
        try? Data().write(to: deliveredFile)
        try? FileManager.default.removeItem(at: footageFile)  // Too big to keep a second copy of.
    }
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
    private var footage: FootageWriter?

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

    /// Call before the recorder gets its first frame.
    func film(with settings: GreenScreenSettings) { footage = FootageWriter(take: take, settings: settings) }

    func append(_ frame: CameraFrame) { footage?.append(frame) }

    /// Whether filming was asked for but didn't work. Known after `finish`.
    var lostFootage: Bool { footage?.failed ?? false }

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
        footage?.finish()
    }
}

/// Saves camera frames as a movie. The movie runs at a steady rate, because Blender picks frames by number,
/// and a list next to it says when each one was really taken.
private final class FootageWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "blendercam.footage", qos: .userInitiated)
    private let take: StoredTake
    private let settings: GreenScreenSettings
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var stamps: [Double] = []
    private var waiting = 0
    private let lock = NSLock()
    private var finished = false
    private(set) var failed = false

    init(take: StoredTake, settings: GreenScreenSettings) {
        self.take = take
        self.settings = settings
    }

    func append(_ frame: CameraFrame) {
        // ARKit stops delivering frames when too many are held on to.
        guard lock.withLock({ waiting < 3 ? { waiting += 1; return true }() : false }) else { return }
        queue.async {
            defer { self.lock.withLock { self.waiting -= 1 } }
            guard !self.finished, !self.failed else { return }
            do {
                if self.writer == nil { try self.start(with: frame) }
                guard let input = self.input, input.isReadyForMoreMediaData else { return }
                if self.adaptor?.append(frame.buffer, withPresentationTime: CMTime(value: CMTimeValue(self.stamps.count), timescale: 60)) == true {
                    self.stamps.append(frame.time)
                } else { self.failed = true }
            } catch { self.failed = true }
        }
    }

    private func start(with frame: CameraFrame) throws {
        let width = CVPixelBufferGetWidth(frame.buffer), height = CVPixelBufferGetHeight(frame.buffer)
        let writer = try AVAssetWriter(outputURL: take.footageFile, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            // Plenty of keyframes, so that scrubbing in Blender stays quick.
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: min(30_000_000, width * height * 11),
                                              AVVideoMaxKeyFrameIntervalKey: 15, AVVideoAllowFrameReorderingKey: false]])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var info: [String: Any] = ["spread": frame.spread, "turn": frame.turn, "strength": settings.strength,
                                   "distance": settings.sentDistance]
        if let color = settings.key { info["color"] = [color.red, color.green, color.blue] }
        try JSONSerialization.data(withJSONObject: info).write(to: take.footageInfoFile)
        (self.writer, self.input, self.adaptor) = (writer, input, adaptor)
    }

    func finish() {
        queue.sync {
            guard !finished else { return }
            finished = true
            if let writer, writer.status == .writing {
                input?.markAsFinished()
                let done = DispatchSemaphore(value: 0)
                writer.finishWriting { done.signal() }
                if done.wait(timeout: .now() + 10) == .timedOut { failed = true }
            }
            if stamps.isEmpty || writer?.status != .completed { failed = true }
            do { try stamps.withUnsafeBytes { try Data($0).write(to: take.stampsFile) } } catch { failed = true }
            // The camera move is still good without the footage.
            if failed { try? FileManager.default.removeItem(at: take.footageInfoFile) }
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

import AVFoundation
import Observation
import SwiftUI
import Synchronization

enum StreamQuality: String, CaseIterable, Identifiable, Sendable {
    case low, medium, high
    var id: Self { self }
    var label: String {
        switch self {
        case .low: "Fast (640)"
        case .medium: "Balanced (960)"
        case .high: "Sharp (1280)"
        }
    }
}

@MainActor @Observable
final class AppModel {
    enum Status: Equatable { case unpaired, connecting, connected, stopped(String) }

    private(set) var status = Status.unpaired
    private(set) var pairing: Pairing?
    private(set) var scene = SceneState()
    private(set) var tracking = TrackingStatus.starting
    private(set) var hasPicture = false
    private(set) var frameRate = 0
    private(set) var delay = 0
    private(set) var lastProblem: String?
    var offered: Pairing?

    enum Recording: Equatable { case off, starting, on(since: Date) }
    private(set) var recording = Recording.off
    private(set) var connectionLost = false
    private(set) var takesToSend = 0
    private(set) var notice: String?
    private(set) var lens: Double?
    var isLocked = false { didSet { tracker?.setLocked(isLocked) } }
    var recordsAudio = UserDefaults.standard.object(forKey: "recordsAudio") as? Bool ?? true {
        didSet { UserDefaults.standard.set(recordsAudio, forKey: "recordsAudio") }
    }
    var startsAtCurrentFrame = UserDefaults.standard.bool(forKey: "startsAtCurrentFrame") {
        didSet { UserDefaults.standard.set(startsAtCurrentFrame, forKey: "startsAtCurrentFrame") }
    }
    var quality = StreamQuality(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .medium {
        didSet {
            UserDefaults.standard.set(quality.rawValue, forKey: "quality")
            link?.setQuality(quality)
        }
    }

    /// The live picture bypasses SwiftUI, which would re-evaluate views for every frame.
    @ObservationIgnored let picture = CALayer()
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private let poses = PoseRouter()
    @ObservationIgnored private var recorder: TakeRecorder?
    /// Takes handed to the current connection, whether or not Blender has answered yet.
    @ObservationIgnored private var queued: Set<String> = []
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var lensTouched = Date.distantPast
    @ObservationIgnored private var tracker: Tracker?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var frames = 0
    @ObservationIgnored private var delays = 0.0
    @ObservationIgnored private var windowStart = CACurrentMediaTime()

    /// Asks the live view, because its window's scene is the one that matters.
    @ObservationIgnored var orientation: () -> UIInterfaceOrientation? = { nil }

    init() {
        picture.contentsGravity = .resizeAspect
        pairing = PairingStore.load()
        #if DEBUG
        if let text = UserDefaults.standard.string(forKey: "pairURL"), let url = URL(string: text) {
            pairing = Pairing(url: url)
        }
        #endif
    }

    // MARK: Pairing

    /// Links can come from anywhere, so the user confirms them. Scanning is already deliberate.
    func offer(url: URL) { offered = Pairing(url: url) }

    func pair(_ pairing: Pairing) {
        PairingStore.save(pairing)
        self.pairing = pairing
        connect()
    }

    func forget() {
        suspend()
        PairingStore.save(nil)
        pairing = nil
        status = .unpaired
    }

    // MARK: Connection

    func resume() {
        if link == nil, retry == nil { connect() }
    }

    func suspend() {
        stopRecording()
        disconnect()
        if pairing != nil { status = .connecting }
    }

    func connect() {
        disconnect()
        guard let pairing else { return status = .unpaired }
        status = .connecting
        attempt += 1
        let attempt = attempt
        let link = Link(pairing: pairing, device: UIDevice.current.model) { [weak self] event in
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.handle(event)
            }
        }
        self.link = link
        link.start()
    }

    private func dropLink() {
        attempt += 1
        retry?.cancel()
        retry = nil
        link?.cancel()
        link = nil
        poses.setLink(nil)
        queued = []
        takesToSend = 0
    }

    private func disconnect() {
        dropLink()
        connectionLost = false
        lens = nil
        tracker?.stop()
        tracker = nil
        scene = SceneState()
        hasPicture = false
        picture.contents = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func handle(_ event: LinkEvent) {
        switch event {
        case .connected:
            status = .connected
            lastProblem = nil
            link?.setQuality(quality)
            poses.setLink(link)
            startTracking()
            sendTakes()
            UIApplication.shared.isIdleTimerDisabled = true
        case .state(let state):
            scene = state
            // While the user is zooming, Blender's replies lag behind their finger.
            if Date.now.timeIntervalSince(lensTouched) > 0.7 { lens = state.lens }
        case .frame(let image, let delay):
            show(image, delay: delay)
        case .recording(let take, let header):
            guard recording == .starting, let recorder, recorder.take.id == take else { return }
            do {
                try recorder.setHeader(header)
                recording = .on(since: .now)
            } catch { cancelRecording("Couldn't save the take: \(error.localizedDescription)") }
        case .recordFailed(let take, let reason):
            if recorder?.take.id == take { cancelRecording(reason) }
        case .takeSaved(let take, let name):
            StoredTake(id: take).markDelivered()
            takesToSend = max(0, takesToSend - 1)
            show(notice: "\(name) saved in Blender")
        case .takeFailed(_, let reason):
            takesToSend = max(0, takesToSend - 1)
            show(notice: "Blender couldn't add the take, so it's kept on this device. \(reason)")
        case .closed(let reason, let canRetry):
            if case .on = recording {  // Finish the take here and send it after reconnecting.
                dropLink()
                connectionLost = true
                return
            }
            cancelRecording(nil)
            disconnect()
            lastProblem = reason
            guard canRetry else { return status = .stopped(reason) }
            status = .connecting
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self?.connect()
            }
        }
    }

    private func show(_ image: CGImage, delay: TimeInterval?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        CATransaction.commit()
        if !hasPicture {
            hasPicture = true
            #if DEBUG
            runDemo()
            #endif
        }
        frames += 1
        delays += delay ?? 0
        let now = CACurrentMediaTime(), elapsed = now - windowStart
        if elapsed >= 1 {
            frameRate = Int((Double(frames) / elapsed).rounded())
            self.delay = Int(delays / Double(frames) * 1000)
            (frames, delays, windowStart) = (0, 0, now)
        }
    }

    #if DEBUG
    /// `-demoTake 3` records for 3 seconds as soon as the picture arrives, for end-to-end tests.
    private func runDemo() {
        let seconds = UserDefaults.standard.double(forKey: "demoTake")
        guard seconds > 0 else { return }
        UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain)  // Only once.
        Task {
            try? await Task.sleep(for: .seconds(1))
            toggleRecording()
            try? await Task.sleep(for: .seconds(seconds / 2))
            setLens(85)
            try? await Task.sleep(for: .seconds(seconds / 2))
            toggleRecording()
        }
    }
    #endif

    // MARK: Recording

    func toggleRecording() {
        switch recording {
        case .off: startRecording()
        case .starting: break
        case .on:
            let reconnect = connectionLost
            stopRecording()
            if reconnect { connect() } else { sendTakes() }
        }
    }

    private func startRecording() {
        guard link != nil, hasPicture, tracking != .starting else { return }
        recording = .starting
        let wantsAudio = recordsAudio, attempt = attempt
        Task {
            var audioProblem: String?
            var allowed = false
            #if targetEnvironment(simulator)
            allowed = wantsAudio
            #else
            if wantsAudio {
                allowed = await AVAudioApplication.requestRecordPermission()
                if !allowed { audioProblem = "Recording without sound. Allow the microphone in Settings." }
            }
            #endif
            guard recording == .starting, self.attempt == attempt else { return }
            do {
                let recorder = try TakeRecorder()
                self.recorder = recorder
                if allowed {
                    let failed = await Task.detached { do { try recorder.startMicrophone(); return false } catch { return true } }.value
                    if failed { audioProblem = "Recording without sound. The microphone isn't available." }
                }
                // The connection may have ended while the microphone was starting.
                guard recording == .starting, self.recorder === recorder, let link else { return recorder.finish() }
                poses.setRecorder(recorder)
                link.startRecording(take: recorder.take.id, fromCurrentFrame: startsAtCurrentFrame, time: CACurrentMediaTime())
                if let audioProblem { show(notice: audioProblem) }
                try? await Task.sleep(for: .seconds(5))
                if recording == .starting, self.recorder === recorder { cancelRecording("Blender didn't start recording.") }
            } catch {
                cancelRecording("Couldn't start recording: \(error.localizedDescription)")
            }
        }
    }

    private func stopRecording() {
        guard case .on = recording, let recorder else { return cancelRecording(nil) }
        poses.setRecorder(nil)
        recorder.finish()
        link?.stopRecording(take: recorder.take.id)
        self.recorder = nil
        recording = .off
        updateOrientation()
    }

    private func cancelRecording(_ reason: String?) {
        poses.setRecorder(nil)
        if let recorder {
            recorder.finish()
            link?.stopRecording(take: recorder.take.id)
            recorder.take.delete()
        }
        recorder = nil
        recording = .off
        if let reason { show(notice: reason) }
    }

    private func sendTakes() {
        guard let link else { return }
        let takes = StoredTake.pending().filter { !queued.contains($0.id) }
        queued.formUnion(takes.map(\.id))
        takesToSend += takes.count
        link.upload(takes)
    }

    private func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    // MARK: Lens

    static let lensRange = 12.0...200.0

    func setLens(_ millimeters: Double) {
        let value = min(max(millimeters, Self.lensRange.lowerBound), Self.lensRange.upperBound)
        lens = value
        lensTouched = .now
        tracker?.setLens(Float(value))
    }

    // MARK: Tracking

    private func startTracking() {
        let tracker = Tracker(
            onPose: { [poses] in poses.send($0) },
            onStatus: { [weak self] status in Task { @MainActor in self?.tracking = status } })
        self.tracker = tracker
        tracker.setLocked(isLocked)
        updateOrientation()
        tracker.start()
    }

    /// Ignored during a take, where it would show up as a sudden roll.
    func updateOrientation() {
        guard recording == .off, let orientation = orientation() else { return }
        tracker?.setOrientation(orientation)
    }

    func recenter() { tracker?.recenter() }
}

/// Lets poses go straight from the tracking queue to the network and disk without the main thread.
private final class PoseRouter: Sendable {
    private struct Targets { var link: Link?; var recorder: TakeRecorder? }
    private let targets = Mutex(Targets())
    func setLink(_ link: Link?) { targets.withLock { $0.link = link } }
    func setRecorder(_ recorder: TakeRecorder?) { targets.withLock { $0.recorder = recorder } }
    func send(_ pose: Pose) {
        let now = targets.withLock { $0 }
        now.recorder?.append(pose)
        now.link?.send(pose)
    }
}

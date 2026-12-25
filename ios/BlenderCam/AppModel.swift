import AVFoundation
import Observation
import SwiftUI
import os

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

    enum Recording: Equatable { case off, countdown(Int), starting, on(since: Date) }
    private(set) var recording = Recording.off
    private(set) var connectionLost = false
    private(set) var isBlenderBusy = false
    private(set) var takesToSend = 0
    private(set) var notice: String?
    private(set) var lens: Double?
    private(set) var library = Library()
    private(set) var pictureAspect = 16.0 / 9
    private(set) var roll = 0.0
    private(set) var focusPoint: CGPoint?
    var guides = Guides.load() {
        didSet {
            guides.save()
            poses.setLevel(guides.level)
        }
    }
    var lensKit = LensKit.load() { didSet { lensKit.save() } }
    var greenScreen = GreenScreenSettings.load() {
        didSet {
            greenScreen.save()
            updateGreenScreen(sending: greenScreen.isOn != oldValue.isOn || greenScreen.sentDistance != oldValue.sentDistance)
        }
    }
    /// How far the camera travels for each metre the device does.
    var movementScale = UserDefaults.standard.object(forKey: "movementScale") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(movementScale, forKey: "movementScale"); updateMovement() }
    }
    var smoothing = UserDefaults.standard.double(forKey: "smoothing") {
        didSet { UserDefaults.standard.set(smoothing, forKey: "smoothing"); updateMovement() }
    }
    var countdown = UserDefaults.standard.integer(forKey: "countdown") {
        didSet { UserDefaults.standard.set(countdown, forKey: "countdown") }
    }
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
    @ObservationIgnored let person = GreenScreen()
    @ObservationIgnored private var viewSpread = 0.0
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private let poses = PoseRouter()
    @ObservationIgnored private var recorder: TakeRecorder?
    /// Takes handed to the current connection, whether or not Blender has answered yet.
    @ObservationIgnored private var queued: Set<String> = []
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var focusTask: Task<Void, Never>?
    @ObservationIgnored private var apertureTouched = Date.distantPast
    @ObservationIgnored private let beeper = Beeper()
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
        isBlenderBusy = false
        lens = nil
        tracker?.stop()
        tracker = nil
        scene = SceneState()
        library = Library()
        hasPicture = false
        isPickingColor = false
        picture.contents = nil
        person?.layer.isHidden = true
        person?.clear()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func handle(_ event: LinkEvent) {
        switch event {
        case .connected:
            status = .connected
            lastProblem = nil
            link?.setQuality(quality)
            poses.setLink(link)
            updateGreenScreen(sending: true)
            startTracking()
            sendTakes()
            UIApplication.shared.isIdleTimerDisabled = true
        case .state(let state):
            scene = state
            // While the user is zooming, Blender's replies lag behind their finger.
            if Date.now.timeIntervalSince(lensTouched) > 0.7 { lens = state.lens }
            if Date.now.timeIntervalSince(apertureTouched) > 0.7 { aperture = state.fstop }
        case .library(let new):
            library = new
        case .focus(let pull):
            tracker?.pullFocus(pull)
        case .depth(let distance, let spread, let turn):
            reach = (distance, spread, turn)
        case .busy(let busy):
            isBlenderBusy = busy
        case .notice(let text):
            show(notice: text)
        case .frame(let image, let time, let view):
            show(image, time: time, view: view)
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

    private func show(_ image: CGImage, time: TimeInterval, view: PersonView?) {
        let delay = time > 0 ? CACurrentMediaTime() - time : nil
        let aspect = Double(image.width) / Double(max(1, image.height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        if var view, greenScreen.isOn, library.playing == nil {
            if isPickingColor { view.width = 0 }  // Nothing may cover the screen then.
            viewSpread = view.spread
            person?.show(at: time, view: view, pictureAspect: aspect)
        } else {
            person?.layer.isHidden = true
        }
        CATransaction.commit()
        if abs(aspect - pictureAspect) > 0.01 { pictureAspect = aspect }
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
        case .off: beginCountdown()
        case .countdown: cancelRecording(nil)
        case .starting: break
        case .on:
            let reconnect = connectionLost
            stopRecording()
            if reconnect { connect() } else { sendTakes() }
        }
    }

    private var canRecord: Bool { link != nil && hasPicture && tracking != .starting && library.playing == nil }

    private func beginCountdown() {
        guard canRecord else { return }
        isRepositioning = false
        isPickingColor = false
        guard countdown > 0 else { return startRecording() }
        recording = .countdown(countdown)
        countdownTask = Task {
            for left in stride(from: countdown, to: 0, by: -1) {
                recording = .countdown(left)
                beeper.beep(high: left == 1)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            recording = .off
            startRecording()
        }
    }

    private func startRecording() {
        guard canRecord else { return }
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
                if greenScreen.isOn { recorder.film(with: greenScreen) }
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
        if recorder.lostFootage { show(notice: "The video couldn't be saved, but the camera move was.") }
        link?.stopRecording(take: recorder.take.id)
        self.recorder = nil
        recording = .off
        updateOrientation()
    }

    private func cancelRecording(_ reason: String?) {
        countdownTask?.cancel()
        countdownTask = nil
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

    // MARK: Takes, spots and cameras. Blender does the work and sends back a new library.

    func play(_ take: Library.Take) { link?.request(["t": "take-play", "take": take.id]) }
    func stopPlaying() { if let id = library.playing { link?.request(["t": "take-stop", "take": id]) } }
    func use(_ take: Library.Take) { link?.request(["t": "take-use", "take": take.id]) }
    func star(_ take: Library.Take) { link?.request(["t": "take-star", "take": take.id, "on": !take.star]) }
    func rename(_ take: Library.Take, to name: String) { link?.request(["t": "take-rename", "take": take.id, "name": name]) }
    func delete(_ take: Library.Take) { link?.request(["t": "take-delete", "take": take.id]) }
    func saveSpot() { link?.request(["t": "spot-save"]) }
    func go(to spot: Library.Spot) { link?.request(["t": "spot-go", "id": spot.id]) }
    func delete(_ spot: Library.Spot) { link?.request(["t": "spot-delete", "id": spot.id]) }
    func useCamera(_ name: String) { link?.request(["t": "camera", "name": name]) }
    func setShading(_ value: String) { link?.request(["t": "shading", "value": value]) }

    // MARK: Focus

    private(set) var aperture: Double?
    static let apertureRange = 0.5...22.0

    /// `point` runs from 0 to 1 across the picture. Blender answers with the distance to pull to.
    func focus(at point: CGPoint) {
        // Blender ignores requests during a take, except this one.
        link?.request(["t": "focus", "x": point.x, "y": point.y])
        focusPoint = point
        focusTask?.cancel()
        focusTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { focusPoint = nil }
        }
    }

    func setDepthOfField(_ on: Bool) { link?.request(["t": "dof", "on": on]) }

    func setAperture(_ stop: Double) {
        let value = min(max(stop, Self.apertureRange.lowerBound), Self.apertureRange.upperBound)
        aperture = value
        apertureTouched = .now
        tracker?.setAperture(Float(value))
    }

    // MARK: Green screen

    private func updateGreenScreen(sending: Bool) {
        poses.setFilming(greenScreen.isOn ? person : nil, settings: greenScreen, untouched: isPickingColor)
        updateMovement()
        if sending { link?.request(["t": "person", "on": greenScreen.isOn, "distance": greenScreen.sentDistance]) }
        if !greenScreen.isOn {
            isPickingColor = false
            person?.layer.isHidden = true
            person?.clear()
        }
    }

    /// Shows the camera's whole picture, so the screen's color can be tapped in it.
    var isPickingColor = false {
        didSet {
            guard isPickingColor != oldValue else { return }
            if isPickingColor { isRepositioning = false }
            updateGreenScreen(sending: false)
        }
    }

    /// `point` runs from 0 to 1 across the picture.
    func pickColor(at point: CGPoint) {
        guard viewSpread > 0 else { return }
        person?.readColor(at: point, viewSpread: viewSpread, pictureAspect: pictureAspect) { [weak self] color in
            Task { @MainActor in
                guard let self, self.isPickingColor else { return }
                guard let color else { return self.show(notice: "Tap inside the camera's picture.") }
                guard !color.isTooGray else { return self.show(notice: "That's too gray to remove. Tap a stronger color.") }
                self.greenScreen.color = color
                self.isPickingColor = false
            }
        }
    }

    /// Zooms Blender's camera to see exactly as much as the device's camera does.
    func matchLens() {
        guard let lens, viewSpread > 0, let filmed = poses.filmedSpread else { return }
        setLens(lens * viewSpread / filmed)
    }

    // MARK: Repositioning

    var isRepositioning = false { didSet { if isRepositioning { isPickingColor = false } } }
    /// Distance to what's under the fingers, and the width of the view per metre of distance.
    @ObservationIgnored private var reach = (distance: 3.0, spread: 0.72, turn: 0.0)

    /// `point` runs from 0 to 1 across the picture.
    func beginReposition(at point: CGPoint) {
        link?.request(["t": "depth", "x": min(max(point.x, 0), 1), "y": min(max(point.y, 0), 1)])
    }

    /// `drag` is a share of the picture's width, `zoom` a factor and `twist` clockwise radians.
    func reposition(drag: CGSize = .zero, zoom: Double = 1, twist: Double = 0) {
        guard recording == .off, zoom > 0 else { return }
        let across = reach.distance * reach.spread
        // Approaching slows down near the object, so zooming can't fly through it.
        let distance = max(0.05, reach.distance / zoom)
        tracker?.reposition(Reposition(right: -drag.width * across, up: drag.height * across,
                                       forward: reach.distance - distance, turn: twist, distance: distance))
        reach.distance = distance
    }

    /// The axis three fingers are sliding the scene along.
    private(set) var slideAxis: SceneAxis?

    /// `drag` is a share of the picture's width. The first call picks the axis, and it stays until `endSlide`.
    func slide(_ drag: CGSize) {
        guard recording == .off, let tracker else { return }
        let across = reach.distance * reach.spread
        let move = SIMD2(drag.width, -drag.height) * across
        let axes = SceneAxis.directions(turn: reach.turn)
        let axis = slideAxis ?? SceneAxis(rawValue: tracker.axis(along: move, axes: axes)) ?? .x
        if slideAxis != axis { slideAxis = axis }
        tracker.slide(move, along: axes[axis.rawValue])
    }

    func endSlide() { slideAxis = nil }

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
            onFrame: { [poses] in poses.send($0) },
            onStatus: { [weak self] status in Task { @MainActor in self?.tracking = status } })
        self.tracker = tracker
        tracker.setLocked(isLocked)
        updateMovement()
        poses.setLevel(guides.level) { [weak self] roll in Task { @MainActor in self?.roll = roll } }
        updateOrientation()
        tracker.start()
    }

    private func updateMovement() {
        // Footage shows every shake, so the scene has to shake with it.
        tracker?.setMovement(scale: movementScale, smoothing: greenScreen.isOn ? 0 : smoothing)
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
    private struct Targets: Sendable {
        var link: Link?
        var recorder: TakeRecorder?
        var levelOn = false
        var onRoll: (@Sendable (Double) -> Void)?
        var count = 0
        var person: GreenScreen?
        var settings = GreenScreenSettings()
        var untouched = false
        var filmedSpread: Double?
    }
    private let targets = OSAllocatedUnfairLock(initialState: Targets())
    func setLevel(_ on: Bool, onRoll: (@Sendable (Double) -> Void)? = nil) {
        targets.withLock {
            $0.levelOn = on
            if let onRoll { $0.onRoll = onRoll }
        }
    }
    var filmedSpread: Double? { targets.withLock { $0.filmedSpread } }
    func setFilming(_ person: GreenScreen?, settings: GreenScreenSettings, untouched: Bool) {
        targets.withLock { ($0.person, $0.settings, $0.untouched) = (person, settings, untouched) }
    }
    func send(_ frame: CameraFrame) {
        let now = targets.withLock { $0.filmedSpread = frame.uprightSpread; return $0 }
        guard let person = now.person else { return }
        person.add(frame, strength: now.settings.strength, color: now.settings.key, untouched: now.untouched)
        now.recorder?.append(frame)
    }
    func setLink(_ link: Link?) { targets.withLock { $0.link = link } }
    func setRecorder(_ recorder: TakeRecorder?) { targets.withLock { $0.recorder = recorder } }
    func send(_ pose: Pose) {
        let now = targets.withLock { $0.count += 1; return $0 }
        now.recorder?.append(pose)
        now.link?.send(pose)
        if now.levelOn, now.count % 3 == 0 {
            let right = pose.rotation.act([1, 0, 0]), up = pose.rotation.act([0, 1, 0])
            now.onRoll?(Double(atan2(right.y, up.y)) * 180 / .pi)
        }
    }
}

/// Countdown beeps, made here so the app needs no sound files.
@MainActor
private final class Beeper {
    private var players: [Bool: AVAudioPlayer] = [:]

    func beep(high: Bool) {
        try? AVAudioSession.sharedInstance().setCategory(.ambient)
        if players[high] == nil { players[high] = try? AVAudioPlayer(data: Self.tone(high ? 1320 : 880)) }
        players[high]?.play()
    }

    private static func tone(_ frequency: Double) -> Data {
        let rate = 44100, count = rate / 10
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); add(UInt32(36 + count * 2)); data.append(contentsOf: "WAVEfmt ".utf8)
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(contentsOf: "data".utf8); add(UInt32(count * 2))
        for i in 0..<count {
            let fade = min(1, Double(min(i, count - i)) / 400)  // Avoids clicks at the ends.
            add(Int16(9000 * fade * sin(2 * .pi * frequency * Double(i) / Double(rate))))
        }
        return data
    }
}

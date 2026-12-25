import ARKit
import os

enum TrackingStatus: Equatable, Sendable {
    case starting, good, limited(String), failed(String)
}

/// Follows the device with ARKit, or fakes a slow orbit in the simulator, which has no ARKit tracking.
final class Tracker: NSObject, ARSessionDelegate, Sendable {
    private struct Shared {
        var orientation = UIInterfaceOrientation.landscapeRight
        var flags: Pose.Flags = .realign
        var status = TrackingStatus.starting
        var rig = MotionRig()
        var lens: Float = 0
        var aperture: Float = 0
        var pull: FocusPull?

        /// Everything the user controls gets applied here, so the live view and the take agree.
        mutating func finish(_ raw: Pose) -> Pose {
            if flags.contains(.realign) { rig.reset() }
            var pose = rig.apply(raw)
            pose.flags = flags
            pose.lens = lens
            pose.aperture = aperture
            if var pull {
                let (distance, done) = pull.distance(at: raw.time)
                pose.focus = distance
                self.pull = done ? nil : pull
            }
            (flags, lens, aperture) = ([], 0, 0)
            return pose
        }
    }

    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    private let onPose: @Sendable (Pose) -> Void
    private let onFrame: @Sendable (CameraFrame) -> Void
    private let onStatus: @Sendable (TrackingStatus) -> Void
    @MainActor private let session = ARSession()
    @MainActor private var simulation: Task<Void, Never>?

    @MainActor
    init(onPose: @escaping @Sendable (Pose) -> Void, onFrame: @escaping @Sendable (CameraFrame) -> Void,
         onStatus: @escaping @Sendable (TrackingStatus) -> Void) {
        self.onPose = onPose
        self.onFrame = onFrame
        self.onStatus = onStatus
        super.init()
        session.delegate = self
        session.delegateQueue = DispatchQueue(label: "blendercam.tracking", qos: .userInteractive)
    }

    @MainActor
    func start() {
        shared.withLock { $0.flags = .realign; $0.status = .starting }
        onStatus(.starting)
        #if targetEnvironment(simulator)
        simulate()
        #else
        guard ARWorldTrackingConfiguration.isSupported else {
            return onStatus(.failed("This device doesn't support motion tracking."))
        }
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        #endif
    }

    @MainActor
    func stop() {
        simulation?.cancel()
        simulation = nil
        session.pause()
    }

    func recenter() { shared.withLock { _ = $0.flags.insert(.recenter) } }

    func setLocked(_ on: Bool) { shared.withLock { $0.rig.isLocked = on } }

    func setMovement(scale: Double, smoothing: Double) {
        shared.withLock {
            $0.rig.scale = scale
            $0.rig.smoothing = smoothing
        }
    }

    func reposition(_ move: Reposition) { shared.withLock { $0.rig.reposition(move) } }

    func axis(along drag: SIMD2<Double>, axes: [SIMD3<Double>]) -> Int {
        shared.withLock { $0.rig.axis(along: drag, axes: axes) }
    }

    func slide(_ drag: SIMD2<Double>, along axis: SIMD3<Double>) { shared.withLock { $0.rig.slide(drag, along: axis) } }

    func setAperture(_ stop: Float) { shared.withLock { $0.aperture = stop } }

    func pullFocus(_ pull: FocusPull) { shared.withLock { $0.pull = pull } }

    func setLens(_ millimeters: Float) { shared.withLock { $0.lens = millimeters } }

    func setOrientation(_ orientation: UIInterfaceOrientation) {
        guard orientation != .unknown else { return }
        shared.withLock { $0.orientation = orientation }
    }

    private func report(_ status: TrackingStatus) {
        let changed = shared.withLock { let changed = $0.status != status; $0.status = status; return changed }
        if changed { onStatus(status) }
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        switch frame.camera.trackingState {
        case .normal: report(.good)
        case .limited(.excessiveMotion): report(.limited("Move more slowly"))
        case .limited(.insufficientFeatures): report(.limited("Not enough detail or light to track"))
        default: return report(.starting)  // Poses aren't meaningful yet.
        }
        let orientation = shared.withLock { $0.orientation }
        let lens = Double(frame.camera.intrinsics[0][0])
        if lens > 0 {
            onFrame(CameraFrame(buffer: frame.capturedImage, time: frame.timestamp,
                                spread: Double(frame.camera.imageResolution.width) / lens, turn: CameraFrame.turn(for: orientation)))
        }
        let transform = frame.camera.viewMatrix(for: orientation).inverse
        let pose = Pose(time: frame.timestamp, transform: transform)
        onPose(shared.withLock { $0.finish(pose) })
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let denied = (error as? ARError)?.code == .cameraUnauthorized
        report(.failed(denied ? "Allow camera access in Settings so BlendrCam can track movement."
                              : error.localizedDescription))
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        // The device may have moved while tracking was off, so continue from the camera's current place.
        Task { @MainActor in self.start() }
    }

    // MARK: Simulator

    @MainActor
    private func simulate() {
        simulation?.cancel()
        let begun = CACurrentMediaTime()
        simulation = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = CACurrentMediaTime(), t = Float(now - begun)
                let turn = simd_quatf(angle: sin(t * 0.5) * 0.15, axis: [0, 1, 0])
                let tilt = simd_quatf(angle: -0.46, axis: [1, 0, 0])
                self.report(.good)
                #if targetEnvironment(simulator)
                if UserDefaults.standard.data(forKey: "greenScreen") != nil, 
                   let frame = CameraFrame.example(time: now, screen: UserDefaults.standard.bool(forKey: "blueExample") ? [30, 60, 160] : [40, 170, 60]) {
                    self.onFrame(frame)
                }
                #endif
                let pose = Pose(time: now, position: [sin(t * 0.5) * 0.5, 0, 0], rotation: turn * tilt)
                self.onPose(self.shared.withLock { $0.finish(pose) })
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }
}

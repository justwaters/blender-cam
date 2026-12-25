import Foundation
import simd

/// Turns raw device motion into the motion Blender gets. The live view and the recorded take both use
/// its output, so what you see is what you record.
struct MotionRig: Sendable {
    /// How far the camera travels for each metre the device does. Turning is never scaled.
    var scale = 1.0
    /// 0 is raw handheld, 1 is a heavy, floating camera.
    var smoothing = 0.0
    /// Tripod mode: the camera can turn but not travel.
    var isLocked = false

    private var lastRaw: SIMD3<Double>?
    private var lastTime = 0.0
    private var travelled = SIMD3<Double>.zero
    // Two filters in a row, which starts and stops moves gently instead of only blurring them.
    private var positions = (SIMD3<Double>.zero, SIMD3<Double>.zero)
    private var rotations = (simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))

    init() {}

    /// Tracking restarted with a new origin.
    mutating func reset() { lastRaw = nil }

    /// Adds up scaled steps, so changing the scale or lock never makes the camera jump.
    mutating func apply(_ pose: Pose) -> Pose {
        let raw = SIMD3<Double>(pose.position)
        guard let previous = lastRaw else {
            lastRaw = raw
            lastTime = pose.time
            travelled = raw
            positions = (raw, raw)
            rotations = (pose.rotation, pose.rotation)
            return pose
        }
        travelled += (raw - previous) * (isLocked ? 0 : scale)
        lastRaw = raw
        let elapsed = max(0, pose.time - lastTime)
        lastTime = pose.time

        let delay = 0.35 * smoothing * smoothing
        let share = delay < 0.001 ? 1 : 1 - exp(-elapsed / delay)
        positions.0 += (travelled - positions.0) * share
        positions.1 += (positions.0 - positions.1) * share
        var result = pose
        result.position = SIMD3<Float>(positions.1)
        if share < 1 {
            rotations.0 = simd_slerp(rotations.0, pose.rotation, Float(share))
            rotations.1 = simd_slerp(rotations.1, rotations.0, Float(share))
            result.rotation = rotations.1
        } else {
            rotations = (pose.rotation, pose.rotation)
        }
        return result
    }
}

/// A smooth move from one focus distance to another, in metres.
struct FocusPull: Sendable {
    static let duration = 0.6
    let from: Float
    let to: Float
    var start: TimeInterval?

    /// The distance at `time`, and whether the pull is over.
    mutating func distance(at time: TimeInterval) -> (Float, done: Bool) {
        guard from > 0 else { return (to, true) }
        let begun = start ?? time
        start = begun
        let t = Float(min(1, max(0, (time - begun) / Self.duration)))
        let eased = t * t * (3 - 2 * t)
        return (from * pow(to / from, eased), t >= 1)
    }
}

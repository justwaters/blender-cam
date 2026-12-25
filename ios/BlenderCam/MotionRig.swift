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
    /// How far the user has turned the scene with their fingers, around the vertical axis.
    private var heading = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    // Two filters in a row, which starts and stops moves gently instead of only blurring them.
    private var positions = (SIMD3<Double>.zero, SIMD3<Double>.zero)
    private var rotations = (simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))

    init() {}

    /// Tracking restarted with a new origin.
    mutating func reset() {
        lastRaw = nil
        heading = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    }

    /// Moves the user's place in the scene. Smoothing doesn't apply, so the picture stays under the fingers.
    mutating func reposition(_ move: Reposition) {
        guard lastRaw != nil else { return }
        let view = simd_quatd(rotations.1)
        let ahead = view.act([0, 0, -1])
        let shift = view.act([move.right, move.up, 0]) + ahead * move.forward
        let turn = simd_quatd(angle: move.turn, axis: [0, 1, 0])
        let pivot = positions.1 + shift + ahead * move.distance
        func moved(_ point: SIMD3<Double>) -> SIMD3<Double> { pivot + turn.act(point + shift - pivot) }
        travelled = moved(travelled)
        positions = (moved(positions.0), moved(positions.1))
        heading = (turn * heading).normalized
        let turned = simd_quatf(turn)
        rotations = ((turned * rotations.0).normalized, (turned * rotations.1).normalized)
    }

    /// Which of the scene's axes a finger movement across the picture follows most closely.
    /// `drag` is right and up. An axis that points into the picture looks short, so it isn't chosen.
    func axis(along drag: SIMD2<Double>, axes: [SIMD3<Double>]) -> Int {
        axes.indices.max { abs(simd_dot(drag, onScreen(axes[$0]))) < abs(simd_dot(drag, onScreen(axes[$1]))) } ?? 0
    }

    /// Slides the scene along one axis, so that it follows the fingers. `drag` is in metres, right and up.
    mutating func slide(_ drag: SIMD2<Double>, along axis: SIMD3<Double>) {
        guard lastRaw != nil else { return }
        let direction = onScreen(axis)
        // Limited, or an axis seen almost end-on would send the scene flying.
        let shift = axis * (simd_dot(drag, direction) / max(0.1, simd_length_squared(direction)))
        travelled -= shift
        positions = (positions.0 - shift, positions.1 - shift)
    }

    private func onScreen(_ axis: SIMD3<Double>) -> SIMD2<Double> {
        let seen = simd_quatd(rotations.1).inverse.act(axis)
        return [seen.x, seen.y]
    }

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
        travelled += heading.act(raw - previous) * (isLocked ? 0 : scale)
        let facing = simd_quatf(heading) * pose.rotation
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
            rotations.0 = simd_slerp(rotations.0, facing, Float(share))
            rotations.1 = simd_slerp(rotations.1, rotations.0, Float(share))
            result.rotation = rotations.1
        } else {
            rotations = (facing, facing)
            result.rotation = facing
        }
        return result
    }
}

/// Blender's axes.
enum SceneAxis: Int, Sendable {
    case x, y, z

    /// X, Y and Z as directions in the device's room, which is Y-up. `turn` is how far the room is turned
    /// anticlockwise to fit the scene.
    static func directions(turn: Double) -> [SIMD3<Double>] {
        [[cos(turn), 0, sin(turn)], [sin(turn), 0, -cos(turn)], [0, 1, 0]]
    }
}

/// A step of the reposition gestures, in metres and radians as seen from the camera.
struct Reposition: Sendable {
    var right = 0.0
    var up = 0.0
    var forward = 0.0
    /// Anticlockwise from above, around the point `distance` ahead.
    var turn = 0.0
    var distance = 0.0
}

private extension simd_quatd {
    init(_ q: simd_quatf) { self.init(vector: SIMD4<Double>(q.vector)) }
}

private extension simd_quatf {
    init(_ q: simd_quatd) { self.init(vector: SIMD4<Float>(q.vector)) }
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

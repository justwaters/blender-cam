import CryptoKit
import Foundation
import simd

/// Wire format shared with the Blender add-on. See docs/protocol.md.
enum Wire {
    static let version = 2
    static let maxInbound = 8 << 20

    enum Kind: UInt8 { case json = 1, pose, video, ack, chunk }

    static func pack(_ kind: Kind, _ payload: Data = Data()) -> Data {
        var data = Data(capacity: payload.count + 5)
        withUnsafeBytes(of: UInt32(payload.count + 1).bigEndian) { data.append(contentsOf: $0) }
        data.append(kind.rawValue)
        data.append(payload)
        return data
    }

    static func pack(json: [String: Any]) -> Data {
        pack(.json, (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8))
    }

    static func mac(token: String, role: String, _ first: String, _ second: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("\(role)|\(first)|\(second)".utf8),
                                        using: SymmetricKey(data: Data(token.utf8)))
            .map { String(format: "%02x", $0) }.joined()
    }
}

struct Pose: Sendable, Equatable {
    struct Flags: OptionSet, Sendable {
        let rawValue: UInt8
        static let realign = Flags(rawValue: 1)
        static let recenter = Flags(rawValue: 2)
    }

    var time: TimeInterval
    var position: SIMD3<Float>
    var rotation: simd_quatf
    /// Focal length in mm when it changes with this pose, otherwise 0.
    var lens: Float = 0
    var flags: Flags = []

    init(time: TimeInterval, position: SIMD3<Float>, rotation: simd_quatf, lens: Float = 0, flags: Flags = []) {
        self.time = time
        self.position = position
        self.rotation = rotation
        self.lens = lens
        self.flags = flags
    }

    init(time: TimeInterval, transform: simd_float4x4, flags: Flags = []) {
        let p = transform.columns.3
        self.init(time: time, position: [p.x, p.y, p.z], rotation: simd_quatf(transform), flags: flags)
    }

    var payload: Data {
        var data = Data(capacity: 41)
        withUnsafeBytes(of: time.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        for value in [position.x, position.y, position.z,
                      rotation.real, rotation.imag.x, rotation.imag.y, rotation.imag.z, lens] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(flags.rawValue)
        return data
    }
}

/// Tripod mode. Holds the reported position still, and on release carries on from there instead of
/// jumping to wherever the device has been carried in the meantime.
struct PositionLock: Sendable {
    private(set) var isOn = false
    private var offset = SIMD3<Float>.zero
    private var held: SIMD3<Float>?

    mutating func set(_ on: Bool) {
        isOn = on
        if !on { held = nil }
    }

    /// Tracking restarted with a new origin.
    mutating func reset() {
        offset = .zero
        held = nil
    }

    mutating func apply(_ position: SIMD3<Float>) -> SIMD3<Float> {
        if isOn {
            let held = held ?? position - offset
            self.held = held
            offset = position - held
        }
        return position - offset
    }
}

struct VideoFrame {
    var poseTime: TimeInterval
    var jpeg: Data

    init?(payload: Data) {
        guard payload.count > 12 else { return nil }
        let bits = payload.dropFirst(4).prefix(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        poseTime = TimeInterval(bitPattern: bits)
        jpeg = Data(payload.dropFirst(12))
    }
}

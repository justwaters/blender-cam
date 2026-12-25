import CryptoKit
import Foundation
import simd

/// Wire format shared with the Blender add-on. See docs/protocol.md.
enum Wire {
    static let version = 4
    static let maxInbound = 8 << 20

    enum Kind: UInt8 { case json = 1, pose, video, ack, chunk, view }

    static func pack(_ kind: Kind, _ payload: Data = Data()) -> Data {
        var data = Data(capacity: payload.count + 5)
        withUnsafeBytes(of: UInt32(payload.count + 1).bigEndian) { data.append(contentsOf: $0) }
        data.append(kind.rawValue)
        data.append(payload)
        return data
    }

    static func encode(_ json: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
    }

    static func mac(token: String, role: String, _ first: String, _ second: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("\(role)|\(first)|\(second)".utf8),
                                        using: SymmetricKey(data: Data(token.utf8)))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// Signs or checks one direction of a session. The counter makes a changed, dropped, repeated or
/// reordered message fail, so nobody on the network can alter a paired connection.
struct Signer {
    static let tagSize = 16
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(token: String, role: String, serverNonce: String, clientNonce: String) {
        key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(
            for: Data("\(role)|\(serverNonce)|\(clientNonce)".utf8), using: SymmetricKey(data: Data(token.utf8)))))
    }

    private mutating func code(_ kind: UInt8) -> HMAC<SHA256> {
        var code = HMAC<SHA256>(key: key)
        withUnsafeBytes(of: counter.bigEndian) { code.update(data: Data($0)) }
        code.update(data: Data([kind]))
        counter += 1
        return code
    }

    mutating func sign(_ kind: Wire.Kind, _ payload: Data) -> Data {
        var code = code(kind.rawValue)
        code.update(data: payload)
        return payload + Data(code.finalize()).prefix(Self.tagSize)
    }

    /// The payload, or nil if the message isn't exactly what the other side sent next.
    mutating func open(_ kind: UInt8, _ body: Data) -> Data? {
        guard body.count >= Self.tagSize else { return nil }
        let payload = body.dropLast(Self.tagSize)
        var code = code(kind)
        code.update(data: payload)
        let difference = zip(Data(code.finalize()), body.suffix(Self.tagSize)).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) }
        return difference == 0 ? Data(payload) : nil
    }
}

struct Pose: Sendable, Equatable {
    static let size = 49

    struct Flags: OptionSet, Sendable {
        let rawValue: UInt8
        static let realign = Flags(rawValue: 1)
        static let recenter = Flags(rawValue: 2)
    }

    var time: TimeInterval
    var position: SIMD3<Float>
    var rotation: simd_quatf
    // These are 0 unless they change with this pose.
    var lens: Float = 0      // mm
    var focus: Float = 0     // metres
    var aperture: Float = 0  // f-stop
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
        var data = Data(capacity: Self.size)
        withUnsafeBytes(of: time.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        for value in [position.x, position.y, position.z,
                      rotation.real, rotation.imag.x, rotation.imag.y, rotation.imag.z,
                      lens, focus, aperture] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(flags.rawValue)
        return data
    }
}

struct VideoFrame {
    var id: UInt32
    var poseTime: TimeInterval
    var jpeg: Data

    init?(payload: Data) {
        guard payload.count > 12 else { return nil }
        id = payload.prefix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
        let bits = payload.dropFirst(4).prefix(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        poseTime = TimeInterval(bitPattern: bits)
        jpeg = Data(payload.dropFirst(12))
    }
}

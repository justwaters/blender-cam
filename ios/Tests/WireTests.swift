import Foundation
import simd
import Testing
@testable import BlenderCam

@Test func parsesPairingLink() throws {
    let token = String(repeating: "a", count: 32)
    let link = "blendercam://pair?h=192.168.1.5%2Cmac.local&p=47800&t=\(token)&n=My+Mac"
    let pairing = try #require(Pairing(url: URL(string: link)!))
    #expect(pairing.hosts == ["192.168.1.5", "mac.local"])
    #expect(pairing.port == 47800)
    #expect(pairing.name == "My Mac")
}

@Test(arguments: ["https://pair?h=a&p=1&t=x", "blendercam://pair?h=&p=1&t=x", "blendercam://pair?h=a&p=99999&t=x"])
func rejectsBadLinks(link: String) {
    #expect(Pairing(url: URL(string: link)!) == nil)
}

@Test func poseMatchesPythonLayout() {
    // struct.pack("<d10fB", 1.5, 1, 2, 3, 1, 0, 0, 0, 50, 0, 0, 2).hex()
    let pose = Pose(time: 1.5, position: [1, 2, 3], rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), lens: 50, flags: .recenter)
    let hex = pose.payload.map { String(format: "%02x", $0) }.joined()
    #expect(hex == "000000000000f83f0000803f00000040000040400000803f00000000000000000000000000004842000000000000000002")
}

@Test func readsVideoHeader() throws {
    var data = Data([7, 0, 0, 0])
    data.append(contentsOf: [0, 0, 0, 0, 0, 0, 0xf8, 0x3f, 0xff, 0xd8])
    let frame = try #require(VideoFrame(payload: data))
    #expect(frame.poseTime == 1.5)
    #expect(frame.jpeg == Data([0xff, 0xd8]))
}

private func pose(_ x: Float, at time: TimeInterval = 0) -> Pose {
    Pose(time: time, position: [x, 0, 0], rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
}

@Test func lockAndScaleNeverJump() {
    var rig = MotionRig()
    #expect(rig.apply(pose(1)).position.x == 1)
    rig.isLocked = true
    #expect(rig.apply(pose(5)).position.x == 1)
    rig.isLocked = false
    #expect(rig.apply(pose(5)).position.x == 1)
    #expect(rig.apply(pose(6)).position.x == 2)
    rig.scale = 10
    #expect(rig.apply(pose(6)).position.x == 2)
    #expect(rig.apply(pose(7)).position.x == 12)
    #expect(rig.apply(pose(6)).position.x == 2)
}

@Test func smoothingRemovesShakeAndStillArrives() {
    var rig = MotionRig()
    rig.smoothing = 0.6
    var largest: Float = 0
    for i in 0..<120 { largest = max(largest, abs(rig.apply(pose(i % 2 == 0 ? 0 : 0.01, at: Double(i) / 60)).position.x - 0.005)) }
    #expect(largest < 0.006)
    var last: Float = 0
    for i in 120..<360 { last = rig.apply(pose(1, at: Double(i) / 60)).position.x }
    #expect(abs(last - 1) < 0.001)
}

@Test func focusPullEndsOnTarget() {
    var pull = FocusPull(from: 1, to: 4)
    #expect(pull.distance(at: 10).0 == 1)
    let middle = pull.distance(at: 10 + FocusPull.duration / 2)
    #expect(abs(middle.0 - 2) < 0.01 && !middle.done)
    let end = pull.distance(at: 11)
    #expect(abs(end.0 - 4) < 0.001 && end.done)
}

@Test func signaturesMatchPythonAndCatchTampering() {
    // protocol.Signer("t" * 32, "app-messages", "a", "b").pack(1, b"hi")
    var signer = Signer(token: String(repeating: "t", count: 32), role: "app-messages", serverNonce: "a", clientNonce: "b")
    var checker = signer
    let first = signer.sign(.json, Data("hi".utf8)), second = signer.sign(.json, Data("hi".utf8))
    #expect(first.map { String(format: "%02x", $0) }.joined() == "68690482503c155845fe341c15d060e9e9f2")
    #expect(first != second)
    #expect(checker.open(1, first) == Data("hi".utf8))
    #expect(checker.open(1, first) == nil)  // Repeated
    var altered = second
    altered[0] ^= 1
    var fresh = Signer(token: String(repeating: "t", count: 32), role: "app-messages", serverNonce: "a", clientNonce: "b")
    _ = fresh.open(1, first)
    #expect(fresh.open(1, altered) == nil)
}

@Test func recorderKeepsAudioInSyncAcrossGaps() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = try TakeRecorder(id: "a", root: root)
    recorder.append(Pose(time: 1, position: .zero, rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)))
    recorder.write([Int16](repeating: 1, count: 1000), at: 10, rate: 1000)
    recorder.write([Int16](repeating: 2, count: 1000), at: 12, rate: 1000)
    recorder.finish()
    #expect(try Data(contentsOf: recorder.take.motionFile).count == Pose.size)
    let audio = try Data(contentsOf: recorder.take.audioFile)
    #expect(audio.count == 6000)
    #expect(audio[3998] == 0 && audio[4000] == 2)

    // Only takes that Blender started and hasn't confirmed are waiting to be sent.
    try recorder.setHeader(Data("{}".utf8))
    _ = try TakeRecorder(id: "never-started", root: root)
    #expect(StoredTake.pending(root: root).map(\.id) == ["a"])
    recorder.take.markDelivered()
    #expect(StoredTake.pending(root: root).isEmpty)
}

@Test func repositionMovesTurnsAndKeepsTracking() {
    var rig = MotionRig()
    _ = rig.apply(pose(0))
    rig.reposition(Reposition(right: 2, up: 1, forward: 3))
    #expect(simd_distance(rig.apply(pose(0)).position, [2, 1, -3]) < 1e-5)

    // Turning a quarter circle around a point 5 m ahead keeps that point in the middle of the picture.
    rig = MotionRig()
    _ = rig.apply(pose(0))
    rig.reposition(Reposition(turn: .pi / 2, distance: 5))
    let turned = rig.apply(pose(0))
    #expect(simd_distance(turned.position, [5, 0, -5]) < 1e-5)
    #expect(simd_distance(turned.position + turned.rotation.act([0, 0, -5]), [0, 0, -5]) < 1e-5)
    // Walking 1 m to the right still goes 1 m to the right of the picture.
    let walked = rig.apply(pose(1))
    #expect(simd_distance(walked.position - turned.position, turned.rotation.act([1, 0, 0])) < 1e-5)
}

@Test func lensKitKeepsOrderAndLimits() {
    var kit = LensKit()
    kit.add(27, suggested: LensKit.common)
    #expect(kit.shown == [18, 24, 27, 35, 50, 85] && kit.custom == [27])
    kit.add(135, suggested: LensKit.common)
    #expect(kit.custom == [27] && kit.shown.last == 135)
    kit.add(500, suggested: [])
    #expect(!kit.custom.contains(500))
    kit.toggle(14)
    #expect(kit.isFull)
    kit.toggle(100)
    #expect(!kit.shown.contains(100))
    kit.remove(custom: 27)
    #expect(kit.custom.isEmpty && !kit.shown.contains(27))
    for lens in kit.shown { kit.toggle(lens) }
    #expect(kit.shown.count == 1)
}

@Test func fieldOfViewGivesPhoneMakersFocalLength() throws {
    // A 24 mm equivalent 4:3 camera sees about 71.6 degrees across.
    #expect(abs(try #require(BuiltInLens.equivalent(horizontalDegrees: 71.6)) - 24) < 0.1)
    #expect(BuiltInLens.equivalent(horizontalDegrees: 0) == nil)
}

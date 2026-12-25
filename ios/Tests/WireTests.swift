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
    // struct.pack("<d8fB", 1.5, 1, 2, 3, 1, 0, 0, 0, 50, 2).hex()
    let pose = Pose(time: 1.5, position: [1, 2, 3], rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), lens: 50, flags: .recenter)
    let hex = pose.payload.map { String(format: "%02x", $0) }.joined()
    #expect(hex == "000000000000f83f0000803f00000040000040400000803f0000000000000000000000000000484202")
}

@Test func readsVideoHeader() throws {
    var data = Data([7, 0, 0, 0])
    data.append(contentsOf: [0, 0, 0, 0, 0, 0, 0xf8, 0x3f, 0xff, 0xd8])
    let frame = try #require(VideoFrame(payload: data))
    #expect(frame.poseTime == 1.5)
    #expect(frame.jpeg == Data([0xff, 0xd8]))
}

@Test func lockHoldsThenContinuesWithoutJumping() {
    var lock = PositionLock()
    #expect(lock.apply([1, 0, 0]) == [1, 0, 0])
    lock.set(true)
    #expect(lock.apply([1, 0, 0]) == [1, 0, 0])
    #expect(lock.apply([5, 0, 2]) == [1, 0, 0])
    lock.set(false)
    #expect(lock.apply([5, 0, 2]) == [1, 0, 0])
    #expect(lock.apply([6, 0, 2]) == [2, 0, 0])
    lock.set(true)
    #expect(lock.apply([9, 0, 2]) == [5, 0, 0])
}

@Test func recorderKeepsAudioInSyncAcrossGaps() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = try TakeRecorder(id: "a", root: root)
    recorder.append(Pose(time: 1, position: .zero, rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)))
    recorder.write([Int16](repeating: 1, count: 1000), at: 10, rate: 1000)
    recorder.write([Int16](repeating: 2, count: 1000), at: 12, rate: 1000)
    recorder.finish()
    #expect(try Data(contentsOf: recorder.take.motionFile).count == 41)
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

import AVFoundation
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

@Test func threeFingersSlideAlongOneAxis() {
    var rig = MotionRig()
    let axes = SceneAxis.directions(turn: 0)
    // Looking straight down with the top of the device towards the scene's Y.
    let down = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
    _ = rig.apply(Pose(time: 0, position: .zero, rotation: down))
    #expect(rig.axis(along: [1, 0.3], axes: axes) == 0)
    #expect(rig.axis(along: [0.3, 1], axes: axes) == 1)
    // The scene follows the fingers to the right, so the camera goes left, and never off the axis.
    rig.slide([1, 0.3], along: axes[0])
    #expect(simd_distance(rig.apply(Pose(time: 0, position: .zero, rotation: down)).position, [-1, 0, 0]) < 1e-5)

    // Looking level, up and down is Z.
    rig = MotionRig()
    _ = rig.apply(pose(0))
    #expect(rig.axis(along: [0.2, 1], axes: axes) == 2)
    #expect(rig.axis(along: [1, 0.2], axes: axes) == 0)
    // With the room turned a quarter circle, right in the picture is the scene's Y.
    #expect(rig.axis(along: [1, 0.2], axes: SceneAxis.directions(turn: .pi / 2)) == 1)
}

private func color(_ pixels: [UInt8], _ x: Int, _ y: Int, width: Int) -> [Int] {
    pixels[(y * width + x) * 4..<(y * width + x) * 4 + 4].map(Int.init)
}

private func viewPayload(spread: Float, width: UInt16 = 0, height: UInt16 = 0, cover: Data = Data()) throws -> Data {
    var data = Data([7, 0, 0, 0])
    withUnsafeBytes(of: spread.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: width.littleEndian) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: height.littleEndian) { data.append(contentsOf: $0) }
    if !cover.isEmpty { data.append(try (cover as NSData).compressed(using: .zlib) as Data) }
    return data
}

@Test func greenScreenKeepsOnlyThePerson() throws {
    let screen = try #require(GreenScreen())
    let frame = try #require(CameraFrame.example(time: .pi))  // The person stands in the middle.
    screen.add(frame, strength: 0.5, wait: true)
    // Blender sees half as much as the camera, so the person looks twice as large.
    let view = try #require(PersonView(payload: viewPayload(spread: 0.6)))
    #expect(view.frame == 7 && view.width == 0)
    let pixels = try #require(screen.snapshot(view: view, pictureAspect: 4.0 / 3, width: 400, height: 300))
    let body = color(pixels, 200, 280, width: 400)
    #expect(body[3] == 255 && abs(body[2] - 200) < 8 && abs(body[1] - 120) < 8 && abs(body[0] - 90) < 8, "\(body)")
    #expect(color(pixels, 20, 280, width: 400) == [0, 0, 0, 0])
    #expect(color(pixels, 296, 280, width: 400)[3] == 255)  // 0.17 / 0.6 * 300 * 2 = 102 points wide each way
    #expect(color(pixels, 310, 280, width: 400)[3] == 0)

    // The right half of the scene is nearer than the person.
    let cover = Data((0..<8).map { $0 % 4 < 2 ? 0 : 255 })
    let hidden = try #require(PersonView(payload: viewPayload(spread: 0.6, width: 4, height: 2, cover: cover)))
    let partly = try #require(screen.snapshot(view: hidden, pictureAspect: 4.0 / 3, width: 400, height: 300))
    #expect(color(partly, 130, 280, width: 400)[3] == 255)
    #expect(color(partly, 270, 280, width: 400) == [0, 0, 0, 0])
}

@Test func removesACustomColor() throws {
    let screen = try #require(GreenScreen())
    let view = try #require(PersonView(payload: viewPayload(spread: 1.2)))
    for backdrop in [SIMD3<Double>(30, 60, 160), [20, 40, 110], [170, 40, 160], [40, 170, 60]] {
        let frame = try #require(CameraFrame.example(time: .pi, screen: backdrop))
        let picked = try #require(frame.color(at: CGPoint(x: 0.1, y: 0.5)))
        #expect(abs(picked.red * 255 - backdrop.x) < 4 && abs(picked.green * 255 - backdrop.y) < 4 && abs(picked.blue * 255 - backdrop.z) < 4)
        #expect(!picked.isTooGray)
        screen.add(frame, strength: 0.5, color: picked, wait: true)
        let pixels = try #require(screen.snapshot(view: view, pictureAspect: 4.0 / 3, width: 400, height: 300))
        let body = color(pixels, 200, 280, width: 400)
        #expect(body[3] == 255 && abs(body[2] - 200) < 8 && abs(body[1] - 120) < 8 && abs(body[0] - 90) < 8, "\(backdrop) \(body)")
        #expect(color(pixels, 20, 280, width: 400) == [0, 0, 0, 0], "\(backdrop)")
    }
    // A darker part of the screen goes too.
    let shade = try #require(CameraFrame.example(time: .pi, screen: [20, 40, 107]))
    screen.clear()
    screen.add(shade, strength: 0.5, color: KeyColor(red: 30 / 255, green: 60 / 255, blue: 160 / 255), wait: true)
    let pixels = try #require(screen.snapshot(view: view, pictureAspect: 4.0 / 3, width: 400, height: 300))
    #expect(color(pixels, 20, 280, width: 400)[3] == 0)
    #expect(KeyColor(red: 0.5, green: 0.5, blue: 0.5).isTooGray && KeyColor(red: 1, green: 1, blue: 1).isTooGray)
}

@Test func choosingAColorShowsTheWholePicture() throws {
    let screen = try #require(GreenScreen())
    let frame = try #require(CameraFrame.example(time: .pi))
    screen.add(frame, strength: 0.5, untouched: true, wait: true)
    let view = try #require(PersonView(payload: viewPayload(spread: 1.2)))
    let pixels = try #require(screen.snapshot(view: view, pictureAspect: 4.0 / 3, width: 400, height: 300))
    let back = color(pixels, 20, 280, width: 400)
    #expect(back[3] == 255 && abs(back[1] - 170) < 6 && abs(back[2] - 40) < 6)
}

@Test func findsWhatWasTappedInTheCameraPicture() throws {
    // Upright, the head at the top of the sensor's picture shows on the right, as in the test below.
    let upright = try #require(CameraFrame.example(time: .pi, turn: -90))
    let head = try #require(upright.position(of: CGPoint(x: 0.7, y: 0.5), viewSpread: 0.9, pictureAspect: 0.75))
    #expect(abs(head.x - 0.5) < 1e-9 && abs(head.y - 0.3) < 1e-9, "\(head)")
    let corner = try #require(upright.position(of: CGPoint(x: 0.5, y: 0.1), viewSpread: 0.9, pictureAspect: 0.75))
    #expect(abs(corner.x - 0.1) < 1e-9 && abs(corner.y - 0.5) < 1e-9, "\(corner)")
    // A wide lens in Blender sees past the camera's picture.
    #expect(upright.position(of: CGPoint(x: 0.02, y: 0.5), viewSpread: 2, pictureAspect: 0.75) == nil)
}

@Test func keepsSettingsFromOlderVersions() throws {
    let old = Data(#"{"isOn":true,"strength":0.8,"isPlaced":true,"distance":5}"#.utf8)
    let settings = try JSONDecoder().decode(GreenScreenSettings.self, from: old)
    #expect(settings == GreenScreenSettings(isOn: true, strength: 0.8, isPlaced: true, distance: 5) && settings.key == nil)
}

@Test func rejectsMasksOfTheWrongSize() throws {
    let huge = Data(count: 50_000_000)
    #expect(try PersonView(payload: viewPayload(spread: 0.6, width: 4, height: 2, cover: huge)) == nil)
    #expect(try PersonView(payload: viewPayload(spread: 0.6, width: 4, height: 2, cover: Data(count: 9))) == nil)
    #expect(try PersonView(payload: viewPayload(spread: 0.6, width: 4, height: 2, cover: Data(count: 7))) == nil)
    #expect(try PersonView(payload: viewPayload(spread: 0.6, width: 4, height: 2, cover: Data(count: 8)))?.cover.count == 8)
}

@Test func greenScreenTurnsWithTheDevice() throws {
    let screen = try #require(GreenScreen())
    // Upright, the left edge of the sensor's picture is at the top, so the head at its top is on the right.
    let frame = try #require(CameraFrame.example(time: .pi, turn: CameraFrame.turn(for: .portrait)))
    #expect(abs(frame.uprightSpread - 0.9) < 1e-9)
    screen.add(frame, strength: 0.5, wait: true)
    let view = try #require(PersonView(payload: viewPayload(spread: 0.9)))
    let pixels = try #require(screen.snapshot(view: view, pictureAspect: 0.75, width: 300, height: 400))
    #expect(color(pixels, 20, 200, width: 300)[3] == 255)   // Feet
    #expect(color(pixels, 210, 200, width: 300)[3] == 255)  // Head
    #expect(color(pixels, 290, 200, width: 300)[3] == 0)
}

@Test func greenScreenShowsTheMatchingMoment() {
    #expect(GreenScreen.nearest([0, 1, 2, 3], to: 1.9) == 2)
    #expect(GreenScreen.nearest([0, 0], to: 1) == nil)
    #expect(PersonView(payload: Data([1, 2, 3])) == nil)
}

@Test func filmingSavesFramesAndTheirTimes() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = try TakeRecorder(root: root)
    recorder.film(with: GreenScreenSettings(isOn: true, isPlaced: true, distance: 4))
    let times = (0..<12).map { 100 + Double($0) / 30 }
    for time in times {
        recorder.append(try #require(CameraFrame.example(time: time)))
        try await Task.sleep(for: .milliseconds(33))
    }
    recorder.finish()
    #expect(!recorder.lostFootage)
    let stamps = try Data(contentsOf: recorder.take.stampsFile).withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
    #expect(stamps.count > 6 && Set(stamps).isSubset(of: times) && stamps == stamps.sorted())
    let video = AVURLAsset(url: recorder.take.footageFile)
    let track = try #require(try await video.loadTracks(withMediaType: .video).first)
    let (size, length) = try await (track.load(.naturalSize), video.load(.duration))
    #expect(size == CGSize(width: 640, height: 480))
    #expect(abs(length.seconds * 60 - Double(stamps.count)) < 1.1)
    let info = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: recorder.take.footageInfoFile)) as? [String: Double])
    #expect(info["distance"] == 4 && info["spread"] == 1.2)
}

@Test func filmingSavesTheCustomColor() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = try TakeRecorder(root: root)
    recorder.film(with: GreenScreenSettings(isOn: true, isCustom: true, color: KeyColor(red: 0.25, green: 0.5, blue: 0.75)))
    recorder.append(try #require(CameraFrame.example(time: 100)))
    recorder.finish()
    let info = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: recorder.take.footageInfoFile)) as? [String: Any])
    #expect(info["color"] as? [Double] == [0.25, 0.5, 0.75])
}

@Test func filmingKeepsUpWithTheCamera() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = try TakeRecorder(root: root)
    recorder.film(with: GreenScreenSettings(isOn: true))
    let example = try #require(CameraFrame.example(time: 0, width: 1920, height: 1440))
    let clock = ContinuousClock(), start = clock.now
    for i in 0..<90 {
        var frame = example
        frame.time = 100 + Double(i) / 60
        recorder.append(frame)
        try await clock.sleep(until: start + .seconds(Double(i + 1) / 60))
    }
    recorder.finish()
    let count = try Data(contentsOf: recorder.take.stampsFile).count / 8
    #expect(!recorder.lostFootage && count >= 75, "\(count) of 90 frames")
    print("FOOTAGE \(count) of 90 frames")
}

import Foundation
import Network
import QuartzCore
import UIKit

struct SceneState: Equatable, Sendable, Decodable {
    var problem: String?
    var camera: String?
    var lens: Double?
    var dof: Bool?
    var fstop: Double?
    var focus: Double?
    var shading: String?
}

/// What the open Blender file has to choose from.
struct Library: Equatable, Sendable, Decodable {
    struct Take: Equatable, Sendable, Decodable, Identifiable {
        var id: String
        var name: String
        var seconds: Double
        var star: Bool
        var used: Bool
    }
    struct Spot: Equatable, Sendable, Decodable, Identifiable { var id: Int; var name: String }

    var cameras: [String] = []
    var spots: [Spot] = []
    var takes: [Take] = []
    var playing: String?
}

enum LinkEvent: Sendable {
    case connected
    case state(SceneState)
    case library(Library)
    case focus(FocusPull)
    /// What's under the fingers: how far away it is, and how wide the view is per metre of distance.
    /// `turn` is how far the device's room is turned to fit the scene.
    case depth(Double, spread: Double, turn: Double)
    case notice(String)
    case busy(Bool)
    case frame(CGImage, time: TimeInterval, view: PersonView?)
    case recording(take: String, header: Data)
    case recordFailed(take: String, String)
    case takeSaved(take: String, name: String)
    case takeFailed(take: String, String)
    /// `retry` is false when trying again can't help, such as a rejected pairing code.
    case closed(String, retry: Bool)
}

/// One connection attempt and, if it succeeds, the session. Everything runs on `queue`.
final class Link: @unchecked Sendable {
    private let queue = DispatchQueue(label: "blendercam.link", qos: .userInteractive)
    private let pairing: Pairing
    private let device: String
    private let onEvent: @Sendable (LinkEvent) -> Void
    private var hosts: [String]
    private var connection: NWConnection?
    private var nonce = ""
    private var serverNonce = ""
    private var ready = false
    private var outgoing: Signer?
    private var incoming: Signer?
    private var finished = false
    private var unsentPoses = 0
    private var lastReceived = 0.0
    private var isBusy = false
    private var timer: DispatchSourceTimer?
    private var uploads: [StoredTake] = []
    private var chunks: [Data] = []
    private var chunksInFlight = 0
    private var view: PersonView?

    init(pairing: Pairing, device: String, onEvent: @escaping @Sendable (LinkEvent) -> Void) {
        self.pairing = pairing
        self.device = device
        self.onEvent = onEvent
        hosts = pairing.hosts
    }

    func start() { queue.async { self.tryNextHost() } }

    func cancel() {
        queue.async {
            self.finished = true
            self.tearDown()
        }
    }

    func send(_ pose: Pose) {
        queue.async {
            // A stale pose is useless, so drop them while the network is stalled. Flagged ones matter.
            guard self.ready, self.unsentPoses < 4 || !pose.flags.isEmpty
                || pose.lens + pose.focus + pose.aperture > 0 else { return }
            self.unsentPoses += 1
            self.write(.pose, pose.payload) { self.unsentPoses -= 1 }
        }
    }

    /// Sends a request such as `["t": "take-play", "take": id]`.
    func request(_ json: [String: Any]) {
        let data = Wire.encode(json)
        queue.async { if self.ready { self.write(.json, data) } }
    }

    func setQuality(_ quality: StreamQuality) { request(["t": "quality", "value": quality.rawValue]) }

    func startRecording(take: String, fromCurrentFrame: Bool, time: TimeInterval) {
        request(["t": "record", "take": take, "time": time, "from": fromCurrentFrame ? "current" : "start"])
    }

    func stopRecording(take: String) { request(["t": "stop", "take": take]) }

    // MARK: Sending takes

    func upload(_ takes: [StoredTake]) {
        queue.async {
            guard self.ready else { return }
            self.uploads += takes
            self.sendChunks()
        }
    }

    /// Two chunks at a time, so that poses don't queue up behind a long recording.
    private func sendChunks() {
        if chunks.isEmpty, chunksInFlight == 0, !uploads.isEmpty { open(uploads.removeFirst()) }
        while chunksInFlight < 2, !chunks.isEmpty {
            write(.chunk, chunks.removeFirst())
            chunksInFlight += 1
        }
    }

    private func open(_ take: StoredTake) {
        let isOld = FileManager.default.fileExists(atPath: take.oldMotionFile.path)
        guard let headerData = try? Data(contentsOf: take.headerFile),
              let header = try? JSONSerialization.jsonObject(with: headerData),
              let motion = try? Data(contentsOf: isOld ? take.oldMotionFile : take.motionFile, options: .mappedIfSafe)
        else { return onEvent(.takeFailed(take: take.id, "The recording couldn't be read.")) }
        let info = (try? Data(contentsOf: take.audioInfoFile))
            .flatMap { try? JSONDecoder().decode(StoredTake.Audio.self, from: $0) }
        let audio = info == nil ? Data() : (try? Data(contentsOf: take.audioFile, options: .mappedIfSafe)) ?? Data()
        var stamps = Data(), footage = Data(), footageInfo: Any = [String: Any]()
        if let info = try? Data(contentsOf: take.footageInfoFile),
           let decoded = try? JSONSerialization.jsonObject(with: info),
           let video = try? Data(contentsOf: take.footageFile, options: .alwaysMapped), !video.isEmpty {
            footageInfo = decoded
            footage = video
            stamps = (try? Data(contentsOf: take.stampsFile)) ?? Data()
        }
        write(.json, Wire.encode(["t": "take", "take": take.id, "header": header,
                                  "stamps": stamps.count, "footage": footage.count, "footageInfo": footageInfo,
                                  "motion": motion.count, "stride": isOld ? 41 : Pose.size, "audio": audio.count,
                                  "audioStart": info?.start ?? 0, "rate": info?.rate ?? 0]))
        // Slices share the mapped files, so this doesn't load the whole take.
        let size = 60_000
        chunks = [motion, audio, stamps, footage].flatMap { data in
            stride(from: 0, to: data.count, by: size).map { data[$0..<min($0 + size, data.count)] }
        }
    }

    // MARK: Connecting

    private func tryNextHost() {
        guard !finished else { return }
        tearDown()
        guard !hosts.isEmpty else {
            return finish("Can't reach \(pairing.name). Check that BlenderCam is started in Blender and both devices are on the same network.", retry: true)
        }
        let host = hosts.removeFirst()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        guard let port = NWEndpoint.Port(rawValue: pairing.port) else { return finish("Bad port", retry: false) }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, connection === self.connection else { return }
            switch state {
            case .ready: self.receive(on: connection)
            case .failed: self.lost()
            default: break  // `.waiting` ends through the timeout below.
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { [weak self, weak connection] in
            guard let self, let connection, connection === self.connection, !self.ready else { return }
            self.tryNextHost()
        }
    }

    private func lost() {
        guard !finished else { return }
        if ready { finish("Lost the connection to \(pairing.name).", retry: true) } else { tryNextHost() }
    }

    private func finish(_ reason: String, retry: Bool) {
        guard !finished else { return }
        finished = true
        tearDown()
        onEvent(.closed(reason, retry: retry))
    }

    private func tearDown() {
        timer?.cancel()
        timer = nil
        ready = false
        incoming = nil
        outgoing = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    // MARK: Messages

    private func write(_ kind: Wire.Kind, _ payload: Data = Data(), sent: (@Sendable () -> Void)? = nil) {
        let signed = outgoing?.sign(kind, payload) ?? payload
        connection?.send(content: Wire.pack(kind, signed), completion: .contentProcessed { _ in sent?() })
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] header, _, _, _ in
            guard let self, connection === self.connection else { return }
            guard let header, header.count == 5 else { return self.lost() }
            let length = header.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard (1...Wire.maxInbound).contains(length) else { return self.lost() }
            let kind = header[header.startIndex + 4]
            guard length > 1 else { return self.lost() }  // Everything has a body or a signature.
            connection.receive(minimumIncompleteLength: length - 1, maximumLength: length - 1) { [weak self] body, _, _, _ in
                guard let self, connection === self.connection else { return }
                guard let body, body.count == length - 1 else { return self.lost() }
                guard let payload = self.incoming == nil ? body : self.incoming?.open(kind, body)
                else { return self.lost() }
                self.handle(Wire.Kind(rawValue: kind), payload)
                // Handling a message can end the connection.
                if connection === self.connection { self.receive(on: connection) }
            }
        }
    }

    private func handle(_ kind: Wire.Kind?, _ body: Data) {
        lastReceived = CACurrentMediaTime()
        if isBusy {
            isBusy = false
            onEvent(.busy(false))
        }
        switch kind {
        case .json:
            if let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] { handle(message, body) }
        case .video where ready:
            showFrame(body)
            view = nil
            write(.ack)
        case .view where ready:
            view = PersonView(payload: body)
        case .chunk where ready:
            chunksInFlight -= 1
            sendChunks()
        default: break
        }
    }

    private func handle(_ message: [String: Any], _ body: Data) {
        switch message["t"] as? String {
        case "hello" where !ready:
            guard message["v"] as? Int == Wire.version else { return versionMismatch() }
            serverNonce = message["nonce"] as? String ?? ""
            nonce = UUID().uuidString
            write(.json, Wire.encode([
                "t": "auth", "v": Wire.version, "nonce": nonce, "device": device,
                "mac": Wire.mac(token: pairing.token, role: "client", serverNonce, nonce)]))
        case "denied" where !ready:
            if message["reason"] as? String == "version" { return versionMismatch() }
            finish("\(pairing.name) no longer accepts this pairing. Scan the code in Blender again.", retry: false)
        case "welcome" where !ready && !nonce.isEmpty:
            guard message["mac"] as? String == Wire.mac(token: pairing.token, role: "server", nonce, serverNonce)
            else { return tryNextHost() }  // Something else answered at this address.
            outgoing = Signer(token: pairing.token, role: "app-messages", serverNonce: serverNonce, clientNonce: nonce)
            incoming = Signer(token: pairing.token, role: "blender-messages", serverNonce: serverNonce, clientNonce: nonce)
            ready = true
            startKeepAlive()
            onEvent(.connected)
        case "state" where ready:
            if let state = try? JSONDecoder().decode(SceneState.self, from: body) { onEvent(.state(state)) }
        case "library" where ready:
            if let library = try? JSONDecoder().decode(Library.self, from: body) { onEvent(.library(library)) }
        case "focus" where ready:
            if let to = message["to"] as? Double, to > 0 {
                onEvent(.focus(FocusPull(from: Float(message["from"] as? Double ?? 0), to: Float(to))))
            }
        case "depth" where ready:
            if let distance = message["distance"] as? Double, let spread = message["spread"] as? Double, distance > 0, spread > 0 {
                onEvent(.depth(distance, spread: spread, turn: message["turn"] as? Double ?? 0))
            }
        case "notice" where ready:
            onEvent(.notice(message["text"] as? String ?? ""))
        case "recording" where ready:
            guard let take = message["take"] as? String, let header = message["header"],
                  let data = try? JSONSerialization.data(withJSONObject: header) else { return }
            onEvent(.recording(take: take, header: data))
        case "record-failed" where ready:
            onEvent(.recordFailed(take: message["take"] as? String ?? "", message["reason"] as? String ?? ""))
        case "take-saved" where ready:
            onEvent(.takeSaved(take: message["take"] as? String ?? "", name: message["name"] as? String ?? "Take"))
            sendChunks()
        case "take-failed" where ready:
            onEvent(.takeFailed(take: message["take"] as? String ?? "", message["reason"] as? String ?? ""))
            sendChunks()
        default: break
        }
    }

    private func versionMismatch() {
        finish("The app and the Blender add-on are different versions. Update both.", retry: false)
    }

    private func showFrame(_ body: Data) {
        guard let frame = VideoFrame(payload: body),
              let image = UIImage(data: frame.jpeg)?.preparingForDisplay()?.cgImage else { return }
        onEvent(.frame(image, time: frame.poseTime, view: view?.frame == frame.id ? view : nil))
    }

    private func startKeepAlive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Generous, because Blender can't answer while it's busy, such as when it first compiles
            // the shaders for Material Preview.
            let silence = CACurrentMediaTime() - self.lastReceived
            if silence > 20 { return self.lost() }
            if silence > 2, !self.isBusy {
                self.isBusy = true
                self.onEvent(.busy(true))
            }
            self.write(.json, Wire.encode(["t": "ping"]))
        }
        timer.resume()
        self.timer = timer
    }
}

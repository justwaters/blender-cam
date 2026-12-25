import Foundation
import Network
import QuartzCore
import UIKit

struct SceneState: Equatable, Sendable {
    var problem: String?
    var camera: String?
    var lens: Double?
}

enum LinkEvent: Sendable {
    case connected
    case state(SceneState)
    case frame(CGImage, delay: TimeInterval?)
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
    private var finished = false
    private var unsentPoses = 0
    private var lastReceived = 0.0
    private var timer: DispatchSourceTimer?
    private var uploads: [StoredTake] = []
    private var chunks: [Data] = []
    private var chunksInFlight = 0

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
            guard self.ready, self.unsentPoses < 4 || !pose.flags.isEmpty || pose.lens > 0 else { return }
            self.unsentPoses += 1
            self.connection?.send(content: Wire.pack(.pose, pose.payload), completion: .contentProcessed { _ in
                self.unsentPoses -= 1
            })
        }
    }

    func setQuality(_ quality: StreamQuality) {
        queue.async {
            guard self.ready else { return }
            self.write(Wire.pack(json: ["t": "quality", "value": quality.rawValue]))
        }
    }

    func startRecording(take: String, fromCurrentFrame: Bool, time: TimeInterval) {
        queue.async {
            guard self.ready else { return }
            self.write(Wire.pack(json: ["t": "record", "take": take, "time": time,
                                        "from": fromCurrentFrame ? "current" : "start"]))
        }
    }

    func stopRecording(take: String) {
        queue.async {
            if self.ready { self.write(Wire.pack(json: ["t": "stop", "take": take])) }
        }
    }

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
            write(Wire.pack(.chunk, chunks.removeFirst()))
            chunksInFlight += 1
        }
    }

    private func open(_ take: StoredTake) {
        guard let headerData = try? Data(contentsOf: take.headerFile),
              let header = try? JSONSerialization.jsonObject(with: headerData),
              let motion = try? Data(contentsOf: take.motionFile, options: .mappedIfSafe)
        else { return onEvent(.takeFailed(take: take.id, "The recording couldn't be read.")) }
        let info = (try? Data(contentsOf: take.audioInfoFile))
            .flatMap { try? JSONDecoder().decode(StoredTake.Audio.self, from: $0) }
        let audio = info == nil ? Data() : (try? Data(contentsOf: take.audioFile, options: .mappedIfSafe)) ?? Data()
        write(Wire.pack(json: ["t": "take", "take": take.id, "header": header,
                               "motion": motion.count, "audio": audio.count,
                               "audioStart": info?.start ?? 0, "rate": info?.rate ?? 0]))
        // Slices share the mapped files, so this doesn't load the whole take.
        let size = 60_000
        chunks = [motion, audio].flatMap { data in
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
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    // MARK: Messages

    private func write(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] header, _, _, _ in
            guard let self, connection === self.connection else { return }
            guard let header, header.count == 5 else { return self.lost() }
            let length = header.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard (1...Wire.maxInbound).contains(length) else { return self.lost() }
            let kind = Wire.Kind(rawValue: header[header.startIndex + 4])
            guard length > 1 else {
                self.handle(kind, Data())
                return self.receive(on: connection)
            }
            connection.receive(minimumIncompleteLength: length - 1, maximumLength: length - 1) { [weak self] body, _, _, _ in
                guard let self, connection === self.connection else { return }
                guard let body, body.count == length - 1 else { return self.lost() }
                self.handle(kind, body)
                // Handling a message can end the connection.
                if connection === self.connection { self.receive(on: connection) }
            }
        }
    }

    private func handle(_ kind: Wire.Kind?, _ body: Data) {
        lastReceived = CACurrentMediaTime()
        switch kind {
        case .json:
            if let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] { handle(message) }
        case .video where ready:
            showFrame(body)
            write(Wire.pack(.ack))
        case .chunk where ready:
            chunksInFlight -= 1
            sendChunks()
        default: break
        }
    }

    private func handle(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "hello" where !ready:
            guard message["v"] as? Int == Wire.version else { return versionMismatch() }
            serverNonce = message["nonce"] as? String ?? ""
            nonce = UUID().uuidString
            write(Wire.pack(json: [
                "t": "auth", "v": Wire.version, "nonce": nonce, "device": device,
                "mac": Wire.mac(token: pairing.token, role: "client", serverNonce, nonce)]))
        case "denied" where !ready:
            if message["reason"] as? String == "version" { return versionMismatch() }
            finish("\(pairing.name) no longer accepts this pairing. Scan the code in Blender again.", retry: false)
        case "welcome" where !ready && !nonce.isEmpty:
            guard message["mac"] as? String == Wire.mac(token: pairing.token, role: "server", nonce, serverNonce)
            else { return tryNextHost() }  // Something else answered at this address.
            ready = true
            startKeepAlive()
            onEvent(.connected)
        case "state" where ready:
            onEvent(.state(SceneState(problem: message["problem"] as? String,
                                      camera: message["camera"] as? String,
                                      lens: message["lens"] as? Double)))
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
        let delay = frame.poseTime > 0 ? CACurrentMediaTime() - frame.poseTime : nil
        onEvent(.frame(image, delay: delay))
    }

    private func startKeepAlive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Generous, because Blender can't answer while it's busy with something long.
            if CACurrentMediaTime() - self.lastReceived > 8 { return self.lost() }
            self.write(Wire.pack(json: ["t": "ping"]))
        }
        timer.resume()
        self.timer = timer
    }
}

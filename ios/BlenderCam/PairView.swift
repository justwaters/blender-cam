import AVFoundation
import SwiftUI

struct PairView: View {
    @Environment(AppModel.self) private var model
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var wrongCode = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 32) { instructions.frame(width: 300); scanner.frame(minWidth: 320) }
            VStack(spacing: 24) { instructions; scanner }
        }
        .padding(24)
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to Blender").font(.title.bold())
            Label("In a 3D viewport, press N and open the BlenderCam tab.", systemImage: "1.circle.fill")
            Label("Press Start.", systemImage: "2.circle.fill")
            Label("Point this device at the code.", systemImage: "3.circle.fill")
            if wrongCode {
                Text("That isn't a BlenderCam code.").foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var scanner: some View {
        Group {
            if AVCaptureDevice.default(for: .video) == nil {
                ContentUnavailableView("No Camera Here", systemImage: "qrcode.viewfinder",
                                       description: Text("This device can't scan codes."))
            } else if access == .authorized {
                CodeScanner { text in
                    if let pairing = URL(string: text).flatMap(Pairing.init(url:)) {
                        model.pair(pairing)
                    } else {
                        wrongCode = true
                    }
                }
            } else if access == .notDetermined {
                Button("Scan Code", systemImage: "qrcode.viewfinder") {
                    Task {
                        _ = await AVCaptureDevice.requestAccess(for: .video)
                        access = AVCaptureDevice.authorizationStatus(for: .video)
                    }
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            } else {
                ContentUnavailableView {
                    Label("Camera Access Is Off", systemImage: "camera")
                } description: {
                    Text("BlendrCam needs the camera to scan the code and track movement.")
                } actions: {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.white.opacity(0.06))
        .clipShape(.rect(cornerRadius: 20))
    }
}

/// Uses AVFoundation because VisionKit's scanner needs an A12 chip or newer.
private struct CodeScanner: UIViewRepresentable {
    let onCode: (String) -> Void

    func makeUIView(context: Context) -> Preview { Preview(onCode: onCode) }
    func updateUIView(_ view: Preview, context: Context) {}
    static func dismantleUIView(_ view: Preview, coordinator: ()) { view.stop() }

    final class Preview: UIView, AVCaptureMetadataOutputObjectsDelegate {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        private var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private let onCode: (String) -> Void
        private let session = AVCaptureSession()
        /// Starting and stopping block, so they stay off the main thread and in order.
        private let queue = DispatchQueue(label: "blendercam.scanner")
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var observer: NSKeyValueObservation?
        private var lastCode: String?

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
            super.init(frame: .zero)
            preview.videoGravity = .resizeAspectFill
            preview.session = session
            let output = AVCaptureMetadataOutput()
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input), session.canAddOutput(output) else { return }
            session.addInput(input)
            session.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.qr) else { return }
            output.metadataObjectTypes = [.qr]
            output.setMetadataObjectsDelegate(self, queue: .main)
            let rotation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
            self.rotation = rotation
            observer = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: .initial) { [weak self] _, _ in
                Task { @MainActor in self?.level() }
            }
            nonisolated(unsafe) let session = session
            queue.async { session.startRunning() }
        }

        required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

        private func level() {
            guard let angle = rotation?.videoRotationAngleForHorizonLevelPreview,
                  let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }

        /// Tracking needs the camera next.
        func stop() {
            nonisolated(unsafe) let session = session
            queue.async { session.stopRunning() }
        }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                                        from connection: AVCaptureConnection) {
            guard let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first
            else { return }
            MainActor.assumeIsolated {  // Delivered on the main queue, many times a second.
                guard text != lastCode else { return }
                lastCode = text
                onCode(text)
            }
        }
    }
}

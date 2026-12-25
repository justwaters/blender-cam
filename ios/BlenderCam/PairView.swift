import AVFoundation
import SwiftUI
import VisionKit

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
            if !DataScannerViewController.isSupported {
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

private struct CodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        try? scanner.startScanning()
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items {
                if let text = code.payloadStringValue { return onCode(text) }
            }
        }
    }
}

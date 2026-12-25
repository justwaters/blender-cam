import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.status {
            case .unpaired: PairView()
            case .connecting: ConnectingView()
            case .connected: ViewfinderView()
            case .stopped(let reason): StoppedView(reason: reason)
            }
        }
        .alert("Pair with \(model.offered?.name ?? "Blender")?",
               isPresented: Binding(get: { model.offered != nil }, set: { if !$0 { model.offered = nil } }),
               presenting: model.offered) { pairing in
            Button("Pair") { model.pair(pairing) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This device will control the camera in that copy of Blender.")
        }
    }
}

private struct ConnectingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text("Connecting to \(model.pairing?.name ?? "Blender")…").font(.headline)
            if let problem = model.lastProblem {
                Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button("Pair with a different computer") { model.forget() }.padding(.top, 8)
        }
        .frame(maxWidth: 440)
        .padding()
    }
}

private struct StoppedView: View {
    @Environment(AppModel.self) private var model
    let reason: String

    var body: some View {
        ContentUnavailableView {
            Label("Not Connected", systemImage: "wifi.exclamationmark")
        } description: {
            Text(reason)
        } actions: {
            Button("Scan Code") { model.forget() }.buttonStyle(.borderedProminent)
            Button("Try Again") { model.connect() }
        }
    }
}

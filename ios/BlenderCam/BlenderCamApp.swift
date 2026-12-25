import SwiftUI

@main
struct BlenderCamApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .onOpenURL { model.offer(url: $0) }
                .onChange(of: phase, initial: true) { _, phase in
                    if phase == .active { model.resume() }
                    if phase == .background { model.suspend() }
                }
        }
    }
}

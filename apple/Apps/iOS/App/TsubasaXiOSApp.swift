import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

@main
struct TsubasaXiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            RootNavigationView()
                .environment(appState)
                .preferredColorScheme(appState.config.settings.theme.preferredColorScheme)
                .task {
                    await appState.bootstrapIfNeeded()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    appState.handleScenePhaseChange(newPhase)
                }
                .onOpenURL { url in
                    appState.requestExternalImport(from: url)
                }
        }
    }
}

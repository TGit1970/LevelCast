import SwiftUI

@main
struct LevelCastApp: App {
    @StateObject private var env: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let env = AppEnvironment()
        _env = StateObject(wrappedValue: env)
        // Background tasks must be registered before launch finishes.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            BackgroundTasks.register(env: env)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(env)
                .environmentObject(env.library)
                .environmentObject(env.engine)
                .environmentObject(env.loudness)
                .environmentObject(env.adSkip)
                .environmentObject(env.autoDownloader)
                .environmentObject(env.downloads)
                .environmentObject(env.ui)
                .tint(.podcastsPurple)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // Coming back from the background: pick up episodes released meanwhile.
                Task { await env.refreshIfStale() }
            } else {
                env.library.saveNow()
                if phase == .background { BackgroundTasks.scheduleAll(env: env) }
            }
        }
    }
}

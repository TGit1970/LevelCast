import SwiftUI

@main
struct LevelCastApp: App {
    @StateObject private var env = AppEnvironment()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(env)
                .environmentObject(env.library)
                .environmentObject(env.engine)
                .environmentObject(env.loudness)
                .environmentObject(env.downloads)
                .environmentObject(env.ui)
                .tint(.podcastsPurple)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { env.library.saveNow() }
        }
    }
}

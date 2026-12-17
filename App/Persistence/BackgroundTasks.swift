import BackgroundTasks
import Foundation

/// Work iOS runs while LevelCast is closed:
/// - **refresh** (`BGAppRefreshTask`, ~30 s, when iOS expects you'll open the app soon): checks
///   followed feeds; if there are new episodes, asks for a download task.
/// - **download** (`BGProcessingTask`, minutes, typically while the phone is idle/charging and
///   online): downloads the new episodes on Wi-Fi and finds their ads.
/// iOS decides when these run, based on how you use the app; they never run if you force-quit
/// LevelCast from the app switcher.
@MainActor
enum BackgroundTasks {
    static let refreshID = "com.example.LevelCast.refresh"
    static let downloadID = "com.example.LevelCast.download"

    /// Must be called before the app finishes launching.
    static func register(env: AppEnvironment) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: .main) { task in
            MainActor.assumeIsolated { handleRefresh(task, env: env) }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: downloadID, using: .main) { task in
            MainActor.assumeIsolated { handleDownload(task, env: env) }
        }
    }

    /// Called when the app goes to the background.
    static func scheduleAll(env: AppEnvironment) {
        scheduleRefresh()
        if env.autoDownloader.isEnabled, !env.autoDownloader.candidates().isEmpty { scheduleDownload() }
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 45 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    static func scheduleDownload() {
        let request = BGProcessingTaskRequest(identifier: downloadID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handleRefresh(_ task: BGTask, env: AppEnvironment) {
        scheduleRefresh()   // keep the chain going
        let work = Task { @MainActor in
            await env.refreshAll(startDownloads: false)
            if env.autoDownloader.isEnabled, !env.autoDownloader.candidates().isEmpty { scheduleDownload() }
            env.library.saveNow()
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = { work.cancel() }
    }

    private static func handleDownload(_ task: BGTask, env: AppEnvironment) {
        let work = Task { @MainActor in
            let finished = await env.autoDownloader.runToCompletion()
            task.setTaskCompleted(success: finished)
        }
        task.expirationHandler = {
            MainActor.assumeIsolated {
                env.autoDownloader.cancel()
                work.cancel()
            }
        }
    }
}

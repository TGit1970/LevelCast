import SwiftUI

/// Diagnostic screen for `AdDetectionSpeedTest`. Reached from Ad Settings → Test Ad Detection Speed.
struct AdDetectionSpeedTestView: View {
    @EnvironmentObject private var engine: PlaybackEngine
    @EnvironmentObject private var downloads: DownloadManager
    @StateObject private var test = AdDetectionSpeedTest()
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Text("Transcribes the episode that's playing, on this iPhone, then asks the on-device AI about one stretch of it, and times each step. Nothing it finds changes playback.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Downloaded episodes start faster. To check background work, leave the app for a minute while it runs, then come back.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                if test.isRunning {
                    if let progress = test.progress {
                        ProgressView(value: progress) { Text("Transcribing \(Int(progress * 100))%") }
                    } else {
                        ProgressView("Getting ready…")
                    }
                    Button("Stop", role: .destructive) { test.cancel() }
                } else if let episode = engine.currentEpisode {
                    Button("Run Test on “\(episode.title)”") {
                        Haptics.tap()
                        copied = false
                        test.run(episode: episode, files: downloads)
                    }
                } else {
                    Text("Play an episode first.").foregroundStyle(.secondary)
                }
            }

            if !test.lines.isEmpty {
                Section {
                    Text(test.report)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    if !test.isRunning {
                        Button(copied ? "Copied" : "Copy Results") {
                            UIPasteboard.general.string = test.report
                            Haptics.success()
                            copied = true
                        }
                    }
                } header: {
                    Text("Results")
                }
            }
        }
        .navigationTitle("Ad Detection Speed")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { if test.isRunning { test.cancel() } }
    }
}

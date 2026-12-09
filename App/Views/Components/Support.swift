import SwiftUI
import UIKit

extension Color {
    /// The purple used throughout Apple Podcasts.
    static let podcastsPurple = Color(red: 0.69, green: 0.32, blue: 0.87)
}

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func firm() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}

enum TimeFormat {
    /// 3:07 or 1:03:07
    static func clock(_ t: TimeInterval) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let total = Int(t)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// -12:34
    static func remaining(_ t: TimeInterval) -> String { "-" + clock(max(0, t)) }

    /// "1 hr 5 min", "45 min", "1 min"
    static func humanDuration(_ t: TimeInterval) -> String {
        let minutes = max(1, Int((t / 60).rounded()))
        if minutes >= 60 {
            let h = minutes / 60, m = minutes % 60
            return m == 0 ? "\(h) hr" : "\(h) hr \(m) min"
        }
        return "\(minutes) min"
    }
}

struct ArtworkView: View {
    let url: URL?
    var size: CGFloat
    var cornerRadius: CGFloat = 10

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            default:
                ZStack {
                    LinearGradient(colors: [.podcastsPurple.opacity(0.8), .indigo.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "mic.fill")
                        .font(.system(size: size * 0.35))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(.black.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// Loading / failure / retry affordance used by network-backed screens.
struct LoadFailureView: View {
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't Load", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            if let retry {
                Button("Try Again", action: retry).buttonStyle(.borderedProminent)
            }
        }
    }
}

extension View {
    /// Shows the mini player above the tab bar, like Apple Podcasts.
    func miniPlayerInset() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayerView() }
    }

    func appDestinations() -> some View {
        navigationDestination(for: Podcast.self) { ShowDetailView(podcast: $0) }
            .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
    }
}

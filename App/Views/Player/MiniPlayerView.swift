import SwiftUI

/// The bar that sits above the tab bar. Tap or swipe up to open Now Playing.
struct MiniPlayerView: View {
    @EnvironmentObject private var engine: PlaybackEngine
    @EnvironmentObject private var ui: UIState

    var body: some View {
        if let episode = engine.currentEpisode {
            HStack(spacing: 12) {
                ArtworkView(url: episode.artworkURL, size: 40, cornerRadius: 6)

                Text(episode.title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if engine.state == .loading || engine.state == .buffering {
                    ProgressView().frame(width: 36, height: 36)
                } else {
                    Button {
                        Haptics.tap()
                        engine.togglePlayPause()
                    } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel(engine.isPlaying ? "Pause" : "Play")
                }

                Button {
                    Haptics.tap()
                    engine.skipForward()
                } label: {
                    Image(systemName: "goforward.30")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Skip forward 30 seconds")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Divider() }
            .contentShape(Rectangle())
            .onTapGesture { ui.isNowPlayingPresented = true }
            .gesture(
                DragGesture(minimumDistance: 20).onEnded { value in
                    if value.translation.height < -30 { ui.isNowPlayingPresented = true }
                }
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
            .accessibilityHint("Opens Now Playing")
        }
    }
}

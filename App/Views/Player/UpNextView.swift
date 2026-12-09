import SwiftUI

struct UpNextView: View {
    @EnvironmentObject private var engine: PlaybackEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if engine.queue.isEmpty {
                    ContentUnavailableView("Up Next is Empty", systemImage: "list.bullet",
                                           description: Text("Swipe an episode and choose Play Next or Play Last to add it here."))
                } else {
                    List {
                        ForEach(engine.queue) { episode in
                            HStack(spacing: 12) {
                                ArtworkView(url: episode.artworkURL, size: 48, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(episode.title).font(.subheadline).lineLimit(2)
                                    Text(episode.podcastTitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Haptics.tap()
                                engine.play(episode)
                            }
                        }
                        .onDelete { engine.removeFromQueue(at: $0) }
                        .onMove { engine.moveInQueue(from: $0, to: $1) }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Up Next")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !engine.queue.isEmpty { EditButton() }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

import SwiftUI

struct RootView: View {
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        TabView {
            NavigationStack { ListenNowView().appDestinations() }
                .miniPlayerInset()
                .tabItem { Label("Listen Now", systemImage: "play.circle.fill") }

            NavigationStack { BrowseView().appDestinations() }
                .miniPlayerInset()
                .tabItem { Label("Browse", systemImage: "square.grid.2x2.fill") }

            NavigationStack { LibraryView().appDestinations() }
                .miniPlayerInset()
                .tabItem { Label("Library", systemImage: "rectangle.stack.fill") }

            NavigationStack { SearchView().appDestinations() }
                .miniPlayerInset()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
        }
        .sheet(isPresented: $ui.isNowPlayingPresented) {
            NowPlayingView()
                .presentationDragIndicator(.visible)
        }
        .alert(item: $ui.alert) { item in
            Alert(title: Text(item.title), message: Text(item.message), dismissButton: .default(Text("OK")))
        }
    }
}

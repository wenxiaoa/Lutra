import SwiftUI

enum TVMainTab: Hashable {
    case home
    case library
    case search
    case favorites
    case settings
}

struct TVRootView: View {
    @ObservedObject var emby: EmbyService

    @State private var selectedTab: TVMainTab = .home
    @State private var homePath = NavigationPath()
    @State private var libraryPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var favoritesPath = NavigationPath()
    @State private var activePlayback: PlaybackLaunchRequest?
    @State private var showingAddServerSheet = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !emby.isLoggedIn {
                TVLoginView(emby: emby)
            } else {
                TabView(selection: $selectedTab) {
                    NavigationStack(path: $homePath) {
                        TVWatchNowView(
                            emby: emby,
                            onOpenItem: { openDetail($0, in: &homePath) },
                            onPlayItem: { launchPlayback($0) }
                        )
                        .navigationDestination(for: DetailNavigationRoute.self) { route in
                            TVMediaDetailView(
                                item: route.item,
                                emby: emby,
                                onPlay: { launchPlayback($0) },
                                onSelectItem: { openDetail($0, in: &homePath) },
                                onSelectPerson: { homePath.append(SelectedPersonRoute(id: $0.Id ?? $0.Name, name: $0.Name, role: $0.Role)) }
                            )
                        }
                        .navigationDestination(for: SelectedPersonRoute.self) { person in
                            TVPersonDetailView(
                                person: person,
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &homePath) },
                                onPlayItem: { launchPlayback($0) }
                            )
                        }
                    }
                    .tabItem {
                        Label("首页", systemImage: "house.fill")
                    }
                    .tag(TVMainTab.home)

                    NavigationStack(path: $libraryPath) {
                        TVLibraryTabView(
                            emby: emby,
                            onOpenItem: { openDetail($0, in: &libraryPath) },
                            onPlayItem: { launchPlayback($0) }
                        )
                        .navigationDestination(for: DetailNavigationRoute.self) { route in
                            TVMediaDetailView(
                                item: route.item,
                                emby: emby,
                                onPlay: { launchPlayback($0) },
                                onSelectItem: { openDetail($0, in: &libraryPath) },
                                onSelectPerson: { libraryPath.append(SelectedPersonRoute(id: $0.Id ?? $0.Name, name: $0.Name, role: $0.Role)) }
                            )
                        }
                        .navigationDestination(for: SelectedPersonRoute.self) { person in
                            TVPersonDetailView(
                                person: person,
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &libraryPath) },
                                onPlayItem: { launchPlayback($0) }
                            )
                        }
                    }
                    .tabItem {
                        Label("媒体库", systemImage: "square.grid.2x2.fill")
                    }
                    .tag(TVMainTab.library)

                    NavigationStack(path: $searchPath) {
                        TVSearchView(
                            emby: emby,
                            onOpenItem: { openDetail($0, in: &searchPath) },
                            onPlayItem: { launchPlayback($0) }
                        )
                        .navigationDestination(for: DetailNavigationRoute.self) { route in
                            TVMediaDetailView(
                                item: route.item,
                                emby: emby,
                                onPlay: { launchPlayback($0) },
                                onSelectItem: { openDetail($0, in: &searchPath) },
                                onSelectPerson: { searchPath.append(SelectedPersonRoute(id: $0.Id ?? $0.Name, name: $0.Name, role: $0.Role)) }
                            )
                        }
                        .navigationDestination(for: SelectedPersonRoute.self) { person in
                            TVPersonDetailView(
                                person: person,
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &searchPath) },
                                onPlayItem: { launchPlayback($0) }
                            )
                        }
                    }
                    .tabItem {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    .tag(TVMainTab.search)

                    NavigationStack(path: $favoritesPath) {
                        TVFavoritesView(
                            emby: emby,
                            onOpenItem: { openDetail($0, in: &favoritesPath) },
                            onPlayItem: { launchPlayback($0) }
                        )
                        .navigationDestination(for: DetailNavigationRoute.self) { route in
                            TVMediaDetailView(
                                item: route.item,
                                emby: emby,
                                onPlay: { launchPlayback($0) },
                                onSelectItem: { openDetail($0, in: &favoritesPath) },
                                onSelectPerson: { favoritesPath.append(SelectedPersonRoute(id: $0.Id ?? $0.Name, name: $0.Name, role: $0.Role)) }
                            )
                        }
                        .navigationDestination(for: SelectedPersonRoute.self) { person in
                            TVPersonDetailView(
                                person: person,
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &favoritesPath) },
                                onPlayItem: { launchPlayback($0) }
                            )
                        }
                    }
                    .tabItem {
                        Label("收藏", systemImage: "heart.fill")
                    }
                    .tag(TVMainTab.favorites)

                    NavigationStack {
                        TVSettingsView(
                            emby: emby,
                            onAddServer: { showingAddServerSheet = true }
                        )
                    }
                    .tabItem {
                        Label("设置", systemImage: "gearshape.fill")
                    }
                    .tag(TVMainTab.settings)
                }
                .fullScreenCover(item: $activePlayback) { req in
                    TVCinemaPlayerView(
                        request: req,
                        emby: emby,
                        onDismiss: { activePlayback = nil }
                    )
                    .ignoresSafeArea()
                }
                .sheet(isPresented: $showingAddServerSheet) {
                    TVLoginView(emby: emby, isSheet: true, onDismiss: { showingAddServerSheet = false })
                }
            }
        }
        .task {
            if emby.isLoggedIn && emby.librarySections.isEmpty {
                await emby.fetchHomeContent(force: false)
            }
        }
    }

    private func openDetail(_ item: EmbyItem, in path: inout NavigationPath) {
        path.append(DetailNavigationRoute(item: item))
    }

    private func launchPlayback(_ request: PlaybackLaunchRequest) {
        activePlayback = request
    }
}

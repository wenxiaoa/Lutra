import SwiftUI

enum TVMainTab: Hashable {
    case home
    case search
    case favorites
    case settings
}

struct LibraryNavigationRoute: Hashable {
    let libraryId: String
}

struct TVRootView: View {
    @ObservedObject var emby: EmbyService

    @State private var selectedTab: TVMainTab = .home
    @State private var selectedLibraryId: String?
    @State private var homePath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var favoritesPath = NavigationPath()
    @State private var activePlayback: PlaybackLaunchRequest?
    @State private var showingAddServerSheet = false

    var body: some View {
        Group {
            if !emby.isLoggedIn {
                TVLoginView(emby: emby)
            } else {
                TabView(selection: $selectedTab) {
                    Tab("搜索", systemImage: "magnifyingglass", value: TVMainTab.search, role: .search) {
                        NavigationStack(path: $searchPath) {
                            TVSearchView(
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &searchPath) },
                                onPlayItem: { launchPlayback($0) }
                            )
                            .navigationDestination(for: DetailNavigationRoute.self) { route in
                                routeDestination(route, path: $searchPath)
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
                    }

                    Tab("首页", systemImage: "house.fill", value: TVMainTab.home) {
                        NavigationStack(path: $homePath) {
                            TVWatchNowView(
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &homePath) },
                                onPlayItem: { launchPlayback($0) },
                                onOpenLibrary: { lib in
                                    selectedLibraryId = lib.Id
                                    homePath.append(LibraryNavigationRoute(libraryId: lib.Id))
                                }
                            )
                            .navigationDestination(for: LibraryNavigationRoute.self) { route in
                                TVLibraryTabView(
                                    emby: emby,
                                    selectedLibraryId: Binding(
                                        get: { selectedLibraryId ?? route.libraryId },
                                        set: { selectedLibraryId = $0 }
                                    ),
                                    onOpenItem: { openDetail($0, in: &homePath) },
                                    onPlayItem: { launchPlayback($0) }
                                )
                            }
                            .navigationDestination(for: DetailNavigationRoute.self) { route in
                                routeDestination(route, path: $homePath)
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
                    }

                    Tab("收藏", systemImage: "heart.fill", value: TVMainTab.favorites) {
                        NavigationStack(path: $favoritesPath) {
                            TVFavoritesView(
                                emby: emby,
                                onOpenItem: { openDetail($0, in: &favoritesPath) },
                                onPlayItem: { launchPlayback($0) }
                            )
                            .navigationDestination(for: DetailNavigationRoute.self) { route in
                                routeDestination(route, path: $favoritesPath)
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
                    }

                    Tab("设置", systemImage: "gearshape.fill", value: TVMainTab.settings) {
                        NavigationStack {
                            TVSettingsView(
                                emby: emby,
                                onAddServer: { showingAddServerSheet = true }
                            )
                        }
                    }
                }
                .tabViewStyle(.sidebarAdaptable)
                .id(emby.activeProfileId ?? "logged-out")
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
        .onChange(of: emby.activeProfileId) { _, _ in
            homePath = NavigationPath()
            searchPath = NavigationPath()
            favoritesPath = NavigationPath()
            selectedLibraryId = nil
            activePlayback = nil
        }
        .task {
            if emby.isLoggedIn && emby.librarySections.isEmpty {
                await emby.fetchHomeContent(force: false)
            }
        }
    }

    @ViewBuilder
    private func routeDestination(_ route: DetailNavigationRoute, path: Binding<NavigationPath>) -> some View {
        switch route {
        case .item(let target):
            TVMediaDetailView(
                item: target,
                emby: emby,
                onPlay: { launchPlayback($0) },
                onSelectItem: { path.wrappedValue.append(DetailNavigationRoute.item($0)) },
                onSelectPerson: {
                    path.wrappedValue.append(
                        SelectedPersonRoute(id: $0.Id ?? $0.Name, name: $0.Name, role: $0.Role)
                    )
                }
            )
        case .person(let person):
            TVPersonDetailView(
                person: person,
                emby: emby,
                onOpenItem: { path.wrappedValue.append(DetailNavigationRoute.item($0)) },
                onPlayItem: { launchPlayback($0) }
            )
        }
    }

    private func openDetail(_ item: EmbyItem, in path: inout NavigationPath) {
        path.append(DetailNavigationRoute.item(item))
    }

    private func launchPlayback(_ request: PlaybackLaunchRequest) {
        activePlayback = request
    }
}

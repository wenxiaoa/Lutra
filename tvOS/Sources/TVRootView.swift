import SwiftUI

enum TVMainTab: Hashable {
    case home
    case search
    case favorites
    case settings
}

enum TVNavRoute: Hashable {
    case library(String)
    case item(EmbyItem)
    case person(SelectedPersonRoute)
}

struct TVRootView: View {
    @ObservedObject var emby: EmbyService

    @State private var selectedTab: TVMainTab = .home
    @State private var selectedLibraryId: String?
    @State private var homePath: [TVNavRoute] = []
    @State private var searchPath: [TVNavRoute] = []
    @State private var favoritesPath: [TVNavRoute] = []
    @State private var activePlayback: PlaybackLaunchRequest?
    @State private var showingAddServerSheet = false

    private let maxRouteStackDepth = 8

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
                            .navigationDestination(for: TVNavRoute.self) { route in
                                routeDestination(route, path: $searchPath)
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
                                    homePath.append(.library(lib.Id))
                                }
                            )
                            .navigationDestination(for: TVNavRoute.self) { route in
                                routeDestination(route, path: $homePath)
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
                            .navigationDestination(for: TVNavRoute.self) { route in
                                routeDestination(route, path: $favoritesPath)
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
            homePath.removeAll()
            searchPath.removeAll()
            favoritesPath.removeAll()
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
    private func routeDestination(_ route: TVNavRoute, path: Binding<[TVNavRoute]>) -> some View {
        switch route {
        case .library(let libId):
            TVLibraryTabView(
                emby: emby,
                selectedLibraryId: Binding(
                    get: { selectedLibraryId ?? libId },
                    set: { selectedLibraryId = $0 }
                ),
                onOpenItem: { openDetail($0, in: &path.wrappedValue) },
                onPlayItem: { launchPlayback($0) }
            )
        case .item(let target):
            TVMediaDetailView(
                item: target,
                emby: emby,
                onPlay: { launchPlayback($0) },
                onSelectItem: { openDetail($0, in: &path.wrappedValue) },
                onSelectPerson: {
                    appendRoute(
                        .person(SelectedPersonRoute(id: $0.Id ?? $0.Name, name: $0.Name, role: $0.Role)),
                        in: &path.wrappedValue
                    )
                }
            )
        case .person(let person):
            TVPersonDetailView(
                person: person,
                emby: emby,
                onOpenItem: { openDetail($0, in: &path.wrappedValue) },
                onPlayItem: { launchPlayback($0) }
            )
        }
    }

    private func openDetail(_ item: EmbyItem, in path: inout [TVNavRoute]) {
        if let existingIdx = path.lastIndex(where: {
            if case .item(let existing) = $0 { return existing.Id == item.Id }
            return false
        }) {
            if existingIdx + 1 < path.count {
                path.removeSubrange((existingIdx + 1)...)
            }
            return
        }

        if let last = path.last,
           case .item(let topItem) = last,
           topItem.isEpisode && item.isEpisode,
           let topSid = topItem.SeriesId,
           topSid == item.SeriesId {
            path[path.count - 1] = .item(item)
            return
        }

        appendRoute(.item(item), in: &path)
    }

    private func appendRoute(_ route: TVNavRoute, in path: inout [TVNavRoute]) {
        path.append(route)
        if path.count > maxRouteStackDepth {
            path.removeFirst(path.count - maxRouteStackDepth)
        }
    }

    private func launchPlayback(_ request: PlaybackLaunchRequest) {
        activePlayback = request
    }
}

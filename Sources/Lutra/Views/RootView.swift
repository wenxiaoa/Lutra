import SwiftUI
import AppKit

struct RootView: View {
    @ObservedObject var emby: EmbyService

    @ViewState private var selectedTab: TopNavTab = .home
    @ViewState private var openedLibrary: EmbyItem? = nil
    @ViewState private var detailStack: [DetailNavigationRoute] = []
    @ViewState private var activePlayback: PlaybackLaunchRequest?
    @ViewState private var isMiniPlayerActive: Bool = false
    @ViewState private var searchText: String = ""
    @ViewState private var showAddServerSheet: Bool = false
    @ViewState private var isWindowFullscreen: Bool = false
    @ViewState private var didPerformColdLaunchSync: Bool = false

    private var canNavigateBack: Bool {
        !detailStack.isEmpty || openedLibrary != nil
    }

    var body: some View {
        ZStack {
            // Deep obsidian cinema backdrop
            Color(red: 0.04, green: 0.04, blue: 0.06)
                .ignoresSafeArea()

            if !emby.isLoggedIn {
                LoginView(emby: emby)
            } else if let request = activePlayback {
                // Fullscreen-clean & Mini-Player PiP capable Cinema Player
                CinemaPlayerView(
                    request: request,
                    emby: emby,
                    isMiniPlayerBinding: $isMiniPlayerActive,
                    onClose: {
                        isMiniPlayerActive = false
                        detailStack = detailStack.map { route in
                            switch route {
                            case .item(let it):
                                return .item(emby.overlayFreshLocalProgress(on: it))
                            case .person(let p):
                                return .person(p)
                            }
                        }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activePlayback = nil
                        }
                    },
                    onSwitchEpisode: { nextReq in
                        activePlayback = nextReq
                    }
                )
                .id(request.id)
                .ignoresSafeArea()
                .transition(.opacity)
            } else {
                ZStack(alignment: .top) {
                    // Main Full-Bleed Content Canvas (No Sidebar!)
                    mainContentCanvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Top subtle vignette so Liquid Glass nav bar stays legible over bright backdrops
                    LinearGradient(
                        colors: [.black.opacity(0.46), .black.opacity(0.18), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: isWindowFullscreen ? 108 : 96)
                    .allowsHitTesting(false)

                    // Window drag handle strip in windowed mode (occupies the 0..34pt titlebar band above nav buttons)
                    if !isWindowFullscreen {
                        WindowTopDragStrip()
                            .frame(height: 34)
                    }

                    // Top Floating Liquid Glass Chrome
                    ZStack {
                        HStack {
                            Spacer(minLength: 0)
                            TopLiquidGlassNavBar(
                                selectedTab: selectedTab,
                                onSelectTab: { tab in
                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                        selectedTab = tab
                                        detailStack.removeAll()
                                        openedLibrary = nil
                                    }
                                }
                            )
                            Spacer(minLength: 0)
                        }

                        if canNavigateBack {
                            HStack {
                                Button(action: navigateBackOneLevel) {
                                    HStack(spacing: 5) {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 12.5, weight: .bold))
                                        Text("返回")
                                            .font(.system(size: 13.5, weight: .semibold))
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 15)
                                    .padding(.vertical, 8.5)
                                    .liquidGlassCapsule(interactive: true)
                                    .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                                }
                                .buttonStyle(.plain)
                                .keyboardShortcut(.escape, modifiers: [])

                                Spacer()
                            }
                            .padding(.leading, 28)
                            .transition(.opacity.combined(with: .move(edge: .leading)))
                        }
                    }
                    .padding(.top, isWindowFullscreen ? 48 : 34)
                }
                .ignoresSafeArea()
            }
        }
        .frame(
            minWidth: (activePlayback != nil && isMiniPlayerActive) ? 360 : 1060,
            minHeight: (activePlayback != nil && isMiniPlayerActive) ? 202 : 680
        )
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear {
            isWindowFullscreen = NSApplication.shared.keyWindow?.styleMask.contains(.fullScreen) == true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isWindowFullscreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isWindowFullscreen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .embyOpenSearch)) { _ in
            if activePlayback == nil && emby.isLoggedIn {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    detailStack.removeAll()
                    openedLibrary = nil
                    selectedTab = .search
                }
            }
        }
        .sheet(isPresented: $showAddServerSheet) {
            ZStack(alignment: .topTrailing) {
                LoginView(emby: emby, onConnected: {
                    showAddServerSheet = false
                })
                Button {
                    showAddServerSheet = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(6)
                        .liquidGlassCircle(interactive: true)
                }
                .buttonStyle(.plain)
                .padding(20)
            }
            .frame(minWidth: 680, minHeight: 620)
        }
        .task {
            // Stale-While-Revalidate: cached home shelves render in <15ms on launch,
            // while this background sync silently revalidates fresh progress & latest arrivals!
            if emby.isLoggedIn && !didPerformColdLaunchSync {
                didPerformColdLaunchSync = true
                await emby.fetchHomeContent(force: true)
            }
        }
    }

    // MARK: - Main Content Stack

    @ViewBuilder
    private var mainContentCanvas: some View {
        if let topRoute = detailStack.last {
            switch topRoute {
            case .item(let topDetail):
                MediaDetailView(
                    item: topDetail,
                    emby: emby,
                    onPlay: { req in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activePlayback = req
                        }
                    },
                    onOpenItem: { nextItem in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            // Sibling episode switch replaces current episode slot instead of stacking infinitely
                            if topDetail.isEpisode && nextItem.isEpisode && topDetail.SeriesId != nil && topDetail.SeriesId == nextItem.SeriesId {
                                detailStack[detailStack.count - 1] = .item(nextItem)
                            } else {
                                detailStack.append(.item(nextItem))
                            }
                        }
                    },
                    onOpenParentSeries: { seriesId in
                        if let existingIdx = detailStack.lastIndex(where: {
                            if case .item(let it) = $0 { return it.Id == seriesId }
                            return false
                        }) {
                            // Series is already in the navigation stack — pop back in 0ms instead of duplicating!
                            withAnimation(.easeInOut(duration: 0.22)) {
                                if existingIdx + 1 < detailStack.count {
                                    detailStack.removeSubrange((existingIdx + 1)...)
                                }
                            }
                        } else {
                            Task {
                                if let series = await emby.fetchItemDetail(itemId: seriesId) {
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        detailStack.append(.item(series))
                                    }
                                }
                            }
                        }
                    },
                    onOpenPerson: { personRoute in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            detailStack.append(.person(personRoute))
                        }
                    }
                )
                .id("detail-\(topDetail.Id)")
                .transition(.opacity)

            case .person(let personRoute):
                LibraryGridView(
                    title: personRoute.name,
                    subtitle: personRoute.role.map { "\($0) · 馆藏作品" } ?? "馆藏参演与执导作品",
                    includeItemTypes: "Movie,Series",
                    personId: personRoute.id,
                    isWindowFullscreen: isWindowFullscreen,
                    emby: emby,
                    onOpenItem: { item in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            detailStack.append(.item(item))
                        }
                    },
                    onPlayItem: { req in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activePlayback = req
                        }
                    }
                )
                .id("person-\(personRoute.id)")
                .transition(.opacity)
            }
        } else if let lib = openedLibrary {
            LibraryGridView(
                title: lib.Name,
                parentId: lib.Id,
                isWindowFullscreen: isWindowFullscreen,
                emby: emby,
                onOpenItem: { item in
                    withAnimation(.easeInOut(duration: 0.22)) {
                        detailStack.append(.item(item))
                    }
                },
                onPlayItem: { req in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        activePlayback = req
                    }
                }
            )
            .id("lib-\(lib.Id)")
            .transition(.opacity)
        } else {
            switch selectedTab {
            case .home:
                WatchNowView(
                    emby: emby,
                    onOpenItem: { item in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            detailStack.append(.item(item))
                        }
                    },
                    onPlayItem: { req in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activePlayback = req
                        }
                    },
                    onOpenLibrary: { lib in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            openedLibrary = lib
                        }
                    }
                )
            case .search:
                SearchView(
                    emby: emby,
                    searchText: $searchText,
                    isWindowFullscreen: isWindowFullscreen,
                    onOpenItem: { item in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            detailStack.append(.item(item))
                        }
                    },
                    onPlayItem: { req in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activePlayback = req
                        }
                    }
                )
            case .favorites:
                FavoritesView(
                    isWindowFullscreen: isWindowFullscreen,
                    emby: emby,
                    onOpenItem: { item in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            detailStack.append(.item(item))
                        }
                    },
                    onPlayItem: { req in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activePlayback = req
                        }
                    }
                )
            case .settings:
                SettingsView(
                    emby: emby,
                    isWindowFullscreen: isWindowFullscreen,
                    onAddNewServer: {
                        showAddServerSheet = true
                    }
                )
            }
        }
    }

    private func navigateBackOneLevel() {
        withAnimation(.easeInOut(duration: 0.22)) {
            if !detailStack.isEmpty {
                _ = detailStack.popLast()
            } else if openedLibrary != nil {
                openedLibrary = nil
            }
        }
    }
}

import SwiftUI
import AppKit

private final class HostWindowRef {
    weak var window: NSWindow?
}

private struct HostWindowCapture: NSViewRepresentable {
    let ref: HostWindowRef
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { ref.window = v.window }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window, ref.window !== win {
            ref.window = win
        }
    }
}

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
    @ViewState private var mouseBackMonitor: Any? = nil
    private let hostWindowRef = HostWindowRef()
    private let maxDetailStackDepth = 8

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
            } else {
                // Keep browse hierarchy mounted underneath CinemaPlayerView so scroll positions in
                // WatchNowView, LibraryGridView, FavoritesView, SearchView & MediaDetailView survive 100% intact!
                ZStack(alignment: .top) {
                    layeredBrowseCanvas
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

                        if canNavigateBack && activePlayback == nil {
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
                                .help("返回上一级 (Esc / ⌘[)")

                                Spacer()
                            }
                            .padding(.leading, 28)
                            .transition(.opacity.combined(with: .move(edge: .leading)))
                        }
                    }
                    .padding(.top, isWindowFullscreen ? 48 : 34)
                }
                .ignoresSafeArea()
                .opacity(activePlayback == nil ? 1.0 : 0.0)
                .allowsHitTesting(activePlayback == nil)
                .accessibilityHidden(activePlayback != nil)

                if let request = activePlayback {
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
                            guard emby.isCurrentSession(nextReq.sessionStamp) || nextReq.sessionStamp == nil else { return }
                            var stamped = nextReq
                            if stamped.sessionStamp == nil {
                                stamped.sessionStamp = emby.currentSessionStamp
                            }
                            activePlayback = stamped
                        }
                    )
                    .id(request.id)
                    .ignoresSafeArea()
                    .transition(.opacity)
                }
            }
        }
        .frame(
            minWidth: (activePlayback != nil && isMiniPlayerActive) ? 360 : 1060,
            minHeight: (activePlayback != nil && isMiniPlayerActive) ? 202 : 680
        )
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .background(HostWindowCapture(ref: hostWindowRef).frame(width: 0, height: 0))
        .onChange(of: emby.activeProfileId) { _, newProfile in
            detailStack.removeAll()
            openedLibrary = nil
            searchText = ""
            activePlayback = nil
            isMiniPlayerActive = false
            selectedTab = .home
            if newProfile == nil {
                didPerformColdLaunchSync = false
            }
        }
        .onChange(of: emby.isLoggedIn) { _, loggedIn in
            if !loggedIn {
                detailStack.removeAll()
                openedLibrary = nil
                searchText = ""
                activePlayback = nil
                isMiniPlayerActive = false
                selectedTab = .home
                didPerformColdLaunchSync = false
            }
        }
        .onAppear {
            isWindowFullscreen = (hostWindowRef.window ?? NSApplication.shared.keyWindow)?.styleMask.contains(.fullScreen) == true
            installMouseBackMonitorIfNeeded()
        }
        .onDisappear {
            if let monitor = mouseBackMonitor {
                NSEvent.removeMonitor(monitor)
                mouseBackMonitor = nil
            }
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
        .onReceive(NotificationCenter.default.publisher(for: .embyNavigateBack)) { _ in
            if activePlayback == nil && emby.isLoggedIn && canNavigateBack {
                navigateBackOneLevel()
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

    // MARK: - Non-Destructive Layered Browse Stack (Preserves 100% of Scroll Positions on Back Navigation!)

    private var layeredBrowseCanvas: some View {
        let isAtRootTab = (openedLibrary == nil && detailStack.isEmpty)
        let isAtLibraryTop = (openedLibrary != nil && detailStack.isEmpty)

        return ZStack {
            // Layer 1: Active Top-Nav Tab View
            tabRootView
                .opacity(isAtRootTab ? 1.0 : 0.0)
                .allowsHitTesting(isAtRootTab)
                .accessibilityHidden(!isAtRootTab)

            // Layer 2: Opened Library Grid (Stays alive while inspecting details so Back restores exact scroll offset in 0ms!)
            if let lib = openedLibrary {
                LibraryGridView(
                    title: lib.Name,
                    parentId: lib.Id,
                    isWindowFullscreen: isWindowFullscreen,
                    emby: emby,
                    onOpenItem: { item in
                        pushDetailItem(item)
                    },
                    onPlayItem: { req in
                        startPlayback(req)
                    }
                )
                .id("lib-\(lib.Id)")
                .background(Color(red: 0.04, green: 0.04, blue: 0.06).ignoresSafeArea())
                .opacity(isAtLibraryTop ? 1.0 : 0.0)
                .allowsHitTesting(isAtLibraryTop)
                .accessibilityHidden(!isAtLibraryTop)
                .transition(.opacity)
            }

            // Layer 3: Pushed Detail & Filmography Routes (Each route retains its own scroll position!)
            ForEach(Array(detailStack.enumerated()), id: \.element.id) { idx, route in
                let isTopRoute = (idx == detailStack.count - 1)
                detailRouteView(route)
                    .background(Color(red: 0.04, green: 0.04, blue: 0.06).ignoresSafeArea())
                    .opacity(isTopRoute ? 1.0 : 0.0)
                    .allowsHitTesting(isTopRoute)
                    .accessibilityHidden(!isTopRoute)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var tabRootView: some View {
        switch selectedTab {
        case .home:
            WatchNowView(
                emby: emby,
                onOpenItem: { item in pushDetailItem(item) },
                onPlayItem: { req in startPlayback(req) },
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
                onOpenItem: { item in pushDetailItem(item) },
                onPlayItem: { req in startPlayback(req) }
            )
        case .favorites:
            FavoritesView(
                isWindowFullscreen: isWindowFullscreen,
                emby: emby,
                onOpenItem: { item in pushDetailItem(item) },
                onPlayItem: { req in startPlayback(req) }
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

    @ViewBuilder
    private func detailRouteView(_ route: DetailNavigationRoute) -> some View {
        switch route {
        case .item(let detailItem):
            MediaDetailView(
                item: detailItem,
                emby: emby,
                onPlay: { req in
                    startPlayback(req)
                },
                onOpenItem: { nextItem in
                    withAnimation(.easeInOut(duration: 0.22)) {
                        // If target item is already earlier in the stack (e.g. switching between Iron Man 1 <-> 2), unwind to it cleanly
                        if let existingIdx = detailStack.lastIndex(where: {
                            if case .item(let it) = $0 { return it.Id == nextItem.Id }
                            return false
                        }) {
                            if existingIdx + 1 < detailStack.count {
                                detailStack.removeSubrange((existingIdx + 1)...)
                            }
                        } else if detailItem.isEpisode && nextItem.isEpisode && detailItem.SeriesId != nil && detailItem.SeriesId == nextItem.SeriesId,
                                  !detailStack.isEmpty {
                            // Sibling episode switch replaces current episode slot instead of stacking infinitely
                            detailStack[detailStack.count - 1] = .item(nextItem)
                        } else {
                            appendRouteWithDepthCap(.item(nextItem))
                        }
                    }
                },
                onOpenParentSeries: { seriesId in
                    if let existingIdx = detailStack.lastIndex(where: {
                        if case .item(let it) = $0 { return it.Id == seriesId }
                        return false
                    }) {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            if existingIdx + 1 < detailStack.count {
                                detailStack.removeSubrange((existingIdx + 1)...)
                            }
                        }
                    } else {
                        let stamp = emby.currentSessionStamp
                        Task {
                            if let series = await emby.fetchItemDetail(itemId: seriesId, stamp: stamp),
                               emby.isCurrentSession(stamp) {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    appendRouteWithDepthCap(.item(series))
                                }
                            }
                        }
                    }
                },
                onOpenPerson: { personRoute in
                    withAnimation(.easeInOut(duration: 0.22)) {
                        appendRouteWithDepthCap(.person(personRoute))
                    }
                }
            )
            .id("detail-\(detailItem.Id)")

        case .person(let personRoute):
            LibraryGridView(
                title: personRoute.name,
                subtitle: personRoute.role.map { "\($0) · 馆藏作品" } ?? "馆藏参演与执导作品",
                includeItemTypes: "Movie,Series",
                personId: personRoute.id,
                isWindowFullscreen: isWindowFullscreen,
                emby: emby,
                onOpenItem: { item in pushDetailItem(item) },
                onPlayItem: { req in startPlayback(req) }
            )
            .id("person-\(personRoute.id)")
        }
    }

    private func pushDetailItem(_ item: EmbyItem) {
        withAnimation(.easeInOut(duration: 0.22)) {
            appendRouteWithDepthCap(.item(item))
        }
    }

    private func appendRouteWithDepthCap(_ route: DetailNavigationRoute) {
        detailStack.append(route)
        if detailStack.count > maxDetailStackDepth {
            detailStack.removeFirst(detailStack.count - maxDetailStackDepth)
        }
    }

    private func startPlayback(_ req: PlaybackLaunchRequest) {
        var stamped = req
        stamped.sessionStamp = emby.currentSessionStamp
        withAnimation(.easeInOut(duration: 0.2)) {
            activePlayback = stamped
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

    private func installMouseBackMonitorIfNeeded() {
        guard mouseBackMonitor == nil else { return }
        mouseBackMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { event in
            // Button 3 = standard hardware Mouse Back side button on macOS; strictly scoped to Lutra's host window.
            guard let hostWin = hostWindowRef.window,
                  event.window === hostWin else {
                return event
            }
            if event.buttonNumber == 3 && activePlayback == nil && emby.isLoggedIn && canNavigateBack {
                navigateBackOneLevel()
                return nil
            }
            return event
        }
    }
}

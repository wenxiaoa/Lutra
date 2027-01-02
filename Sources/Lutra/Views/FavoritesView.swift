import SwiftUI

// MARK: - Categorized Favorites View (Top Nav Tab #3: "个人收藏")
// Features:
// 1. No redundant "个人收藏" page title (already highlighted in TopLiquidGlassNavBar).
// 2. 100% locked-geometry top filter bar (0px shift before, during, or after network load).
// 3. Default grouped presentation by category (电影 · 剧集 · 剧集单集 · 合集) instead of flat mixed grid.

private enum FavoriteCategoryTab: String, CaseIterable, Identifiable {
    case all = "全部"
    case movies = "电影"
    case series = "剧集"
    case episodes = "单集"

    var id: String { rawValue }
}

struct FavoritesView: View {
    var isWindowFullscreen: Bool = false
    @ObservedObject var emby: EmbyService
    let onOpenItem: (EmbyItem) -> Void
    let onPlayItem: (PlaybackLaunchRequest) -> Void

    @ViewState private var items: [EmbyItem] = []
    @ViewState private var categoryTab: FavoriteCategoryTab = .all
    @ViewState private var watchedFilter: WatchedStatusFilter = .all
    @ViewState private var sortOption: LibrarySortOption = .latest
    @ViewState private var isLoading: Bool = false
    @ViewState private var hasLoadedOnce: Bool = false
    @ViewState private var loadError: String? = nil
    @ViewState private var loadGeneration: UInt64 = 0
    @ViewState private var hoveredCategoryTab: FavoriteCategoryTab? = nil
    @ViewState private var hoveredWatchedFilter: WatchedStatusFilter? = nil
    @ViewState private var isSortHovered: Bool = false

    private var activeFavoriteItems: [EmbyItem] {
        items.filter { item in
            guard emby.isEffectivelyFavorite(item) else { return false }
            if let wantPlayed = watchedFilter.boolValue {
                return emby.isEffectivelyPlayed(item) == wantPlayed
            }
            return true
        }
    }

    private var favoriteMovies: [EmbyItem] {
        activeFavoriteItems.filter { $0.isMovie }
    }

    private var favoriteSeries: [EmbyItem] {
        activeFavoriteItems.filter { $0.isSeries }
    }

    private var favoriteEpisodes: [EmbyItem] {
        activeFavoriteItems.filter { $0.isEpisode }
    }

    private var favoriteOthers: [EmbyItem] {
        activeFavoriteItems.filter { !$0.isMovie && !$0.isSeries && !$0.isEpisode }
    }

    private var visibleCategoryTabs: [FavoriteCategoryTab] {
        if favoriteEpisodes.isEmpty && categoryTab != .episodes {
            return [.all, .movies, .series]
        }
        return FavoriteCategoryTab.allCases
    }

    private var hasAnyVisibleItems: Bool {
        switch categoryTab {
        case .all:
            return !activeFavoriteItems.isEmpty
        case .movies:
            return !favoriteMovies.isEmpty
        case .series:
            return !favoriteSeries.isEmpty
        case .episodes:
            return !favoriteEpisodes.isEmpty
        }
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 28) {
                // 1. Fixed-Geometry Filter Toolbar (Width = .infinity, Height = 38pt -> ZERO shift before/after loading!)
                HStack(alignment: .center, spacing: 14) {
                    // Left: Category Tabs (全部 · 电影 · 剧集)
                    HStack(spacing: 4) {
                        ForEach(visibleCategoryTabs) { tab in
                            let active = (categoryTab == tab)
                            let hovered = (hoveredCategoryTab == tab)
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    categoryTab = tab
                                }
                            } label: {
                                Text(tab.rawValue)
                                    .font(.system(size: 12.5, weight: active ? .bold : .medium))
                                    .foregroundStyle(active ? .black : .white.opacity(hovered ? 1.0 : 0.82))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6.5)
                                    .background(active ? Color.white.opacity(0.95) : (hovered ? Color.white.opacity(0.10) : Color.clear), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .onHover { inside in
                                if inside { hoveredCategoryTab = tab } else if hoveredCategoryTab == tab { hoveredCategoryTab = nil }
                            }
                        }
                    }
                    .padding(3.5)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.06))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                    )

                    Spacer(minLength: 16)

                    // Right: Watched Filter + Sort Dropdown (Pinned to exact trailing edge!)
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            ForEach(WatchedStatusFilter.allCases) { wf in
                                let active = (watchedFilter == wf)
                                let hovered = (hoveredWatchedFilter == wf)
                                Button {
                                    watchedFilter = wf
                                } label: {
                                    Text(wf.rawValue)
                                        .font(.system(size: 12, weight: active ? .bold : .medium))
                                        .foregroundStyle(active ? .black : .white.opacity(hovered ? 1.0 : 0.82))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(active ? Color.white.opacity(0.95) : (hovered ? Color.white.opacity(0.10) : Color.clear), in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .onHover { inside in
                                    if inside { hoveredWatchedFilter = wf } else if hoveredWatchedFilter == wf { hoveredWatchedFilter = nil }
                                }
                            }
                        }
                        .padding(3.5)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.06))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                        )

                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 11))
                            Text(sortOption.label)
                                .font(.system(size: 12.5, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(.white.opacity(isSortHovered ? 1.0 : 0.90))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(isSortHovered ? 0.12 : 0.06))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(isSortHovered ? 0.24 : 0.14), lineWidth: 0.8))
                        )
                        .appKitPopUpMenu(direction: .below, onHoverChanged: { isSortHovered = $0 }) { builder in
                            for opt in LibrarySortOption.allCases {
                                builder.addItem(
                                    title: opt.label,
                                    checked: sortOption == opt
                                ) {
                                    sortOption = opt
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 104 : 90)

                // 2. Body Content (Categorized Sections)
                if isLoading && items.isEmpty && !hasLoadedOnce {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.white)
                        Text("正在同步收藏列表...")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.58))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 130)
                } else if !hasAnyVisibleItems {
                    VStack(spacing: 12) {
                        Image(systemName: loadError != nil ? "wifi.exclamationmark" : "heart.slash")
                            .font(.system(size: 40))
                            .foregroundStyle(.white.opacity(loadError != nil ? 0.45 : 0.26))
                        Text(loadError ?? emptyStateTitle)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.68))
                        if loadError != nil {
                            Button("重试") {
                                Task { await reloadFavorites() }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 9)
                            .background(Color.white, in: Capsule())
                        } else {
                            Text("在海报右键菜单或影片详情页点击爱心即可加入收藏")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.42))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 130)
                } else {
                    VStack(alignment: .leading, spacing: 36) {
                        if let loadError {
                            HStack(spacing: 12) {
                                Image(systemName: "wifi.exclamationmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.orange)
                                Text("\(loadError)，当前显示本地缓存")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white.opacity(0.84))
                                Spacer()
                                Button("重试") {
                                    Task { await reloadFavorites() }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 5)
                                .background(Color.white, in: Capsule())
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8))
                            )
                            .padding(.horizontal, 40)
                        }

                        if (categoryTab == .all || categoryTab == .movies) && !favoriteMovies.isEmpty {
                            posterCategorySection(
                                title: "电影",
                                icon: "film.fill",
                                sectionItems: favoriteMovies
                            )
                        }

                        if (categoryTab == .all || categoryTab == .series) && !favoriteSeries.isEmpty {
                            posterCategorySection(
                                title: "剧集",
                                icon: "tv.fill",
                                sectionItems: favoriteSeries
                            )
                        }

                        if (categoryTab == .all || categoryTab == .episodes) && !favoriteEpisodes.isEmpty {
                            episodeCategorySection(sectionItems: favoriteEpisodes)
                        }

                        if categoryTab == .all && !favoriteOthers.isEmpty {
                            posterCategorySection(
                                title: "合集与其它",
                                icon: "square.stack.3d.up.fill",
                                sectionItems: favoriteOthers
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 64)
        }
        .onAppear {
            if items.isEmpty && !emby.cachedFavoriteItems.isEmpty && watchedFilter == .all && sortOption == .latest {
                items = emby.cachedFavoriteItems
                hasLoadedOnce = true
            }
        }
        .task(id: "\(sortOption.rawValue)|\(watchedFilter.rawValue)|\(emby.favoritesRevision)") {
            await reloadFavorites()
        }
    }

    private var emptyStateTitle: String {
        switch categoryTab {
        case .all:
            return watchedFilter == .all ? "暂无收藏内容" : "没有符合筛选条件的收藏"
        case .movies:
            return "暂无收藏的电影"
        case .series:
            return "暂无收藏的剧集"
        case .episodes:
            return "暂无收藏的单集"
        }
    }

    private func posterCategorySection(title: String, icon: String, sectionItems: [EmbyItem]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))

                Text("\(sectionItems.count)")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.08), in: Capsule())

                Spacer()
            }
            .padding(.horizontal, 40)

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 168, maximum: 196), spacing: 22)],
                spacing: 28
            ) {
                ForEach(sectionItems) { item in
                    PosterCardView(
                        item: item,
                        emby: emby,
                        width: 168,
                        onSelect: { onOpenItem(item) },
                        onPlayDirect: {
                            if item.isDirectlyPlayable {
                                onPlayItem(PlaybackLaunchRequest(item: item))
                            } else {
                                onOpenItem(item)
                            }
                        },
                        onRefreshRequested: {
                            Task { await reloadFavorites() }
                        }
                    )
                }
            }
            .padding(.horizontal, 40)
        }
    }

    private func episodeCategorySection(sectionItems: [EmbyItem]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                Text("剧集单集")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))

                Text("\(sectionItems.count)")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.08), in: Capsule())

                Spacer()
            }
            .padding(.horizontal, 40)

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 300, maximum: 340), spacing: 22)],
                spacing: 24
            ) {
                ForEach(sectionItems) { ep in
                    UpNextWideCard(
                        item: ep,
                        emby: emby,
                        onPlay: { onPlayItem(PlaybackLaunchRequest(item: ep)) },
                        onOpenDetail: { onOpenItem(ep) },
                        onRefreshRequested: {
                            Task { await reloadFavorites() }
                        }
                    )
                }
            }
            .padding(.horizontal, 40)
        }
    }

    private func reloadFavorites() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        isLoading = true
        loadError = nil
        let result = await emby.fetchAllFavoritesResult(
            sortBy: sortOption.sortBy,
            sortOrder: sortOption.sortOrder,
            watchedFilter: watchedFilter.boolValue
        )
        guard !Task.isCancelled, gen == loadGeneration else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            if result.didSucceed {
                self.items = result.items
                self.loadError = nil
            } else {
                if !result.items.isEmpty {
                    self.items = result.items
                }
                self.loadError = "同步失败，请检查网络连接"
            }
            self.hasLoadedOnce = true
            self.isLoading = false
        }
    }
}

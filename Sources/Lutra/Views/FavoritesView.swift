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
    @ViewState private var loadError: NetworkFailure? = nil
    @ViewState private var requestGeneration: UInt64 = 0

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
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    categoryTab = tab
                                }
                            } label: {
                                Text(tab.rawValue)
                                    .font(.system(size: 12.5, weight: active ? .bold : .medium))
                                    .foregroundStyle(active ? .black : .white.opacity(0.84))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6.5)
                                    .background(active ? Color.white.opacity(0.95) : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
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
                                Button {
                                    watchedFilter = wf
                                } label: {
                                    Text(wf.rawValue)
                                        .font(.system(size: 12, weight: active ? .bold : .medium))
                                        .foregroundStyle(active ? .black : .white.opacity(0.84))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(active ? Color.white.opacity(0.95) : Color.clear, in: Capsule())
                                }
                                .buttonStyle(.plain)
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
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.06))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                        )
                        .appKitPopUpMenu(direction: .below) { builder in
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
                } else if let failure = loadError, !hasAnyVisibleItems {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.45))
                        Text(failure.userMessage.isEmpty ? "同步收藏列表失败" : failure.userMessage)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                        Button {
                            Task { await reloadFavorites() }
                        } label: {
                            Text("重试")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.95), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 130)
                } else if !hasAnyVisibleItems {
                    VStack(spacing: 12) {
                        Image(systemName: "heart.slash")
                            .font(.system(size: 40))
                            .foregroundStyle(.white.opacity(0.26))
                        Text(emptyStateTitle)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.68))
                        Text("在海报右键菜单或影片详情页点击爱心即可加入收藏")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.42))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 130)
                } else {
                    VStack(alignment: .leading, spacing: 36) {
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
        .onChange(of: emby.activeProfileId) { _, _ in
            requestGeneration &+= 1
            items = []
            hasLoadedOnce = false
            loadError = nil
            isLoading = false
        }
        .task(id: "\(emby.activeProfileId ?? "")|\(sortOption.rawValue)|\(watchedFilter.rawValue)|\(emby.favoritesRevision)") {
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
                            if item.isSeries {
                                onOpenItem(item)
                            } else {
                                onPlayItem(PlaybackLaunchRequest(item: item))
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
        requestGeneration &+= 1
        let gen = requestGeneration
        guard let stamp = emby.currentSessionStamp else {
            items = []
            hasLoadedOnce = false
            loadError = nil
            isLoading = false
            return
        }
        isLoading = true
        loadError = nil
        let outcome = await emby.fetchAllFavoritesResult(
            sortBy: sortOption.sortBy,
            sortOrder: sortOption.sortOrder,
            watchedFilter: watchedFilter.boolValue,
            stamp: stamp
        )
        guard !Task.isCancelled, gen == requestGeneration, emby.isCurrentSession(stamp) else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            if let failure = outcome.failure, !failure.isCancellation {
                self.loadError = failure
            } else {
                self.loadError = nil
                self.items = outcome.items
            }
            self.hasLoadedOnce = true
            self.isLoading = false
        }
    }
}

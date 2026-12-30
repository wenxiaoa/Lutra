import SwiftUI

// MARK: - Library Tab (Stable Focus Filter Pills + Library Switcher + Paginated Poster Grid)

struct TVLibraryTabView: View {
    @ObservedObject var emby: EmbyService
    @Binding var selectedLibraryId: String?
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    @State private var sortOption: SortOption = .dateAdded
    @State private var watchStatus: WatchStatusFilter = .all
    @State private var items: [EmbyItem] = []
    @State private var totalCount: Int = 0
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var loadError: String? = nil
    @State private var showSortDialog = false
    @State private var showWatchFilterDialog = false
    @State private var reloadTask: Task<Void, Never>?
    @State private var nextPageTask: Task<Void, Never>?
    @State private var queryGeneration: UInt64 = 0

    enum SortOption: String, CaseIterable, Identifiable {
        case dateAdded = "最新入库"
        case premiereDate = "上映年份"
        case rating = "评分最高"
        case title = "名称排序"

        var id: String { rawValue }
        var apiSortBy: String {
            switch self {
            case .dateAdded: return "DateCreated,SortName"
            case .premiereDate: return "PremiereDate,ProductionYear,SortName"
            case .rating: return "CommunityRating,SortName"
            case .title: return "SortName"
            }
        }
        var apiOrder: String {
            self == .title ? "Ascending" : "Descending"
        }
    }

    enum WatchStatusFilter: String, CaseIterable, Identifiable {
        case all = "不限状态"
        case unwatched = "未观看"
        case watched = "已观看"

        var id: String { rawValue }
        var apiBool: Bool? {
            switch self {
            case .all: return nil
            case .unwatched: return false
            case .watched: return true
            }
        }
    }

    private let columns = [
        GridItem(.adaptive(minimum: 250, maximum: 280), spacing: 36)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                HStack(alignment: .center, spacing: 24) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        TVGlassContainer(spacing: 18) {
                            HStack(spacing: 18) {
                                ForEach(emby.visibleLibraries) { lib in
                                    let isSelected = (selectedLibraryId ?? emby.visibleLibraries.first?.Id) == lib.Id
                                    Button {
                                        selectedLibraryId = lib.Id
                                    } label: {
                                        Text(lib.Name)
                                            .font(.caption)
                                            .fontWeight(isSelected ? .bold : .medium)
                                    }
                                    .tvSelectablePillStyle(selected: isSelected)
                                    .id("lib-\(lib.Id)")
                                }
                            }
                        }
                        .padding(.vertical, 18)
                        .padding(.horizontal, 20)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .mask(
                        HStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 28)
                        }
                    )

                    HStack(spacing: 14) {
                        Button {
                            showSortDialog = true
                        } label: {
                            Label(sortOption.rawValue, systemImage: "arrow.up.arrow.down")
                                .font(.caption)
                        }
                        .buttonStyle(TVFilterPillButtonStyle(selected: false))

                        Button {
                            showWatchFilterDialog = true
                        } label: {
                            Label(watchStatus.rawValue, systemImage: "line.3.horizontal.decrease.circle")
                                .font(.caption)
                        }
                        .buttonStyle(TVFilterPillButtonStyle(selected: watchStatus != .all))
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 80)
                .focusSection()
                .confirmationDialog("排序方式", isPresented: $showSortDialog, titleVisibility: .visible) {
                    ForEach(SortOption.allCases) { opt in
                        Button(sortOption == opt ? "✓ \(opt.rawValue)" : opt.rawValue) {
                            sortOption = opt
                        }
                    }
                    Button("取消", role: .cancel) {}
                }
                .confirmationDialog("观看状态", isPresented: $showWatchFilterDialog, titleVisibility: .visible) {
                    ForEach(WatchStatusFilter.allCases) { status in
                        Button(watchStatus == status ? "✓ \(status.rawValue)" : status.rawValue) {
                            watchStatus = status
                        }
                    }
                    Button("取消", role: .cancel) {}
                }

                if !isLoading, let loadError, items.isEmpty {
                    VStack(spacing: 24) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(loadError)
                            .font(.body)
                            .foregroundStyle(.secondary)
                        Button("重试") {
                            scheduleReloadFirstPage()
                        }
                        .buttonStyle(TVActionPillButtonStyle(emphasis: .primary))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 100)
                } else if !isLoading && items.isEmpty {
                    Text("当前筛选下暂无影片")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(items) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 256,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    if item.isSeries { onOpenItem(item) } else { onPlayItem(PlaybackLaunchRequest(item: item)) }
                                }
                            )
                            .onAppear {
                                if item.Id == items.last?.Id && items.count < totalCount && !isLoading && !isLoadingMore {
                                    scheduleLoadNextPageIfNeeded()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 80)
                    .focusSection()
                }

                if isLoading || isLoadingMore {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .padding(.vertical, 40)
                }
            }
            .padding(.top, 24)
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: .horizontal)
        .tvCinemaBackdrop()
        .task(id: emby.activeProfileId) {
            if selectedLibraryId == nil || !emby.visibleLibraries.contains(where: { $0.Id == selectedLibraryId }) {
                selectedLibraryId = emby.visibleLibraries.first?.Id
            }
            scheduleReloadFirstPage()
        }
        .onChange(of: emby.libraryPrefsRevision) { _, _ in
            if selectedLibraryId == nil || !emby.visibleLibraries.contains(where: { $0.Id == selectedLibraryId }) {
                selectedLibraryId = emby.visibleLibraries.first?.Id
            }
            scheduleReloadFirstPage()
        }
        .onChange(of: selectedLibraryId) { _, _ in
            scheduleReloadFirstPage()
        }
        .onChange(of: sortOption) { _, _ in
            scheduleReloadFirstPage()
        }
        .onChange(of: watchStatus) { _, _ in
            scheduleReloadFirstPage()
        }
        .onDisappear {
            reloadTask?.cancel()
            nextPageTask?.cancel()
        }
    }

    private func scheduleReloadFirstPage() {
        reloadTask?.cancel()
        nextPageTask?.cancel()
        nextPageTask = nil
        isLoadingMore = false
        queryGeneration &+= 1
        let generation = queryGeneration
        reloadTask = Task {
            await reloadFirstPage(generation: generation)
        }
    }

    private func scheduleLoadNextPageIfNeeded() {
        guard !isLoading, !isLoadingMore, items.count < totalCount else { return }
        let generation = queryGeneration
        nextPageTask?.cancel()
        nextPageTask = Task {
            await loadNextPage(generation: generation)
        }
    }

    private func reloadFirstPage(generation: UInt64) async {
        guard let libId = selectedLibraryId ?? emby.visibleLibraries.first?.Id else {
            items = []
            totalCount = 0
            isLoading = false
            isLoadingMore = false
            return
        }
        isLoading = true
        loadError = nil
        let res = await emby.fetchLibraryPageResult(
            parentId: libId,
            sortBy: sortOption.apiSortBy,
            sortOrder: sortOption.apiOrder,
            watchedFilter: watchStatus.apiBool,
            startIndex: 0,
            limit: 42
        )
        guard !Task.isCancelled, generation == queryGeneration else { return }
        if res.didSucceed {
            items = res.items
            totalCount = res.total
            loadError = nil
        } else {
            loadError = "加载失败，请检查网络连接"
        }
        isLoading = false
    }

    private func loadNextPage(generation: UInt64) async {
        guard let libId = selectedLibraryId ?? emby.visibleLibraries.first?.Id,
              !isLoading,
              !isLoadingMore,
              generation == queryGeneration else { return }
        isLoadingMore = true
        let startIndex = items.count
        let res = await emby.fetchLibraryPageResult(
            parentId: libId,
            sortBy: sortOption.apiSortBy,
            sortOrder: sortOption.apiOrder,
            watchedFilter: watchStatus.apiBool,
            startIndex: startIndex,
            limit: 42
        )
        guard !Task.isCancelled, generation == queryGeneration else { return }
        if res.didSucceed {
            let existingIds = Set(items.map(\.Id))
            let fresh = res.items.filter { !existingIds.contains($0.Id) }
            items.append(contentsOf: fresh)
            if res.total > 0 {
                totalCount = res.total
            }
        }
        isLoadingMore = false
    }
}

// MARK: - Search View (Native tvOS Siri Voice Dictation + iPhone Remote Keyboard)

struct TVSearchView: View {
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    @State private var query: String = ""
    @State private var results: [EmbyItem] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?

    private let columns = [
        GridItem(.adaptive(minimum: 250, maximum: 280), spacing: 36)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 18) {
                        Image(systemName: "waveform.and.magnifyingglass")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("使用 Siri 语音或 iPhone 键盘搜索")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
                } else if isSearching && results.isEmpty {
                    HStack(spacing: 16) {
                        ProgressView()
                        Text("正在搜索“\(query)”...")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 100)
                } else if results.isEmpty {
                    Text("未找到与“\(query)”匹配的影片或剧集")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(results) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 256,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    if item.isSeries { onOpenItem(item) } else { onPlayItem(PlaybackLaunchRequest(item: item)) }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.top, 24)
                }
            }
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: .horizontal)
        .tvCinemaBackdrop()
        .searchable(text: $query, prompt: "搜索电影、剧集、合集")
        .onChange(of: emby.activeProfileId) { _, _ in
            searchTask?.cancel()
            query = ""
            results = []
            isSearching = false
        }
        .onChange(of: query) { _, newValue in
            searchTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                results = []
                isSearching = false
                return
            }
            searchTask = Task {
                try? await Task.sleep(nanoseconds: 320_000_000)
                guard !Task.isCancelled else { return }
                isSearching = true
                let found = await emby.search(query: trimmed)
                guard !Task.isCancelled else { return }
                results = found
                isSearching = false
            }
        }
    }
}

// MARK: - Favorites View (Stable Focus Filter Pills — Zero Segmented Picker Focus Jump Bug)

struct TVFavoritesView: View {
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    enum TypeFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case movies = "电影"
        case series = "剧集"

        var id: String { rawValue }
    }

    enum WatchFilter: String, CaseIterable, Identifiable {
        case all = "不限状态"
        case unwatched = "未观看"
        case watched = "已观看"

        var id: String { rawValue }
    }

    @State private var favorites: [EmbyItem] = []
    @State private var typeFilter: TypeFilter = .all
    @State private var watchFilter: WatchFilter = .all
    @State private var showWatchFilterDialog = false
    @State private var isLoading = false

    private let columns = [
        GridItem(.adaptive(minimum: 250, maximum: 280), spacing: 36)
    ]

    private var filteredFavorites: [EmbyItem] {
        favorites.filter { item in
            let matchesType: Bool = {
                switch typeFilter {
                case .all: return true
                case .movies: return item.isMovie
                case .series: return item.isSeries || item.isEpisode
                }
            }()
            guard matchesType else { return false }

            let isPlayed = emby.isEffectivelyPlayed(item)
            switch watchFilter {
            case .all: return true
            case .unwatched: return !isPlayed
            case .watched: return isPlayed
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                HStack(spacing: 24) {
                    TVGlassContainer(spacing: 14) {
                        HStack(spacing: 14) {
                            ForEach(TypeFilter.allCases) { filter in
                                let selected = typeFilter == filter
                                Button {
                                    typeFilter = filter
                                } label: {
                                    Text(filter.rawValue)
                                        .font(.caption)
                                        .fontWeight(selected ? .bold : .medium)
                                }
                                .tvSelectablePillStyle(selected: selected)
                                .id("fav-type-\(filter.id)")
                            }
                        }
                    }

                    Spacer()

                    Button {
                        showWatchFilterDialog = true
                    } label: {
                        Label(watchFilter.rawValue, systemImage: "line.3.horizontal.decrease.circle")
                            .font(.caption)
                    }
                    .buttonStyle(TVFilterPillButtonStyle(selected: watchFilter != .all))
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 8)
                .focusSection()
                .confirmationDialog("观看状态", isPresented: $showWatchFilterDialog, titleVisibility: .visible) {
                    ForEach(WatchFilter.allCases) { status in
                        Button(watchFilter == status ? "✓ \(status.rawValue)" : status.rawValue) {
                            watchFilter = status
                        }
                    }
                    Button("取消", role: .cancel) {}
                }

                if isLoading && favorites.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .padding(.top, 100)
                } else if favorites.isEmpty {
                    Text("长按任意影片卡片即可加入收藏")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                } else if filteredFavorites.isEmpty {
                    Text("当前筛选下暂无收藏")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(filteredFavorites) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 256,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    if item.isSeries { onOpenItem(item) } else { onPlayItem(PlaybackLaunchRequest(item: item)) }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 80)
                    .focusSection()
                }
            }
            .padding(.top, 24)
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: .horizontal)
        .tvCinemaBackdrop()
        .task(id: "\(emby.activeProfileId ?? "")-\(emby.favoritesRevision)") {
            isLoading = true
            favorites = await emby.fetchAllFavorites()
            isLoading = false
        }
    }
}

// MARK: - Cast & Crew Filmography View

struct TVPersonDetailView: View {
    let person: SelectedPersonRoute
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    @State private var credits: [EmbyItem] = []
    @State private var isLoading = true

    private let columns = [
        GridItem(.adaptive(minimum: 250, maximum: 280), spacing: 36)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(person.name)
                        .font(.title3)
                        .fontWeight(.bold)
                        .foregroundStyle(.primary)
                    if let role = person.role, !role.isEmpty {
                        Text(role)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.top, 60)

                if isLoading {
                    ProgressView()
                        .padding(.horizontal, 80)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(credits) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 256,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    if item.isSeries { onOpenItem(item) } else { onPlayItem(PlaybackLaunchRequest(item: item)) }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 80)
                }
            }
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: .horizontal)
        .tvCinemaBackdrop()
        .toolbar(.hidden, for: .tabBar)
        .task(id: person.id) {
            isLoading = true
            let res = await emby.fetchLibraryPage(personId: person.id, limit: 60)
            credits = res.items
            isLoading = false
        }
    }
}

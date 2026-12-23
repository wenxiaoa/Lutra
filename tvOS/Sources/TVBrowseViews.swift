import SwiftUI

// MARK: - Library Tab (Library Switcher + Sort/Filter + Paginated Poster Grid)

struct TVLibraryTabView: View {
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    @State private var selectedLibraryId: String?
    @State private var sortOption: SortOption = .dateAdded
    @State private var watchedFilter: Bool? = nil
    @State private var items: [EmbyItem] = []
    @State private var totalCount: Int = 0
    @State private var isLoading = false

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

    private let columns = [
        GridItem(.adaptive(minimum: 230, maximum: 260), spacing: 38)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(emby.visibleLibraries) { lib in
                            let isSelected = (selectedLibraryId ?? emby.visibleLibraries.first?.Id) == lib.Id
                            Button {
                                selectedLibraryId = lib.Id
                                Task { await reloadFirstPage() }
                            } label: {
                                Text(lib.Name)
                                    .font(.system(size: 24, weight: isSelected ? .bold : .medium))
                            }
                            .buttonStyle(TVGlassPillButtonStyle(prominent: isSelected))
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 12)
                }

                HStack(spacing: 18) {
                    ForEach(SortOption.allCases) { opt in
                        Button {
                            sortOption = opt
                            Task { await reloadFirstPage() }
                        } label: {
                            Text(opt.rawValue)
                                .font(.system(size: 20, weight: sortOption == opt ? .bold : .regular))
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: sortOption == opt))
                    }

                    Spacer()

                    Button {
                        if watchedFilter == nil { watchedFilter = false }
                        else if watchedFilter == false { watchedFilter = true }
                        else { watchedFilter = nil }
                        Task { await reloadFirstPage() }
                    } label: {
                        Text(watchedFilter == nil ? "状态：全部" : (watchedFilter == false ? "状态：未观看" : "状态：已观看"))
                            .font(.system(size: 20, weight: .medium))
                    }
                    .buttonStyle(TVGlassPillButtonStyle(prominent: watchedFilter != nil))
                }
                .padding(.horizontal, 80)

                LazyVGrid(columns: columns, spacing: 46) {
                    ForEach(items) { item in
                        TVPosterCard(
                            item: item,
                            emby: emby,
                            width: 236,
                            onOpen: { onOpenItem(item) },
                            onPlay: {
                                onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                            }
                        )
                        .onAppear {
                            if item.Id == items.last?.Id && items.count < totalCount && !isLoading {
                                Task { await loadNextPage() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 80)

                if isLoading {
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
        .background(Color.black.ignoresSafeArea())
        .task {
            if selectedLibraryId == nil {
                selectedLibraryId = emby.visibleLibraries.first?.Id
            }
            if items.isEmpty {
                await reloadFirstPage()
            }
        }
    }

    private func reloadFirstPage() async {
        guard let libId = selectedLibraryId ?? emby.visibleLibraries.first?.Id else { return }
        isLoading = true
        defer { isLoading = false }
        let res = await emby.fetchLibraryPage(
            parentId: libId,
            sortBy: sortOption.apiSortBy,
            sortOrder: sortOption.apiOrder,
            watchedFilter: watchedFilter,
            startIndex: 0,
            limit: 42
        )
        items = res.items
        totalCount = res.total
    }

    private func loadNextPage() async {
        guard let libId = selectedLibraryId ?? emby.visibleLibraries.first?.Id, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let res = await emby.fetchLibraryPage(
            parentId: libId,
            sortBy: sortOption.apiSortBy,
            sortOrder: sortOption.apiOrder,
            watchedFilter: watchedFilter,
            startIndex: items.count,
            limit: 42
        )
        let existingIds = Set(items.map(\.Id))
        let fresh = res.items.filter { !existingIds.contains($0.Id) }
        items.append(contentsOf: fresh)
        totalCount = res.total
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
        GridItem(.adaptive(minimum: 230, maximum: 260), spacing: 38)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 18) {
                        Image(systemName: "waveform.and.magnifyingglass")
                            .font(.system(size: 64))
                            .foregroundStyle(.white.opacity(0.45))
                        Text("按住遥控器 Siri 键语音听写，或使用 iPhone 键盘搜索")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
                } else if isSearching && results.isEmpty {
                    HStack(spacing: 16) {
                        ProgressView()
                        Text("正在搜索“\(query)”...")
                            .font(.system(size: 26))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 100)
                } else if results.isEmpty {
                    Text("未找到与“\(query)”匹配的影片或剧集")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(results) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 236,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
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
        .background(Color.black.ignoresSafeArea())
        .searchable(text: $query, prompt: "搜索电影、剧集、合集...")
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

// MARK: - Favorites View

struct TVFavoritesView: View {
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    @State private var favorites: [EmbyItem] = []
    @State private var isLoading = false

    private let columns = [
        GridItem(.adaptive(minimum: 230, maximum: 260), spacing: 38)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text("我的收藏")
                    .font(.system(size: 42, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 80)
                    .padding(.top, 24)

                if favorites.isEmpty && !isLoading {
                    Text("长按任意影片卡片即可快速加入收藏")
                        .font(.system(size: 26))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.horizontal, 80)
                        .padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(favorites) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 236,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 80)
                }
            }
            .padding(.bottom, 100)
        }
        .background(Color.black.ignoresSafeArea())
        .task(id: emby.favoritesRevision) {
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
        GridItem(.adaptive(minimum: 230, maximum: 260), spacing: 38)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(person.name)
                        .font(.system(size: 48, weight: .bold))
                        .foregroundStyle(.white)
                    if let role = person.role, !role.isEmpty {
                        Text(role)
                            .font(.system(size: 24))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                .padding(.horizontal, 80)
                .padding(.top, 36)

                if isLoading {
                    ProgressView()
                        .padding(.horizontal, 80)
                } else {
                    LazyVGrid(columns: columns, spacing: 46) {
                        ForEach(credits) { item in
                            TVPosterCard(
                                item: item,
                                emby: emby,
                                width: 236,
                                onOpen: { onOpenItem(item) },
                                onPlay: {
                                    onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 80)
                }
            }
            .padding(.bottom, 100)
        }
        .background(Color.black.ignoresSafeArea())
        .task {
            let res = await emby.fetchLibraryPage(personId: person.id, limit: 60)
            credits = res.items
            isLoading = false
        }
    }
}

import SwiftUI

enum LibrarySortOption: String, CaseIterable, Identifiable {
    case latest = "DateCreated,SortName|Descending"
    case premiere = "PremiereDate,SortName|Descending"
    case rating = "CommunityRating,SortName|Descending"
    case title = "SortName|Ascending"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .latest: return "最新入库"
        case .premiere: return "上映时间"
        case .rating: return "评分最高"
        case .title: return "名称排序"
        }
    }

    var sortBy: String {
        rawValue.components(separatedBy: "|").first ?? "DateCreated,SortName"
    }

    var sortOrder: String {
        rawValue.components(separatedBy: "|").last ?? "Descending"
    }
}

enum WatchedStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case unplayed = "未看"
    case played = "已看"

    var id: String { rawValue }

    var boolValue: Bool? {
        switch self {
        case .all: return nil
        case .unplayed: return false
        case .played: return true
        }
    }
}

struct LibraryGridView: View {
    let title: String
    var subtitle: String? = nil
    var parentId: String? = nil
    var includeItemTypes: String? = nil
    var personId: String? = nil
    var isFavoriteOnly: Bool = false
    var isWindowFullscreen: Bool = false

    @ObservedObject var emby: EmbyService
    let onOpenItem: (EmbyItem) -> Void
    let onPlayItem: (PlaybackLaunchRequest) -> Void

    @ViewState private var items: [EmbyItem] = []
    @ViewState private var genres: [String] = []
    @ViewState private var selectedGenre: String = ""
    @ViewState private var watchedFilter: WatchedStatusFilter = .all
    @ViewState private var totalCount: Int = 0
    @ViewState private var sortOption: LibrarySortOption = .latest
    @ViewState private var isLoading = false
    @ViewState private var isLoadingMore = false
    @ViewState private var loadError: NetworkFailure? = nil
    @ViewState private var loadGeneration: UInt64 = 0

    private let pageSize = 36

    private var headerSubtitleText: String {
        if let subtitle, !subtitle.isEmpty {
            if isLoading && items.isEmpty {
                return "\(subtitle)  ·  正在同步..."
            }
            if loadError != nil && items.isEmpty {
                return "\(subtitle)  ·  加载失败"
            }
            return totalCount > 0 ? "\(subtitle)  ·  共 \(totalCount) 部作品" : subtitle
        }
        if isLoading && items.isEmpty {
            return "正在统计作品..."
        }
        if loadError != nil && items.isEmpty {
            return "加载失败，请重试"
        }
        return totalCount > 0 ? "共 \(totalCount) 部作品" : "暂无匹配作品"
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                // Locked-Geometry Header & Filter Toolbar (0px shift before, during, or after loading!)
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(headerSubtitleText)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.52))
                            .lineLimit(1)
                    }
                    .frame(minHeight: 54, alignment: .leading)

                    Spacer(minLength: 16)

                    HStack(spacing: 10) {
                        // Watched Status Filter Pills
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

                        // Genre Dropdown (Constant slot when browsing a library so toolbar width never jumps!)
                        if personId == nil {
                            HStack(spacing: 5) {
                                Image(systemName: "tag")
                                    .font(.system(size: 11))
                                Text(selectedGenre.isEmpty ? "全部类型" : selectedGenre)
                                    .font(.system(size: 12.5, weight: .medium))
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .foregroundStyle(.white.opacity(genres.isEmpty ? 0.45 : 0.92))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                            )
                            .appKitPopUpMenu(direction: .below, isEnabled: !genres.isEmpty) { builder in
                                builder.addItem(
                                    title: "全部类型",
                                    checked: selectedGenre.isEmpty
                                ) {
                                    selectedGenre = ""
                                }
                                if !genres.isEmpty {
                                    builder.addSeparator()
                                    for g in genres {
                                        builder.addItem(
                                            title: g,
                                            checked: selectedGenre == g
                                        ) {
                                            selectedGenre = g
                                        }
                                    }
                                }
                            }
                        }

                        // Sort Menu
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
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 104 : 90)

                if isLoading && items.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.white)
                        Text("正在加载片库...")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.58))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 120)
                } else if let failure = loadError, items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.45))
                        Text(failure.userMessage.isEmpty ? "加载片库失败" : failure.userMessage)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                        Button {
                            Task { await reloadFromScratch() }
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
                    .padding(.vertical, 120)
                } else if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: isFavoriteOnly ? "heart.slash" : "film.stack")
                            .font(.system(size: 42))
                            .foregroundStyle(.white.opacity(0.28))
                        Text(isFavoriteOnly ? "暂无收藏内容" : "没有符合筛选条件的内容")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 120)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 168, maximum: 196), spacing: 22)],
                        spacing: 28
                    ) {
                        ForEach(items) { item in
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
                                    if isFavoriteOnly || watchedFilter != .all {
                                        Task { await reloadFromScratch() }
                                    }
                                }
                            )
                            .onAppear {
                                if item.Id == items.last?.Id {
                                    Task { await loadNextPageIfNeeded() }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 40)

                    if isLoadingMore {
                        HStack {
                            Spacer()
                            ProgressView()
                                .tint(.white)
                            Spacer()
                        }
                        .padding(.vertical, 20)
                    } else if let failure = loadError {
                        HStack(spacing: 10) {
                            Spacer()
                            Text(failure.userMessage.isEmpty ? "加载更多失败" : failure.userMessage)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.68))
                            Button("重试") {
                                Task { await loadNextPageIfNeeded() }
                            }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            Spacer()
                        }
                        .padding(.vertical, 16)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 56)
        }
        .onChange(of: emby.activeProfileId) { _, _ in
            loadGeneration &+= 1
            items = []
            totalCount = 0
            genres = []
            loadError = nil
            isLoading = false
            isLoadingMore = false
        }
        .task(id: "\(emby.activeProfileId ?? "")|\(parentId ?? "")|\(includeItemTypes ?? "")|\(personId ?? "")") {
            selectedGenre = ""
            guard let stamp = emby.currentSessionStamp else {
                genres = []
                return
            }
            if personId == nil {
                let fetched = await emby.fetchGenres(parentId: parentId, includeItemTypes: includeItemTypes, stamp: stamp)
                if !Task.isCancelled && emby.isCurrentSession(stamp) {
                    genres = fetched
                }
            } else {
                genres = []
            }
        }
        .task(id: "\(emby.activeProfileId ?? "")|\(parentId ?? "")|\(includeItemTypes ?? "")|\(personId ?? "")|\(isFavoriteOnly)|\(sortOption.rawValue)|\(watchedFilter.rawValue)|\(selectedGenre)") {
            await reloadFromScratch()
        }
    }

    private func reloadFromScratch() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        guard let stamp = emby.currentSessionStamp else {
            items = []
            totalCount = 0
            loadError = nil
            isLoading = false
            isLoadingMore = false
            return
        }
        isLoading = true
        isLoadingMore = false
        loadError = nil
        let result = await emby.fetchLibraryPageResult(
            parentId: parentId,
            includeItemTypes: includeItemTypes,
            personId: personId,
            sortBy: sortOption.sortBy,
            sortOrder: sortOption.sortOrder,
            isFavorite: isFavoriteOnly,
            watchedFilter: watchedFilter.boolValue,
            genre: selectedGenre.isEmpty ? nil : selectedGenre,
            startIndex: 0,
            limit: pageSize,
            stamp: stamp
        )
        guard !Task.isCancelled, gen == loadGeneration, emby.isCurrentSession(stamp) else { return }
        if let failure = result.failure, !failure.isCancellation {
            self.items = []
            self.totalCount = 0
            self.loadError = failure
        } else {
            self.loadError = nil
            self.items = result.items
            self.totalCount = result.total
        }
        isLoading = false
    }

    private func loadNextPageIfNeeded() async {
        guard !isLoading && !isLoadingMore && items.count < totalCount,
              let stamp = emby.currentSessionStamp else { return }
        let gen = loadGeneration
        isLoadingMore = true
        loadError = nil
        let next = await emby.fetchLibraryPageResult(
            parentId: parentId,
            includeItemTypes: includeItemTypes,
            personId: personId,
            sortBy: sortOption.sortBy,
            sortOrder: sortOption.sortOrder,
            isFavorite: isFavoriteOnly,
            watchedFilter: watchedFilter.boolValue,
            genre: selectedGenre.isEmpty ? nil : selectedGenre,
            startIndex: items.count,
            limit: pageSize,
            stamp: stamp
        )
        guard !Task.isCancelled, gen == loadGeneration, emby.isCurrentSession(stamp) else { return }
        if let failure = next.failure, !failure.isCancellation {
            loadError = failure
        } else {
            let existing = Set(items.map(\.Id))
            for newItem in next.items where !existing.contains(newItem.Id) {
                items.append(newItem)
            }
            if next.total > 0 {
                totalCount = next.total
            }
        }
        isLoadingMore = false
    }
}

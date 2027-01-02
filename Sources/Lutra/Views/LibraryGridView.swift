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

    @ViewState private var queryState = LibraryQueryPaginationState<EmbyItem>()
    @ViewState private var genres: [String] = []
    @ViewState private var selectedGenre: String = ""
    @ViewState private var watchedFilter: WatchedStatusFilter = .all
    @ViewState private var sortOption: LibrarySortOption = .latest
    @ViewState private var nextPageTask: Task<Void, Never>? = nil
    @ViewState private var hoveredWatchedFilter: WatchedStatusFilter? = nil
    @ViewState private var isGenreHovered: Bool = false
    @ViewState private var isSortHovered: Bool = false

    private let pageSize = 36

    private var items: [EmbyItem] { queryState.items }
    private var totalCount: Int { queryState.totalCount }
    private var isLoading: Bool { queryState.isLoading }
    private var isLoadingMore: Bool { queryState.isLoadingMore }
    private var loadError: String? { queryState.loadError }
    private var currentQueryKey: String {
        "\(parentId ?? "")|\(includeItemTypes ?? "")|\(personId ?? "")|\(isFavoriteOnly)|\(sortOption.rawValue)|\(watchedFilter.rawValue)|\(selectedGenre)"
    }

    private var headerSubtitleText: String {
        if let subtitle, !subtitle.isEmpty {
            if isLoading && items.isEmpty {
                return "\(subtitle)  ·  正在同步..."
            }
            return totalCount > 0 ? "\(subtitle)  ·  共 \(totalCount) 部作品" : subtitle
        }
        if isLoading && items.isEmpty {
            return "正在统计作品..."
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
                            .foregroundStyle(.white.opacity(genres.isEmpty ? 0.45 : (isGenreHovered ? 1.0 : 0.90)))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(!genres.isEmpty && isGenreHovered ? 0.12 : 0.06))
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(!genres.isEmpty && isGenreHovered ? 0.24 : 0.14), lineWidth: 0.8))
                            )
                            .appKitPopUpMenu(direction: .below, isEnabled: !genres.isEmpty, onHoverChanged: { isGenreHovered = $0 }) { builder in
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
                } else if let loadError, items.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 40))
                            .foregroundStyle(.white.opacity(0.45))
                        Text(loadError)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.76))
                        Button("重试") {
                            Task { await reloadFromScratch() }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 9)
                        .background(Color.white, in: Capsule())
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
                    if let loadError {
                        HStack(spacing: 12) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.orange)
                            Text(loadError)
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.84))
                            Spacer()
                            Button("重试") {
                                Task { await reloadFromScratch() }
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
                                    if item.isDirectlyPlayable {
                                        onPlayItem(PlaybackLaunchRequest(item: item))
                                    } else {
                                        onOpenItem(item)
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
                                    scheduleLoadNextPageIfNeeded()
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
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 56)
        }
        .onDisappear {
            nextPageTask?.cancel()
            nextPageTask = nil
            queryState.cancelAndInvalidate()
        }
        .task(id: "\(parentId ?? "")|\(includeItemTypes ?? "")|\(personId ?? "")") {
            selectedGenre = ""
            if personId == nil {
                genres = await emby.fetchGenres(parentId: parentId, includeItemTypes: includeItemTypes)
            } else {
                genres = []
            }
        }
        .task(id: currentQueryKey) {
            await reloadFromScratch()
        }
    }

    private func reloadFromScratch() async {
        nextPageTask?.cancel()
        nextPageTask = nil
        let key = currentQueryKey
        let gen = queryState.beginFirstPage(queryKey: key)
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
            limit: pageSize
        )
        guard !Task.isCancelled else { return }
        queryState.finishFirstPage(
            generation: gen,
            queryKey: key,
            items: result.items,
            total: result.total,
            didSucceed: result.didSucceed
        )
    }

    private func scheduleLoadNextPageIfNeeded() {
        let key = currentQueryKey
        guard let nextReq = queryState.beginNextPage(queryKey: key) else { return }
        nextPageTask?.cancel()
        nextPageTask = Task {
            let next = await emby.fetchLibraryPageResult(
                parentId: parentId,
                includeItemTypes: includeItemTypes,
                personId: personId,
                sortBy: sortOption.sortBy,
                sortOrder: sortOption.sortOrder,
                isFavorite: isFavoriteOnly,
                watchedFilter: watchedFilter.boolValue,
                genre: selectedGenre.isEmpty ? nil : selectedGenre,
                startIndex: nextReq.startIndex,
                limit: pageSize
            )
            guard !Task.isCancelled else {
                queryState.cancelNextPage(generation: nextReq.generation)
                return
            }
            queryState.finishNextPage(
                generation: nextReq.generation,
                items: next.items,
                total: next.total,
                didSucceed: next.didSucceed
            )
            nextPageTask = nil
        }
    }
}

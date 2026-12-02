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

    private let pageSize = 36

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                // Header & Infuse-style Filter Toolbar
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                        if let subtitle, !subtitle.isEmpty {
                            Text(totalCount > 0 ? "\(subtitle)  ·  共 \(totalCount) 部作品" : subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.55))
                        } else if totalCount > 0 {
                            Text("共 \(totalCount) 部作品")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.5))
                        }
                    }

                    Spacer()

                    LiquidGlassCluster(spacing: 10) {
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
                                            .padding(.vertical, 6)
                                            .background(active ? Color.white.opacity(0.95) : Color.clear, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(3.5)
                            .liquidGlassCapsule()

                            // Genre Dropdown (if available)
                            if !genres.isEmpty {
                                Menu {
                                    Button {
                                        selectedGenre = ""
                                    } label: {
                                        HStack {
                                            Text("全部类型")
                                            if selectedGenre.isEmpty { Image(systemName: "checkmark") }
                                        }
                                    }
                                    Divider()
                                    ForEach(genres, id: \.self) { g in
                                        Button {
                                            selectedGenre = g
                                        } label: {
                                            HStack {
                                                Text(g)
                                                if selectedGenre == g { Image(systemName: "checkmark") }
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "tag")
                                            .font(.system(size: 11))
                                        Text(selectedGenre.isEmpty ? "全部类型" : selectedGenre)
                                            .font(.system(size: 12.5, weight: .medium))
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 7.5)
                                    .liquidGlassCapsule(interactive: true)
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                            }

                            // Sort Menu
                            Menu {
                                ForEach(LibrarySortOption.allCases) { opt in
                                    Button {
                                        sortOption = opt
                                    } label: {
                                        HStack {
                                            Text(opt.label)
                                            if sortOption == opt { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.system(size: 11))
                                    Text(sortOption.label)
                                        .font(.system(size: 12.5, weight: .medium))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7.5)
                                .liquidGlassCapsule(interactive: true)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }
                }
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 112 : 98)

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
                                    Task { await reloadFromScratch() }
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
                    }
                }
            }
            .padding(.bottom, 56)
        }
        .task(id: "\(parentId ?? "")|\(includeItemTypes ?? "")|\(personId ?? "")") {
            selectedGenre = ""
            if personId == nil {
                genres = await emby.fetchGenres(parentId: parentId, includeItemTypes: includeItemTypes)
            } else {
                genres = []
            }
        }
        .task(id: "\(parentId ?? "")|\(includeItemTypes ?? "")|\(personId ?? "")|\(isFavoriteOnly)|\(sortOption.rawValue)|\(watchedFilter.rawValue)|\(selectedGenre)") {
            await reloadFromScratch()
        }
    }

    private func reloadFromScratch() async {
        isLoading = true
        let result = await emby.fetchLibraryPage(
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
        self.items = result.items
        self.totalCount = result.total
        isLoading = false
    }

    private func loadNextPageIfNeeded() async {
        guard !isLoading && !isLoadingMore && items.count < totalCount else { return }
        isLoadingMore = true
        let next = await emby.fetchLibraryPage(
            parentId: parentId,
            includeItemTypes: includeItemTypes,
            personId: personId,
            sortBy: sortOption.sortBy,
            sortOrder: sortOption.sortOrder,
            isFavorite: isFavoriteOnly,
            watchedFilter: watchedFilter.boolValue,
            genre: selectedGenre.isEmpty ? nil : selectedGenre,
            startIndex: items.count,
            limit: pageSize
        )
        let existing = Set(items.map(\.Id))
        for newItem in next.items where !existing.contains(newItem.Id) {
            items.append(newItem)
        }
        if next.total > 0 {
            totalCount = next.total
        }
        isLoadingMore = false
    }
}

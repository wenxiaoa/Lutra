import SwiftUI

struct SearchView: View {
    @ObservedObject var emby: EmbyService
    @Binding var searchText: String
    var isWindowFullscreen: Bool = false
    let onOpenItem: (EmbyItem) -> Void
    let onPlayItem: (PlaybackLaunchRequest) -> Void

    @ViewState private var results: [EmbyItem] = []
    @ViewState private var isSearching = false

    private var moviesAndSeries: [EmbyItem] {
        results.filter { !$0.isEpisode }
    }

    private var episodeResults: [EmbyItem] {
        results.filter { $0.isEpisode }
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("搜索")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)

                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.white.opacity(0.65))
                        TextField("搜索电影、剧集、动漫或英文原名...", text: $searchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 15))
                            .foregroundStyle(.white)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                                results = []
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .liquidGlassCapsule()
                    .frame(maxWidth: 560)
                }
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 112 : 98)

                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("搜索小贴士（适配 TMDb 刮削库）", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.84))
                        Text("· 若中文译名未搜到，可尝试输入英文/日文原名检索。\n· 剧场版或续作动漫可能归类在母剧集的对应季（Season）下，可直接搜索母剧名称。")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineSpacing(4)
                    }
                    .padding(18)
                    .liquidGlassRounded(cornerRadius: 16, clear: true)
                    .padding(.horizontal, 40)
                } else if isSearching {
                    HStack {
                        Spacer()
                        ProgressView("正在检索媒体库...")
                            .tint(.white)
                        Spacer()
                    }
                    .padding(.vertical, 80)
                } else if results.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.28))
                        Text("未找到与“\(searchText)”相关的结果")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.7))
                        Text("试试英文原名或母剧集名称")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 90)
                } else {
                    if !moviesAndSeries.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("电影与剧集 (\(moviesAndSeries.count))")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 40)

                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 168, maximum: 196), spacing: 22)],
                                spacing: 28
                            ) {
                                ForEach(moviesAndSeries) { item in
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
                                        }
                                    )
                                }
                            }
                            .padding(.horizontal, 40)
                        }
                    }

                    if !episodeResults.isEmpty {
                        MediaShelfSection(title: "匹配单集 (\(episodeResults.count))", items: episodeResults) { ep in
                            UpNextWideCard(
                                item: ep,
                                emby: emby,
                                onPlay: { onPlayItem(PlaybackLaunchRequest(item: ep)) },
                                onOpenDetail: { onOpenItem(ep) }
                            )
                        }
                    }
                }
            }
            .padding(.bottom, 56)
        }
        .task(id: searchText) {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                results = []
                isSearching = false
                return
            }
            isSearching = true
            // 450ms debounce to protect Terminus firewall
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            let fetched = await emby.search(query: trimmed)
            if !Task.isCancelled {
                results = fetched
                isSearching = false
            }
        }
    }
}

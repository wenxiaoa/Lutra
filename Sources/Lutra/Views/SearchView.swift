import SwiftUI
import AppKit

struct SearchView: View {
    @ObservedObject var emby: EmbyService
    @Binding var searchText: String
    var isWindowFullscreen: Bool = false
    let onOpenItem: (EmbyItem) -> Void
    let onPlayItem: (PlaybackLaunchRequest) -> Void

    @ViewState private var results: [EmbyItem] = []
    @ViewState private var isSearching = false
    @ViewState private var recentSearches: [String] = []
    @ViewState private var focusTriggerToken: Int = 0

    private static let recentStorageKey = "lutra_recent_searches_v1"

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
                        AutoFocusedSearchTextField(
                            placeholder: "搜索电影、剧集、动漫或英文原名...",
                            text: $searchText,
                            focusTrigger: focusTriggerToken,
                            onCommit: {
                                recordRecentSearchIfValid(searchText)
                            }
                        )
                        .frame(height: 22)

                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                                results = []
                                focusTriggerToken &+= 1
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
                    if !recentSearches.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("最近搜索")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.88))

                                Spacer()

                                Button {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        recentSearches.removeAll()
                                        UserDefaults.standard.removeObject(forKey: Self.recentStorageKey)
                                    }
                                } label: {
                                    Text("清空")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                .buttonStyle(.plain)
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                LiquidGlassCluster(spacing: 8) {
                                    HStack(spacing: 8) {
                                        ForEach(recentSearches, id: \.self) { term in
                                            HStack(spacing: 6) {
                                                Button {
                                                    searchText = term
                                                } label: {
                                                    HStack(spacing: 5) {
                                                        Image(systemName: "clock.arrow.circlepath")
                                                            .font(.system(size: 11, weight: .medium))
                                                            .foregroundStyle(.white.opacity(0.55))
                                                        Text(term)
                                                            .font(.system(size: 13, weight: .medium))
                                                            .foregroundStyle(.white.opacity(0.92))
                                                            .lineLimit(1)
                                                    }
                                                }
                                                .buttonStyle(.plain)

                                                Button {
                                                    removeRecentSearch(term)
                                                } label: {
                                                    Image(systemName: "xmark")
                                                        .font(.system(size: 9.5, weight: .bold))
                                                        .foregroundStyle(.white.opacity(0.42))
                                                        .frame(width: 16, height: 16)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            .padding(.leading, 13)
                                            .padding(.trailing, 9)
                                            .padding(.vertical, 7.5)
                                            .liquidGlassCapsule(interactive: true)
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.horizontal, 40)
                    }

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
                                        onSelect: {
                                            recordRecentSearchIfValid(searchText)
                                            onOpenItem(item)
                                        },
                                        onPlayDirect: {
                                            recordRecentSearchIfValid(searchText)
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
                                onPlay: {
                                    recordRecentSearchIfValid(searchText)
                                    onPlayItem(PlaybackLaunchRequest(item: ep))
                                },
                                onOpenDetail: {
                                    recordRecentSearchIfValid(searchText)
                                    onOpenItem(ep)
                                }
                            )
                        }
                    }
                }
            }
            .padding(.bottom, 56)
        }
        .onAppear {
            loadRecentSearches()
            focusTriggerToken &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .embyOpenSearch)) { _ in
            focusTriggerToken &+= 1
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
                if !fetched.isEmpty && trimmed.count >= 2 {
                    recordRecentSearchIfValid(trimmed)
                }
            }
        }
    }

    private func loadRecentSearches() {
        recentSearches = UserDefaults.standard.stringArray(forKey: Self.recentStorageKey) ?? []
    }

    private func recordRecentSearchIfValid(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = UserDefaults.standard.stringArray(forKey: Self.recentStorageKey) ?? []
        list.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        list.insert(trimmed, at: 0)
        if list.count > 12 {
            list = Array(list.prefix(12))
        }
        recentSearches = list
        UserDefaults.standard.set(list, forKey: Self.recentStorageKey)
    }

    private func removeRecentSearch(_ term: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            recentSearches.removeAll { $0 == term }
            UserDefaults.standard.set(recentSearches, forKey: Self.recentStorageKey)
        }
    }
}

// MARK: - Zero-Latency AppKit Auto-Focused Search TextField (Works Without SwiftUIMacros!)

private struct AutoFocusedSearchTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let focusTrigger: Int
    let onCommit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let tf = NSTextField()
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        tf.textColor = .white
        tf.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.42),
                .font: NSFont.systemFont(ofSize: 15, weight: .regular)
            ]
        )
        tf.lineBreakMode = .byTruncatingTail
        tf.maximumNumberOfLines = 1
        tf.cell?.isScrollable = true
        tf.cell?.usesSingleLineMode = true
        tf.delegate = context.coordinator
        tf.stringValue = text

        DispatchQueue.main.async {
            if let win = tf.window {
                win.makeFirstResponder(tf)
            }
        }
        return tf
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                if let win = nsView.window, win.firstResponder !== nsView.currentEditor() {
                    win.makeFirstResponder(nsView)
                    if let editor = nsView.currentEditor() {
                        editor.selectedRange = NSRange(location: nsView.stringValue.utf16.count, length: 0)
                    }
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoFocusedSearchTextField
        var lastFocusTrigger: Int = -1

        init(_ parent: AutoFocusedSearchTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            if parent.text != tf.stringValue {
                parent.text = tf.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onCommit()
                return true
            }
            return false
        }
    }
}

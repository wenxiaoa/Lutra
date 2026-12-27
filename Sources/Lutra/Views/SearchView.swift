import SwiftUI
import AppKit

// MARK: - Zero-Shift Spotlight-Grade Media Search View (Top Nav Tab #2: "搜索")
// Features:
// 1. No redundant "搜索" page title (already highlighted in TopLiquidGlassNavBar).
// 2. Search input capsule is locked at dead-center (width = 620pt, exact top offset) — 0px movement across empty, loading & results states!
// 3. Results cleanly categorized into 电影 · 剧集 · 匹配单集 sections.

// MARK: - Profile-Scoped Search History Store

enum SearchHistoryStore {
    static func storageKey(for profileId: String) -> String {
        let encoded = Data(profileId.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return "lutra_recent_searches_v2_\(encoded)"
    }

    static func load(for profileId: String?, defaults: UserDefaults = .standard) -> [String] {
        guard let profileId, !profileId.isEmpty else { return [] }
        return defaults.stringArray(forKey: storageKey(for: profileId)) ?? []
    }

    @discardableResult
    static func record(_ raw: String, for profileId: String?, defaults: UserDefaults = .standard) -> [String] {
        guard let profileId, !profileId.isEmpty else { return [] }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return load(for: profileId, defaults: defaults) }
        var list = load(for: profileId, defaults: defaults)
        list.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        list.insert(trimmed, at: 0)
        if list.count > 12 {
            list = Array(list.prefix(12))
        }
        defaults.set(list, forKey: storageKey(for: profileId))
        return list
    }

    @discardableResult
    static func remove(_ term: String, for profileId: String?, defaults: UserDefaults = .standard) -> [String] {
        guard let profileId, !profileId.isEmpty else { return [] }
        var list = load(for: profileId, defaults: defaults)
        list.removeAll { $0 == term }
        defaults.set(list, forKey: storageKey(for: profileId))
        return list
    }

    static func clear(for profileId: String?, defaults: UserDefaults = .standard) {
        guard let profileId, !profileId.isEmpty else { return }
        defaults.removeObject(forKey: storageKey(for: profileId))
    }
}

struct SearchView: View {
    @ObservedObject var emby: EmbyService
    @Binding var searchText: String
    var isWindowFullscreen: Bool = false
    let onOpenItem: (EmbyItem) -> Void
    let onPlayItem: (PlaybackLaunchRequest) -> Void

    @ViewState private var results: [EmbyItem] = []
    @ViewState private var isSearching = false
    @ViewState private var searchError: NetworkFailure? = nil
    @ViewState private var retryToken: Int = 0
    @ViewState private var searchGeneration: UInt64 = 0
    @ViewState private var recentSearches: [String] = []
    @ViewState private var focusTriggerToken: Int = 0

    private var movieResults: [EmbyItem] {
        results.filter { $0.isMovie }
    }

    private var seriesResults: [EmbyItem] {
        results.filter { $0.isSeries }
    }

    private var otherNonEpisodeResults: [EmbyItem] {
        results.filter { !$0.isMovie && !$0.isSeries && !$0.isEpisode }
    }

    private var episodeResults: [EmbyItem] {
        results.filter { $0.isEpisode }
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 32) {
                // 1. Locked-Position Centered Search Capsule (Never shifts 1px before/during/after search!)
                HStack(spacing: 11) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))

                    AutoFocusedSearchTextField(
                        placeholder: "搜索电影、剧集、动漫或英文原名...",
                        text: $searchText,
                        focusTrigger: focusTriggerToken,
                        onCommit: {
                            recordRecentSearchIfValid(searchText)
                        },
                        onEscapeClear: {
                            searchText = ""
                            results = []
                            searchError = nil
                        }
                    )
                    .frame(height: 22)

                    if isSearching && !searchText.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white.opacity(0.75))
                    }

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            results = []
                            searchError = nil
                            focusTriggerToken &+= 1
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(.white.opacity(0.48))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(maxWidth: 620)
                .liquidGlassCapsule()
                .shadow(color: .black.opacity(0.32), radius: 14, y: 5)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 104 : 90)

                // 2. Dynamic Search Body (Always full-width container so header never shifts!)
                let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

                if trimmedQuery.isEmpty {
                    VStack(alignment: .leading, spacing: 22) {
                        if !recentSearches.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("最近搜索")
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.75))

                                    Spacer()

                                    Button {
                                        withAnimation(.easeOut(duration: 0.18)) {
                                            recentSearches.removeAll()
                                            SearchHistoryStore.clear(for: emby.activeProfileId)
                                        }
                                    } label: {
                                        Text("清空")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.48))
                                    }
                                    .buttonStyle(.plain)
                                }

                                FlowRecentSearchPills(
                                    terms: recentSearches,
                                    onSelect: { term in
                                        searchText = term
                                    },
                                    onRemove: { term in
                                        removeRecentSearch(term)
                                    }
                                )
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Label("搜索提示", systemImage: "sparkles")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.78))
                            Text("支持中文片名或英文 / 日文原名检索；剧场版与番剧续作通常归类在母剧集对应季（Season）下。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.50))
                                .lineSpacing(3)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(0.035))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
                                )
                        )
                    }
                    .frame(maxWidth: 620, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 40)
                } else if isSearching && results.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("正在检索媒体库...")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.58))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 100)
                } else if let failure = searchError, results.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.white.opacity(0.45))
                        Text(failure.userMessage.isEmpty ? "搜索请求失败" : failure.userMessage)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                        Button {
                            retryToken &+= 1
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
                    .padding(.vertical, 100)
                } else if results.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.26))
                        Text("未找到与“\(trimmedQuery)”相关的结果")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.70))
                        Text("试试英文原名或母剧集名称")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.44))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 100)
                } else {
                    VStack(alignment: .leading, spacing: 36) {
                        if !movieResults.isEmpty {
                            searchPosterSection(title: "电影", icon: "film.fill", items: movieResults)
                        }

                        if !seriesResults.isEmpty {
                            searchPosterSection(title: "剧集", icon: "tv.fill", items: seriesResults)
                        }

                        if !otherNonEpisodeResults.isEmpty {
                            searchPosterSection(title: "其它作品", icon: "square.stack.3d.up.fill", items: otherNonEpisodeResults)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 64)
        }
        .onAppear {
            loadRecentSearches()
            focusTriggerToken &+= 1
        }
        .onChange(of: emby.activeProfileId) { _, _ in
            searchGeneration &+= 1
            results = []
            searchError = nil
            isSearching = false
            loadRecentSearches()
        }
        .onReceive(NotificationCenter.default.publisher(for: .embyOpenSearch)) { _ in
            focusTriggerToken &+= 1
        }
        .task(id: "\(emby.activeProfileId ?? "")|\(searchText)|\(retryToken)") {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            searchGeneration &+= 1
            let gen = searchGeneration
            guard !trimmed.isEmpty else {
                results = []
                searchError = nil
                isSearching = false
                return
            }
            guard let stamp = emby.currentSessionStamp else { return }
            isSearching = true
            searchError = nil
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled, gen == searchGeneration, emby.isCurrentSession(stamp) else { return }
            let outcome = await emby.searchResult(query: trimmed, stamp: stamp)
            guard !Task.isCancelled, gen == searchGeneration, emby.isCurrentSession(stamp) else { return }
            if let failure = outcome.failure, !failure.isCancellation {
                results = []
                searchError = failure
            } else {
                searchError = nil
                results = outcome.items
                if !outcome.items.isEmpty && trimmed.count >= 2 {
                    recordRecentSearchIfValid(trimmed)
                }
            }
            isSearching = false
        }
    }

    private func searchPosterSection(title: String, icon: String, items: [EmbyItem]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))

                Text("\(items.count)")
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
                ForEach(items) { item in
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

    private func loadRecentSearches() {
        recentSearches = SearchHistoryStore.load(for: emby.activeProfileId)
    }

    private func recordRecentSearchIfValid(_ raw: String) {
        recentSearches = SearchHistoryStore.record(raw, for: emby.activeProfileId)
    }

    private func removeRecentSearch(_ term: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            recentSearches = SearchHistoryStore.remove(term, for: emby.activeProfileId)
        }
    }
}

private struct FlowRecentSearchPills: View {
    let terms: [String]
    let onSelect: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(terms, id: \.self) { term in
                    HStack(spacing: 6) {
                        Button {
                            onSelect(term)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.52))
                                Text(term)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)

                        Button {
                            onRemove(term)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.40))
                                .frame(width: 15, height: 15)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 8)
                    .padding(.vertical, 7)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.06))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                    )
                }
            }
            .padding(.vertical, 2)
        }
    }
}

// MARK: - Zero-Latency AppKit Auto-Focused Search TextField

private struct AutoFocusedSearchTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let focusTrigger: Int
    let onCommit: () -> Void
    let onEscapeClear: () -> Void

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
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) && !parent.text.isEmpty {
                parent.onEscapeClear()
                return true
            }
            return false
        }
    }
}

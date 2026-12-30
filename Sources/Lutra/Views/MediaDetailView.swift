import SwiftUI

// MARK: - Full-Window Liquid Glass Media Detail View (Supports Movie, Series & Episode)

struct MediaDetailView: View {
    let initialItem: EmbyItem
    @ObservedObject var emby: EmbyService
    let onPlay: (PlaybackLaunchRequest) -> Void
    let onOpenItem: (EmbyItem) -> Void
    let onOpenParentSeries: ((String) -> Void)?
    let onOpenPerson: ((SelectedPersonRoute) -> Void)?
    var onModalVisibilityChanged: ((Bool) -> Void)? = nil
    var dismissModalToken: UInt64 = 0

    @ViewState private var item: EmbyItem
    @ViewState private var seasons: [EmbyItem] = []
    @ViewState private var selectedSeasonId: String?
    @ViewState private var loadedEpisodesSeriesId: String?
    @ViewState private var loadedEpisodesSeasonId: String?
    @ViewState private var episodes: [EmbyItem] = []

    /// Episodes strictly bound to the currently selected season and series (empty while loading or stale).
    private var activeSeasonEpisodes: [EmbyItem] {
        guard !isLoadingEpisodes,
              loadedEpisodesSeriesId == activeSeriesId,
              loadedEpisodesSeasonId == selectedSeasonId else { return [] }
        return episodes
    }
    @ViewState private var collectionItems: [EmbyItem] = []
    @ViewState private var collectionSectionTitle: String = "合集收录作品"
    @ViewState private var similarItems: [EmbyItem] = []
    @ViewState private var isLoadingEpisodes = false
    @ViewState private var seasonLoadGeneration: UInt64 = 0
    @ViewState private var episodeLoadTask: Task<Void, Never>? = nil
    @ViewState private var similarLoadTask: Task<Void, Never>? = nil
    @ViewState private var isLoadingCollection = false
    @ViewState private var isSeriesLinkHovered = false

    // Pre-Playback Selectors (Video Source, Audio, Subtitle & Saved Online Subtitles)
    @ObservedObject private var subtitleService = OnlineSubtitleService.shared
    @ViewState private var selectedMediaSourceId: String?
    @ViewState private var selectedAudioIndex: Int?
    @ViewState private var selectedSubtitleIndex: Int? = nil // -1 = Off, nil = Default
    @ViewState private var selectedSavedSubtitleId: String? = nil
    @ViewState private var showOnlineSubtitleSheet: Bool = false
    @ViewState private var hoveredSelectorId: String? = nil

    init(
        item: EmbyItem,
        emby: EmbyService,
        onPlay: @escaping (PlaybackLaunchRequest) -> Void,
        onOpenItem: @escaping (EmbyItem) -> Void,
        onOpenParentSeries: ((String) -> Void)? = nil,
        onOpenPerson: ((SelectedPersonRoute) -> Void)? = nil,
        onModalVisibilityChanged: ((Bool) -> Void)? = nil,
        dismissModalToken: UInt64 = 0
    ) {
        self.initialItem = item
        self.emby = emby
        self.onPlay = onPlay
        self.onOpenItem = onOpenItem
        self.onOpenParentSeries = onOpenParentSeries
        self.onOpenPerson = onOpenPerson
        self.onModalVisibilityChanged = onModalVisibilityChanged
        self.dismissModalToken = dismissModalToken
        let overlaid = emby.overlayFreshLocalProgress(on: item)
        self._item = ViewState(initialValue: overlaid)
        self._selectedMediaSourceId = ViewState(initialValue: overlaid.MediaSources?.first?.Id)
    }

    /// For Movies/Episodes, inspects `item`; for TV Series, inspects the target playable episode
    private var streamTargetItem: EmbyItem {
        if item.isSeries, let ep = primaryPlayableEpisode {
            return ep
        }
        return item
    }

    private var activeSeriesId: String? {
        if item.isSeries { return item.Id }
        if item.isEpisode { return item.SeriesId }
        return nil
    }

    private var availableSources: [EmbyMediaSource] {
        streamTargetItem.MediaSources ?? []
    }

    private var activeMediaSource: EmbyMediaSource? {
        guard !availableSources.isEmpty else { return nil }
        if let wanted = selectedMediaSourceId,
           let found = availableSources.first(where: { $0.Id == wanted }) {
            return found
        }
        let rememberedSig = SeriesPlaybackMemoryStore.shared.profile(for: activeSeriesId, profileID: emby.activeProfileId)?.preferredVideoSpecSignature
        if let preferred = EmbyMediaSource.preferredSource(in: availableSources, matchingSignature: rememberedSig) {
            return preferred
        }
        return availableSources.first
    }

    private var audioStreams: [EmbyMediaStream] {
        let streams = activeMediaSource?.MediaStreams ?? streamTargetItem.MediaStreams ?? []
        return streams.filter { $0.Type == "Audio" }
    }

    private var subtitleStreams: [EmbyMediaStream] {
        let streams = activeMediaSource?.MediaStreams ?? streamTargetItem.MediaStreams ?? []
        return streams.filter { $0.Type == "Subtitle" }
    }

    private var primaryPlayableEpisode: EmbyItem? {
        guard item.isSeries else { return nil }
        let currentEps = activeSeasonEpisodes
        if let inProgress = currentEps.first(where: { $0.resumeSeconds > 15 && !emby.isEffectivelyPlayed($0) }) {
            return inProgress
        }
        if let nextUnplayed = currentEps.first(where: { !emby.isEffectivelyPlayed($0) }) {
            return nextUnplayed
        }
        return currentEps.first
    }

    private var primaryPlayableCollectionItem: EmbyItem? {
        guard item.isBoxSet else { return nil }
        let playableMovies = collectionItems.filter { !$0.isSeries && !$0.isBoxSet }
        if let inProgress = playableMovies.first(where: { $0.resumeSeconds > 15 && !emby.isEffectivelyPlayed($0) }) {
            return inProgress
        }
        if let nextUnplayed = playableMovies.first(where: { !emby.isEffectivelyPlayed($0) }) {
            return nextUnplayed
        }
        return playableMovies.first
    }

    private var activeFallbackDate: String? {
        streamTargetItem.formattedDateAdded ?? item.formattedDateAdded
    }

    /// Pure metadata value chips (NO field names!)
    private var pureDetailValueChips: [String] {
        var chips: [String] = []
        if let genres = item.Genres, !genres.isEmpty {
            chips.append(genres.joined(separator: " / "))
        }
        if let directors = item.People?.filter({ $0.Type == "Director" }).map(\.Name), !directors.isEmpty {
            chips.append(directors.prefix(3).joined(separator: " · "))
        }
        if let premiere = item.formattedPremiereDate {
            chips.append(premiere)
        }
        if let src = activeMediaSource {
            for val in src.pureMetadataValues(fallbackDate: activeFallbackDate) where !chips.contains(val) {
                chips.append(val)
            }
        } else if let added = activeFallbackDate, !chips.contains(added) {
            chips.append(added)
        }
        return chips
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 26) {
                // 1. Cinematic Full-Bleed Backdrop Header + Percentage-Filled Continue Play Button
                headerBanner

                // 2. Pure-Value Liquid Glass Video Source, Audio & Subtitle Selectors (NO field labels, NO 版本1/字幕数!)
                if !item.isBoxSet && (!availableSources.isEmpty || !audioStreams.isEmpty || !subtitleStreams.isEmpty) {
                    streamSelectorsBar
                        .padding(.horizontal, 44)
                }

                // 3. Plot Overview & Pure-Value Metadata Strip (NO field labels!)
                overviewAndPureValuesSection
                    .padding(.horizontal, 44)

                // 4. TV Series / Sibling Episodes OR BoxSet / Movie Franchise Series Collection
                if item.isBoxSet || (item.isMovie && !collectionItems.isEmpty) {
                    collectionItemsSection
                } else if item.isSeries || (item.isEpisode && !episodes.isEmpty) {
                    seasonsAndEpisodesSection
                }

                // 5. Cast & Crew
                if let people = item.People, !people.isEmpty {
                    castSection(people: Array(people.prefix(18)))
                }

                // 6. Similar Recommendations
                if !similarItems.isEmpty {
                    MediaShelfSection(title: "相关推荐", items: similarItems) { sim in
                        PosterCardView(
                            item: sim,
                            emby: emby,
                            onSelect: { onOpenItem(sim) },
                            onPlayDirect: {
                                if sim.isSeries {
                                    onOpenItem(sim)
                                } else {
                                    onPlay(PlaybackLaunchRequest(item: sim))
                                }
                            }
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 64)
        }
        .ignoresSafeArea(edges: .top)
        .task(id: initialItem.Id) {
            await loadFullDetails()
        }
        .onDisappear {
            episodeLoadTask?.cancel()
            similarLoadTask?.cancel()
            onModalVisibilityChanged?(false)
        }
        .onChange(of: showOnlineSubtitleSheet) { _, isVisible in
            onModalVisibilityChanged?(isVisible)
        }
        .onChange(of: dismissModalToken) { _, _ in
            if showOnlineSubtitleSheet {
                withAnimation(.easeOut(duration: 0.2)) {
                    showOnlineSubtitleSheet = false
                }
            }
        }
        .onReceive(emby.$localPlaybackSnapshots) { _ in
            self.item = emby.overlayLiveUserData(on: self.item)
            if !self.episodes.isEmpty {
                self.episodes = self.episodes.map { emby.overlayLiveUserData(on: $0) }
            }
            if !self.collectionItems.isEmpty {
                self.collectionItems = self.collectionItems.map { emby.overlayLiveUserData(on: $0) }
            }
        }
        .onReceive(emby.$playedItemIds) { _ in
            self.item = emby.overlayLiveUserData(on: self.item)
            if !self.episodes.isEmpty {
                self.episodes = self.episodes.map { emby.overlayLiveUserData(on: $0) }
            }
            if !self.collectionItems.isEmpty {
                self.collectionItems = self.collectionItems.map { emby.overlayLiveUserData(on: $0) }
            }
        }
        .onReceive(emby.$favoriteItemIds) { _ in
            self.item = emby.overlayLiveUserData(on: self.item)
        }
        .onChange(of: primaryPlayableEpisode?.Id) { oldId, newId in
            if oldId != newId {
                syncDefaultTracksForActiveSource()
            }
        }
        .overlay {
            if showOnlineSubtitleSheet {
                ZStack {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showOnlineSubtitleSheet = false
                            }
                        }

                    OnlineSubtitleSearchPanel(
                        item: streamTargetItem,
                        rawSourceFileName: activeMediaSource?.rawFileName,
                        targetDurationSeconds: streamTargetItem.durationSeconds,
                        emby: emby,
                        panelWidth: 440,
                        maxPanelHeight: 540,
                        onSubtitleDownloaded: { saved, _, _ in
                            selectedSubtitleIndex = nil
                            selectedSavedSubtitleId = saved.id
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 280_000_000)
                                withAnimation(.easeOut(duration: 0.2)) {
                                    showOnlineSubtitleSheet = false
                                }
                            }
                        },
                        onClose: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showOnlineSubtitleSheet = false
                            }
                        }
                    )

                    // Capture Esc exclusively for closing the online subtitle sheet
                    Button("") {
                        withAnimation(.easeOut(duration: 0.2)) {
                            showOnlineSubtitleSheet = false
                        }
                    }
                    .buttonStyle(.plain)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .keyboardShortcut(.escape, modifiers: [])
                }
                .transition(.opacity)
            }
        }
    }

    // MARK: - Header Banner

    private var headerBanner: some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { geo in
                if let backdrop = emby.backdropURL(for: item, maxWidth: 1920)
                    ?? (item.isEpisode ? emby.wideCardURL(for: item, maxWidth: 1600) : nil) {
                    CachedRemoteImage(url: backdrop, maxPixelSize: 1600) {
                        detailAmbientFallback(size: geo.size)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                } else {
                    detailAmbientFallback(size: geo.size)
                }
            }
            .frame(height: 500)

            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.34), location: 0.0),
                    .init(color: .clear, location: 0.28),
                    .init(color: Color(red: 0.04, green: 0.04, blue: 0.06).opacity(0.76), location: 0.75),
                    .init(color: Color(red: 0.04, green: 0.04, blue: 0.06), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 500)
            .allowsHitTesting(false)

            LinearGradient(
                colors: [.black.opacity(0.72), .black.opacity(0.26), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 500)
            .allowsHitTesting(false)

            HStack(alignment: .bottom, spacing: 28) {
                CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 480), maxPixelSize: 480) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                }
                .frame(width: 168, height: 252)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.6), radius: 22, y: 10)

                VStack(alignment: .leading, spacing: 13) {
                    if item.isEpisode, let seriesName = item.SeriesName, !seriesName.isEmpty {
                        HStack(alignment: .center, spacing: 10) {
                            // Dedicated Series Link Capsule (strictly navigates/pops to TV Series overview)
                            Button {
                                guard let seriesId = item.SeriesId else { return }
                                if let onOpenParentSeries {
                                    onOpenParentSeries(seriesId)
                                } else {
                                    Task {
                                        if let series = await emby.fetchItemDetail(itemId: seriesId) {
                                            onOpenItem(series)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "tv")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(seriesName)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.68))
                                }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white.opacity(isSeriesLinkHovered ? 1.0 : 0.94))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(Color.black.opacity(isSeriesLinkHovered ? 0.62 : 0.46))
                                        .overlay(
                                            Capsule().strokeBorder(
                                                Color.white.opacity(isSeriesLinkHovered ? 0.42 : 0.24),
                                                lineWidth: 0.8
                                            )
                                        )
                                )
                                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                            }
                            .buttonStyle(.plain)
                            .onHover { isSeriesLinkHovered = $0 }
                            .help("查看《\(seriesName)》剧集主页")

                            // Static Current Episode Coordinate Label (Decoupled from Series button — non-clickable!)
                            if let code = item.episodeCode, !code.isEmpty {
                                Text(code)
                                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.76))
                                    .shadow(color: .black.opacity(0.55), radius: 6, y: 2)
                            }
                        }
                    }

                    if !item.isEpisode, let logoURL = emby.logoURL(for: item, maxWidth: 760) {
                        CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 760) {
                            Text(item.Name)
                                .font(.system(size: 36, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: 380, maxHeight: 92, alignment: .bottomLeading)
                        .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                    } else {
                        Text(item.Name)
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }

                    if let orig = item.OriginalTitle, !orig.isEmpty, orig != item.Name {
                        Text(orig)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.58))
                    }

                    HStack(spacing: 8) {
                        if let year = item.ProductionYear {
                            Text(String(year))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }

                        if !item.durationText.isEmpty {
                            Text("·").foregroundStyle(.white.opacity(0.4))
                            Text(item.durationText)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }

                        if let official = item.OfficialRating, !official.isEmpty {
                            MediaBadgePill(text: official)
                        }

                        if let rating = item.CommunityRating, rating > 0 {
                            HStack(spacing: 3.5) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.yellow)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.95))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .liquidGlassCapsule(clear: true)
                        }

                        if item.isBoxSet && !collectionItems.isEmpty {
                            MediaBadgePill(text: "合集 · 共 \(collectionItems.count) 部")
                        }

                        ForEach(streamTargetItem.mediaBadges(for: activeMediaSource), id: \.self) { badge in
                            MediaBadgePill(text: badge)
                        }
                    }

                    // Primary Action Buttons with Percentage-Filled Progress Bar!
                    LiquidGlassCluster(spacing: 12) {
                        HStack(spacing: 12) {
                            if item.isBoxSet {
                                if let targetMovie = primaryPlayableCollectionItem {
                                    let liveTarget = emby.overlayLiveUserData(on: targetMovie)
                                    let hasResume = !emby.isEffectivelyPlayed(liveTarget) && (liveTarget.resumeSeconds > 15 || liveTarget.progressRatio > 0.01)
                                    let pctText = Int(round(liveTarget.progressRatio * 100))
                                    let playableQueue = collectionItems.filter { !$0.isSeries && !$0.isBoxSet }
                                    LiquidGlassProgressPlayButton(
                                        title: hasResume
                                            ? "继续播放《\(liveTarget.Name)》· \(pctText)%"
                                            : "顺序播放 ·《\(liveTarget.Name)》",
                                        progress: hasResume ? liveTarget.progressRatio : 0,
                                        action: {
                                            onPlay(PlaybackLaunchRequest(
                                                item: liveTarget,
                                                episodeQueue: playableQueue
                                            ))
                                        }
                                    )
                                } else if let firstChild = collectionItems.first {
                                    LiquidGlassProgressPlayButton(
                                        title: "查看《\(firstChild.Name)》",
                                        progress: 0,
                                        action: { onOpenItem(firstChild) }
                                    )
                                }
                            } else if item.isSeries {
                                if let targetEp = primaryPlayableEpisode {
                                    let liveEp = emby.overlayLiveUserData(on: targetEp)
                                    let hasResume = !emby.isEffectivelyPlayed(liveEp) && (liveEp.resumeSeconds > 15 || liveEp.progressRatio > 0.01)
                                    let pctText = Int(round(liveEp.progressRatio * 100))
                                    LiquidGlassProgressPlayButton(
                                        title: hasResume
                                            ? "继续播放 \(liveEp.episodeShortCode ?? "") · \(pctText)%（\(liveEp.resumeTimeFormatted)）"
                                            : "播放 \(liveEp.episodeShortCode ?? "第 1 集")",
                                        progress: hasResume ? liveEp.progressRatio : 0,
                                        action: {
                                            let chosenSaved = selectedSavedSubtitle
                                            onPlay(PlaybackLaunchRequest(
                                                item: liveEp,
                                                mediaSourceId: activeMediaSource?.Id,
                                                preferredAudioStreamIndex: selectedAudioIndex,
                                                preferredSubtitleStreamIndex: chosenSaved != nil ? nil : selectedSubtitleIndex,
                                                preferredLocalSubtitlePath: chosenSaved.flatMap { subtitleService.localFileURL(for: $0, itemId: liveEp.Id, profileID: emby.activeProfileId)?.path },
                                                preferredLocalSubtitleTitle: chosenSaved?.displayTitle,
                                                episodeQueue: episodes
                                            ))
                                        }
                                    )

                                    if hasResume {
                                        Button {
                                            let chosenSaved = selectedSavedSubtitle
                                            onPlay(PlaybackLaunchRequest(
                                                item: liveEp,
                                                mediaSourceId: activeMediaSource?.Id,
                                                preferredAudioStreamIndex: selectedAudioIndex,
                                                preferredSubtitleStreamIndex: chosenSaved != nil ? nil : selectedSubtitleIndex,
                                                preferredLocalSubtitlePath: chosenSaved.flatMap { subtitleService.localFileURL(for: $0, itemId: liveEp.Id, profileID: emby.activeProfileId)?.path },
                                                preferredLocalSubtitleTitle: chosenSaved?.displayTitle,
                                                startFromBeginning: true,
                                                episodeQueue: episodes
                                            ))
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: "arrow.counterclockwise")
                                                Text("从头播放")
                                            }
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 18)
                                            .padding(.vertical, 11)
                                            .liquidGlassCapsule(interactive: true)
                                        }
                                        .buttonStyle(.plain)
                                        .interactiveGlassHover(scale: 1.025)
                                    }
                                }
                            } else {
                                let liveItem = emby.overlayLiveUserData(on: item)
                                let effectivePlayed = emby.isEffectivelyPlayed(liveItem)
                                let hasResume = !effectivePlayed && (liveItem.resumeSeconds > 15 || liveItem.progressRatio > 0.01)
                                let pctText = Int(round(liveItem.progressRatio * 100))
                                LiquidGlassProgressPlayButton(
                                    title: hasResume
                                        ? "继续播放 · \(pctText)%（\(liveItem.resumeTimeFormatted)）"
                                        : "立即播放",
                                    progress: hasResume ? liveItem.progressRatio : 0,
                                    action: {
                                        launchPlayback(fromBeginning: false)
                                    }
                                )

                                if hasResume {
                                    Button {
                                        launchPlayback(fromBeginning: true)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "arrow.counterclockwise")
                                            Text("从头播放")
                                        }
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 11)
                                        .liquidGlassCapsule(interactive: true)
                                    }
                                    .buttonStyle(.plain)
                                    .interactiveGlassHover(scale: 1.025)
                                }
                            }

                            let itemIsPlayed = emby.isEffectivelyPlayed(item)
                            DetailCircleToggleButton(
                                icon: "checkmark",
                                isActive: itemIsPlayed,
                                helpText: itemIsPlayed ? "标记为未观看" : "标记为已观看",
                                action: {
                                    Task {
                                        let target = !emby.isEffectivelyPlayed(item)
                                        if await emby.setPlayed(itemId: item.Id, played: target),
                                           let refreshed = await emby.fetchItemDetail(itemId: item.Id) {
                                            self.item = refreshed
                                        }
                                    }
                                }
                            )

                            let itemIsFavorite = emby.isEffectivelyFavorite(item)
                            DetailCircleToggleButton(
                                icon: itemIsFavorite ? "heart.fill" : "heart",
                                isActive: itemIsFavorite,
                                helpText: itemIsFavorite ? "取消收藏" : "加入收藏",
                                action: {
                                    Task {
                                        let target = !emby.isEffectivelyFavorite(item)
                                        if await emby.setFavorite(itemId: item.Id, favorite: target, itemSnapshot: item),
                                           let refreshed = await emby.fetchItemDetail(itemId: item.Id) {
                                            self.item = refreshed
                                        }
                                    }
                                }
                            )
                        }
                    }
                    .padding(.top, 4)
                }

                Spacer()
            }
            .padding(.horizontal, 44)
            .padding(.bottom, 22)
        }
    }

    // MARK: - Pure-Value Liquid Glass Video Source, Audio & Subtitle Selectors (Capped Widths + Full Dropdown Specs!)

    private var streamSelectorsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LiquidGlassCluster(spacing: 10) {
                HStack(spacing: 10) {
                    if item.isSeries, let ep = primaryPlayableEpisode, let code = ep.episodeShortCode {
                        Text(code)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8.5)
                            .liquidGlassCapsule()
                    }

                    // 1. Video Source Selector: Concise middle-truncated filename + size on collapsed capsule; full rich values in dropdown!
                    if !availableSources.isEmpty {
                        let collapsedSourceText = Self.middleShorten(
                            activeMediaSource?.compactCapsuleTitle ?? availableSources[0].compactCapsuleTitle,
                            head: 24,
                            tail: 18
                        )

                        pureValueSelectorCapsule(
                            icon: "film.stack.fill",
                            value: collapsedSourceText,
                            isHovered: hoveredSelectorId == "source",
                            maxWidth: 360,
                            truncationMode: .middle
                        )
                        .appKitPopUpMenu(direction: .below, onHoverChanged: { hovered in
                            if hovered { hoveredSelectorId = "source" } else if hoveredSelectorId == "source" { hoveredSelectorId = nil }
                        }) { builder in
                            for src in availableSources {
                                builder.addItem(
                                    title: src.richValuesSummary(fallbackDate: activeFallbackDate),
                                    checked: src.Id == activeMediaSource?.Id
                                ) {
                                    selectedMediaSourceId = src.Id
                                    if let sid = activeSeriesId {
                                        SeriesPlaybackMemoryStore.shared.update(for: sid, profileID: emby.activeProfileId) {
                                            $0.preferredVideoSpecSignature = src.qualitySpecSignature
                                        }
                                    }
                                    syncDefaultTracks(for: src)
                                }
                            }
                        }
                    }

                    // 2. Audio Track Selector: Capped width so Subtitle selector never gets pushed off-screen
                    if !audioStreams.isEmpty {
                        let currentAudio = audioStreams.first(where: { $0.Index == selectedAudioIndex })
                            ?? audioStreams.first(where: { $0.IsDefault == true })
                            ?? audioStreams.first
                        let collapsedAudioText = Self.tailShorten(currentAudio?.readableTitle ?? "", limit: 28)

                        pureValueSelectorCapsule(
                            icon: "speaker.wave.2.fill",
                            value: collapsedAudioText,
                            isHovered: hoveredSelectorId == "audio",
                            maxWidth: 250,
                            truncationMode: .tail
                        )
                        .appKitPopUpMenu(direction: .below, onHoverChanged: { hovered in
                            if hovered { hoveredSelectorId = "audio" } else if hoveredSelectorId == "audio" { hoveredSelectorId = nil }
                        }) { builder in
                            for stream in audioStreams {
                                builder.addItem(
                                    title: stream.readableTitle,
                                    checked: stream.Index == currentAudio?.Index
                                ) {
                                    selectedAudioIndex = stream.Index
                                }
                            }
                        }
                    }

                    // 3. Subtitle Track Selector (Includes Saved Online Subtitles + Pre-Playback Online Search!)
                    let savedSubs = subtitleService.savedSubtitles(for: streamTargetItem.Id, profileID: emby.activeProfileId)
                    if !availableSources.isEmpty || !subtitleStreams.isEmpty || !savedSubs.isEmpty {
                        let currentSubTitle: String = {
                            if selectedSubtitleIndex == -1 { return "关闭字幕" }
                            if let chosenSaved = selectedSavedSubtitle {
                                return chosenSaved.displayTitle
                            }
                            if let sIdx = selectedSubtitleIndex,
                               let match = subtitleStreams.first(where: { $0.Index == sIdx }) {
                                return match.readableTitle
                            }
                            if let def = subtitleStreams.first(where: { $0.IsDefault == true }) {
                                return def.readableTitle
                            }
                            if let firstStream = subtitleStreams.first {
                                return firstStream.readableTitle
                            }
                            if let defSaved = savedSubs.first(where: \.isSelectedDefault) ?? savedSubs.first {
                                return defSaved.displayTitle
                            }
                            return "无内封字幕 · 在线搜索"
                        }()
                        let collapsedSubText = Self.tailShorten(currentSubTitle, limit: 28)

                        pureValueSelectorCapsule(
                            icon: selectedSubtitleIndex == -1 ? "captions.bubble" : "captions.bubble.fill",
                            value: collapsedSubText,
                            isHovered: hoveredSelectorId == "subtitle",
                            maxWidth: 260,
                            truncationMode: .tail
                        )
                        .appKitPopUpMenu(direction: .below, onHoverChanged: { hovered in
                            if hovered { hoveredSelectorId = "subtitle" } else if hoveredSelectorId == "subtitle" { hoveredSelectorId = nil }
                        }) { builder in
                            builder.addItem(
                                title: "关闭字幕",
                                checked: selectedSubtitleIndex == -1
                            ) {
                                selectedSubtitleIndex = -1
                                selectedSavedSubtitleId = nil
                                subtitleService.markSelectedSavedSubtitle(id: nil, for: streamTargetItem.Id, profileID: emby.activeProfileId)
                            }

                            if !savedSubs.isEmpty {
                                builder.addSeparator()
                                builder.addHeader("已下载外挂字幕")
                                for saved in savedSubs {
                                    let isChosen = (selectedSubtitleIndex != -1) && (
                                        selectedSavedSubtitleId == saved.id ||
                                        (selectedSavedSubtitleId == nil && selectedSubtitleIndex == nil && saved.isSelectedDefault)
                                    )
                                    builder.addItem(
                                        title: saved.displayTitle,
                                        checked: isChosen
                                    ) {
                                        selectedSubtitleIndex = nil
                                        selectedSavedSubtitleId = saved.id
                                        subtitleService.markSelectedSavedSubtitle(id: saved.id, for: streamTargetItem.Id, profileID: emby.activeProfileId)
                                    }
                                }
                            }

                            if !subtitleStreams.isEmpty {
                                builder.addSeparator()
                                builder.addHeader("片源内封/服务端字幕")
                                for sub in subtitleStreams {
                                    let isEffective = (selectedSavedSubtitleId == nil) && (
                                        (selectedSubtitleIndex == sub.Index) ||
                                        (selectedSubtitleIndex == nil && savedSubs.isEmpty && (sub.IsDefault == true || sub.Index == subtitleStreams.first?.Index))
                                    )
                                    builder.addItem(
                                        title: sub.readableTitle,
                                        checked: isEffective
                                    ) {
                                        selectedSavedSubtitleId = nil
                                        selectedSubtitleIndex = sub.Index
                                        subtitleService.markSelectedSavedSubtitle(id: nil, for: streamTargetItem.Id, profileID: emby.activeProfileId)
                                    }
                                }
                            }

                            builder.addSeparator()
                            builder.addItem(
                                title: "在线搜索字幕...",
                                symbolName: "magnifyingglass"
                            ) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showOnlineSubtitleSheet = true
                                }
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func pureValueSelectorCapsule(
        icon: String,
        value: String,
        isHovered: Bool = false,
        maxWidth: CGFloat = 320,
        truncationMode: Text.TruncationMode = .tail
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 0.96 : 0.76))
            Text(value)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.94))
                .lineLimit(1)
                .truncationMode(truncationMode)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.white.opacity(isHovered ? 0.78 : 0.48))
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 9)
        .frame(maxWidth: maxWidth)
        .liquidGlassCapsule(interactive: true)
        .brightness(isHovered ? 0.08 : 0.0)
        .animation(.easeOut(duration: 0.14), value: isHovered)
    }

    private static func middleShorten(_ text: String, head: Int, tail: Int) -> String {
        guard text.count > (head + tail + 3) else { return text }
        return "\(text.prefix(head))…\(text.suffix(tail))"
    }

    private static func tailShorten(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return "\(text.prefix(limit - 1))…"
    }

    // MARK: - Overview & Pure-Value Metadata Chips (Zero Field Labels!)

    private var overviewAndPureValuesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let tagline = item.Taglines?.first, !tagline.isEmpty {
                Text("“\(tagline)”")
                    .font(.system(size: 15, weight: .semibold))
                    .italic()
                    .foregroundStyle(.white.opacity(0.75))
            }

            if let overview = item.Overview, !overview.isEmpty {
                Text(overview)
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !pureDetailValueChips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pureDetailValueChips, id: \.self) { val in
                            Text(val)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.78))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .liquidGlassCapsule(clear: true)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - BoxSet & Movie Franchise Series Collection Section

    private var collectionItemsSection: some View {
        let playableQueue = collectionItems.filter { !$0.isSeries && !$0.isBoxSet }

        return Group {
            if item.isBoxSet {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(collectionSectionTitle)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white.opacity(0.96))

                        Spacer()

                        if !collectionItems.isEmpty {
                            Text("共 \(collectionItems.count) 部 · 按上映年份排序")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                    }
                    .padding(.horizontal, 44)

                    if isLoadingCollection && collectionItems.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView("加载合集作品...")
                                .tint(.white)
                            Spacer()
                        }
                        .padding(.vertical, 36)
                    } else if !collectionItems.isEmpty {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 168, maximum: 196), spacing: 22)],
                            spacing: 28
                        ) {
                            ForEach(collectionItems) { child in
                                PosterCardView(
                                    item: child,
                                    emby: emby,
                                    width: 168,
                                    onSelect: { onOpenItem(child) },
                                    onPlayDirect: {
                                        if child.isSeries || child.isBoxSet {
                                            onOpenItem(child)
                                        } else {
                                            onPlay(PlaybackLaunchRequest(
                                                item: child,
                                                episodeQueue: playableQueue
                                            ))
                                        }
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 44)
                    }
                }
            } else {
                // On individual Movie Detail pages (e.g.《钢铁侠》), render the sibling movie series shelf!
                MediaShelfSection(
                    title: collectionSectionTitle,
                    subtitle: "共 \(collectionItems.count) 部 · 按上映年份排序",
                    items: collectionItems
                ) { child in
                    PosterCardView(
                        item: child,
                        emby: emby,
                        width: 168,
                        isCurrentViewing: child.Id == item.Id,
                        onSelect: {
                            if child.Id != item.Id {
                                onOpenItem(child)
                            }
                        },
                        onPlayDirect: {
                            onPlay(PlaybackLaunchRequest(
                                item: child,
                                episodeQueue: playableQueue
                            ))
                        }
                    )
                }
            }
        }
    }

    // MARK: - Seasons & Episodes Section (Vector-Sharp Segmented Season Pills & Crisp Episode Cards)

    private var seasonsAndEpisodesSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 16) {
                Text(item.isEpisode ? "同季分集列表" : "剧集选集")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))

                if seasons.count > 1, let seriesId = item.isSeries ? item.Id : item.SeriesId {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(seasons) { season in
                                SeasonPillButton(
                                    title: season.Name,
                                    isSelected: season.Id == selectedSeasonId,
                                    action: {
                                        guard selectedSeasonId != season.Id else { return }
                                        selectedSeasonId = season.Id
                                        scheduleLoadEpisodes(seriesId: seriesId, seasonId: season.Id)
                                    }
                                )
                                .contextMenu {
                                    Button {
                                        Task {
                                            await markWholeSeasonPlayed(seriesId: seriesId, season: season, played: true)
                                        }
                                    } label: {
                                        Label("标记\(season.Name)为已观看", systemImage: "checkmark.circle")
                                    }
                                    Button {
                                        Task {
                                            await markWholeSeasonPlayed(seriesId: seriesId, season: season, played: false)
                                        }
                                    } label: {
                                        Label("标记\(season.Name)为未观看", systemImage: "eye.slash")
                                    }
                                }
                            }
                        }
                        .padding(4)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.06))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                                )
                        )
                        .padding(.vertical, 2)
                    }
                }

                Spacer()

                if !activeSeasonEpisodes.isEmpty, let seriesId = item.isSeries ? item.Id : item.SeriesId {
                    let currentEps = activeSeasonEpisodes
                    let allCurrentPlayed = currentEps.allSatisfy { emby.isEffectivelyPlayed($0) }
                    let currentSeasonObj = seasons.first(where: { $0.Id == selectedSeasonId }) ?? seasons.first
                    HStack(spacing: 5) {
                        Text("\(currentEps.count) 集")
                            .font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.56))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.05), in: Capsule())
                    .appKitPopUpMenu(tooltip: "本季观看状态", direction: .below) { builder in
                        let seasonLabel = currentSeasonObj?.Name ?? "本季"
                        builder.addItem(
                            title: "标记\(seasonLabel)全部为已观看",
                            checked: allCurrentPlayed,
                            symbolName: "checkmark.circle"
                        ) {
                            Task {
                                await markWholeSeasonPlayed(seriesId: seriesId, season: currentSeasonObj, played: true)
                            }
                        }
                        builder.addItem(
                            title: "标记\(seasonLabel)全部为未观看",
                            checked: false,
                            symbolName: "eye.slash"
                        ) {
                            Task {
                                await markWholeSeasonPlayed(seriesId: seriesId, season: currentSeasonObj, played: false)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 44)

            if isLoadingEpisodes {
                HStack {
                    Spacer()
                    ProgressView("加载分集列表...")
                        .tint(.white)
                    Spacer()
                }
                .padding(.vertical, 30)
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(episodes) { ep in
                        EpisodeCardRow(
                            episode: ep,
                            isCurrentViewing: item.isEpisode && ep.Id == item.Id,
                            emby: emby,
                            onOpenEpisodeDetail: {
                                if ep.Id != item.Id {
                                    onOpenItem(ep)
                                }
                            },
                            onPlayDirect: {
                                onPlay(PlaybackLaunchRequest(
                                    item: ep,
                                    mediaSourceId: ep.MediaSources?.first?.Id,
                                    episodeQueue: episodes
                                ))
                            },
                            onPlayFromStart: {
                                onPlay(PlaybackLaunchRequest(
                                    item: ep,
                                    mediaSourceId: ep.MediaSources?.first?.Id,
                                    startFromBeginning: true,
                                    episodeQueue: episodes
                                ))
                            },
                            onTogglePlayed: {
                                Task {
                                    let target = !emby.isEffectivelyPlayed(ep)
                                    let targetSeason = selectedSeasonId
                                    let gen = seasonLoadGeneration
                                    if await emby.setPlayed(itemId: ep.Id, played: target) {
                                        let sid = item.isSeries ? item.Id : (item.SeriesId ?? "")
                                        if !sid.isEmpty {
                                            let refreshedEps = await emby.fetchEpisodes(seriesId: sid, seasonId: targetSeason)
                                            if selectedSeasonId == targetSeason && seasonLoadGeneration == gen {
                                                self.episodes = refreshedEps
                                            }
                                        }
                                        if item.Id == ep.Id, let refreshed = await emby.fetchItemDetail(itemId: item.Id) {
                                            self.item = refreshed
                                        }
                                    }
                                }
                            }
                        )
                    }
                }
                .padding(.horizontal, 44)
            }
        }
    }

    // MARK: - Cast Section (Interactive Filmography Drill-Down!)

    private func castSection(people: [EmbyPerson]) -> some View {
        MediaShelfSection(title: "演职人员", items: people) { person in
            CastMemberCardButton(
                person: person,
                emby: emby,
                onSelect: {
                    guard let pid = person.Id, !pid.isEmpty else { return }
                    let roleSubtitle: String? = {
                        if person.Type == "Director" { return "导演" }
                        if let r = person.Role, !r.isEmpty { return r }
                        return nil
                    }()
                    onOpenPerson?(SelectedPersonRoute(id: pid, name: person.Name, role: roleSubtitle))
                }
            )
        }
    }

    private func detailAmbientFallback(size: CGSize) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.13, blue: 0.19), Color(red: 0.04, green: 0.04, blue: 0.06)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 480), maxPixelSize: 360) {
                Color.clear
            }
            .frame(width: size.width, height: size.height)
            .blur(radius: 42)
            .scaleEffect(1.22)
            .overlay(Color.black.opacity(0.32))
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    // MARK: - Helpers

    private var selectedSavedSubtitle: SavedLocalSubtitle? {
        let savedSubs = subtitleService.savedSubtitles(for: streamTargetItem.Id, profileID: emby.activeProfileId)
        guard selectedSubtitleIndex != -1, !savedSubs.isEmpty else { return nil }
        if let wantedId = selectedSavedSubtitleId,
           let match = savedSubs.first(where: { $0.id == wantedId }) {
            return match
        }
        if selectedSubtitleIndex == nil, let def = savedSubs.first(where: \.isSelectedDefault) {
            return def
        }
        return nil
    }

    private func launchPlayback(fromBeginning: Bool) {
        let chosenSaved = selectedSavedSubtitle
        let movieSeriesQueue = item.isMovie ? collectionItems.filter(\.isMovie) : episodes
        onPlay(PlaybackLaunchRequest(
            item: item,
            mediaSourceId: activeMediaSource?.Id,
            preferredAudioStreamIndex: selectedAudioIndex,
            preferredSubtitleStreamIndex: chosenSaved != nil ? nil : selectedSubtitleIndex,
            preferredLocalSubtitlePath: chosenSaved.flatMap { subtitleService.localFileURL(for: $0, itemId: item.Id, profileID: emby.activeProfileId)?.path },
            preferredLocalSubtitleTitle: chosenSaved?.displayTitle,
            startFromBeginning: fromBeginning,
            episodeQueue: movieSeriesQueue
        ))
    }

    private func syncDefaultTracksForActiveSource() {
        if let src = activeMediaSource {
            selectedMediaSourceId = src.Id
            syncDefaultTracks(for: src)
        }
    }

    private func syncDefaultTracks(for src: EmbyMediaSource) {
        let streams = src.MediaStreams ?? []
        selectedAudioIndex = streams.first(where: { $0.Type == "Audio" && $0.IsDefault == true })?.Index
            ?? streams.first(where: { $0.Type == "Audio" })?.Index
        let savedSubs = subtitleService.savedSubtitles(for: streamTargetItem.Id, profileID: emby.activeProfileId)
        if let defSaved = savedSubs.first(where: \.isSelectedDefault) {
            selectedSavedSubtitleId = defSaved.id
            selectedSubtitleIndex = nil
        } else {
            selectedSavedSubtitleId = nil
            selectedSubtitleIndex = streams.first(where: { $0.Type == "Subtitle" && $0.IsDefault == true })?.Index
                ?? streams.first(where: { $0.Type == "Subtitle" })?.Index
        }
    }

    private func loadFullDetails() async {
        similarLoadTask?.cancel()
        let targetInitialId = initialItem.Id
        let simTargetId = (initialItem.isEpisode ? initialItem.SeriesId : initialItem.Id) ?? initialItem.Id

        // Load similar items concurrently without blocking detail or episode list first paint.
        similarLoadTask = Task { @MainActor in
            let fetchedSimilar = await emby.fetchSimilar(itemId: simTargetId)
            guard !Task.isCancelled, initialItem.Id == targetInitialId else { return }
            if item.isMovie && !collectionItems.isEmpty {
                let seriesIds = Set(collectionItems.map(\.Id))
                self.similarItems = fetchedSimilar.filter { !seriesIds.contains($0.Id) }
            } else {
                self.similarItems = fetchedSimilar
            }
        }

        if let full = await emby.fetchItemDetail(itemId: initialItem.Id) {
            guard !Task.isCancelled else { return }
            self.item = full
            if let sources = full.MediaSources, !sources.isEmpty {
                let rememberedSig = SeriesPlaybackMemoryStore.shared.profile(for: activeSeriesId, profileID: emby.activeProfileId)?.preferredVideoSpecSignature
                let chosen = EmbyMediaSource.preferredSource(in: sources, matchingSignature: rememberedSig) ?? sources[0]
                self.selectedMediaSourceId = chosen.Id
                syncDefaultTracks(for: chosen)
            }
        }

        if item.isSeries {
            let fetchedSeasons = await emby.fetchSeasons(seriesId: item.Id)
            guard !Task.isCancelled else { return }
            self.seasons = fetchedSeasons
            let preferredId = PlayerSessionLifecycle.preferredSeasonId(
                in: fetchedSeasons,
                seriesId: item.Id,
                resumeItems: emby.resumeItems,
                nextUpItems: emby.nextUpItems
            )
            self.selectedSeasonId = preferredId
            await loadEpisodes(seriesId: item.Id, seasonId: preferredId)
            syncDefaultTracksForActiveSource()
        } else if item.isEpisode, let seriesId = item.SeriesId {
            let fetchedSeasons = await emby.fetchSeasons(seriesId: seriesId)
            guard !Task.isCancelled else { return }
            self.seasons = fetchedSeasons
            let preferredId = PlayerSessionLifecycle.preferredSeasonId(
                in: fetchedSeasons,
                seriesId: seriesId,
                resumeItems: emby.resumeItems,
                nextUpItems: emby.nextUpItems,
                explicitSeasonId: item.SeasonId
            )
            self.selectedSeasonId = preferredId
            await loadEpisodes(seriesId: seriesId, seasonId: preferredId)
        } else if item.isBoxSet {
            isLoadingCollection = true
            self.collectionSectionTitle = "合集收录作品"
            self.collectionItems = await emby.fetchCollectionItems(boxSetId: item.Id)
            isLoadingCollection = false
        } else if item.isMovie {
            if let franchise = await emby.fetchMovieSeriesCollection(for: item), franchise.items.count >= 2 {
                guard !Task.isCancelled else { return }
                self.collectionSectionTitle = franchise.title
                self.collectionItems = franchise.items
                let seriesIds = Set(franchise.items.map(\.Id))
                if !self.similarItems.isEmpty {
                    self.similarItems = self.similarItems.filter { !seriesIds.contains($0.Id) }
                }
            } else {
                self.collectionItems = []
            }
        }
    }

    private func scheduleLoadEpisodes(seriesId: String, seasonId: String?) {
        episodeLoadTask?.cancel()
        seasonLoadGeneration &+= 1
        loadedEpisodesSeriesId = nil
        loadedEpisodesSeasonId = nil
        episodes = []
        let gen = seasonLoadGeneration
        let capturedStamp = emby.currentStamp()
        isLoadingEpisodes = true
        episodeLoadTask = Task {
            let outcome = await emby.fetchEpisodesResult(seriesId: seriesId, seasonId: seasonId, stamp: capturedStamp)
            guard !Task.isCancelled, seasonLoadGeneration == gen, selectedSeasonId == seasonId else { return }
            guard let capturedStamp, emby.isCurrent(capturedStamp), outcome.didSucceed else {
                self.episodes = []
                self.loadedEpisodesSeriesId = nil
                self.loadedEpisodesSeasonId = nil
                self.isLoadingEpisodes = false
                self.episodeLoadTask = nil
                return
            }
            self.episodes = outcome.items
            self.loadedEpisodesSeriesId = seriesId
            self.loadedEpisodesSeasonId = seasonId
            self.isLoadingEpisodes = false
            self.episodeLoadTask = nil
        }
    }

    private func loadEpisodes(seriesId: String, seasonId: String?) async {
        episodeLoadTask?.cancel()
        episodeLoadTask = nil
        seasonLoadGeneration &+= 1
        loadedEpisodesSeriesId = nil
        loadedEpisodesSeasonId = nil
        episodes = []
        let gen = seasonLoadGeneration
        let capturedStamp = emby.currentStamp()
        isLoadingEpisodes = true
        let outcome = await emby.fetchEpisodesResult(seriesId: seriesId, seasonId: seasonId, stamp: capturedStamp)
        guard !Task.isCancelled, seasonLoadGeneration == gen, selectedSeasonId == seasonId else { return }
        guard let capturedStamp, emby.isCurrent(capturedStamp), outcome.didSucceed else {
            self.episodes = []
            self.loadedEpisodesSeriesId = nil
            self.loadedEpisodesSeasonId = nil
            self.isLoadingEpisodes = false
            return
        }
        self.episodes = outcome.items
        self.loadedEpisodesSeriesId = seriesId
        self.loadedEpisodesSeasonId = seasonId
        isLoadingEpisodes = false
    }

    private func markWholeSeasonPlayed(seriesId: String, season: EmbyItem?, played: Bool) async {
        guard let stamp = emby.currentStamp() else { return }
        let targetSeasonId = season?.Id ?? selectedSeasonId
        let hasOwnedCachedEpisodes =
            loadedEpisodesSeriesId == seriesId &&
            loadedEpisodesSeasonId == targetSeasonId &&
            !isLoadingEpisodes &&
            !episodes.isEmpty &&
            episodes.allSatisfy { $0.SeasonId == nil || $0.SeasonId == targetSeasonId }
        let targetEpisodes: [EmbyItem]
        if hasOwnedCachedEpisodes {
            targetEpisodes = episodes
        } else {
            let outcome = await emby.fetchEpisodesResult(seriesId: seriesId, seasonId: targetSeasonId, stamp: stamp)
            guard outcome.didSucceed, emby.isCurrent(stamp) else { return }
            targetEpisodes = outcome.items
        }
        guard emby.isCurrent(stamp) else { return }
        guard EmbyService.validateSeasonEpisodes(
            targetEpisodes,
            expectedSeriesId: seriesId,
            expectedSeasonId: targetSeasonId,
            requireExplicitSeasonId: false
        ) else { return }
        if let targetSeasonId, !targetSeasonId.isEmpty {
            for ep in targetEpisodes where (ep.SeasonId ?? "").isEmpty {
                guard let verified = await emby.fetchItemDetail(itemId: ep.Id),
                      emby.isCurrent(stamp),
                      EmbyService.validateSeasonEpisodes(
                        [verified],
                        expectedSeriesId: seriesId,
                        expectedSeasonId: targetSeasonId,
                        requireExplicitSeasonId: true
                      ) else { return }
            }
        }
        guard emby.isCurrent(stamp) else { return }
        let epIds = targetEpisodes.map(\.Id)
        _ = await emby.setSeasonPlayed(
            seasonId: targetSeasonId,
            episodeIds: epIds,
            played: played,
            expectedStamp: stamp
        )
        guard emby.isCurrent(stamp) else { return }
        if targetSeasonId == selectedSeasonId {
            let gen = seasonLoadGeneration
            let outcome = await emby.fetchEpisodesResult(seriesId: seriesId, seasonId: targetSeasonId, stamp: stamp)
            if outcome.didSucceed, emby.isCurrent(stamp), selectedSeasonId == targetSeasonId && seasonLoadGeneration == gen {
                self.episodes = outcome.items
                self.loadedEpisodesSeriesId = seriesId
                self.loadedEpisodesSeasonId = targetSeasonId
            }
        }
        guard emby.isCurrent(stamp) else { return }
        if let refreshed = await emby.fetchItemDetail(itemId: item.Id), emby.isCurrent(stamp) {
            self.item = refreshed
        }
    }
}

// MARK: - Episode Horizontal Row Card
// Fixed 210×118 thumbnail on left (zero empty space around image!) + adaptive full-width text on right,
// with video source dropdown & subtitle count badge cleanly removed.

private struct EpisodeCardRow: View {
    let episode: EmbyItem
    var isCurrentViewing: Bool = false
    @ObservedObject var emby: EmbyService
    let onOpenEpisodeDetail: () -> Void
    let onPlayDirect: () -> Void
    var onPlayFromStart: (() -> Void)? = nil
    var onTogglePlayed: (() -> Void)? = nil

    @ViewState private var isHovered = false

    private let thumbWidth: CGFloat = 210
    private let thumbHeight: CGFloat = 118

    private var effectiveEpisodePlayed: Bool {
        emby.isEffectivelyPlayed(episode)
    }

    private var isCompletelyUnwatched: Bool {
        !effectiveEpisodePlayed && episode.progressRatio <= 0.005
    }

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            // Strictly fixed 210×118 Retina-sharp thumbnail container (Click row to open Episode Detail; right-click to play directly)
            ZStack(alignment: .bottomLeading) {
                CachedRemoteImage(url: emby.wideCardURL(for: episode, maxWidth: 640), maxPixelSize: 640) {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                        .overlay {
                            Image(systemName: "play.rectangle")
                                .foregroundStyle(.white.opacity(0.3))
                        }
                }
                .frame(width: thumbWidth, height: thumbHeight)
                .clipped()

                // Watch Progress Bar pinned strictly inside thumbnail width (only when partially watched)
                if episode.progressRatio > 0 && !effectiveEpisodePlayed {
                    let barTrackWidth = thumbWidth - 16
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.black.opacity(0.62))
                            .frame(width: barTrackWidth, height: 3.5)
                        Capsule().fill(Color.white)
                            .frame(width: max(barTrackWidth * episode.progressRatio, 5), height: 3.5)
                    }
                    .frame(width: barTrackWidth, height: 3.5)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 7)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: thumbWidth, height: thumbHeight)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
            )

            // Apple TV Subtraction Philosophy:
            // Watched episodes stay 100% clean & badge-free; completely unwatched episodes get a crisp 6.5pt luminous dot!
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    if isCompletelyUnwatched {
                        Circle()
                            .fill(Color.white.opacity(0.96))
                            .frame(width: 6.5, height: 6.5)
                            .shadow(color: .white.opacity(0.35), radius: 3)
                    }

                    if let idx = episode.IndexNumber {
                        Text("第 \(idx) 集")
                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                            .foregroundStyle(isCurrentViewing ? .white : .white.opacity(0.66))
                    }

                    Text(episode.Name)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                        .lineLimit(1)

                    if isCurrentViewing {
                        Text("当前查看")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.95), in: Capsule())
                    }

                    Spacer(minLength: 12)

                    if !episode.durationText.isEmpty {
                        Text(episode.durationText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }

                if let overview = episode.Overview, !overview.isEmpty {
                    Text(overview)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.66))
                        .lineSpacing(3)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !episode.mediaBadges.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(episode.mediaBadges.prefix(4), id: \.self) { badge in
                            MediaBadgePill(text: badge)
                        }
                    }
                    .padding(.top, 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color.white.opacity(isCurrentViewing ? 0.11 : (isHovered ? 0.068 : 0.028)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(isCurrentViewing ? 0.34 : (isHovered ? 0.20 : 0.09)),
                    lineWidth: 0.8
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .onTapGesture(perform: onOpenEpisodeDetail)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .contextMenu {
            let liveEp = emby.overlayLiveUserData(on: episode)
            Button(action: onPlayDirect) {
                Label(!effectiveEpisodePlayed && liveEp.resumeSeconds > 15 ? "继续播放本集" : "立即播放本集", systemImage: "play.fill")
            }
            if let onPlayFromStart, !effectiveEpisodePlayed && liveEp.resumeSeconds > 15 {
                Button(action: onPlayFromStart) {
                    Label("从头播放本集", systemImage: "arrow.counterclockwise")
                }
            }
            if !isCurrentViewing {
                Button(action: onOpenEpisodeDetail) {
                    Label("查看本集详情", systemImage: "info.circle")
                }
            }
            if let onTogglePlayed {
                Divider()
                Button(action: onTogglePlayed) {
                    Label(
                        effectiveEpisodePlayed ? "标记为未观看" : "标记为已观看",
                        systemImage: effectiveEpisodePlayed ? "eye.slash" : "checkmark.circle"
                    )
                }
            }
        }
    }
}

private struct SeasonPillButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .bold : .semibold))
                .foregroundStyle(
                    isSelected
                        ? Color.black
                        : Color.white.opacity(isHovered ? 1.0 : 0.86)
                )
                .padding(.horizontal, 15)
                .padding(.vertical, 6.5)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(Color.white.opacity(0.96))
                            .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
                    } else if isHovered {
                        Capsule()
                            .fill(Color.white.opacity(0.10))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct DetailCircleToggleButton: View {
    let icon: String
    let isActive: Bool
    let helpText: String
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            if isActive {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(isHovered ? 1.0 : 0.95), in: Circle())
                    .shadow(color: .black.opacity(0.32), radius: 8, y: 3)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.90))
                    .frame(width: 42, height: 42)
                    .liquidGlassCircle(interactive: true)
            }
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.05 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: isHovered)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

private struct CastMemberCardButton: View {
    let person: EmbyPerson
    @ObservedObject var emby: EmbyService
    let onSelect: () -> Void

    @ViewState private var isHovered: Bool = false

    private var canOpenFilmography: Bool {
        guard let pid = person.Id else { return false }
        return !pid.isEmpty
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 8) {
                CachedRemoteImage(url: emby.personImageURL(for: person), maxPixelSize: 260) {
                    Circle()
                        .fill(Color.white.opacity(0.08))
                        .overlay {
                            Image(systemName: "person.fill")
                                .font(.title3)
                                .foregroundStyle(.white.opacity(0.32))
                        }
                }
                .frame(width: 96, height: 96)
                .clipShape(Circle())
                .overlay(
                    Circle().strokeBorder(
                        Color.white.opacity(isHovered && canOpenFilmography ? 0.65 : 0.18),
                        lineWidth: isHovered && canOpenFilmography ? 1.6 : 1.0
                    )
                )
                .scaleEffect(isHovered && canOpenFilmography ? 1.04 : 1.0)
                .shadow(color: .black.opacity(isHovered ? 0.45 : 0.2), radius: isHovered ? 12 : 5, y: 4)

                Text(person.Name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.92))
                    .lineLimit(1)
                    .frame(width: 108)

                if let role = person.Role, !role.isEmpty {
                    Text(role)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                        .frame(width: 108)
                } else if person.Type == "Director" {
                    Text("导演")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                        .frame(width: 108)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpenFilmography)
        .onHover { isHovered = $0 }
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isHovered)
        .help(canOpenFilmography ? "查看 \(person.Name) 的馆藏作品" : person.Name)
    }
}

#if DEBUG
// Audit-only access to the existing action. This extension doesn't change the implementation.
extension MediaDetailView {
    func testAuditMarkOtherSeason(seriesId: String, season: EmbyItem) async {
        await markWholeSeasonPlayed(seriesId: seriesId, season: season, played: true)
    }

    // Seed the state left by an unsuccessful season switch and call the existing action.
    // This is a headless action test, not a mounted SwiftUI UI test.
    mutating func testAuditMarkSeasonWithStaleList(seriesId: String, season: EmbyItem,
                                                   previousEpisodes: [EmbyItem]) async {
        _selectedSeasonId = ViewState(initialValue: season.Id)
        _episodes = ViewState(initialValue: previousEpisodes)
        _isLoadingEpisodes = ViewState(initialValue: false)
        await markWholeSeasonPlayed(seriesId: seriesId, season: season, played: true)
    }
}
#endif

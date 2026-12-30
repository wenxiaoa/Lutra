import SwiftUI

struct TVMediaDetailView: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var onPlay: (PlaybackLaunchRequest) -> Void
    var onSelectItem: (EmbyItem) -> Void
    var onSelectPerson: (EmbyPerson) -> Void

    @State private var detail: EmbyItem?
    @State private var seasons: [EmbyItem] = []
    @State private var selectedSeasonId: String?
    @State private var loadedEpisodesSeriesId: String?
    @State private var loadedEpisodesSeasonId: String?
    @State private var episodes: [EmbyItem] = []
    @State private var selectedMediaSourceId: String?
    @State private var showVersionPicker = false
    @State private var showMoreDialog = false
    @State private var franchiseCollection: (title: String, items: [EmbyItem])?
    @State private var similarItems: [EmbyItem] = []
    @State private var isLoadingEpisodes = false
    @State private var episodeLoadTask: Task<Void, Never>?
    @State private var similarLoadTask: Task<Void, Never>?
    @State private var seasonLoadGeneration: UInt64 = 0

    /// Episodes strictly bound to the currently selected season and series (empty while a new season is loading).
    private var activeSeasonEpisodes: [EmbyItem] {
        guard !isLoadingEpisodes,
              loadedEpisodesSeriesId == parentSeriesId,
              loadedEpisodesSeasonId == selectedSeasonId else { return [] }
        return episodes
    }

    private var activeItem: EmbyItem {
        emby.overlayLiveUserData(on: detail ?? item)
    }

    private var mediaSources: [EmbyMediaSource] {
        activeItem.MediaSources ?? []
    }

    private var selectedMediaSource: EmbyMediaSource? {
        if let id = selectedMediaSourceId, let match = mediaSources.first(where: { $0.Id == id }) {
            return match
        }
        return mediaSources.first
    }

    private var primaryPlayTarget: EmbyItem {
        if activeItem.isSeries {
            let currentEps = activeSeasonEpisodes
            if let resuming = currentEps.first(where: { $0.resumeSeconds > 15 && !emby.isEffectivelyPlayed($0) }) {
                return resuming
            }
            if let nextUnplayed = currentEps.first(where: { !emby.isEffectivelyPlayed($0) }) {
                return nextUnplayed
            }
            if let first = currentEps.first {
                return first
            }
        }
        return activeItem
    }

    private var parentSeriesId: String? {
        if activeItem.isSeries { return activeItem.Id }
        if activeItem.isEpisode { return activeItem.SeriesId }
        return nil
    }

    var body: some View {
        let current = activeItem
        let isPlayed = emby.isEffectivelyPlayed(current)
        let isFav = emby.isEffectivelyFavorite(current)
        let badges = current.mediaBadges(for: selectedMediaSource)

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 50) {
                ZStack(alignment: .bottomLeading) {
                    CachedRemoteImage(
                        url: emby.backdropURL(for: current, maxWidth: 1920)
                            ?? (current.isEpisode ? emby.wideCardURL(for: current, maxWidth: 1920) : nil)
                            ?? emby.posterURL(for: current, maxWidth: 1200),
                        contentMode: .fill,
                        maxPixelSize: 1920
                    ) {
                        Color(white: 0.08)
                    }
                    .frame(height: 680)
                    .frame(maxWidth: .infinity)
                    .clipped()

                    LinearGradient(
                        colors: [.black.opacity(0.08), TVPalette.canvasBase.opacity(0.70), TVPalette.canvasBase],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    LinearGradient(
                        colors: [.black.opacity(0.84), .black.opacity(0.32), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )

                    VStack(alignment: .leading, spacing: 20) {
                        if current.isEpisode, let seriesName = current.SeriesName, !seriesName.isEmpty {
                            Button {
                                guard let seriesId = current.SeriesId else { return }
                                Task {
                                    if let series = await emby.fetchItemDetail(itemId: seriesId) {
                                        onSelectItem(series)
                                    }
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "tv")
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                    Text(seriesName)
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .fontWeight(.bold)
                                        .opacity(0.68)
                                }
                            }
                            .buttonStyle(TVFilterPillButtonStyle(selected: false))
                            .accessibilityLabel("查看剧集 \(seriesName)")
                        }

                        if !current.isEpisode, let logoURL = emby.logoURL(for: current, maxWidth: 700) {
                            CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 700) {
                                Text(current.displayTitle)
                                    .font(.title2)
                                    .fontWeight(.bold)
                                    .foregroundStyle(.white)
                            }
                            .frame(maxWidth: 560, maxHeight: 150, alignment: .leading)
                        } else {
                            let titleText = current.isEpisode
                                ? [current.episodeShortCode, current.Name].compactMap { $0 }.joined(separator: " ")
                                : current.displayTitle
                            Text(titleText)
                                .font(.title2)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }

                        HStack(spacing: 14) {
                            if let year = current.ProductionYear {
                                Text(String(year))
                            }
                            if let rating = current.CommunityRating {
                                Text(String(format: "★ %.1f", rating))
                            }
                            if let official = current.OfficialRating, !official.isEmpty {
                                Text(official)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.5), lineWidth: 1))
                            }
                            if !current.durationText.isEmpty {
                                Text(current.durationText)
                            }
                            ForEach(badges.prefix(4), id: \.self) { badge in
                                Text(badge)
                                    .font(.caption2)
                                    .fontWeight(.bold)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.18), in: Capsule())
                            }
                        }
                        .font(.caption2)
                        .fontWeight(.medium)
                        .foregroundStyle(.white.opacity(0.90))

                        if let genres = current.Genres, !genres.isEmpty {
                            Text(genres.prefix(5).joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.72))
                        }

                        if let overview = current.Overview, !overview.isEmpty {
                            Text(overview)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.84))
                                .lineLimit(4)
                                .frame(maxWidth: 960, alignment: .leading)
                        }

                        HStack(spacing: 20) {
                            let currentEps = activeSeasonEpisodes
                            let target = emby.overlayLiveUserData(on: primaryPlayTarget)
                            let targetIsPlayed = emby.isEffectivelyPlayed(target)
                            let hasResume = !targetIsPlayed && (target.resumeSeconds > 15 || target.progressRatio > 0.01)
                            let canPlayPrimary = !current.isSeries || !currentEps.isEmpty
                            let playTitle: String = {
                                if current.isSeries {
                                    if currentEps.isEmpty {
                                        return isLoadingEpisodes ? "加载剧集中..." : "暂无剧集"
                                    }
                                    if let epCode = target.episodeShortCode {
                                        return hasResume ? "继续播放 \(epCode)" : "播放 \(epCode)"
                                    }
                                }
                                return hasResume ? "继续播放" : "立即播放"
                            }()

                            Button {
                                launch(target, fromStart: false)
                            } label: {
                                Label(playTitle, systemImage: "play.fill")
                                    .font(.caption)
                                    .fontWeight(.semibold)
                            }
                            .buttonStyle(TVActionPillButtonStyle(emphasis: .primary))
                            .disabled(!canPlayPrimary)

                            if canPlayPrimary && hasResume {
                                Button {
                                    launch(target, fromStart: true)
                                } label: {
                                    Label("从头播放", systemImage: "arrow.counterclockwise")
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                }
                                .buttonStyle(TVActionPillButtonStyle(emphasis: .secondary))
                            }

                            if mediaSources.count > 1, let selected = selectedMediaSource {
                                Button {
                                    showVersionPicker = true
                                } label: {
                                    Label(shortVersionButtonTitle(for: selected), systemImage: "square.stack")
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                }
                                .buttonStyle(TVActionPillButtonStyle(emphasis: .secondary))
                            }

                            // Textless 60x60 circle watched toggle (matching ♡ and …)
                            Button {
                                Task { _ = await emby.setPlayed(itemId: current.Id, played: !isPlayed) }
                            } label: {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 24, weight: .bold))
                            }
                            .buttonStyle(TVActionCircleButtonStyle(isActive: isPlayed))
                            .accessibilityLabel(isPlayed ? "标记为未观看" : "标记为已观看")

                            Button {
                                Task { _ = await emby.setFavorite(itemId: current.Id, favorite: !isFav, itemSnapshot: current) }
                            } label: {
                                Image(systemName: isFav ? "heart.fill" : "heart")
                                    .font(.system(size: 23, weight: .semibold))
                            }
                            .buttonStyle(
                                TVActionCircleButtonStyle(
                                    isActive: isFav,
                                    activeIconColor: TVPalette.favoritePink,
                                    focusedActiveIconColor: TVPalette.favoritePinkOnLight
                                )
                            )
                            .accessibilityLabel(isFav ? "取消收藏" : "加入收藏")

                            if !currentEps.isEmpty || (current.isEpisode && current.SeriesId != nil) {
                                Button {
                                    showMoreDialog = true
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 23, weight: .bold))
                                }
                                .buttonStyle(TVActionCircleButtonStyle(isActive: false))
                                .accessibilityLabel("更多操作")
                            }
                        }
                        .padding(.top, 8)
                        .focusSection()
                        .confirmationDialog("更多操作", isPresented: $showMoreDialog, titleVisibility: .visible) {
                            let currentEps = activeSeasonEpisodes
                            if !currentEps.isEmpty, let seriesId = parentSeriesId {
                                let capturedSeasonId = selectedSeasonId
                                let capturedIds = currentEps.map(\.Id)
                                let allWatched = currentEps.allSatisfy { emby.isEffectivelyPlayed($0) }
                                Button(allWatched ? "本季标为未看" : "本季标为已看") {
                                    let capturedStamp = emby.currentStamp()
                                    guard loadedEpisodesSeriesId == seriesId,
                                          loadedEpisodesSeasonId == capturedSeasonId,
                                          EmbyService.validateSeasonEpisodes(currentEps, expectedSeriesId: seriesId, expectedSeasonId: capturedSeasonId, requireExplicitSeasonId: false) else { return }
                                    Task {
                                        if let capturedSeasonId, !capturedSeasonId.isEmpty {
                                            for ep in currentEps where (ep.SeasonId ?? "").isEmpty {
                                                guard let verified = await emby.fetchItemDetail(itemId: ep.Id),
                                                      let capturedStamp, emby.isCurrent(capturedStamp),
                                                      EmbyService.validateSeasonEpisodes([verified], expectedSeriesId: seriesId, expectedSeasonId: capturedSeasonId, requireExplicitSeasonId: true) else { return }
                                            }
                                        }
                                        _ = await emby.setSeasonPlayed(
                                            seasonId: capturedSeasonId,
                                            episodeIds: capturedIds,
                                            played: !allWatched,
                                            expectedStamp: capturedStamp
                                        )
                                    }
                                }
                            }
                            if current.isEpisode, let seriesId = current.SeriesId {
                                Button("查看所属剧集") {
                                    Task {
                                        if let series = await emby.fetchItemDetail(itemId: seriesId) {
                                            onSelectItem(series)
                                        }
                                    }
                                }
                            }
                            Button("取消", role: .cancel) {}
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.bottom, 60)
                }
                .frame(height: 680)
                .frame(maxWidth: .infinity)

                if let seriesId = parentSeriesId, current.isSeries || !episodes.isEmpty || isLoadingEpisodes {
                    VStack(alignment: .leading, spacing: 24) {
                        if !seasons.isEmpty {
                            Group {
                                if seasons.count > 1 {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        TVGlassContainer(spacing: 18) {
                                            HStack(spacing: 18) {
                                                ForEach(seasons) { season in
                                                    let isSelected = (selectedSeasonId ?? seasons.first?.Id) == season.Id
                                                    let seasonEps = isSelected ? activeSeasonEpisodes : []
                                                    let seasonAllWatched = !seasonEps.isEmpty && seasonEps.allSatisfy { emby.isEffectivelyPlayed($0) }
                                                    Button {
                                                        guard selectedSeasonId != season.Id else { return }
                                                        selectedSeasonId = season.Id
                                                        scheduleLoadEpisodes(seriesId: seriesId, seasonId: season.Id)
                                                    } label: {
                                                        Text(season.Name)
                                                            .font(.caption)
                                                            .fontWeight(isSelected ? .bold : .medium)
                                                    }
                                                    .tvSelectablePillStyle(selected: isSelected)
                                                    .contextMenu {
                                                        if !seasonEps.isEmpty {
                                                            let capturedIds = seasonEps.map(\.Id)
                                                            Button {
                                                                let capturedStamp = emby.currentStamp()
                                                                guard loadedEpisodesSeriesId == seriesId,
                                                                      loadedEpisodesSeasonId == season.Id,
                                                                      EmbyService.validateSeasonEpisodes(seasonEps, expectedSeriesId: seriesId, expectedSeasonId: season.Id, requireExplicitSeasonId: false) else { return }
                                                                Task {
                                                                    for ep in seasonEps where (ep.SeasonId ?? "").isEmpty {
                                                                        guard let verified = await emby.fetchItemDetail(itemId: ep.Id),
                                                                              let capturedStamp, emby.isCurrent(capturedStamp),
                                                                              EmbyService.validateSeasonEpisodes([verified], expectedSeriesId: seriesId, expectedSeasonId: season.Id, requireExplicitSeasonId: true) else { return }
                                                                    }
                                                                    _ = await emby.setSeasonPlayed(
                                                                        seasonId: season.Id,
                                                                        episodeIds: capturedIds,
                                                                        played: !seasonAllWatched,
                                                                        expectedStamp: capturedStamp
                                                                    )
                                                                }
                                                            } label: {
                                                                Label(
                                                                    seasonAllWatched ? "本季标为未看" : "本季标为已看",
                                                                    systemImage: seasonAllWatched ? "eye.slash" : "checkmark.circle"
                                                                )
                                                            }
                                                        }
                                                    }
                                                    .id("season-\(season.Id)")
                                                }
                                            }
                                        }
                                        .padding(.vertical, 20)
                                        .padding(.horizontal, 80)
                                    }
                                    .scrollClipDisabled()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else if let onlySeason = seasons.first {
                                    Text(onlySeason.Name)
                                        .font(.callout)
                                        .fontWeight(.bold)
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 80)
                                }
                            }
                            .focusSection()
                        }

                        if isLoadingEpisodes {
                            ProgressView()
                                .padding(.horizontal, 80)
                        } else if !episodes.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 34) {
                                    ForEach(episodes) { ep in
                                        TVWideContinueCard(
                                            item: ep,
                                            emby: emby,
                                            width: 420,
                                            primaryOpensDetail: true,
                                            showSeriesName: false,
                                            showRemoveFromResume: false,
                                            isCurrentViewing: current.isEpisode && ep.Id == current.Id,
                                            onPlay: { launch(ep, fromStart: false) },
                                            onPlayFromStart: { launch(ep, fromStart: true) },
                                            onOpenDetail: {
                                                if ep.Id != current.Id {
                                                    onSelectItem(ep)
                                                }
                                            }
                                        )
                                    }
                                }
                                .padding(.horizontal, 80)
                                .padding(.vertical, 20)
                            }
                            .scrollClipDisabled()
                            .focusSection()
                        }
                    }
                }

                if let franchise = franchiseCollection, franchise.items.count > 1 {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(franchise.title)
                            .font(.callout)
                            .fontWeight(.bold)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 80)

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 32) {
                                ForEach(franchise.items) { movie in
                                    TVPosterCard(
                                        item: movie,
                                        emby: emby,
                                        isCurrentViewing: movie.Id == current.Id,
                                        onOpen: {
                                            if movie.Id != current.Id {
                                                onSelectItem(movie)
                                            }
                                        },
                                        onPlay: { launch(movie, fromStart: false) }
                                    )
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 20)
                        }
                        .scrollClipDisabled()
                    }
                    .focusSection()
                }

                if let people = current.People, !people.isEmpty {
                    castRailSection(people: Array(people.prefix(16)))
                }

                if !similarItems.isEmpty {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("相关推荐")
                            .font(.callout)
                            .fontWeight(.bold)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 80)

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 32) {
                                ForEach(similarItems) { sim in
                                    TVPosterCard(
                                        item: sim,
                                        emby: emby,
                                        onOpen: { onSelectItem(sim) },
                                        onPlay: { launch(sim, fromStart: false) }
                                    )
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 20)
                        }
                        .scrollClipDisabled()
                    }
                    .focusSection()
                }
            }
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: [.top, .horizontal])
        .tvCinemaBackdrop()
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showVersionPicker) {
            TVMediaSourcePickerSheet(
                item: current,
                sources: mediaSources,
                selectedSourceId: selectedMediaSource?.Id,
                onSelect: { src in
                    selectedMediaSourceId = src.Id
                    showVersionPicker = false
                }
            )
        }
        .task(id: item.Id) {
            await loadAllDetails()
        }
        .onDisappear {
            episodeLoadTask?.cancel()
            similarLoadTask?.cancel()
        }
    }

    private func shortVersionButtonTitle(for source: EmbyMediaSource) -> String {
        let badges = activeItem.mediaBadges(for: source)
        let primary = badges.prefix(2).joined(separator: " ")
        if !primary.isEmpty {
            return primary
        }
        return "切换版本"
    }

    private func loadAllDetails() async {
        episodeLoadTask?.cancel()
        similarLoadTask?.cancel()
        let currentItemId = item.Id
        let simTargetId = (item.isEpisode ? item.SeriesId : item.Id) ?? item.Id

        // Load similar items asynchronously without blocking main detail or episode list first paint.
        similarLoadTask = Task { @MainActor in
            let fetched = await emby.fetchSimilar(itemId: simTargetId)
            guard !Task.isCancelled, item.Id == currentItemId else { return }
            similarItems = fetched
        }

        let fetchedDetail = await emby.fetchItemDetail(itemId: item.Id)
        guard !Task.isCancelled else { return }
        let resolved = fetchedDetail ?? item
        detail = resolved
        if selectedMediaSourceId == nil {
            selectedMediaSourceId = resolved.MediaSources?.first?.Id
        }

        if resolved.isSeries {
            let fetchedSeasons = await emby.fetchSeasons(seriesId: resolved.Id)
            guard !Task.isCancelled else { return }
            seasons = fetchedSeasons
            let preferredId = PlayerSessionLifecycle.preferredSeasonId(
                in: fetchedSeasons,
                seriesId: resolved.Id,
                resumeItems: emby.resumeItems,
                nextUpItems: emby.nextUpItems
            )
            selectedSeasonId = preferredId
            scheduleLoadEpisodes(seriesId: resolved.Id, seasonId: preferredId)
        } else if resolved.isEpisode, let seriesId = resolved.SeriesId {
            let fetchedSeasons = await emby.fetchSeasons(seriesId: seriesId)
            guard !Task.isCancelled else { return }
            seasons = fetchedSeasons
            let preferredId = PlayerSessionLifecycle.preferredSeasonId(
                in: fetchedSeasons,
                seriesId: seriesId,
                resumeItems: emby.resumeItems,
                nextUpItems: emby.nextUpItems,
                explicitSeasonId: resolved.SeasonId
            )
            selectedSeasonId = preferredId
            scheduleLoadEpisodes(seriesId: seriesId, seasonId: preferredId)
        } else if resolved.isMovie {
            franchiseCollection = await emby.fetchMovieSeriesCollection(for: resolved)
        }
    }

    private func scheduleLoadEpisodes(seriesId: String, seasonId: String?) {
        episodeLoadTask?.cancel()
        seasonLoadGeneration &+= 1
        loadedEpisodesSeriesId = nil
        loadedEpisodesSeasonId = nil
        episodes = []
        isLoadingEpisodes = true
        let generation = seasonLoadGeneration
        let capturedStamp = emby.currentStamp()
        episodeLoadTask = Task {
            await loadEpisodes(seriesId: seriesId, seasonId: seasonId, generation: generation, stamp: capturedStamp)
        }
    }

    private func loadEpisodes(seriesId: String, seasonId: String?, generation: UInt64, stamp: SessionStamp?) async {
        isLoadingEpisodes = true
        let outcome = await emby.fetchEpisodesResult(seriesId: seriesId, seasonId: seasonId, stamp: stamp)
        guard !Task.isCancelled, generation == seasonLoadGeneration, selectedSeasonId == seasonId else { return }
        guard let stamp, emby.isCurrent(stamp), outcome.didSucceed else {
            episodes = []
            loadedEpisodesSeriesId = nil
            loadedEpisodesSeasonId = nil
            isLoadingEpisodes = false
            return
        }
        episodes = outcome.items
        loadedEpisodesSeriesId = seriesId
        loadedEpisodesSeasonId = seasonId
        isLoadingEpisodes = false
    }

    @ViewBuilder
    private func castRailSection(people: [EmbyPerson]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("演职员")
                .font(.callout)
                .fontWeight(.bold)
                .foregroundStyle(.primary)
                .padding(.horizontal, 80)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 34) {
                    ForEach(Array(people.enumerated()), id: \.offset) { _, person in
                        VStack(spacing: 20) {
                            Button {
                                onSelectPerson(person)
                            } label: {
                                CachedRemoteImage(
                                    url: emby.personImageURL(for: person, maxWidth: 260),
                                    contentMode: .fill,
                                    maxPixelSize: 260
                                ) {
                                    Circle()
                                        .fill(Color.white.opacity(0.1))
                                        .overlay(
                                            Image(systemName: "person.fill")
                                                .font(.title3)
                                                .foregroundStyle(.white.opacity(0.35))
                                        )
                                }
                                .frame(width: 170, height: 170)
                                .clipShape(Circle())
                            }
                            .buttonStyle(.borderless)
                            .buttonBorderShape(.circle)
                            .accessibilityLabel(person.Name)

                            VStack(spacing: 4) {
                                Text(person.Name)
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let role = person.Role ?? person.Type, !role.isEmpty {
                                    Text(role)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(width: 190)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 24)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }

    private func launch(_ target: EmbyItem, fromStart: Bool) {
        if target.isSeries {
            onSelectItem(target)
            return
        }
        let preferredSource = target.Id == activeItem.Id ? selectedMediaSourceId : nil
        let queue = (activeItem.isSeries || activeItem.isEpisode) ? episodes : []
        onPlay(
            PlaybackLaunchRequest(
                item: target,
                mediaSourceId: preferredSource,
                startFromBeginning: fromStart,
                episodeQueue: queue
            )
        )
    }
}

private struct TVMediaSourcePickerSheet: View {
    let item: EmbyItem
    let sources: [EmbyMediaSource]
    let selectedSourceId: String?
    var onSelect: (EmbyMediaSource) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text("选择片源")
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundStyle(.white)
                Text("共 \(sources.count) 个版本")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 36)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 16) {
                    ForEach(sources) { src in
                        let isSelected = src.Id == selectedSourceId
                        let badges = item.mediaBadges(for: src)
                        let metrics = sizeAndBitrateText(for: src)
                        Button {
                            onSelect(src)
                        } label: {
                            HStack(alignment: .center, spacing: 24) {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 10) {
                                        ForEach(badges, id: \.self) { badge in
                                            Text(badge)
                                                .font(.caption2)
                                                .fontWeight(.bold)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 4)
                                                .background(Color.gray.opacity(0.24), in: Capsule())
                                        }
                                        if !metrics.isEmpty {
                                            Text(metrics)
                                                .font(.caption2)
                                                .fontWeight(.semibold)
                                                .monospacedDigit()
                                                .opacity(0.72)
                                        }
                                    }

                                    Text(src.rawFileName)
                                        .font(.caption)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(3)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.title3)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(TVCardRowButtonStyle(selected: isSelected, cornerRadius: 22))
                    }
                }
                .padding(.vertical, 20)
                .padding(.horizontal, 36)
            }
        }
        .padding(.vertical, 44)
        .padding(.horizontal, 16)
        .frame(maxWidth: 1180, maxHeight: 820, alignment: .topLeading)
    }

    private func sizeAndBitrateText(for source: EmbyMediaSource) -> String {
        var parts: [String] = []
        if let size = source.Size, size > 0 {
            let gb = Double(size) / 1_073_741_824.0
            parts.append(gb >= 1.0 ? String(format: "%.2f GB", gb) : String(format: "%.0f MB", Double(size) / 1_048_576.0))
        }
        if let bitrate = source.Bitrate, bitrate > 0 {
            let mbps = Double(bitrate) / 1_000_000.0
            parts.append(mbps >= 1.0 ? String(format: "%.1f Mbps", mbps) : String(format: "%.0f kbps", Double(bitrate) / 1_000.0))
        }
        return parts.joined(separator: " · ")
    }
}

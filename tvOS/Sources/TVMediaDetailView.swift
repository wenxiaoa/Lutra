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
    @State private var episodes: [EmbyItem] = []
    @State private var selectedMediaSourceId: String?
    @State private var franchiseCollection: (title: String, items: [EmbyItem])?
    @State private var similarItems: [EmbyItem] = []
    @State private var isLoadingEpisodes = false

    private var activeItem: EmbyItem {
        emby.overlayLiveUserData(on: detail ?? item)
    }

    private var mediaSources: [EmbyMediaSource] {
        activeItem.MediaSources ?? []
    }

    private var primaryPlayTarget: EmbyItem {
        if activeItem.isSeries {
            if let resuming = episodes.first(where: { $0.resumeSeconds > 15 && !emby.isEffectivelyPlayed($0) }) {
                return resuming
            }
            if let nextUnplayed = episodes.first(where: { !emby.isEffectivelyPlayed($0) }) {
                return nextUnplayed
            }
            if let first = episodes.first {
                return first
            }
        }
        return activeItem
    }

    var body: some View {
        let current = activeItem
        let isPlayed = emby.isEffectivelyPlayed(current)
        let isFav = emby.isEffectivelyFavorite(current)

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 50) {
                // Full-Bleed Backdrop Hero Header
                ZStack(alignment: .bottomLeading) {
                    CachedRemoteImage(
                        url: emby.backdropURL(for: current, maxWidth: 1920) ?? emby.posterURL(for: current, maxWidth: 1200),
                        contentMode: .fill,
                        maxPixelSize: 1920
                    ) {
                        Color(white: 0.08)
                    }
                    .frame(height: 660)
                    .frame(maxWidth: .infinity)
                    .clipped()

                    LinearGradient(
                        colors: [.black.opacity(0.08), .black.opacity(0.65), .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    LinearGradient(
                        colors: [.black.opacity(0.84), .black.opacity(0.32), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )

                    VStack(alignment: .leading, spacing: 20) {
                        if let logoURL = emby.logoURL(for: current, maxWidth: 700) {
                            CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 700) {
                                Text(current.displayTitle)
                                    .font(.system(size: 54, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                            .frame(maxWidth: 560, maxHeight: 150, alignment: .leading)
                        } else {
                            Text(current.displayTitle)
                                .font(.system(size: 56, weight: .bold))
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
                            if let dur = current.durationText {
                                Text(dur)
                            }
                            ForEach(current.mediaBadges.prefix(4), id: \.self) { badge in
                                Text(badge)
                                    .font(.system(size: 18, weight: .bold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.18), in: Capsule())
                            }
                        }
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))

                        if let genres = current.Genres, !genres.isEmpty {
                            Text(genres.prefix(5).joined(separator: " · "))
                                .font(.system(size: 21))
                                .foregroundStyle(.white.opacity(0.65))
                        }

                        if let overview = current.Overview, !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 23))
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(4)
                                .frame(maxWidth: 960, alignment: .leading)
                        }

                        // Action Bar
                        HStack(spacing: 22) {
                            let target = primaryPlayTarget
                            let playTitle: String = {
                                if current.isSeries, let epCode = target.episodeShortCode {
                                    return target.resumeSeconds > 15 ? "继续播放 \(epCode)" : "播放 \(epCode)"
                                }
                                return target.resumeSeconds > 15 ? "继续播放" : "立即播放"
                            }()

                            Button {
                                launch(target, fromStart: false)
                            } label: {
                                Label(playTitle, systemImage: "play.fill")
                                    .font(.system(size: 24, weight: .semibold))
                            }
                            .buttonStyle(TVGlassPillButtonStyle(prominent: true))

                            if target.resumeSeconds > 15 {
                                Button {
                                    launch(target, fromStart: true)
                                } label: {
                                    Label("从头播放", systemImage: "arrow.counterclockwise")
                                        .font(.system(size: 22))
                                }
                                .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                            }

                            Button {
                                Task { _ = await emby.setPlayed(itemId: current.Id, played: !isPlayed) }
                            } label: {
                                Label(isPlayed ? "已观看" : "标为已看", systemImage: isPlayed ? "checkmark.circle.fill" : "checkmark.circle")
                                    .font(.system(size: 22))
                            }
                            .buttonStyle(TVGlassPillButtonStyle(prominent: false))

                            Button {
                                Task { _ = await emby.setFavorite(itemId: current.Id, favorite: !isFav, itemSnapshot: current) }
                            } label: {
                                Image(systemName: isFav ? "heart.fill" : "heart")
                                    .font(.system(size: 24))
                                    .foregroundStyle(isFav ? Color.pink : Color.white)
                            }
                            .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                        }
                        .padding(.top, 8)
                    }
                    .padding(.horizontal, 80)
                    .padding(.bottom, 44)
                }
                .frame(height: 660)

                // Multi-Version Source Selector
                if mediaSources.count > 1 {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("片源版本")
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 80)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 18) {
                                ForEach(mediaSources) { src in
                                    let chosen = (selectedMediaSourceId ?? mediaSources.first?.Id) == src.Id
                                    Button {
                                        selectedMediaSourceId = src.Id
                                    } label: {
                                        Text(src.displayLabel)
                                            .font(.system(size: 21, weight: chosen ? .bold : .medium))
                                    }
                                    .buttonStyle(TVGlassPillButtonStyle(prominent: chosen))
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 8)
                        }
                    }
                }

                // Seasons & Episodes Rail
                if current.isSeries {
                    VStack(alignment: .leading, spacing: 24) {
                        if !seasons.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 18) {
                                    ForEach(seasons) { season in
                                        let isSelected = (selectedSeasonId ?? seasons.first?.Id) == season.Id
                                        Button {
                                            selectedSeasonId = season.Id
                                            Task { await loadEpisodes(seriesId: current.Id, seasonId: season.Id) }
                                        } label: {
                                            Text(season.Name)
                                                .font(.system(size: 23, weight: isSelected ? .bold : .medium))
                                        }
                                        .buttonStyle(TVGlassPillButtonStyle(prominent: isSelected))
                                    }

                                    if !episodes.isEmpty {
                                        let allWatched = episodes.allSatisfy { emby.isEffectivelyPlayed($0) }
                                        Button {
                                            let ids = episodes.map(\.Id)
                                            Task {
                                                _ = await emby.setSeasonPlayed(
                                                    seasonId: selectedSeasonId,
                                                    episodeIds: ids,
                                                    played: !allWatched
                                                )
                                            }
                                        } label: {
                                            Label(allWatched ? "本季标为未看" : "本季全部已看", systemImage: allWatched ? "eye.slash" : "checkmark.circle")
                                                .font(.system(size: 21))
                                        }
                                        .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                                    }
                                }
                                .padding(.horizontal, 80)
                                .padding(.vertical, 8)
                            }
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
                                            showRemoveFromResume: false,
                                            onPlay: { launch(ep, fromStart: false) },
                                            onOpenDetail: { onSelectItem(ep) }
                                        )
                                    }
                                }
                                .padding(.horizontal, 80)
                                .padding(.vertical, 20)
                            }
                        }
                    }
                }

                // Movie Franchise / Series Collection Shelf
                if let franchise = franchiseCollection, franchise.items.count > 1 {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(franchise.title)
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 80)

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 32) {
                                ForEach(franchise.items) { movie in
                                    TVPosterCard(
                                        item: movie,
                                        emby: emby,
                                        onOpen: { onSelectItem(movie) },
                                        onPlay: { launch(movie, fromStart: false) }
                                    )
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 20)
                        }
                    }
                }

                // Cast & Crew Rail
                if let people = current.People, !people.isEmpty {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("演职员")
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 80)

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 30) {
                                ForEach(Array(people.prefix(16).enumerated()), id: \.offset) { _, person in
                                    Button {
                                        onSelectPerson(person)
                                    } label: {
                                        VStack(spacing: 12) {
                                            CachedRemoteImage(
                                                url: emby.personImageURL(for: person, maxWidth: 260),
                                                contentMode: .fill,
                                                maxPixelSize: 260
                                            ) {
                                                Circle()
                                                    .fill(Color.white.opacity(0.1))
                                                    .overlay(
                                                        Image(systemName: "person.fill")
                                                            .font(.system(size: 44))
                                                            .foregroundStyle(.white.opacity(0.35))
                                                    )
                                            }
                                            .frame(width: 170, height: 170)
                                            .clipShape(Circle())

                                            Text(person.Name)
                                                .font(.system(size: 21, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            if let role = person.Role ?? person.PersonType, !role.isEmpty {
                                                Text(role)
                                                    .font(.system(size: 18))
                                                    .foregroundStyle(.white.opacity(0.55))
                                                    .lineLimit(1)
                                            }
                                        }
                                        .frame(width: 190)
                                        .padding(14)
                                    }
                                    .buttonStyle(TVCinemaCardButtonStyle(cornerRadius: 24, focusedScale: 1.08))
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 20)
                        }
                    }
                }

                // Similar Recommendations
                if !similarItems.isEmpty {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("相关推荐")
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.white)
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
                    }
                }
            }
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: .top)
        .background(Color.black.ignoresSafeArea())
        .task(id: item.Id) {
            await loadAllDetails()
        }
    }

    private func loadAllDetails() async {
        async let detailTask = emby.fetchItemDetail(itemId: item.Id)
        async let similarTask = emby.fetchSimilar(itemId: item.Id)

        let fetchedDetail = await detailTask
        let resolved = fetchedDetail ?? item
        detail = resolved
        if selectedMediaSourceId == nil {
            selectedMediaSourceId = resolved.MediaSources?.first?.Id
        }
        similarItems = await similarTask

        if resolved.isSeries {
            let fetchedSeasons = await emby.fetchSeasons(seriesId: resolved.Id)
            seasons = fetchedSeasons
            if let firstSeason = fetchedSeasons.first {
                selectedSeasonId = firstSeason.Id
                await loadEpisodes(seriesId: resolved.Id, seasonId: firstSeason.Id)
            } else {
                await loadEpisodes(seriesId: resolved.Id, seasonId: nil)
            }
        } else if resolved.isMovie {
            franchiseCollection = await emby.fetchMovieSeriesCollection(for: resolved)
        }
    }

    private func loadEpisodes(seriesId: String, seasonId: String?) async {
        isLoadingEpisodes = true
        defer { isLoadingEpisodes = false }
        episodes = await emby.fetchEpisodes(seriesId: seriesId, seasonId: seasonId)
    }

    private func launch(_ target: EmbyItem, fromStart: Bool) {
        let startSec = fromStart ? 0 : target.resumeSeconds
        let preferredSource = target.Id == activeItem.Id ? selectedMediaSourceId : nil
        let queue = activeItem.isSeries ? episodes : []
        onPlay(
            PlaybackLaunchRequest(
                item: target,
                startPositionSeconds: startSec,
                preferredMediaSourceId: preferredSource,
                episodeQueue: queue
            )
        )
    }
}

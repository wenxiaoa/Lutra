import SwiftUI

struct TVWatchNowView: View {
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void
    var onOpenLibrary: (EmbyItem) -> Void

    /// Prioritizes movies/shows with genuine 16:9 cinema backdrops
    private var activeHero: EmbyItem? {
        let pool = emby.latestMovies.prefix(10) + emby.latestShows.prefix(8)
        if let backdropItem = pool.first(where: { $0.hasBackdrop }) {
            return backdropItem
        }
        return pool.first
    }

    /// Unified deduplicated Continue Watching + Next Up rail
    private var combinedUpNext: [EmbyItem] {
        var list = emby.resumeItems
        for next in emby.nextUpItems where !list.contains(where: { $0.Id == next.Id }) {
            list.append(next)
        }
        return list
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 52) {
                if let hero = activeHero {
                    heroShowcase(for: hero)
                } else if emby.isLoadingHome {
                    HStack(spacing: 20) {
                        ProgressView()
                        Text("正在同步 \(emby.serverName) 媒体库...")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 520)
                }

                if let err = emby.errorMessage, !err.isEmpty {
                    HStack(spacing: 20) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.body)
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("重试同步") {
                            Task { await emby.fetchHomeContent(force: true) }
                        }
                        .tvGlassActionButtonStyle(prominent: true)
                    }
                    .padding(28)
                    .tvLiquidGlassRounded(cornerRadius: 22)
                    .padding(.horizontal, 80)
                    .focusSection()
                }

                // Unified Continue Watching / Up Next Shelf (Tap -> Open Detail; Long-press -> Direct Play / From Start / Remove)
                if !combinedUpNext.isEmpty {
                    shelfSection(title: "继续观看") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 36) {
                                ForEach(combinedUpNext) { item in
                                    let isResume = emby.resumeItems.contains(where: { $0.Id == item.Id })
                                    TVWideContinueCard(
                                        item: item,
                                        emby: emby,
                                        primaryOpensDetail: true,
                                        showRemoveFromResume: isResume,
                                        onPlay: {
                                            if item.isDirectlyPlayable {
                                                onPlayItem(PlaybackLaunchRequest(item: item))
                                            } else {
                                                onOpenItem(item)
                                            }
                                        },
                                        onPlayFromStart: item.isDirectlyPlayable ? {
                                            onPlayItem(PlaybackLaunchRequest(item: item, startFromBeginning: true))
                                        } : nil,
                                        onOpenDetail: { onOpenItem(item) }
                                    )
                                    .id("upnext-\(item.Id)")
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 24)
                        }
                        .scrollClipDisabled()
                    }
                }


                // Fallback Shelves if Server Returns No Library Views
                if emby.librarySections.isEmpty {
                    if !emby.latestMovies.isEmpty {
                        shelfSection(title: "最新添加电影") {
                            posterRail(items: emby.latestMovies, idPrefix: "latest-movies")
                        }
                    }
                    if !emby.latestShows.isEmpty {
                        shelfSection(title: "最新添加剧集") {
                            posterRail(items: emby.latestShows, idPrefix: "latest-shows")
                        }
                    }
                }

                // Curated Library Shelves (Mixing 16:9 Editorial Showcases & 2:3 Cinema Posters, aligned with macOS)
                ForEach(Array(emby.librarySections.enumerated()), id: \.element.library.Id) { sectionIdx, section in
                    let useEditorialLandscape = shouldRenderAsEditorialLandscape(
                        libraryName: section.library.Name,
                        index: sectionIdx,
                        items: section.items
                    )

                    shelfSection(title: section.library.Name, onTapHeader: { onOpenLibrary(section.library) }) {
                        if useEditorialLandscape {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 36) {
                                    ForEach(section.items) { item in
                                        TVWideContinueCard(
                                            item: item,
                                            emby: emby,
                                            width: 460,
                                            showRemoveFromResume: false,
                                            onPlay: {
                                                if item.isDirectlyPlayable {
                                                    onPlayItem(PlaybackLaunchRequest(item: item))
                                                } else {
                                                    onOpenItem(item)
                                                }
                                            },
                                            onOpenDetail: { onOpenItem(item) }
                                        )
                                        .id("shelf-\(section.library.Id)-\(item.Id)")
                                    }
                                }
                                .padding(.horizontal, 80)
                                .padding(.vertical, 24)
                            }
                            .scrollClipDisabled()
                        } else {
                            posterRail(items: section.items, idPrefix: "shelf-\(section.library.Id)")
                        }
                    }
                }
            }
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: [.top, .horizontal])
        .tvCinemaBackdrop()
    }

    @ViewBuilder
    private func posterRail(items: [EmbyItem], idPrefix: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 34) {
                ForEach(items) { item in
                    TVPosterCard(
                        item: item,
                        emby: emby,
                        onOpen: { onOpenItem(item) },
                        onPlay: {
                            if item.isDirectlyPlayable {
                                onPlayItem(PlaybackLaunchRequest(item: item))
                            } else {
                                onOpenItem(item)
                            }
                        }
                    )
                    .id("\(idPrefix)-\(item.Id)")
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 24)
        }
        .scrollClipDisabled()
    }

    @ViewBuilder
    private func heroShowcase(for item: EmbyItem) -> some View {
        let isFav = emby.isEffectivelyFavorite(item)

        ZStack(alignment: .bottomLeading) {
            if item.hasBackdrop, let backdrop = emby.backdropURL(for: item, maxWidth: 1920) {
                CachedRemoteImage(url: backdrop, contentMode: .fill, maxPixelSize: 1920) {
                    Color(white: 0.08)
                }
                .frame(height: 700)
                .frame(maxWidth: .infinity)
                .clipped()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.10, green: 0.12, blue: 0.18), .black],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 480), contentMode: .fill, maxPixelSize: 480) {
                        Color.clear
                    }
                    .frame(height: 700)
                    .frame(maxWidth: .infinity)
                    .blur(radius: 45)
                    .scaleEffect(1.2)
                    .overlay(Color.black.opacity(0.35))
                }
                .frame(height: 700)
                .frame(maxWidth: .infinity)
                .clipped()
            }

            LinearGradient(
                colors: [.black.opacity(0.08), TVPalette.canvasBase.opacity(0.62), TVPalette.canvasBase],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                colors: [.black.opacity(0.82), .black.opacity(0.28), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )

            HStack(alignment: .bottom, spacing: 36) {
                if !item.hasBackdrop {
                    CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 500), contentMode: .fill, maxPixelSize: 500) {
                        RoundedRectangle(cornerRadius: 18).fill(Color.white.opacity(0.1))
                    }
                    .frame(width: 210, height: 315)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.25), lineWidth: 1.5)
                    )
                    .shadow(color: .black.opacity(0.6), radius: 22, y: 10)
                }

                VStack(alignment: .leading, spacing: 20) {
                    if let logoURL = emby.logoURL(for: item, maxWidth: 760) {
                        CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 760) {
                            Text(item.displayTitle)
                                .font(.title2)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: 560, maxHeight: 150, alignment: .leading)
                    } else {
                        Text(item.displayTitle)
                            .font(.title2)
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }

                    HStack(spacing: 14) {
                        Text(item.isSeries ? "剧集" : "电影")
                            .fontWeight(.semibold)
                        if let genres = item.Genres, !genres.isEmpty {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            Text(genres.prefix(2).joined(separator: " / "))
                        }
                        if let year = item.ProductionYear {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            Text(String(year))
                        }
                        if let rating = item.CommunityRating, rating > 0 {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            Text(String(format: "★ %.1f", rating))
                                .foregroundStyle(.yellow)
                        }
                        if !item.durationText.isEmpty {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            Text(item.durationText)
                        }
                        ForEach(item.mediaBadges.prefix(3), id: \.self) { badge in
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

                    if let overview = item.Overview, !overview.isEmpty {
                        Text(overview)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(2)
                            .frame(maxWidth: 920, alignment: .leading)
                    }

                    HStack(spacing: 20) {
                        let liveHero = emby.overlayLiveUserData(on: item)
                        let hasHeroResume = liveHero.isDirectlyPlayable && !emby.isEffectivelyPlayed(liveHero) && (liveHero.resumeSeconds > 15 || liveHero.progressRatio > 0.01)

                        Button {
                            if liveHero.isDirectlyPlayable {
                                onPlayItem(PlaybackLaunchRequest(item: liveHero))
                            } else {
                                onOpenItem(liveHero)
                            }
                        } label: {
                            Label(
                                liveHero.isSeries ? "查看剧集" : (liveHero.isBoxSet ? "查看合集" : (!liveHero.isDirectlyPlayable ? "查看详情" : (hasHeroResume ? "继续播放" : "立即播放"))),
                                systemImage: liveHero.isDirectlyPlayable ? "play.fill" : "rectangle.stack.fill"
                            )
                            .font(.caption)
                            .fontWeight(.semibold)
                        }
                        .buttonStyle(TVActionPillButtonStyle(emphasis: .primary))

                        if liveHero.isDirectlyPlayable {
                            Button {
                                onOpenItem(liveHero)
                            } label: {
                                Label("影片详情", systemImage: "info.circle")
                                    .font(.caption)
                                    .fontWeight(.semibold)
                            }
                            .buttonStyle(TVActionPillButtonStyle(emphasis: .secondary))
                        }

                        Button {
                            Task { _ = await emby.setFavorite(itemId: item.Id, favorite: !isFav, itemSnapshot: liveHero) }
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
                    }
                    .padding(.top, 6)
                    .focusSection()
                }

                Spacer()
            }
            .padding(.horizontal, 80)
            .padding(.bottom, 60)
        }
        .frame(height: 700)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func shelfSection<Content: View>(title: String, onTapHeader: (() -> Void)? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let onTapHeader {
                Button(action: onTapHeader) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.callout)
                            .fontWeight(.bold)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .fontWeight(.bold)
                            .opacity(0.60)
                    }
                }
                .buttonStyle(TVShelfHeaderButtonStyle())
                .padding(.horizontal, 64)
            } else {
                Text(title)
                    .font(.callout)
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 80)
            }
            content()
        }
        .focusSection()
    }

    private func shouldRenderAsEditorialLandscape(libraryName: String, index: Int, items: [EmbyItem]) -> Bool {
        let lower = libraryName.lowercased()
        if lower.contains("高分") || lower.contains("netflix") || lower.contains("精选") {
            return true
        }
        let backdropRatio = Double(items.filter(\.hasBackdrop).count) / Double(max(items.count, 1))
        return index == 2 && backdropRatio >= 0.5
    }


}

import SwiftUI

struct TVWatchNowView: View {
    @ObservedObject var emby: EmbyService
    var onOpenItem: (EmbyItem) -> Void
    var onPlayItem: (PlaybackLaunchRequest) -> Void

    @State private var heroIndex: Int = 0

    private var heroPool: [EmbyItem] {
        var out: [EmbyItem] = []
        var seen = Set<String>()
        for candidate in (emby.resumeItems.prefix(2) + emby.latestMovies.prefix(4) + emby.latestShows.prefix(3)) {
            if seen.insert(candidate.Id).inserted && emby.backdropURL(for: candidate) != nil {
                out.append(candidate)
            }
            if out.count >= 6 { break }
        }
        if out.isEmpty {
            return Array((emby.resumeItems + emby.latestMovies + emby.latestShows).prefix(5))
        }
        return out
    }

    private var activeHero: EmbyItem? {
        guard !heroPool.isEmpty else { return nil }
        return heroPool[heroIndex % heroPool.count]
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 54) {
                if let hero = activeHero {
                    heroShowcase(for: hero)
                }

                if !emby.resumeItems.isEmpty {
                    shelfSection(title: "继续观看") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 36) {
                                ForEach(emby.resumeItems) { item in
                                    TVWideContinueCard(
                                        item: item,
                                        emby: emby,
                                        showRemoveFromResume: true,
                                        onPlay: {
                                            onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                                        },
                                        onOpenDetail: { onOpenItem(item) }
                                    )
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 24)
                        }
                    }
                }

                if !emby.nextUpItems.isEmpty {
                    shelfSection(title: "接下来观看") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 36) {
                                ForEach(emby.nextUpItems) { item in
                                    TVWideContinueCard(
                                        item: item,
                                        emby: emby,
                                        showRemoveFromResume: false,
                                        onPlay: {
                                            onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                                        },
                                        onOpenDetail: { onOpenItem(item) }
                                    )
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 24)
                        }
                    }
                }

                ForEach(emby.librarySections, id: \.library.Id) { section in
                    shelfSection(title: section.library.Name) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 34) {
                                ForEach(section.items) { item in
                                    TVPosterCard(
                                        item: item,
                                        emby: emby,
                                        onOpen: { onOpenItem(item) },
                                        onPlay: {
                                            onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                                        }
                                    )
                                }
                            }
                            .padding(.horizontal, 80)
                            .padding(.vertical, 24)
                        }
                    }
                }

                if emby.isLoadingHome && emby.librarySections.isEmpty {
                    HStack(spacing: 20) {
                        ProgressView()
                        Text("正在同步 \(emby.serverName) 媒体库...")
                            .font(.system(size: 26))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 60)
                }
            }
            .padding(.bottom, 100)
        }
        .ignoresSafeArea(edges: .top)
        .background(Color.black.ignoresSafeArea())
        .refreshable {
            await emby.fetchHomeContent(force: true)
        }
    }

    @ViewBuilder
    private func heroShowcase(for item: EmbyItem) -> some View {
        let isFav = emby.isEffectivelyFavorite(item)
        ZStack(alignment: .bottomLeading) {
            CachedRemoteImage(
                url: emby.backdropURL(for: item, maxWidth: 1920) ?? emby.posterURL(for: item, maxWidth: 1200),
                contentMode: .fill,
                maxPixelSize: 1920
            ) {
                Color(white: 0.08)
            }
            .frame(height: 680)
            .frame(maxWidth: .infinity)
            .clipped()

            LinearGradient(
                colors: [.black.opacity(0.05), .black.opacity(0.55), .black],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                colors: [.black.opacity(0.78), .black.opacity(0.25), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )

            VStack(alignment: .leading, spacing: 20) {
                if let logoURL = emby.logoURL(for: item, maxWidth: 720) {
                    CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 720) {
                        Text(item.displayTitle)
                            .font(.system(size: 56, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: 560, maxHeight: 150, alignment: .leading)
                } else {
                    Text(item.displayTitle)
                        .font(.system(size: 58, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                }

                HStack(spacing: 14) {
                    if let year = item.ProductionYear {
                        Text(String(year))
                    }
                    if let rating = item.CommunityRating {
                        Text(String(format: "★ %.1f", rating))
                    }
                    if let dur = item.durationText {
                        Text(dur)
                    }
                    ForEach(item.mediaBadges.prefix(3), id: \.self) { badge in
                        Text(badge)
                            .font(.system(size: 18, weight: .bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.16), in: Capsule())
                    }
                }
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.84))

                if let overview = item.Overview, !overview.isEmpty {
                    Text(overview)
                        .font(.system(size: 23))
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(2)
                        .frame(maxWidth: 880, alignment: .leading)
                }

                HStack(spacing: 22) {
                    Button {
                        onPlayItem(PlaybackLaunchRequest(item: item, startPositionSeconds: item.resumeSeconds))
                    } label: {
                        Label(item.resumeSeconds > 15 ? "继续播放" : "立即播放", systemImage: "play.fill")
                            .font(.system(size: 24, weight: .semibold))
                    }
                    .buttonStyle(TVGlassPillButtonStyle(prominent: true))

                    Button {
                        onOpenItem(item)
                    } label: {
                        Label("影片详情", systemImage: "info.circle")
                            .font(.system(size: 24, weight: .medium))
                    }
                    .buttonStyle(TVGlassPillButtonStyle(prominent: false))

                    Button {
                        Task { _ = await emby.setFavorite(itemId: item.Id, favorite: !isFav, itemSnapshot: item) }
                    } label: {
                        Image(systemName: isFav ? "heart.fill" : "heart")
                            .font(.system(size: 24))
                            .foregroundStyle(isFav ? Color.pink : Color.white)
                    }
                    .buttonStyle(TVGlassPillButtonStyle(prominent: false))

                    if heroPool.count > 1 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.35)) {
                                heroIndex = (heroIndex + 1) % heroPool.count
                            }
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 22, weight: .bold))
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                    }
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 80)
            .padding(.bottom, 48)
        }
        .frame(height: 680)
    }

    @ViewBuilder
    private func shelfSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 80)
            content()
        }
    }
}

import SwiftUI

// MARK: - Infuse / Apple TV Technical Spec Pill

struct MediaBadgePill: View {
    let text: String
    var prominent: Bool = false

    var body: some View {
        if prominent {
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .tracking(0.25)
                .foregroundStyle(Color.black)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 3.5)
                .background(Color.white.opacity(0.94), in: Capsule())
        } else {
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .tracking(0.25)
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(.horizontal, 8.5)
                .padding(.vertical, 3.5)
                .liquidGlassCapsule(clear: true)
        }
    }
}

// MARK: - Apple TV "Up Next / 继续观看" 16:9 Widescreen Card

struct UpNextWideCard: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    let onPlay: () -> Void
    let onOpenDetail: () -> Void
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onRefreshRequested: (() -> Void)? = nil

    @ViewState private var isHovered = false

    var body: some View {
        let liveItem = emby.overlayLiveUserData(on: item)
        let effectivePlayed = emby.isEffectivelyPlayed(liveItem)

        VStack(alignment: .leading, spacing: 9) {
            ZStack(alignment: .bottomLeading) {
                wideArtworkSurface(width: 308, height: 173)

                LinearGradient(
                    colors: [.clear, .black.opacity(0.28), .black.opacity(0.86)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 96)
                .allowsHitTesting(false)

                if isHovered {
                    Color.black.opacity(0.14)
                        .frame(width: 308, height: 173)
                        .allowsHitTesting(false)
                }

                // Bottom Overlay: Episode Badge + Dedicated Play Button + Progress Bar
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .bottom) {
                        if let code = liveItem.episodeShortCode {
                            Text(code)
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.96))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .liquidGlassCapsule()
                                .allowsHitTesting(false)
                        }

                        Spacer()

                        // Dedicated Play Button: ONLY clicking this button triggers direct playback!
                        Button(action: onPlay) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(isHovered ? .black : .white)
                                .frame(width: 36, height: 36)
                                .background {
                                    if isHovered {
                                        Circle().fill(Color.white)
                                    } else {
                                        Circle()
                                            .fill(.ultraThinMaterial)
                                            .overlay(
                                                Circle().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.8)
                                            )
                                    }
                                }
                                .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .help(!effectivePlayed && liveItem.resumeSeconds > 15 ? "直接继续播放" : "直接播放")
                    }

                    if !effectivePlayed && liveItem.progressRatio > 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.28))
                                Capsule().fill(Color.white)
                                    .frame(width: max(geo.size.width * liveItem.progressRatio, 6))
                            }
                        }
                        .frame(height: 4)
                        .allowsHitTesting(false)
                    }
                }
                .padding(12)
            }
            .frame(width: 308, height: 173)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(isHovered ? 0.42 : 0.18), .white.opacity(isHovered ? 0.16 : 0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(isHovered ? 0.52 : 0.28), radius: isHovered ? 16 : 8, y: isHovered ? 9 : 4)
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .offset(y: isHovered ? -2 : 0)
            .animation(.spring(response: 0.26, dampingFraction: 0.8), value: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            // Clicking anywhere on the card (outside the Play button) opens the Detail Page!
            .onTapGesture(perform: onOpenDetail)
            .onAppear { emby.enqueueViewportUserDataCalibration(itemId: item.Id) }
            .onHover { isHovered = $0 }
            .task(id: isHovered) {
                guard isHovered, !emby.hasVerifiedUserData(for: item.Id) else { return }
                let stamp = emby.currentSessionStamp
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }
                await emby.probeItemUserDataIfNeeded(itemId: item.Id, stamp: stamp)
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(item.displayTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)

                Text(item.upNextSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            .frame(width: 308, height: 36, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture(perform: onOpenDetail)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.displayTitle)，\(item.upNextSubtitle)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("查看详情"), onOpenDetail)
        .accessibilityAction(named: Text(!effectivePlayed && liveItem.resumeSeconds > 15 ? "继续播放" : "立即播放"), onPlay)
        .contextMenu {
            MediaItemContextMenu(
                item: item,
                emby: emby,
                onPlay: onPlay,
                onOpenDetail: onOpenDetail,
                onRemoveFromContinueWatching: onRemoveFromContinueWatching,
                onRefreshRequested: onRefreshRequested
            )
        }
    }

    @ViewBuilder
    private func wideArtworkSurface(width: CGFloat, height: CGFloat) -> some View {
        if let wideURL = emby.wideCardURL(for: item, maxWidth: 720) {
            CachedRemoteImage(url: wideURL, maxPixelSize: 720) {
                ambientPosterFallback(width: width, height: height)
            }
            .frame(width: width, height: height)
            .clipped()
        } else {
            ambientPosterFallback(width: width, height: height)
        }
    }

    private func ambientPosterFallback(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 360), maxPixelSize: 360) {
                LinearGradient(
                    colors: [Color(white: 0.16), Color(white: 0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            .blur(radius: 18)
            .scaleEffect(1.15)
            .overlay(Color.black.opacity(0.35))
        }
        .frame(width: width, height: height)
        .clipped()
    }
}

// MARK: - Apple TV 16:9 Editorial Landscape Showcase Card (Used for Featured Curated Shelves!)

struct LandscapeShowcaseCard: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    let onSelect: () -> Void
    let onPlayDirect: () -> Void
    var onRefreshRequested: (() -> Void)? = nil

    @ViewState private var isHovered = false

    private let width: CGFloat = 312
    private let height: CGFloat = 176

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ZStack(alignment: .bottomLeading) {
                if let backdrop = emby.backdropURL(for: item, maxWidth: 760) {
                    CachedRemoteImage(url: backdrop, maxPixelSize: 760) {
                        posterAmbientCard
                    }
                    .frame(width: width, height: height)
                    .clipped()
                } else {
                    posterAmbientCard
                }

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.25),
                        .init(color: .black.opacity(0.45), location: 0.65),
                        .init(color: .black.opacity(0.88), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(width: width, height: height)
                .allowsHitTesting(false)

                // Top-left Rating Pill
                if let rating = item.CommunityRating, rating > 0 {
                    VStack {
                        HStack {
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.yellow)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3.5)
                            .background(Color.black.opacity(0.58), in: Capsule())
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(10)
                    .allowsHitTesting(false)
                }

                // Bottom-left Logo or Cinema Title + Bottom-right Quick Play
                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        if let logoURL = emby.logoURL(for: item, maxWidth: 420) {
                            CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 420) {
                                Text(item.Name)
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: 185, maxHeight: 44, alignment: .bottomLeading)
                        } else {
                            Text(item.Name)
                                .font(.system(size: 16.5, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
                        }

                        Text(secondaryMetaLine)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }

                    Spacer()

                    if isHovered && !item.isSeries {
                        Button(action: onPlayDirect) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.black)
                                .frame(width: 34, height: 34)
                                .background(Color.white, in: Circle())
                                .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(14)
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(isHovered ? 0.44 : 0.20), .white.opacity(isHovered ? 0.14 : 0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(isHovered ? 0.55 : 0.28), radius: isHovered ? 18 : 8, y: isHovered ? 10 : 5)
            .scaleEffect(isHovered ? 1.032 : 1.0)
            .offset(y: isHovered ? -3 : 0)
            .animation(.spring(response: 0.26, dampingFraction: 0.8), value: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .onTapGesture(perform: onSelect)
            .onAppear { emby.enqueueViewportUserDataCalibration(itemId: item.Id) }
            .onHover { isHovered = $0 }
            .task(id: isHovered) {
                guard isHovered, !emby.hasVerifiedUserData(for: item.Id) else { return }
                let stamp = emby.currentSessionStamp
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }
                await emby.probeItemUserDataIfNeeded(itemId: item.Id, stamp: stamp)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.Name)，\(secondaryMetaLine)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("查看详情"), onSelect)
        .accessibilityAction(named: Text("立即播放"), onPlayDirect)
        .contextMenu {
            MediaItemContextMenu(
                item: item,
                emby: emby,
                onPlay: onPlayDirect,
                onOpenDetail: onSelect,
                onRefreshRequested: onRefreshRequested
            )
        }
    }

    private var secondaryMetaLine: String {
        var parts: [String] = []
        if let y = item.ProductionYear { parts.append(String(y)) }
        if let g = item.Genres?.prefix(2), !g.isEmpty {
            parts.append(g.joined(separator: " · "))
        } else {
            parts.append(item.isSeries ? "剧集" : "电影")
        }
        return parts.joined(separator: " · ")
    }

    private var posterAmbientCard: some View {
        ZStack {
            CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 400), maxPixelSize: 400) {
                LinearGradient(
                    colors: [Color(white: 0.16), Color(white: 0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            .frame(width: width, height: height)
            .blur(radius: 22)
            .scaleEffect(1.2)
            .overlay(Color.black.opacity(0.32))

            HStack {
                Spacer()
                CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 320), maxPixelSize: 320) {
                    Color.clear
                }
                .frame(width: 88, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                .padding(.trailing, 18)
                .padding(.bottom, 10)
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }
}

// MARK: - Apple TV / Infuse 8 2:3 Vertical Cinema Poster Card

struct PosterCardView: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var width: CGFloat = 168
    var isCurrentViewing: Bool = false
    let onSelect: () -> Void
    let onPlayDirect: () -> Void
    var onRefreshRequested: (() -> Void)? = nil

    @ViewState private var isHovered = false

    private var height: CGFloat { round(width * 1.5) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ZStack(alignment: .bottom) {
                CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 440), maxPixelSize: 460) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(white: 0.15), Color(white: 0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay {
                            VStack(spacing: 8) {
                                Image(systemName: item.isSeries ? "tv" : "film")
                                    .font(.title2)
                                    .foregroundStyle(.white.opacity(0.25))
                                Text(item.Name)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.55))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(3)
                                    .padding(.horizontal, 10)
                            }
                        }
                }
                .frame(width: width, height: height)
                .clipped()

                // Top Badges: Rating on left (hover or high-score), Infuse Unwatched / Watched on right
                VStack {
                    HStack(alignment: .top) {
                        if let rating = item.CommunityRating, rating > 0 {
                            HStack(spacing: 2.5) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(.yellow)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.62), in: Capsule())
                        }

                        Spacer()

                        if isCurrentViewing {
                            Text("当前查看")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.96), in: Capsule())
                                .shadow(color: .black.opacity(0.5), radius: 4, y: 2)
                        } else if item.isSeries, let count = item.UserData?.UnplayedItemCount, count > 0 {
                            Text("\(count)")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.96), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.black.opacity(0.24), lineWidth: 0.7))
                                .shadow(color: .black.opacity(0.55), radius: 5, y: 2)
                        }
                    }
                    Spacer()
                }
                .padding(9)
                .allowsHitTesting(false)

                // Hover Quick-Play Corner Button (Apple TV macOS style)
                if isHovered {
                    ZStack(alignment: .bottomTrailing) {
                        LinearGradient(
                            colors: [.white.opacity(0.05), .clear, .black.opacity(0.45)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .allowsHitTesting(false)

                        if !item.isSeries {
                            Button(action: onPlayDirect) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundStyle(.black)
                                    .frame(width: 32, height: 32)
                                    .background(Color.white, in: Circle())
                                    .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
                            }
                            .buttonStyle(.plain)
                            .padding(10)
                            .help("立即播放")
                        }
                    }
                }

                // Bottom Progress Bar if Partially Watched (Monochrome Apple TV White)
                let liveItem = emby.overlayLiveUserData(on: item)
                if liveItem.progressRatio > 0 && !emby.isEffectivelyPlayed(liveItem) {
                    VStack {
                        Spacer()
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.black.opacity(0.62))
                                Capsule().fill(Color.white.opacity(0.95))
                                    .frame(width: max(geo.size.width * liveItem.progressRatio, 5))
                            }
                        }
                        .frame(height: 4)
                        .padding(10)
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                .white.opacity(isCurrentViewing ? 0.62 : (isHovered ? 0.45 : 0.20)),
                                .white.opacity(isCurrentViewing ? 0.28 : (isHovered ? 0.14 : 0.05))
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: isCurrentViewing ? 1.4 : 1
                    )
            )
            .shadow(color: .black.opacity(isHovered ? 0.55 : 0.28), radius: isHovered ? 18 : 7, y: isHovered ? 10 : 5)
            .scaleEffect(isHovered ? 1.045 : 1.0)
            .offset(y: isHovered ? -3 : 0)
            .animation(.spring(response: 0.26, dampingFraction: 0.78), value: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onTapGesture(perform: onSelect)
            .onAppear { emby.enqueueViewportUserDataCalibration(itemId: item.Id) }
            .onHover { isHovered = $0 }
            .task(id: isHovered) {
                guard isHovered, !emby.hasVerifiedUserData(for: item.Id) else { return }
                let stamp = emby.currentSessionStamp
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }
                await emby.probeItemUserDataIfNeeded(itemId: item.Id, stamp: stamp)
            }

            // Fixed-Height Crisp Typography Footer (Guaranteed Baseline Alignment Across Row!)
            VStack(alignment: .leading, spacing: 2.5) {
                Text(item.Name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)

                Text(posterSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
            }
            .frame(width: width, height: 35, alignment: .topLeading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.Name)，\(posterSubtitle)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("查看详情"), onSelect)
        .accessibilityAction(named: Text("立即播放"), onPlayDirect)
        .contextMenu {
            MediaItemContextMenu(
                item: item,
                emby: emby,
                onPlay: onPlayDirect,
                onOpenDetail: onSelect,
                onRefreshRequested: onRefreshRequested
            )
        }
    }

    private var posterSubtitle: String {
        var parts: [String] = []
        if let year = item.ProductionYear {
            parts.append(String(year))
        }
        if let g = item.Genres?.first, !g.isEmpty {
            parts.append(g)
        } else {
            parts.append(item.isSeries ? "剧集" : "电影")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Shared Native Context Menu

struct MediaItemContextMenu: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    let onPlay: () -> Void
    let onOpenDetail: () -> Void
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onRefreshRequested: (() -> Void)?

    var body: some View {
        let liveItem = emby.overlayLiveUserData(on: item)
        let effectivePlayed = emby.isEffectivelyPlayed(liveItem)
        let effectiveFavorite = emby.isEffectivelyFavorite(liveItem)

        if !liveItem.isSeries {
            Button(action: onPlay) {
                Label(!effectivePlayed && liveItem.resumeSeconds > 15 ? "继续播放" : "立即播放", systemImage: "play.fill")
            }
        }

        Button(action: onOpenDetail) {
            Label("查看详情", systemImage: "info.circle")
        }

        Divider()

        Button {
            Task {
                _ = await emby.setPlayed(itemId: item.Id, played: !effectivePlayed)
                onRefreshRequested?()
            }
        } label: {
            Label(effectivePlayed ? "标记为未观看" : "标记为已观看", systemImage: effectivePlayed ? "eye.slash" : "checkmark.circle")
        }

        Button {
            Task {
                _ = await emby.setFavorite(itemId: item.Id, favorite: !effectiveFavorite, itemSnapshot: liveItem)
                onRefreshRequested?()
            }
        } label: {
            Label(effectiveFavorite ? "取消收藏" : "加入收藏", systemImage: effectiveFavorite ? "heart.slash" : "heart")
        }

        if let onRemoveFromContinueWatching {
            Divider()
            Button(role: .destructive, action: onRemoveFromContinueWatching) {
                Label("移除继续观看", systemImage: "minus.circle")
            }
        }
    }
}

// MARK: - Apple TV / Infuse Horizontal Shelf with Trackpad Scroll + Hover Quick-Jump Chevrons

struct MediaShelfSection<Item: Identifiable, CardContent: View>: View {
    let title: String
    var subtitle: String? = nil
    let items: [Item]
    var onSeeAll: (() -> Void)? = nil
    @ViewBuilder var cardBuilder: (Item) -> CardContent

    @ViewState private var isShelfHovered = false
    @ViewState private var anchorIndex: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let onSeeAll {
                    Button(action: onSeeAll) {
                        HStack(spacing: 5) {
                            Text(title)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.white.opacity(0.96))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white.opacity(0.96))
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.46))
                }

                Spacer()
            }
            .padding(.horizontal, 40)

            ScrollViewReader { proxy in
                ZStack {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 20) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, element in
                                cardBuilder(element)
                                    .id("shelf-\(title)-\(idx)")
                            }
                        }
                        .padding(.horizontal, 40)
                        .padding(.vertical, 12)
                    }

                    // Apple TV macOS edge hover page chevrons (complements two-finger trackpad swipe)
                    if isShelfHovered && items.count > 5 {
                        HStack {
                            Button {
                                let prev = max(anchorIndex - 4, 0)
                                anchorIndex = prev
                                withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                                    proxy.scrollTo("shelf-\(title)-\(prev)", anchor: .leading)
                                }
                            } label: {
                                shelfArrowPill(systemName: "chevron.left")
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 10)

                            Spacer()

                            Button {
                                let next = min(anchorIndex + 4, max(items.count - 1, 0))
                                anchorIndex = next
                                withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                                    proxy.scrollTo("shelf-\(title)-\(next)", anchor: .leading)
                                }
                            } label: {
                                shelfArrowPill(systemName: "chevron.right")
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 10)
                        }
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                    }
                }
            }
        }
        .onHover { isShelfHovered = $0 }
    }

    private func shelfArrowPill(systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 64)
            .liquidGlassCapsule(interactive: true)
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
    }
}

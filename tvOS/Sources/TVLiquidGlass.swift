import SwiftUI

// MARK: - Apple TV+ Monochrome Liquid Glass Palette & Modifiers

enum TVPalette {
    static let canvasBase = Color(red: 0.035, green: 0.039, blue: 0.052)
    static let ambientGlow = Color(red: 0.12, green: 0.14, blue: 0.20)
    static let destructiveRed = Color(red: 1.0, green: 0.38, blue: 0.36)
}

struct TVCinemaBackdrop: View {
    var body: some View {
        ZStack {
            TVPalette.canvasBase
            RadialGradient(
                colors: [TVPalette.ambientGlow.opacity(0.42), .clear],
                center: UnitPoint(x: 0.5, y: 0.0),
                startRadius: 40,
                endRadius: 960
            )
        }
        .ignoresSafeArea()
    }
}

struct TVGlassContainer<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(tvOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

struct TVSelectablePillButtonStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        let isLightSurface = isFocused || selected
        configuration.label
            .foregroundStyle(isLightSurface ? Color.black : Color.white)
            .padding(.horizontal, 24)
            .padding(.vertical, 13)
            .background(
                Capsule()
                    .fill(
                        isFocused
                            ? Color.white
                            : (selected ? Color.white.opacity(0.88) : Color.white.opacity(0.12))
                    )
                    .shadow(color: isFocused ? Color.black.opacity(0.30) : .clear, radius: 12, y: 5)
            )
            .tvLiquidGlassCapsule(interactive: false)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.97 : 1.05) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

extension View {
    func tvCinemaBackdrop() -> some View {
        self.background(TVCinemaBackdrop())
    }

    @ViewBuilder
    func tvGlassActionButtonStyle(prominent: Bool = false) -> some View {
        if prominent {
            self.buttonStyle(TVSelectablePillButtonStyle(selected: true))
        } else if #available(tvOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }

    /// Apple TV+ monochrome selectable pill/row:
    /// - Compact pills (`cornerRadius == nil`): uses a single unified `TVSelectablePillButtonStyle` so toggling `selected`
    ///   NEVER changes SwiftUI structural view identity or causes tvOS UIFocusEngine to jump back to the first item.
    /// - Full-width rows/cards (`cornerRadius != nil`): always uses `.glass` (no branch on `selected`) so focus stays stable.
    @ViewBuilder
    func tvSelectablePillStyle(selected: Bool, cornerRadius: CGFloat? = nil) -> some View {
        if let cornerRadius {
            if #available(tvOS 26.0, *) {
                self.buttonStyle(.glass)
                    .buttonBorderShape(.roundedRectangle(radius: cornerRadius))
            } else {
                self.buttonStyle(.bordered)
                    .buttonBorderShape(.roundedRectangle(radius: cornerRadius))
            }
        } else {
            self.buttonStyle(TVSelectablePillButtonStyle(selected: selected))
        }
    }

    @ViewBuilder
    func tvGlassCircleButtonStyle() -> some View {
        if #available(tvOS 26.0, *) {
            self.buttonStyle(.glass)
                .buttonBorderShape(.circle)
        } else {
            self.buttonStyle(.bordered)
                .buttonBorderShape(.circle)
        }
    }

    @ViewBuilder
    func tvLiquidGlassCapsule(interactive: Bool = false) -> some View {
        if #available(tvOS 26.0, *) {
            let base: Glass = interactive ? .regular.interactive() : .regular
            self.glassEffect(base, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }

    @ViewBuilder
    func tvLiquidGlassRounded(cornerRadius: CGFloat = 24, interactive: Bool = false) -> some View {
        if #available(tvOS 26.0, *) {
            let base: Glass = interactive ? .regular.interactive() : .regular
            self.glassEffect(base, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

// MARK: - Shared Context Menu (Aligned 1:1 with macOS MediaItemContextMenu)

struct TVMediaItemContextMenu: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var onPlay: (() -> Void)? = nil
    var onPlayFromStart: (() -> Void)? = nil
    let onOpenDetail: () -> Void
    var onRemoveFromContinueWatching: (() -> Void)? = nil

    var body: some View {
        let liveItem = emby.overlayLiveUserData(on: item)
        let effectivePlayed = emby.isEffectivelyPlayed(liveItem)
        let effectiveFavorite = emby.isEffectivelyFavorite(liveItem)

        if !liveItem.isSeries, let onPlay {
            Button(action: onPlay) {
                Label(!effectivePlayed && liveItem.resumeSeconds > 15 ? "继续播放" : "立即播放", systemImage: "play.fill")
            }
        }

        if !liveItem.isSeries, let onPlayFromStart, !effectivePlayed && liveItem.resumeSeconds > 15 {
            Button(action: onPlayFromStart) {
                Label("从头播放", systemImage: "arrow.counterclockwise")
            }
        }

        Button(action: onOpenDetail) {
            Label("查看详情", systemImage: "info.circle")
        }

        Divider()

        Button {
            Task { _ = await emby.setPlayed(itemId: item.Id, played: !effectivePlayed) }
        } label: {
            Label(effectivePlayed ? "标记为未观看" : "标记为已观看", systemImage: effectivePlayed ? "eye.slash" : "checkmark.circle")
        }

        Button {
            Task { _ = await emby.setFavorite(itemId: item.Id, favorite: !effectiveFavorite, itemSnapshot: liveItem) }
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

// MARK: - Reusable Apple TV Poster & Landscape Cards (Native .card 3D Parallax + Dynamic Type >= 23pt)

struct TVPosterCard: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var width: CGFloat = 246
    var onOpen: () -> Void
    var onPlay: (() -> Void)? = nil

    private var height: CGFloat { width * 1.5 }

    var body: some View {
        let liveItem = emby.overlayLiveUserData(on: item)
        let isPlayed = emby.isEffectivelyPlayed(liveItem)

        VStack(alignment: .leading, spacing: 14) {
            Button(action: onOpen) {
                ZStack(alignment: .bottomLeading) {
                    CachedRemoteImage(
                        url: emby.posterURL(for: item, maxWidth: 480),
                        contentMode: .fill,
                        maxPixelSize: 520
                    ) {
                        Rectangle()
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                Image(systemName: item.isSeries ? "tv" : "film")
                                    .font(.title3)
                                    .foregroundStyle(.white.opacity(0.28))
                            )
                    }
                    .frame(width: width, height: height)
                    .clipped()

                    if liveItem.progressRatio > 0.01 && !isPlayed {
                        VStack {
                            Spacer()
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.black.opacity(0.55))
                                    Capsule().fill(Color.white)
                                        .frame(width: geo.size.width * CGFloat(liveItem.progressRatio))
                                }
                            }
                            .frame(height: 6)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 12)
                        }
                    }

                    if isPlayed {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.7), radius: 6)
                                    .padding(12)
                            }
                            Spacer()
                        }
                    }
                }
                .frame(width: width, height: height)
            }
            .buttonStyle(.card)
            .contextMenu {
                TVMediaItemContextMenu(
                    item: item,
                    emby: emby,
                    onPlay: onPlay,
                    onOpenDetail: onOpen
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if !isPlayed && item.isEpisode {
                        Circle().fill(Color.white).frame(width: 8, height: 8)
                    }
                    Text(item.displayTitle)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if let year = item.ProductionYear {
                    let ratingSuffix = item.CommunityRating.map { String(format: " · ★ %.1f", $0) } ?? ""
                    Text(String(year) + ratingSuffix)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .onAppear {
            emby.enqueueViewportUserDataCalibration(itemId: item.Id)
        }
    }
}

struct TVWideContinueCard: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var width: CGFloat = 460
    var primaryOpensDetail: Bool = true
    var showSeriesName: Bool = true
    var showRemoveFromResume: Bool = true
    var onPlay: () -> Void
    var onPlayFromStart: (() -> Void)? = nil
    var onOpenDetail: () -> Void

    private var height: CGFloat { width * 9.0 / 16.0 }

    var body: some View {
        let liveItem = emby.overlayLiveUserData(on: item)
        let isPlayed = emby.isEffectivelyPlayed(liveItem)

        VStack(alignment: .leading, spacing: 14) {
            Button(action: primaryOpensDetail ? onOpenDetail : onPlay) {
                ZStack(alignment: .bottomLeading) {
                    CachedRemoteImage(
                        url: emby.wideCardURL(for: item, maxWidth: 820),
                        contentMode: .fill,
                        maxPixelSize: 820
                    ) {
                        Rectangle()
                            .fill(Color.white.opacity(0.08))
                    }
                    .frame(width: width, height: height)
                    .clipped()

                    LinearGradient(
                        colors: [.clear, .black.opacity(0.78)],
                        startPoint: .center,
                        endPoint: .bottom
                    )

                    if isPlayed {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.7), radius: 6)
                                    .padding(14)
                            }
                            Spacer()
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        if let ep = liveItem.episodeShortCode {
                            Text(ep)
                                .font(.caption2)
                                .fontWeight(.bold)
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        if liveItem.progressRatio > 0.01 && !isPlayed {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.28))
                                    Capsule().fill(Color.white)
                                        .frame(width: geo.size.width * CGFloat(liveItem.progressRatio))
                                }
                            }
                            .frame(height: 6)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
                .frame(width: width, height: height)
            }
            .buttonStyle(.card)
            .contextMenu {
                TVMediaItemContextMenu(
                    item: item,
                    emby: emby,
                    onPlay: onPlay,
                    onPlayFromStart: onPlayFromStart,
                    onOpenDetail: onOpenDetail,
                    onRemoveFromContinueWatching: showRemoveFromResume ? {
                        Task { await emby.removeFromContinueWatching(itemId: item.Id) }
                    } : nil
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                if item.isEpisode && !showSeriesName {
                    Text(item.Name)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(isPlayed ? "已观看" : (liveItem.remainingTimeText ?? item.durationText))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(item.isEpisode ? (item.SeriesName ?? item.Name) : item.Name)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(item.isEpisode ? "\(item.episodeShortCode ?? "") \(item.Name)" : (liveItem.remainingTimeText ?? item.durationText))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .onAppear {
            emby.enqueueViewportUserDataCalibration(itemId: item.Id)
        }
    }
}

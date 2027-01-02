import SwiftUI

// MARK: - Apple TV+ Monochrome Liquid Glass Palette & Unified Focus Button System

enum TVPalette {
    static let canvasBase = Color(red: 0.035, green: 0.039, blue: 0.052)
    static let ambientGlow = Color(red: 0.12, green: 0.14, blue: 0.20)
    static let destructiveRed = Color(red: 1.0, green: 0.38, blue: 0.36)
    static let favoritePink = Color(red: 1.0, green: 0.34, blue: 0.48)
    static let favoritePinkOnLight = Color(red: 0.88, green: 0.14, blue: 0.36)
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

/// Passthrough container (avoids `GlassEffectContainer` SDF blur/melting between adjacent buttons).
struct TVGlassContainer<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
    }
}

// MARK: - 1. Unified 60pt Action Text Pill (Focus = ONLY solid white state)

enum TVActionButtonEmphasis {
    case primary
    case secondary
}

struct TVActionPillButtonStyle: ButtonStyle {
    var emphasis: TVActionButtonEmphasis = .secondary
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let fillColor: Color = {
            if isFocused { return Color.white }
            return emphasis == .primary ? Color.white.opacity(0.24) : Color.white.opacity(0.11)
        }()
        let borderColor: Color = {
            if isFocused { return Color.white }
            return emphasis == .primary ? Color.white.opacity(0.55) : Color.white.opacity(0.22)
        }()
        let borderWidth: CGFloat = emphasis == .primary ? 1.2 : 1.0
        let textColor: Color = {
            if isFocused { return Color.black }
            return emphasis == .primary ? Color.white : Color.white.opacity(0.92)
        }()

        configuration.label
            .foregroundStyle(textColor)
            .padding(.horizontal, 28)
            .frame(height: 60)
            .background {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .opacity(isFocused ? 0.0 : 0.72)
                    .overlay(Capsule().fill(fillColor))
                    .overlay(Capsule().strokeBorder(borderColor, lineWidth: borderWidth))
            }
            .shadow(color: isFocused ? Color.black.opacity(0.38) : .clear, radius: 16, y: 7)
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.96 : 1.06) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - 2. Unified 60x60pt Action Circle Icon Button (Pixel-matched with Action Pill)

struct TVActionCircleButtonStyle: ButtonStyle {
    var isActive: Bool = false
    var activeIconColor: Color? = nil
    var focusedActiveIconColor: Color? = nil
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let fillColor: Color = {
            if isFocused { return Color.white }
            return isActive ? Color.white.opacity(0.25) : Color.white.opacity(0.11)
        }()
        let borderColor: Color = {
            if isFocused { return Color.white }
            return isActive ? Color.white.opacity(0.60) : Color.white.opacity(0.22)
        }()
        let borderWidth: CGFloat = isActive ? 1.4 : 1.0
        let iconColor: Color = {
            if isFocused {
                if isActive, let focusedActiveIconColor { return focusedActiveIconColor }
                return Color.black
            }
            if isActive, let activeIconColor { return activeIconColor }
            return isActive ? Color.white : Color.white.opacity(0.92)
        }()

        configuration.label
            .foregroundStyle(iconColor)
            .frame(width: 60, height: 60)
            .background {
                Circle()
                    .fill(.ultraThinMaterial)
                    .opacity(isFocused ? 0.0 : 0.72)
                    .overlay(Circle().fill(fillColor))
                    .overlay(Circle().strokeBorder(borderColor, lineWidth: borderWidth))
            }
            .shadow(color: isFocused ? Color.black.opacity(0.38) : .clear, radius: 16, y: 7)
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.95 : 1.07) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - 3. Unified 52pt Filter / Season / Segmented Pill (Focus != Selected)

struct TVFilterPillButtonStyle: ButtonStyle {
    var selected: Bool = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let fillColor: Color = {
            if isFocused { return Color.white }
            return selected ? Color.white.opacity(0.24) : Color.white.opacity(0.09)
        }()
        let borderColor: Color = {
            if isFocused { return Color.white }
            return selected ? Color.white.opacity(0.55) : Color.white.opacity(0.16)
        }()
        let borderWidth: CGFloat = selected ? 1.3 : 1.0
        let textColor: Color = {
            if isFocused { return Color.black }
            return selected ? Color.white : Color.white.opacity(0.78)
        }()

        configuration.label
            .fontWeight(selected ? .bold : .medium)
            .foregroundStyle(textColor)
            .padding(.horizontal, 22)
            .frame(height: 52)
            .background {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .opacity(isFocused ? 0.0 : (selected ? 0.72 : 0.65))
                    .overlay(Capsule().fill(fillColor))
                    .overlay(Capsule().strokeBorder(borderColor, lineWidth: borderWidth))
            }
            .shadow(color: isFocused ? Color.black.opacity(0.32) : .clear, radius: 12, y: 5)
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.96 : 1.05) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - 4. Unified Full-Width Rounded Card Row (Servers, Versions, Settings Actions)

struct TVCardRowButtonStyle: ButtonStyle {
    var selected: Bool = false
    var cornerRadius: CGFloat = 20
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fillColor: Color = {
            if isFocused { return Color.white }
            return selected ? Color.white.opacity(0.18) : Color.white.opacity(0.08)
        }()
        let borderColor: Color = {
            if isFocused { return Color.white }
            return selected ? Color.white.opacity(0.42) : Color.white.opacity(0.14)
        }()
        let borderWidth: CGFloat = selected ? 1.2 : 1.0

        configuration.label
            .foregroundStyle(isFocused ? Color.black : Color.white)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background {
                shape
                    .fill(fillColor)
                    .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
            }
            .shadow(color: isFocused ? Color.black.opacity(0.34) : .clear, radius: 14, y: 6)
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.98 : 1.02) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - 5. Clean Shelf Header Button Style

struct TVShelfHeaderButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFocused ? Color.black : Color.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule()
                    .fill(isFocused ? Color.white : Color.clear)
            )
            .shadow(color: isFocused ? Color.black.opacity(0.28) : .clear, radius: 10, y: 4)
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.97 : 1.03) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// Backwards-compatible helpers mapped strictly to the unified styles above
extension View {
    func tvCinemaBackdrop() -> some View {
        self.background(TVCinemaBackdrop())
    }

    func tvGlassActionButtonStyle(prominent: Bool = false) -> some View {
        self.buttonStyle(TVActionPillButtonStyle(emphasis: prominent ? .primary : .secondary))
    }

    @ViewBuilder
    func tvSelectablePillStyle(selected: Bool, cornerRadius: CGFloat? = nil) -> some View {
        if let cornerRadius {
            self.buttonStyle(TVCardRowButtonStyle(selected: selected, cornerRadius: cornerRadius))
        } else {
            self.buttonStyle(TVFilterPillButtonStyle(selected: selected))
        }
    }

    func tvGlassCircleButtonStyle() -> some View {
        self.buttonStyle(TVActionCircleButtonStyle())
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

        if liveItem.isDirectlyPlayable, let onPlay {
            Button(action: onPlay) {
                Label(!effectivePlayed && liveItem.resumeSeconds > 15 ? "继续播放" : "立即播放", systemImage: "play.fill")
            }
        }

        if liveItem.isDirectlyPlayable, let onPlayFromStart, !effectivePlayed && liveItem.resumeSeconds > 15 {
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

// MARK: - Reusable Apple TV Poster & Landscape Cards (Native .card 3D Parallax + Detail-First Tap)

struct TVPosterCard: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var width: CGFloat = 246
    var isCurrentViewing: Bool = false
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

                    VStack {
                        HStack {
                            if isCurrentViewing {
                                Text("当前")
                                    .font(.caption2)
                                    .fontWeight(.bold)
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.95), in: Capsule())
                                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                            }
                            Spacer()
                            if isPlayed {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.7), radius: 6)
                            }
                        }
                        .padding(12)
                        Spacer()
                    }
                }
                .frame(width: width, height: height)
            }
            .buttonStyle(.card)
            .onPlayPauseCommand {
                if liveItem.isDirectlyPlayable, let onPlay {
                    onPlay()
                } else {
                    onOpen()
                }
            }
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
    var isCurrentViewing: Bool = false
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

                    VStack {
                        HStack {
                            if isCurrentViewing {
                                Text("当前")
                                    .font(.caption2)
                                    .fontWeight(.bold)
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.95), in: Capsule())
                                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                            }
                            Spacer()
                            if isPlayed {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.7), radius: 6)
                            }
                        }
                        .padding(14)
                        Spacer()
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
            .onPlayPauseCommand {
                if liveItem.isDirectlyPlayable {
                    onPlay()
                } else {
                    onOpenDetail()
                }
            }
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

import SwiftUI

// MARK: - tvOS 26 Native Liquid Glass Modifiers (Graceful Fallback)

extension View {
    @ViewBuilder
    func tvLiquidGlassCapsule(interactive: Bool = true) -> some View {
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

    @ViewBuilder
    func tvLiquidGlassCircle(interactive: Bool = true) -> some View {
        if #available(tvOS 26.0, *) {
            let base: Glass = interactive ? .regular.interactive() : .regular
            self.glassEffect(base, in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
        }
    }
}

// MARK: - Siri Remote Focus-Aware Cinema Card Button Style

struct TVCinemaCardButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 18
    var focusedScale: CGFloat = 1.07

    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? focusedScale : 1.0))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.white.opacity(0.88) : Color.white.opacity(0.08),
                        lineWidth: isFocused ? 3.5 : 1
                    )
            )
            .shadow(
                color: isFocused ? Color.white.opacity(0.22) : Color.black.opacity(0.45),
                radius: isFocused ? 26 : 10,
                y: isFocused ? 14 : 6
            )
            .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isFocused)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct TVGlassPillButtonStyle: ButtonStyle {
    var prominent: Bool = false
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(prominent && isFocused ? .black : .white)
            .padding(.horizontal, 34)
            .padding(.vertical, 18)
            .background {
                if prominent && isFocused {
                    Capsule().fill(Color.white)
                } else if prominent {
                    Capsule().fill(Color.white.opacity(0.22))
                } else {
                    Capsule().fill(Color.white.opacity(isFocused ? 0.24 : 0.10))
                }
            }
            .tvLiquidGlassCapsule(interactive: true)
            .scaleEffect(configuration.isPressed ? 0.96 : (isFocused ? 1.06 : 1.0))
            .shadow(color: isFocused ? .white.opacity(0.25) : .black.opacity(0.35), radius: isFocused ? 18 : 8, y: 6)
            .animation(.spring(response: 0.22, dampingFraction: 0.8), value: isFocused)
    }
}

// MARK: - Reusable Apple TV Poster & Landscape Cards (With Long-Press Siri Remote Context Menu)

struct TVPosterCard: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    var width: CGFloat = 240
    var onOpen: () -> Void
    var onPlay: (() -> Void)? = nil

    private var height: CGFloat { width * 1.5 }

    var body: some View {
        let isPlayed = emby.isEffectivelyPlayed(item)
        let isFav = emby.isEffectivelyFavorite(item)

        VStack(alignment: .leading, spacing: 12) {
            Button(action: onOpen) {
                ZStack(alignment: .bottomLeading) {
                    CachedRemoteImage(
                        url: emby.posterURL(for: item, maxWidth: 480),
                        contentMode: .fill,
                        maxPixelSize: 520
                    ) {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                Image(systemName: item.isSeries ? "tv" : "film")
                                    .font(.system(size: 40))
                                    .foregroundStyle(.white.opacity(0.25))
                            )
                    }
                    .frame(width: width, height: height)
                    .clipped()

                    if item.progressRatio > 0.01 && !isPlayed {
                        VStack {
                            Spacer()
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.black.opacity(0.55))
                                    Capsule().fill(Color.white)
                                        .frame(width: geo.size.width * CGFloat(item.progressRatio))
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
                                    .font(.system(size: 24))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.7), radius: 6)
                                    .padding(12)
                            }
                            Spacer()
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(TVCinemaCardButtonStyle(cornerRadius: 18))
            .contextMenu {
                if let onPlay {
                    Button {
                        onPlay()
                    } label: {
                        Label("立即播放", systemImage: "play.fill")
                    }
                }
                Button {
                    Task { _ = await emby.setPlayed(itemId: item.Id, played: !isPlayed) }
                } label: {
                    Label(isPlayed ? "标记为未观看" : "标记为已观看", systemImage: isPlayed ? "eye.slash" : "checkmark.circle")
                }
                Button {
                    Task { _ = await emby.setFavorite(itemId: item.Id, favorite: !isFav, itemSnapshot: item) }
                } label: {
                    Label(isFav ? "取消收藏" : "加入收藏", systemImage: isFav ? "heart.slash" : "heart.fill")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if !isPlayed && item.isEpisode {
                        Circle().fill(Color.white).frame(width: 8, height: 8)
                    }
                    Text(item.displayTitle)
                        .font(.system(size: 23, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                if let year = item.ProductionYear {
                    let ratingSuffix = item.CommunityRating.map { String(format: " · ★ %.1f", $0) } ?? ""
                    Text(String(year) + ratingSuffix)
                        .font(.system(size: 19))
                        .foregroundStyle(.white.opacity(0.58))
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
    var showRemoveFromResume: Bool = true
    var onPlay: () -> Void
    var onOpenDetail: () -> Void

    private var height: CGFloat { width * 9.0 / 16.0 }

    var body: some View {
        let isPlayed = emby.isEffectivelyPlayed(item)
        let isFav = emby.isEffectivelyFavorite(item)

        VStack(alignment: .leading, spacing: 12) {
            Button(action: onPlay) {
                ZStack(alignment: .bottomLeading) {
                    CachedRemoteImage(
                        url: emby.wideCardURL(for: item, maxWidth: 820),
                        contentMode: .fill,
                        maxPixelSize: 820
                    ) {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    }
                    .frame(width: width, height: height)
                    .clipped()

                    LinearGradient(
                        colors: [.clear, .black.opacity(0.78)],
                        startPoint: .center,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        if let ep = item.episodeShortCode {
                            Text(ep)
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        if item.progressRatio > 0.01 && !isPlayed {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.28))
                                    Capsule().fill(Color.white)
                                        .frame(width: geo.size.width * CGFloat(item.progressRatio))
                                }
                            }
                            .frame(height: 6)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .buttonStyle(TVCinemaCardButtonStyle(cornerRadius: 20))
            .contextMenu {
                Button(action: onOpenDetail) {
                    Label("查看详情", systemImage: "info.circle")
                }
                Button {
                    Task { _ = await emby.setPlayed(itemId: item.Id, played: !isPlayed) }
                } label: {
                    Label(isPlayed ? "标记为未观看" : "标记为已观看", systemImage: isPlayed ? "eye.slash" : "checkmark.circle")
                }
                Button {
                    Task { _ = await emby.setFavorite(itemId: item.Id, favorite: !isFav, itemSnapshot: item) }
                } label: {
                    Label(isFav ? "取消收藏" : "加入收藏", systemImage: isFav ? "heart.slash" : "heart.fill")
                }
                if showRemoveFromResume {
                    Button(role: .destructive) {
                        Task { await emby.removeFromContinueWatching(itemId: item.Id) }
                    } label: {
                        Label("从继续观看移除", systemImage: "xmark.circle")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.isEpisode ? (item.SeriesName ?? item.Name) : item.Name)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(item.isEpisode ? "\(item.episodeShortCode ?? "") \(item.Name)" : (item.remainingTimeText ?? item.durationText ?? ""))
                    .font(.system(size: 19))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        }
    }
}

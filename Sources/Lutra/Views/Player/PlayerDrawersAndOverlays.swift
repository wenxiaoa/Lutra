import SwiftUI
import AppKit

// MARK: - Native SwiftUI Cinema Subtitle Renderers (Top Annotation Slot + Bilingual Bottom Dialogue)

struct AppleTVTopAnnotationSubtitleOverlay: View {
    let subtitleState: MPVSubtitleState
    let scale: Double
    let viewportHeight: CGFloat

    private var fontSize: CGFloat {
        let minSize: CGFloat = viewportHeight < 420 ? 12.5 : 16.0
        let base = min(max(viewportHeight * 0.023, minSize), 25.0)
        return round(base * CGFloat(scale) * 2.0) / 2.0
    }

    var body: some View {
        if !subtitleState.usesNativeRenderer && !subtitleState.topLines.isEmpty {
            VStack(spacing: 3) {
                ForEach(Array(subtitleState.topLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: fontSize, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.95), radius: 1.1, x: 0, y: 0.7)
                        .shadow(color: .black.opacity(0.85), radius: 2.5, x: 0, y: 1.2)
                        .shadow(color: .black.opacity(0.55), radius: 6.0, x: 0, y: 2.0)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

struct AppleTVSubtitleOverlay: View {
    let subtitleState: MPVSubtitleState
    let avFallbackText: String?
    let scale: Double
    let viewportHeight: CGFloat

    private var parsedLines: [String] {
        if let av = avFallbackText, !av.isEmpty {
            return SubtitleSemanticSanitizer.sanitizeLivePayload(rawAss: av, rawPlain: av).bottomLines
        }
        if subtitleState.usesNativeRenderer {
            return []
        }
        return subtitleState.bottomLines
    }

    private var primaryFontSize: CGFloat {
        let minSize: CGFloat = viewportHeight < 420 ? 15.0 : 20.0
        let base = min(max(viewportHeight * 0.031, minSize), 35.0)
        return round(base * CGFloat(scale) * 2.0) / 2.0
    }

    private static func containsCJK(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) ||
               (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                return true
            }
        }
        return false
    }

    var body: some View {
        let lines = parsedLines
        let isBilingualPair = (lines.count == 2) && (Self.containsCJK(lines[0]) != Self.containsCJK(lines[1]))

        ZStack(alignment: .bottom) {
            Color.clear.frame(height: 1)

            if !lines.isEmpty {
                VStack(spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        let isSecondaryEnglish = isBilingualPair && !Self.containsCJK(line)
                        Text(line)
                            .font(.system(
                                size: isSecondaryEnglish ? round(primaryFontSize * 0.76) : primaryFontSize,
                                weight: isSecondaryEnglish ? .medium : .semibold,
                                design: .rounded
                            ))
                            .foregroundStyle(.white.opacity(isSecondaryEnglish ? 0.90 : 0.99))
                            .multilineTextAlignment(.center)
                            .lineSpacing(2)
                            .shadow(color: .black.opacity(0.96), radius: 1.1, x: 0, y: 0.7)
                            .shadow(color: .black.opacity(0.90), radius: 2.4, x: 0, y: 1.2)
                            .shadow(color: .black.opacity(0.62), radius: 6.5, x: 0, y: 2.2)
                    }
                }
                .padding(.vertical, 2)
                .animation(nil, value: lines)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - In-Player Floating Liquid Glass Episode / Movie Collection Picker Drawer

struct EpisodeQuickDrawer: View {
    let episodes: [EmbyItem]
    let currentEpisodeId: String
    @ObservedObject var emby: EmbyService
    let onSelectEpisode: (EmbyItem) -> Void
    let onClose: () -> Void

    @ViewState private var isCloseHovered: Bool = false
    @ViewState private var hoveredEpisodeId: String? = nil

    private var isMovieCollection: Bool {
        episodes.first?.isMovie == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(isMovieCollection ? "系列合集（\(episodes.count)）" : "同季选集（\(episodes.count)）")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white.opacity(isCloseHovered ? 1.0 : 0.65))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(isCloseHovered ? 0.16 : 0.08)))
                }
                .buttonStyle(.plain)
                .onHover { isCloseHovered = $0 }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(episodes) { ep in
                            let isPlaying = (ep.Id == currentEpisodeId)
                            let isHovered = (hoveredEpisodeId == ep.Id)
                            let effPlayed = emby.isEffectivelyPlayed(ep)
                            Button {
                                onSelectEpisode(ep)
                            } label: {
                                HStack(spacing: 12) {
                                    CachedRemoteImage(url: emby.wideCardURL(for: ep, maxWidth: 260), maxPixelSize: 260) {
                                        RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08))
                                    }
                                    .frame(width: 92, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 5) {
                                            if !isPlaying && !effPlayed && ep.progressRatio <= 0.005 {
                                                Circle()
                                                    .fill(Color.white.opacity(0.92))
                                                    .frame(width: 5.5, height: 5.5)
                                            }
                                            let metaTag: String = {
                                                if ep.isMovie {
                                                    return ep.ProductionYear.map(String.init) ?? "电影"
                                                }
                                                return ep.IndexNumber.map { "第 \($0) 集" } ?? (ep.episodeShortCode ?? "")
                                            }()
                                            if !metaTag.isEmpty {
                                                Text(metaTag)
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(.white.opacity(0.60))
                                            }
                                        }

                                        Text(ep.Name)
                                            .font(.system(size: 13, weight: isPlaying ? .bold : .medium))
                                            .foregroundStyle(.white.opacity(isPlaying ? 1.0 : 0.88))
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 4)

                                    if isPlaying {
                                        Image(systemName: "waveform")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(isPlaying ? Color.white.opacity(0.16) : Color.white.opacity(isHovered ? 0.10 : 0.03))
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { inside in
                                if inside { hoveredEpisodeId = ep.Id } else if hoveredEpisodeId == ep.Id { hoveredEpisodeId = nil }
                            }
                            .id(ep.Id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 14)
                }
                .onAppear {
                    proxy.scrollTo(currentEpisodeId, anchor: .center)
                }
            }
        }
        .frame(width: 320)
        .frame(maxHeight: 440)
        .liquidGlassRounded(cornerRadius: 22)
        .shadow(color: .black.opacity(0.55), radius: 22, y: 8)
    }
}

// MARK: - Top-Right 3-Tier Floating Liquid Glass Playback Info Card

struct TopRightPlaybackInfoCard: View {
    let sourceFileName: String
    let modeDescription: String
    let specBadges: [String]
    let timeline: MPVTimelineState

    private var cleanConnectionLabel: String {
        if modeDescription.localizedCaseInsensitiveContains("HLS") {
            return "HLS"
        }
        return "Direct Play"
    }

    private var allBadges: [String] {
        var list = specBadges
        list.append(cleanConnectionLabel)
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !sourceFileName.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "film")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))

                    Text(sourceFileName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 0.6)

            HStack(spacing: 5) {
                ForEach(allBadges, id: \.self) { badge in
                    Text(badge)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.90))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.white.opacity(0.12))
                        )
                }
            }

            let bufferAhead = max(Int(round(timeline.cachedUntilTime - timeline.currentTime)), 0)
            HStack(spacing: 14) {
                HStack(spacing: 3.5) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(CinemaPlayerView.formatNetSpeed(timeline.cacheSpeedBytesPerSec))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }

                Spacer(minLength: 12)

                Text("缓冲 +\(bufferAhead)s")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.68))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minWidth: 230, maxWidth: 320, alignment: .leading)
        .liquidGlassRounded(cornerRadius: 16)
        .shadow(color: .black.opacity(0.42), radius: 14, y: 5)
    }
}

// MARK: - Pre-Roll Curtain (Strictly Viewport-Bounded!) & Mid-Stream Buffer Badge

struct StartupPreRollCurtain: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    let viewportSize: CGSize
    let isResolvingStream: Bool
    let timeline: MPVTimelineState

    var body: some View {
        ZStack {
            CachedRemoteImage(
                url: emby.backdropURL(for: item, maxWidth: 1280) ?? emby.posterURL(for: item, maxWidth: 500),
                maxPixelSize: 640
            ) {
                Color.black
            }
            .frame(width: viewportSize.width, height: viewportSize.height)
            .blur(radius: 28)
            .scaleEffect(1.08)
            .overlay(Color.black.opacity(0.68))
            .frame(width: viewportSize.width, height: viewportSize.height)
            .clipped()

            VStack(spacing: 18) {
                if let logoURL = emby.logoURL(for: item, maxWidth: 640) {
                    CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 640) {
                        Text(item.displayTitle)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: 320, maxHeight: 88)
                } else {
                    Text(item.displayTitle)
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)
                }

                if item.isEpisode {
                    Text("\(item.episodeShortCode ?? "") · \(item.Name)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.70))
                }

                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(
                        isResolvingStream
                            ? "正在准备播放..."
                            : (timeline.cacheSpeedBytesPerSec > 0
                                ? "正在加载 · \(CinemaPlayerView.formatNetSpeed(timeline.cacheSpeedBytesPerSec))"
                                : "正在连接媒体服务器...")
                    )
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.88))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .liquidGlassCapsule()
            }
        }
        .frame(width: viewportSize.width, height: viewportSize.height)
        .clipped()
    }
}

struct MidPlaybackBufferBadge: View {
    let timeline: MPVTimelineState

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            if timeline.cacheSpeedBytesPerSec > 0 {
                Text(CinemaPlayerView.formatNetSpeed(timeline.cacheSpeedBytesPerSec))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .liquidGlassRounded(cornerRadius: 18)
    }
}

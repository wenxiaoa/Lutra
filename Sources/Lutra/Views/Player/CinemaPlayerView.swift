import SwiftUI
import AppKit
import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

// MARK: - Apple HIG Native Liquid Glass Cinema Player

struct CinemaPlayerView: View {
    let request: PlaybackLaunchRequest
    @ObservedObject var emby: EmbyService
    @Binding var isMiniPlayerBinding: Bool
    let onClose: () -> Void
    let onSwitchEpisode: (PlaybackLaunchRequest) -> Void

    @StateObject private var mpvController = MPVPlayerController()
    @StateObject private var trickplay = TrickplayController()
    @ObservedObject private var seriesMemory = SeriesPlaybackMemoryStore.shared
    @ViewState private var avPlayer: AVPlayer?
    @ViewState private var avTimeObserver: Any?
    @ViewState private var avEndObserver: NSObjectProtocol?
    @ViewState private var avFailedEndObserver: NSObjectProtocol?
    @ViewState private var avStatusObservation: NSKeyValueObservation?
    @ViewState private var avRate: Double = 1.0
    @ViewState private var avVolume: Double = 100.0
    @ViewState private var useAVPlayerMode: Bool = false

    @ViewState private var resolvedStream: ResolvedPlaybackStream?
    @ViewState private var fullDetailItem: EmbyItem?
    @ViewState private var selectedMediaSourceId: String?
    @ViewState private var isResolvingStream: Bool = true
    @ViewState private var streamError: String?

    @ViewState private var avIsPlaying: Bool = true
    @ViewState private var avDidReachEOF: Bool = false
    @ViewState private var externalCues: [SubtitleCue] = []
    @ViewState private var activeCueText: String = ""

    // Unified HUD Visibility (Apple TV / Infuse synchronized subtitle lift + AppKit geometric hover lock)
    @ViewState private var showHUD: Bool = true
    @ViewState private var manuallyHiddenWhilePaused: Bool = false
    @ViewState private var measuredPodTotalHeight: CGFloat = 112

    @ViewState private var isWindowFullscreen: Bool = false
    @ViewState private var enteredFullscreenInPlayer: Bool = false

    @ViewState private var activeIntroEndSeconds: Double? = nil
    @ViewState private var dismissedIntroSkip: Bool = false
    @ViewState private var didAutoSkipIntroThisEpisode: Bool = false
    @ViewState private var showUpNextPill: Bool = false
    @ViewState private var dismissedUpNextPrompt: Bool = false
    @ViewState private var resolvedEpisodeQueue: [EmbyItem] = []

    @ViewState private var showEpisodeDrawer: Bool = false
    @ViewState private var showSubtitleSearchDrawer: Bool = false
    @ViewState private var subtitleToastText: String? = nil
    @ViewState private var showPlaybackStats: Bool = UserDefaults.standard.object(forKey: "lutra_show_playback_stats") as? Bool ?? true
    @ViewState private var isHoldingFastForward: Bool = false
    @ViewState private var showVolumeToast: Bool = false
    @ViewState private var autoReconnectCount: Int = 0
    @ViewState private var isAutoReconnecting: Bool = false
    @ViewState private var preResolvedNextCache: (key: PreResolvedStreamCacheKey, detail: EmbyItem, stream: ResolvedPlaybackStream, resolvedAt: Date)? = nil
    @ViewState private var inFlightPreResolveNextId: String? = nil
    @ViewState private var preResolveGeneration: UInt64 = 0

    private var isPlaybackCompleted: Bool {
        let reachedEOF = useAVPlayerMode ? avDidReachEOF : mpvController.didReachEOF
        return reachedEOF && nextEpisodeInQueue == nil && streamError == nil && mpvController.playerError == nil && !isResolvingStream
    }

    @ViewState private var sessionLifecycle = PlayerSessionLifecycle()
    @ViewState private var sourceSwitchGate = SourceSwitchGate()
    @ViewState private var sourceSwitchTask: Task<Void, Never>? = nil
    @ViewState private var keyDownMonitor: Any?
    @ViewState private var keyUpMonitor: Any?
    @ViewState private var mouseMoveMonitor: Any?
    @ViewState private var scrollWheelMonitor: Any?
    @ViewState private var autoReconnectTask: Task<Void, Never>? = nil
    @ViewState private var preResolveTask: Task<Void, Never>? = nil
    @ViewState private var pendingMiniPlayerAfterFullscreenExit: Bool = false

    private let clock = InteractionClock()
    private let sleepBlocker = DisplaySleepBlocker()

    private var shouldPreventDisplaySleep: Bool {
        isCurrentlyPlaying && !mpvController.didReachEOF && streamError == nil && mpvController.playerError == nil
    }

    private var item: EmbyItem { fullDetailItem ?? request.item }

    private var availableSources: [EmbyMediaSource] {
        var merged: [EmbyMediaSource] = []
        var seen = Set<String>()
        for src in (resolvedStream?.allMediaSources ?? []) where seen.insert(src.Id).inserted {
            merged.append(src)
        }
        for src in (item.MediaSources ?? []) where seen.insert(src.Id).inserted {
            merged.append(src)
        }
        return merged
    }

    private var isCurrentlyPlaying: Bool {
        useAVPlayerMode ? avIsPlaying : mpvController.isPlaying
    }

    private var activeCurrentTime: Double {
        useAVPlayerMode ? (avPlayer?.currentTime().seconds ?? 0) : mpvController.accuratePlaybackTime
    }

    private var activeDurationSeconds: Double {
        if useAVPlayerMode,
           let d = avPlayer?.currentItem?.duration.seconds,
           d.isFinite && d > 0 {
            return d
        }
        return mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds
    }

    private var activeVolumePercentage: Double {
        useAVPlayerMode ? avVolume : mpvController.volume
    }

    private var effectiveEpisodeQueue: [EmbyItem] {
        !resolvedEpisodeQueue.isEmpty ? resolvedEpisodeQueue : request.episodeQueue
    }

    private var hasEpisodeList: Bool {
        effectiveEpisodeQueue.count > 1
    }

    private var isMovieCollectionQueue: Bool {
        effectiveEpisodeQueue.first?.isMovie == true
    }

    private var nextEpisodeInQueue: EmbyItem? {
        PlayerSessionLifecycle.nextEpisode(after: request.item, in: effectiveEpisodeQueue)
    }

    private var appleTVEpisodeSubtitle: String {
        if let s = item.ParentIndexNumber, let e = item.IndexNumber {
            return "S\(s) E\(e) · \(item.Name)"
        }
        if let code = item.episodeShortCode {
            return "\(code) · \(item.Name)"
        }
        return item.Name
    }

    private var activeSourceFileName: String {
        if let raw = resolvedStream?.mediaSource?.rawFileName, !raw.isEmpty {
            return raw
        }
        if let selId = selectedMediaSourceId,
           let match = availableSources.first(where: { $0.Id == selId }) {
            return match.rawFileName
        }
        return availableSources.first?.rawFileName ?? item.Name
    }

    /// Detects Intro / Opening bounds via per-series custom override, Emby 4.8+ MarkerType, or chapter title matching
    private var introChapterBounds: (start: Double, end: Double)? {
        if item.isEpisode,
           let customEnd = seriesMemory.profile(for: item.SeriesId, profileID: emby.activeProfileId)?.customIntroEndSeconds,
           customEnd >= 10 {
            return (0, customEnd)
        }

        if let embyChs = item.Chapters, !embyChs.isEmpty {
            var markerIntroStart: Double? = nil
            var markerIntroEnd: Double? = nil
            for ch in embyChs {
                let mt = (ch.MarkerType ?? "").lowercased()
                if mt == "introstart" {
                    markerIntroStart = ch.startSeconds
                } else if mt == "introend" {
                    markerIntroEnd = ch.startSeconds
                }
            }
            if let end = markerIntroEnd {
                let start = markerIntroStart ?? 0
                if end > start + 5 && end - start <= 260 {
                    return (start, end)
                }
            }
        }

        if !mpvController.chapters.isEmpty {
            let chs = mpvController.chapters
            for (i, ch) in chs.enumerated() {
                let lower = ch.title.lowercased()
                if lower.contains("intro") || lower.contains("opening") || lower == "op" || lower.contains("片头") {
                    let start = ch.timeSeconds
                    let end = (i + 1 < chs.count) ? chs[i + 1].timeSeconds : (start + 85)
                    if end > start + 12 && end - start <= 200 {
                        return (start, end)
                    }
                }
            }
        }
        if let embyChs = item.Chapters, !embyChs.isEmpty {
            for (i, ch) in embyChs.enumerated() {
                let lower = (ch.Name ?? "").lowercased()
                if lower.contains("intro") || lower.contains("opening") || lower == "op" || lower.contains("片头") {
                    let start = ch.startSeconds
                    let end: Double = (i + 1 < embyChs.count) ? embyChs[i + 1].startSeconds : (start + 85)
                    if end > start + 12 && end - start <= 200 {
                        return (start, end)
                    }
                }
            }
        }
        return nil
    }

    /// Detects Credits / Outro start timestamp for surfacing the "Next Episode / Next Movie" prompt early during ending credits
    private func resolvedOutroStartSeconds(totalDuration: Double) -> Double {
        guard totalDuration > 180 else { return max(totalDuration - 20, 0) }

        if item.isEpisode,
           let customLead = seriesMemory.profile(for: item.SeriesId, profileID: emby.activeProfileId)?.customOutroLeadSeconds,
           customLead >= 10, customLead < totalDuration * 0.45 {
            return totalDuration - customLead
        }

        if let embyChs = item.Chapters {
            if let creditsMarker = embyChs.first(where: { ($0.MarkerType ?? "").lowercased() == "creditsstart" }),
               creditsMarker.startSeconds > totalDuration * 0.55,
               creditsMarker.startSeconds < totalDuration - 5 {
                return creditsMarker.startSeconds
            }
            for ch in embyChs where ch.startSeconds > totalDuration * 0.62 && ch.startSeconds < totalDuration - 5 {
                let lower = (ch.Name ?? "").lowercased()
                if lower.contains("credits") || lower.contains("ending") || lower.contains("outro") || lower == "ed" || lower.contains("片尾") || lower.contains("预告") {
                    return ch.startSeconds
                }
            }
        }

        for ch in mpvController.chapters where ch.timeSeconds > totalDuration * 0.62 && ch.timeSeconds < totalDuration - 5 {
            let lower = ch.title.lowercased()
            if lower.contains("credits") || lower.contains("ending") || lower.contains("outro") || lower == "ed" || lower.contains("片尾") || lower.contains("预告") {
                return ch.timeSeconds
            }
        }

        return totalDuration - 20.0
    }

    var body: some View {
        GeometryReader { viewport in
            let vw = max(viewport.size.width, 320)
            let vh = max(viewport.size.height, 200)
            let isCompactMini = isMiniPlayerBinding || vw < 580
            let adaptivePodWidth = isCompactMini
                ? max(vw - 24, 336)
                : min(max(round(vw * 0.50), 540), 760)
            let isVideoReady = (useAVPlayerMode || mpvController.hasFirstFrame) &&
                streamError == nil && mpvController.playerError == nil
            let effectiveBottomPodVisible = showHUD && isVideoReady

            let idleSubtitleBottom: CGFloat = (isCompactMini ? 14 : (isWindowFullscreen ? 28 : 24)) +
                (isCompactMini ? 0 : CGFloat(mpvController.subtitleExtraLiftPt))
            let liftedSubtitleBottom: CGFloat = max(measuredPodTotalHeight + (isCompactMini ? 10 : 16), idleSubtitleBottom)
            let bottomSyncAnimation: Animation = effectiveBottomPodVisible
                ? .spring(response: 0.34, dampingFraction: 0.88)
                : .easeInOut(duration: 0.50)

            ZStack {
                // 1. Edge-to-Edge Black Backing & Video Surface
                Color.black
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !useAVPlayerMode {
                    MPVVideoSurface(controller: mpvController)
                        .equatable()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    PlayerCanvasInteractionOverlay(
                        onAttachView: { nsView in
                            clock.canvasNSView = nsView
                        },
                        onSingleClick: {
                            NSCursor.setHiddenUntilMouseMoves(false)
                            let now = CFAbsoluteTimeGetCurrent()
                            clock.lastActiveTime = now
                            if showEpisodeDrawer {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                                    showEpisodeDrawer = false
                                }
                            } else if showHUD {
                                if !isCurrentlyPlaying {
                                    manuallyHiddenWhilePaused = true
                                }
                                showHUD = false
                            } else {
                                manuallyHiddenWhilePaused = false
                                clock.hudShownAt = now
                                showHUD = true
                            }
                        },
                        onDoubleClick: {
                            toggleWindowFullscreen()
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let player = avPlayer {
                    AVKitVideoSurface(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // 2. Pre-Roll Startup Curtain
                let isPreRollActive = streamError == nil && mpvController.playerError == nil &&
                    (isResolvingStream || (!useAVPlayerMode && !mpvController.hasFirstFrame))
                if isPreRollActive {
                    StartupPreRollCurtain(
                        item: item,
                        emby: emby,
                        viewportSize: CGSize(width: vw, height: vh),
                        isResolvingStream: isResolvingStream,
                        timeline: mpvController.timeline
                    )
                    .frame(width: vw, height: vh)
                    .clipped()
                    .transition(.opacity)
                    .animation(.easeOut(duration: 0.48), value: isPreRollActive)
                    .allowsHitTesting(false)
                }

                // 3. Mid-Stream Buffering Indicator
                if !useAVPlayerMode && mpvController.hasFirstFrame && mpvController.isBuffering && streamError == nil {
                    MidPlaybackBufferBadge(timeline: mpvController.timeline)
                        .allowsHitTesting(false)
                }

                // 4. Top-Center Transient Pills (Hold-to-2x Speed · Scroll/Mute Volume · Subtitle/Frame Step · Silent Reconnect)
                if isHoldingFastForward || showVolumeToast || isAutoReconnecting || subtitleToastText != nil {
                    VStack(spacing: 8) {
                        if isAutoReconnecting {
                            HStack(spacing: 7) {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text("网络波动，正在自动重连...")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 15)
                            .padding(.vertical, 7.5)
                            .liquidGlassCapsule()
                            .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                        } else if let subMsg = subtitleToastText {
                            HStack(spacing: 7) {
                                Image(systemName: "captions.bubble.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                Text(subMsg)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 15)
                            .padding(.vertical, 7.5)
                            .frame(maxWidth: min(vw - 80, 460))
                            .liquidGlassCapsule()
                            .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                        } else if isHoldingFastForward {
                            HStack(spacing: 6) {
                                Text(String(format: "%.1fx", useAVPlayerMode ? avRate : mpvController.playbackSpeed))
                                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                Image(systemName: "forward.fill")
                                    .font(.system(size: 10.5, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule()
                            .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                        } else if showVolumeToast {
                            let volInt = Int(round(activeVolumePercentage))
                            let icon = volInt <= 1 ? "speaker.slash.fill" : (volInt < 45 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
                            HStack(spacing: 7) {
                                Image(systemName: icon)
                                    .font(.system(size: 12, weight: .semibold))
                                Text("\(volInt)%")
                                    .font(.system(size: 12.5, weight: .bold, design: .rounded).monospacedDigit())
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule()
                            .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                        }

                        Spacer()
                    }
                    .padding(.top, isCompactMini ? 16 : (isWindowFullscreen ? 50 : 38))
                    .frame(width: vw, height: vh)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                // 5. Error Recovery Card
                if !isAutoReconnecting, let err = streamError ?? mpvController.playerError {
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.85))
                        Text(err)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                        HStack(spacing: 12) {
                            Button {
                                Task { await prepareAndStartPlayback(preserveCurrentPosition: true) }
                            } label: {
                                Text("重新加载")
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                                    .background(Color.white, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                closeAndSyncProgress()
                            } label: {
                                Text("返回详情")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                                    .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: min(vw - 80, 520))
                    .liquidGlassRounded(cornerRadius: 24)
                }

                // 6. Contextual Bottom-Right Single Action Anchor (Skip Intro OR Next Episode / Next Movie)
                if streamError == nil && mpvController.playerError == nil {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            contextualBottomRightAction
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named("PlayerRootSpace"))
                                } action: { rect in
                                    clock.contextActionFrame = rect
                                }
                        }
                        .padding(.trailing, 34)
                        .padding(.bottom, effectiveBottomPodVisible ? (measuredPodTotalHeight + 16) : 84)
                        .animation(bottomSyncAnimation, value: effectiveBottomPodVisible)
                    }
                    .frame(width: vw, height: vh)
                }

                // 5B. Playback Completion Overlay (when movie or final episode finishes with no next item)
                if isPlaybackCompleted {
                    VStack(spacing: 16) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.white.opacity(0.92))

                        VStack(spacing: 5) {
                            Text(item.isEpisode ? "本季已全部看完" : "播放完成")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(.white)
                            Text(item.isEpisode ? appleTVEpisodeSubtitle : item.Name)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }

                        HStack(spacing: 12) {
                            Button {
                                Task { await prepareAndStartPlayback(preserveCurrentPosition: false, forceStartFromBeginning: true) }
                            } label: {
                                Text("重新播放")
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                                    .background(Color.white, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                closeAndSyncProgress()
                            } label: {
                                Text("返回详情")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                                    .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: min(vw - 80, 440))
                    .liquidGlassRounded(cornerRadius: 24)
                    .shadow(color: .black.opacity(0.5), radius: 22, y: 10)
                }

                // 6B. Native SwiftUI Dual-Slot Subtitle Layer
                if streamError == nil && mpvController.playerError == nil {
                    VStack(spacing: 0) {
                        AppleTVTopAnnotationSubtitleOverlay(
                            subtitleState: mpvController.subtitleState,
                            scale: mpvController.subtitleScale,
                            viewportHeight: vh
                        )
                        .padding(.horizontal, max(round(vw * 0.12), 64))
                        .padding(.top, isCompactMini ? 16 : (showHUD ? (isWindowFullscreen ? 104 : 92) : (isWindowFullscreen ? 42 : 32)))
                        .animation(.easeOut(duration: 0.28), value: showHUD)

                        Spacer(minLength: 0)

                        AppleTVSubtitleOverlay(
                            subtitleState: mpvController.subtitleState,
                            avFallbackText: useAVPlayerMode ? activeCueText : nil,
                            scale: mpvController.subtitleScale,
                            viewportHeight: vh
                        )
                        .padding(.horizontal, max(round(vw * 0.08), 48))
                        .padding(.bottom, effectiveBottomPodVisible ? liftedSubtitleBottom : idleSubtitleBottom)
                        .animation(bottomSyncAnimation, value: effectiveBottomPodVisible)
                        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: mpvController.subtitleExtraLiftPt)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }

                // 7. Floating Right-Side Drawers (Episode/Collection Picker OR Online Subtitle Search)
                if showSubtitleSearchDrawer && !isCompactMini {
                    HStack {
                        Spacer()
                        OnlineSubtitleSearchPanel(
                            item: item,
                            rawSourceFileName: activeSourceFileName,
                            targetDurationSeconds: mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds,
                            emby: emby,
                            mpvController: useAVPlayerMode ? nil : mpvController,
                            panelWidth: min(max(vw * 0.34, 368), 424),
                            maxPanelHeight: max(min(vh - measuredPodTotalHeight - 132, 540), 300),
                            onSubtitleDownloaded: { saved, localURL, utf8Content in
                                applyDownloadedSubtitle(saved: saved, localURL: localURL, utf8Content: utf8Content)
                            },
                            onClose: {
                                NSApplication.shared.keyWindow?.makeFirstResponder(nil)
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                                    showSubtitleSearchDrawer = false
                                }
                            }
                        )
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .named("PlayerRootSpace"))
                        } action: { rect in
                            clock.drawerFrame = rect
                        }
                        .padding(.trailing, 34)
                        .padding(.top, isWindowFullscreen ? 112 : 100)
                        .padding(.bottom, measuredPodTotalHeight + 14)
                    }
                    .frame(width: vw, height: vh)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if showEpisodeDrawer && hasEpisodeList {
                    HStack {
                        Spacer()
                        EpisodeQuickDrawer(
                            episodes: effectiveEpisodeQueue,
                            currentEpisodeId: item.Id,
                            emby: emby,
                            onSelectEpisode: { chosenEp in
                                showEpisodeDrawer = false
                                if chosenEp.Id != item.Id {
                                    switchToEpisode(chosenEp)
                                }
                            },
                            onClose: {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                                    showEpisodeDrawer = false
                                }
                            }
                        )
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .named("PlayerRootSpace"))
                        } action: { rect in
                            clock.drawerFrame = rect
                        }
                        .padding(.trailing, 34)
                        .padding(.top, isWindowFullscreen ? 112 : 100)
                        .padding(.bottom, measuredPodTotalHeight + 14)
                    }
                    .frame(width: vw, height: vh)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                // 8. Unified Apple TV / Infuse HUD (Top Bar + Natural Bottom-Anchored Control Pod)
                VStack(spacing: 0) {
                    topOverlayBar(
                        isInfoCardVisible: showHUD && isVideoReady && showPlaybackStats && !isCompactMini,
                        isCompactMini: isCompactMini
                    )
                    .opacity(showHUD ? 1.0 : 0.0)
                    .offset(y: showHUD ? 0 : -6)
                    .allowsHitTesting(showHUD)
                    .animation(
                        showHUD ? .easeOut(duration: 0.32) : .easeInOut(duration: 0.50),
                        value: showHUD
                    )

                    Spacer(minLength: 0)

                    if !useAVPlayerMode {
                        AppleTVFloatingControlPod(
                            podWidth: adaptivePodWidth,
                            bottomMargin: isCompactMini ? 12 : (isWindowFullscreen ? 26 : 22),
                            isMiniPlayer: isMiniPlayerBinding,
                            controller: mpvController,
                            timeline: mpvController.timeline,
                            trickplay: trickplay,
                            availableSources: availableSources,
                            selectedMediaSourceId: selectedMediaSourceId ?? resolvedStream?.mediaSource?.Id,
                            fallbackDuration: item.durationSeconds,
                            profileID: emby.activeProfileId,
                            seriesId: item.isEpisode ? item.SeriesId : nil,
                            seriesProfile: item.isEpisode ? seriesMemory.profile(for: item.SeriesId, profileID: emby.activeProfileId) : nil,
                            hasEpisodeList: hasEpisodeList,
                            isMovieCollectionQueue: isMovieCollectionQueue,
                            showEpisodeDrawer: $showEpisodeDrawer,
                            showPlaybackStats: $showPlaybackStats,
                            preMuteVolumeProvider: { clock.preMuteVolume },
                            onSavePreMuteVolume: { clock.preMuteVolume = $0 },
                            onScrubberDragActiveChanged: { active in
                                clock.isDraggingScrubber = active
                                clock.lastActiveTime = CFAbsoluteTimeGetCurrent()
                            },
                            onVolumeDragActiveChanged: { active in
                                clock.isDraggingVolume = active
                                clock.lastActiveTime = CFAbsoluteTimeGetCurrent()
                            },
                            onCardFrameChanged: { frameInRoot in
                                clock.bottomPodFrame = frameInRoot
                            },
                            onUserInteract: { wakeFullHUD() },
                            onToggleMiniPlayer: { toggleMiniPlayerMode() },
                            onSelectMediaSource: { newSourceId in
                                guard newSourceId != (selectedMediaSourceId ?? resolvedStream?.mediaSource?.Id) else { return }
                                sourceSwitchTask?.cancel()
                                sourceSwitchTask = Task { await switchMediaSourceSafely(to: newSourceId) }
                            },
                            onOpenOnlineSubtitleSearch: { openOnlineSubtitleDrawer() },
                            onPickLocalSubtitle: { pickLocalSubtitleFile() },
                            onShowSubtitleToast: { msg in triggerSubtitleLoadedToast(msg) }
                        )
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { newHeight in
                            if newHeight > 40 && abs(measuredPodTotalHeight - newHeight) > 0.5 {
                                measuredPodTotalHeight = newHeight
                            }
                        }
                        .opacity(effectiveBottomPodVisible ? 1.0 : 0.0)
                        .offset(y: effectiveBottomPodVisible ? 0 : 10)
                        .allowsHitTesting(effectiveBottomPodVisible)
                        .animation(bottomSyncAnimation, value: effectiveBottomPodVisible)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .coordinateSpace(name: "PlayerRootSpace")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .onChange(of: showHUD) { _, vis in
                mpvController.setTelemetryVisible(vis)
                setWindowTrafficLightsVisible(vis, animated: true)
            }
            .onChange(of: showEpisodeDrawer) { _, open in
                if open { showSubtitleSearchDrawer = false }
            }
            .onChange(of: showPlaybackStats) { _, visible in
                UserDefaults.standard.set(visible, forKey: "lutra_show_playback_stats")
            }
            .onChange(of: mpvController.chapters) { _, newChs in
                trickplay.updateChapters(item: item, mpvChapters: newChs, emby: emby)
            }
            .onChange(of: mpvController.subtitleDelay) { _, newDelay in
                if item.isEpisode, let sid = item.SeriesId {
                    seriesMemory.update(for: sid, profileID: emby.activeProfileId) { $0.subtitleDelaySeconds = newDelay }
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: mpvController.hasFirstFrame) { _, ready in
            if ready {
                autoReconnectCount = 0
                isAutoReconnecting = false
                let now = CFAbsoluteTimeGetCurrent()
                clock.hudShownAt = now
                clock.lastActiveTime = now
                manuallyHiddenWhilePaused = false
                showHUD = true
            }
        }
        .onChange(of: isCurrentlyPlaying) { _, playing in
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)
            let curPos = activeCurrentTime
            let dur = activeDurationSeconds
            let rate = useAVPlayerMode ? avRate : mpvController.playbackSpeed
            NowPlayingManager.shared.updateProgress(duration: dur, elapsed: curPos, rate: rate, isPlaying: playing)
            if !playing {
                manuallyHiddenWhilePaused = false
                wakeFullHUD()
            } else {
                manuallyHiddenWhilePaused = false
                clock.lastActiveTime = CFAbsoluteTimeGetCurrent()
            }
        }
        .onChange(of: mpvController.playerError) { _, newErr in
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)
            guard let newErr, !newErr.isEmpty else { return }
            if mpvController.accuratePlaybackTime > 3 && autoReconnectCount < 2 {
                autoReconnectCount += 1
                isAutoReconnecting = true
                mpvController.playerError = nil
                autoReconnectTask?.cancel()
                autoReconnectTask = Task {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    await prepareAndStartPlayback(preserveCurrentPosition: true)
                    if streamError != nil {
                        isAutoReconnecting = false
                    }
                }
            } else {
                isAutoReconnecting = false
            }
        }
        .onChange(of: streamError != nil) { _, _ in
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            clock.isMenuOpen = true
            mpvController.setMenuTrackingActive(true)
            wakeFullHUD()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            restoreHoldFastForwardIfActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            restoreHoldFastForwardIfActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard pendingMiniPlayerAfterFullscreenExit,
                  let win = note.object as? NSWindow else { return }
            pendingMiniPlayerAfterFullscreenExit = false
            isMiniPlayerBinding = true
            MiniPlayerWindowCoordinator.enterMiniPlayer(window: win)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            clock.isMenuOpen = false
            mpvController.setMenuTrackingActive(false)
            clock.lastActiveTime = CFAbsoluteTimeGetCurrent()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isWindowFullscreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isWindowFullscreen = false
            enteredFullscreenInPlayer = false
            setWindowTrafficLightsVisible(showHUD, animated: false)
        }
        .task {
            MiniPlayerWindowCoordinator.isPlayerViewActive = true
            MiniPlayerWindowCoordinator.isTransitioningEpisode = false
            ImagePipeline.shared.trimMemoryCache()
            isWindowFullscreen = NSApplication.shared.keyWindow?.styleMask.contains(.fullScreen) == true
            selectedMediaSourceId = request.mediaSourceId
            useAVPlayerMode = (emby.enginePreference == .nativeAVKit)
            let savedVol = UserDefaults.standard.object(forKey: "emby_player_volume") as? Double ?? 100.0
            avVolume = min(max(savedVol, 0), 100)
            clock.preMuteVolume = max(mpvController.volume, 50)
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)

            let rememberedSeriesProfile = request.item.isEpisode ? seriesMemory.profile(for: request.item.SeriesId, profileID: emby.activeProfileId) : nil
            if let initialSpd = request.inheritedSpeed ?? rememberedSeriesProfile?.preferredSpeed,
               abs(initialSpd - 1.0) > 0.01 {
                avRate = initialSpd
                mpvController.setSpeed(initialSpd)
            }
            if let rememberedDelay = rememberedSeriesProfile?.subtitleDelaySeconds,
               abs(rememberedDelay) >= 0.05 {
                mpvController.setSubtitleDelay(rememberedDelay)
            }

            mpvController.onPeriodicProgressTick = { pos, paused in
                handlePlaybackTick(seconds: pos, paused: paused)
            }

            installKeyboardShortcuts()
            Task { await hydrateEpisodeQueueIfNeeded() }
            await prepareAndStartPlayback()
            await autoHideLoop()
        }
        .onChange(of: mpvController.didReachEOF) { _, reached in
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)
            guard reached, !useAVPlayerMode else { return }
            if let nextEp = nextEpisodeInQueue {
                switchToEpisode(nextEp)
            }
        }
        .onDisappear {
            MiniPlayerWindowCoordinator.isPlayerViewActive = false
            sleepBlocker.release()
            NSCursor.setHiddenUntilMouseMoves(false)
            if !MiniPlayerWindowCoordinator.isTransitioningEpisode {
                if isMiniPlayerBinding, let win = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first {
                    isMiniPlayerBinding = false
                    MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: false, restoreTrafficLightsVisible: true)
                } else {
                    setWindowTrafficLightsVisible(true, animated: false)
                }
            }
            removeKeyboardShortcuts()
            teardownEngines()
        }
    }

    private func setWindowTrafficLightsVisible(_ visible: Bool, animated: Bool) {
        guard let win = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first,
              !win.styleMask.contains(.fullScreen) else { return }
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        if isMiniPlayerBinding {
            for type in types {
                win.standardWindowButton(type)?.alphaValue = 0.0
                win.standardWindowButton(type)?.isHidden = true
            }
            return
        }
        for type in types {
            guard let btn = win.standardWindowButton(type) else { continue }
            btn.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = visible ? 0.36 : 0.68
                    btn.animator().alphaValue = visible ? 1.0 : 0.0
                }
            } else {
                btn.alphaValue = visible ? 1.0 : 0.0
            }
        }
    }

    // MARK: - Top Bar: Left Back + Title | Top-Right 3-Tier Floating Playback Info Card

    private func topOverlayBar(isInfoCardVisible: Bool, isCompactMini: Bool) -> some View {
        HStack(alignment: .top, spacing: 16) {
            HStack(alignment: .center, spacing: isCompactMini ? 10 : 14) {
                Button {
                    closeAndSyncProgress()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: isCompactMini ? 12.5 : 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: isCompactMini ? 32 : 38, height: isCompactMini ? 32 : 38)
                        .liquidGlassCircle(interactive: true)
                }
                .buttonStyle(.plain)
                .help("返回")

                VStack(alignment: .leading, spacing: 2.5) {
                    if item.isEpisode {
                        if !isCompactMini {
                            Text(item.displayTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                        }

                        Text(appleTVEpisodeSubtitle)
                            .font(.system(size: isCompactMini ? 13.5 : 15.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.Name)
                                .font(.system(size: isCompactMini ? 14 : 16, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            if !isCompactMini, let year = item.ProductionYear {
                                Text(String(year))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.58))
                            }
                        }
                    }
                }
                .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("PlayerRootSpace"))
            } action: { rect in
                clock.topLeftFrame = rect
            }

            Spacer(minLength: 12)

            if !isCompactMini && isInfoCardVisible {
                TopRightPlaybackInfoCard(
                    sourceFileName: activeSourceFileName,
                    modeDescription: resolvedStream?.modeDescription ?? "Direct Play",
                    specBadges: mpvController.videoSpecBadges,
                    timeline: mpvController.timeline
                )
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named("PlayerRootSpace"))
                } action: { rect in
                    clock.topRightFrame = rect
                }
                .transition(.opacity.combined(with: .offset(y: -6)))
                .animation(.easeOut(duration: 0.28), value: isInfoCardVisible)
            }
        }
        .padding(.horizontal, isCompactMini ? 16 : (isWindowFullscreen ? 38 : 34))
        .padding(.top, isCompactMini ? 14 : (isWindowFullscreen ? 52 : 48))
        .padding(.bottom, isCompactMini ? 12 : 22)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.56), .black.opacity(0.18), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
    }

    // MARK: - Single Bottom-Right Contextual Action Anchor

    @ViewBuilder
    private var contextualBottomRightAction: some View {
        if showUpNextPill && !dismissedUpNextPrompt, let nextEp = nextEpisodeInQueue {
            let prefixLabel = nextEp.isMovie ? "下一部" : "下一集"
            HStack(spacing: 10) {
                Button {
                    switchToEpisode(nextEp)
                } label: {
                    HStack(spacing: 10) {
                        CachedRemoteImage(url: emby.wideCardURL(for: nextEp, maxWidth: 240), maxPixelSize: 240) {
                            RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12))
                        }
                        .frame(width: 54, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                        Text("\(prefixLabel) · \(nextEp.episodeShortCode ?? nextEp.Name)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()
                    .frame(height: 16)
                    .opacity(0.3)

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        dismissedUpNextPrompt = true
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .padding(.vertical, 7)
            .liquidGlassCapsule(interactive: true)
            .shadow(color: .black.opacity(0.45), radius: 14, y: 5)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        } else if let introEnd = activeIntroEndSeconds, !dismissedIntroSkip {
            Button {
                wakeFullHUD()
                if useAVPlayerMode, let p = avPlayer {
                    p.seek(to: CMTime(seconds: introEnd, preferredTimescale: 600))
                } else {
                    mpvController.seekAbsolute(to: introEnd)
                }
                dismissedIntroSkip = true
            } label: {
                HStack(spacing: 6) {
                    Text("跳过片头")
                        .font(.system(size: 13, weight: .bold))
                    Image(systemName: "forward.fill")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 16)
                .padding(.vertical, 8.5)
                .background(Color.white.opacity(0.95), in: Capsule())
            }
            .buttonStyle(.plain)
            .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    // MARK: - Stream Startup, Track Mapping & Cross-Episode Preference Inheritance

    private func switchMediaSourceSafely(to newSourceId: String) async {
        let capturedStamp = emby.currentStamp()
        let currentPos = activeCurrentTime
        let oldDuration = activeDurationSeconds
        let currentItemSnapshot = item
        let ticket = sourceSwitchGate.begin(
            itemId: currentItemSnapshot.Id,
            sessionGeneration: sessionLifecycle.sessionGeneration,
            stamp: capturedStamp
        )
        let candidate = await emby.resolvePlaybackStream(
            for: currentItemSnapshot,
            preferredMediaSourceId: newSourceId,
            useUniversalEngine: !useAVPlayerMode,
            audioStreamIndex: request.preferredAudioStreamIndex,
            subtitleStreamIndex: request.preferredSubtitleStreamIndex,
            requireConfirmedSource: true
        )
        guard !Task.isCancelled,
              sourceSwitchGate.isValid(
                ticket,
                currentItemId: item.Id,
                currentSessionGeneration: sessionLifecycle.sessionGeneration,
                currentStamp: emby.currentStamp()
              ) else { return }
        guard let candidate, candidate.mediaSource?.Id == newSourceId else {
            sourceSwitchTask = nil
            triggerSubtitleLoadedToast("所选片源当前不可用，已保持原版本")
            return
        }
        let newDuration = candidate.mediaSource?.RunTimeTicks.map { Double($0) / 10_000_000.0 } ?? oldDuration
        let posPolicy = MediaVersionSwitchPolicy.resolvePosition(
            currentSeconds: currentPos,
            oldDuration: oldDuration,
            newDuration: newDuration
        )
        selectedMediaSourceId = newSourceId
        if let notice = posPolicy.noticeMessage {
            triggerSubtitleLoadedToast(notice)
        }
        // Detach this completed resolution task before entering prepareAndStartPlayback so it never cancels itself.
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        await prepareAndStartPlayback(
            preserveCurrentPosition: true,
            preResolvedOverride: candidate,
            explicitStartSeconds: posPolicy.targetSeconds
        )
    }

    private func prepareAndStartPlayback(
        preserveCurrentPosition: Bool = false,
        forceStartFromBeginning: Bool = false,
        preResolvedOverride: ResolvedPlaybackStream? = nil,
        explicitStartSeconds: Double? = nil
    ) async {
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        let previousDidStart = sessionLifecycle.consumeStopEligibility()
        let previousStamp = sessionLifecycle.sessionStamp
        let previousItemId = item.Id
        let previousMsId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let previousPsId = resolvedStream?.playSessionId
        let previousPos = activeCurrentTime
        let previousDuration = activeDurationSeconds

        let capturedStamp = emby.currentStamp()
        guard let sessionGen = sessionLifecycle.beginTransition() else { return }
        isResolvingStream = true
        streamError = nil
        mpvController.playerError = nil
        avDidReachEOF = false
        dismissedUpNextPrompt = false
        dismissedIntroSkip = false
        activeIntroEndSeconds = nil
        showUpNextPill = false

        // Settle /Stopped for the previous playSessionId in an independent task so outer cancellation cannot drop it.
        if previousDidStart {
            let stopTicks = Int64(max(previousPos, 0) * 10_000_000)
            let stopSent = await Task { @MainActor in
                await emby.reportPlaybackStopped(
                    itemId: previousItemId,
                    mediaSourceId: previousMsId,
                    playSessionId: previousPsId,
                    positionTicks: stopTicks,
                    stamp: previousStamp
                )
            }.value
            if !stopSent {
                DiagnosticsLogger.shared.record(
                    category: "playback",
                    route: "/Sessions/Playing/Stopped",
                    outcome: "switch-stop-failed",
                    isError: true
                )
            }
            guard sessionLifecycle.isCurrent(sessionGen),
                  capturedStamp == nil || emby.isCurrent(capturedStamp!) else { return }
        }

        let activeGen = sessionLifecycle.beginSession(stamp: capturedStamp)

        if !preserveCurrentPosition, fullDetailItem == nil, let preDetail = request.preResolvedDetail {
            self.fullDetailItem = preDetail
        } else if fullDetailItem == nil && request.item.MediaSources == nil {
            if let det = await emby.fetchItemDetail(itemId: request.item.Id) {
                guard sessionLifecycle.isCurrent(activeGen) else { return }
                self.fullDetailItem = det
            }
        }
        guard sessionLifecycle.isCurrent(activeGen) else { return }

        // Apply per-series remembered multi-version video quality spec if user hasn't locked a specific MediaSourceId
        if self.selectedMediaSourceId == nil, let sources = item.MediaSources, !sources.isEmpty {
            let rememberedSig = item.isEpisode ? seriesMemory.profile(for: item.SeriesId, profileID: emby.activeProfileId)?.preferredVideoSpecSignature : nil
            let chosen = EmbyMediaSource.preferredSource(in: sources, matchingSignature: rememberedSig) ?? sources[0]
            self.selectedMediaSourceId = chosen.Id
        }

        let currentPos = activeCurrentTime
        let liveItem = emby.overlayLiveUserData(on: item)
        let normalResumeTarget: Double = emby.isEffectivelyPlayed(liveItem) ? 0 : max(liveItem.resumeSeconds - 2.0, 0)
        var switchPolicyNotice: String? = nil
        let provisionalResumeTarget: Double = {
            if forceStartFromBeginning {
                return 0
            }
            if let explicitStartSeconds {
                return max(explicitStartSeconds, 0)
            }
            if preserveCurrentPosition && currentPos > 3 {
                return currentPos
            }
            if request.startFromBeginning {
                return 0
            }
            return normalResumeTarget
        }()

        cleanupAVPlayer()

        let preStreamMatch: ResolvedPlaybackStream? = {
            if let preResolvedOverride { return preResolvedOverride }
            guard !preserveCurrentPosition, !forceStartFromBeginning, let pre = request.preResolvedStream else { return nil }
            if selectedMediaSourceId == nil || selectedMediaSourceId == pre.mediaSource?.Id {
                return pre
            }
            return nil
        }()

        let resolvedOpt: ResolvedPlaybackStream?
        if let preStreamMatch {
            resolvedOpt = preStreamMatch
        } else {
            let mustConfirm = preserveCurrentPosition || explicitStartSeconds != nil || request.mediaSourceId != nil
            resolvedOpt = await emby.resolvePlaybackStream(
                for: item,
                preferredMediaSourceId: selectedMediaSourceId,
                useUniversalEngine: !useAVPlayerMode,
                audioStreamIndex: request.preferredAudioStreamIndex,
                subtitleStreamIndex: request.preferredSubtitleStreamIndex,
                requireConfirmedSource: mustConfirm
            )
        }
        guard sessionLifecycle.isCurrent(activeGen) else { return }

        guard let resolved = resolvedOpt else {
            streamError = "无法解析视频流地址，请检查网络或服务器状态"
            isResolvingStream = false
            return
        }

        let resumeTarget: Double
        if preserveCurrentPosition && explicitStartSeconds == nil && !forceStartFromBeginning {
            let newDuration = resolved.mediaSource?.RunTimeTicks.map { Double($0) / 10_000_000.0 } ?? previousDuration
            let posPolicy = MediaVersionSwitchPolicy.resolvePosition(
                currentSeconds: provisionalResumeTarget,
                oldDuration: previousDuration,
                newDuration: newDuration
            )
            resumeTarget = posPolicy.targetSeconds
            switchPolicyNotice = posPolicy.noticeMessage
        } else {
            resumeTarget = provisionalResumeTarget
        }
        if let switchPolicyNotice {
            triggerSubtitleLoadedToast(switchPolicyNotice)
        }

        preResolveGeneration &+= 1
        self.preResolvedNextCache = nil
        self.inFlightPreResolveNextId = nil

        self.resolvedStream = resolved
        if self.selectedMediaSourceId == nil {
            self.selectedMediaSourceId = resolved.mediaSource?.Id
        }
        isResolvingStream = false
        didAutoSkipIntroThisEpisode = false

        trickplay.configure(
            item: item,
            mediaSourceId: resolved.mediaSource?.Id,
            mpvChapters: mpvController.chapters,
            emby: emby
        )

        if useAVPlayerMode {
            mpvController.playerError = nil
            mpvController.setPaused(true)
            await startAVPlayer(resolved: resolved, resumeSeconds: resumeTarget, sessionGeneration: activeGen)
            guard sessionLifecycle.isCurrent(activeGen) else { return }
        } else {
            let activeSource = resolved.mediaSource
            let allStreams = activeSource?.MediaStreams ?? item.MediaStreams ?? []
            let audioStreams = allStreams.filter { $0.Type == "Audio" }
            let embeddedSubStreams = allStreams.filter { $0.Type == "Subtitle" && $0.IsExternal != true }
            let externalSubStreams = allStreams.filter { $0.Type == "Subtitle" && $0.IsExternal == true }
            let rememberedSeries = item.isEpisode ? seriesMemory.profile(for: item.SeriesId, profileID: emby.activeProfileId) : nil
            let effectiveAudioLang = request.inheritedAudioLang ?? rememberedSeries?.preferredAudioLang
            let effectiveSubLang = request.inheritedSubLang ?? rememberedSeries?.preferredSubLang

            let preferredAudioOrd: Int? = {
                if let wantedIdx = request.preferredAudioStreamIndex,
                   let pos = audioStreams.firstIndex(where: { $0.Index == wantedIdx }) {
                    return pos + 1
                }
                if let lang = effectiveAudioLang, !lang.isEmpty,
                   let pos = audioStreams.firstIndex(where: { ($0.Language ?? "").localizedCaseInsensitiveContains(lang) }) {
                    return pos + 1
                }
                return nil
            }()

            let rememberedSubOff = request.inheritedSubDisabled || (rememberedSeries?.isSubDisabled == true)
            let effectiveSubOff = (request.preferredSubtitleStreamIndex == -1) ||
                (request.preferredSubtitleStreamIndex == nil && request.preferredLocalSubtitlePath == nil && rememberedSubOff)

            let savedOnlineSubs = OnlineSubtitleService.shared.savedSubtitles(for: item.Id, profileID: emby.activeProfileId)
            let prechosenLocalPath = request.preferredLocalSubtitlePath
            let hasAutoSelectedSavedSub = !effectiveSubOff && (
                prechosenLocalPath != nil ||
                (request.preferredSubtitleStreamIndex == nil && savedOnlineSubs.contains(where: \.isSelectedDefault))
            )

            var externalSubsToAttach: [ExternalServerSubtitle] = []
            for saved in savedOnlineSubs {
                guard let localURL = OnlineSubtitleService.shared.localFileURL(for: saved, itemId: item.Id, profileID: emby.activeProfileId) else { continue }
                let path = localURL.path
                let shouldSelect: Bool = {
                    guard !effectiveSubOff else { return false }
                    if let prechosenLocalPath { return prechosenLocalPath == path }
                    return request.preferredSubtitleStreamIndex == nil && saved.isSelectedDefault
                }()
                externalSubsToAttach.append(ExternalServerSubtitle(
                    url: path,
                    title: saved.displayTitle,
                    lang: saved.langCode,
                    autoSelect: shouldSelect
                ))
            }

            if let ms = activeSource {
                let candidateExternalSubs: [(stream: EmbyMediaStream, url: URL)] = externalSubStreams.compactMap { sub in
                    guard let subURL = emby.externalSubtitleURL(itemId: item.Id, mediaSourceId: ms.Id, stream: sub) else { return nil }
                    return (sub, subURL)
                }
                let bestExternalIdx: Int? = {
                    if request.preferredSubtitleStreamIndex != nil { return nil }
                    return SubtitleSelectionPolicy.bestExternalSubtitleIndex(
                        trackLanguages: candidateExternalSubs.map { $0.stream.Language },
                        preferSubDisabled: effectiveSubOff,
                        hasSavedLocalSubtitle: hasAutoSelectedSavedSub,
                        preferredSubLang: effectiveSubLang
                    )
                }()
                for (idx, entry) in candidateExternalSubs.enumerated() {
                    let sub = entry.stream
                    let shouldAutoSelect: Bool = {
                        if let wanted = request.preferredSubtitleStreamIndex {
                            return !effectiveSubOff && !hasAutoSelectedSavedSub && wanted == sub.Index
                        }
                        return idx == bestExternalIdx
                    }()
                    externalSubsToAttach.append(ExternalServerSubtitle(
                        url: entry.url.absoluteString,
                        title: sub.readableTitle,
                        lang: sub.Language ?? "chi",
                        autoSelect: shouldAutoSelect
                    ))
                }
            }

            let preferredEmbeddedSubOrd: Int? = {
                if effectiveSubOff { return 0 }
                if hasAutoSelectedSavedSub { return nil }
                if let wantedIdx = request.preferredSubtitleStreamIndex,
                   let pos = embeddedSubStreams.firstIndex(where: { $0.Index == wantedIdx }) {
                    return pos + 1
                }
                if let subLang = effectiveSubLang, !subLang.isEmpty,
                   let pos = embeddedSubStreams.firstIndex(where: { ($0.Language ?? "").localizedCaseInsensitiveContains(subLang) }) {
                    return pos + 1
                }
                return nil
            }()

            mpvController.loadStream(
                url: resolved.url,
                headers: resolved.headers,
                proxyURL: resolved.proxyURL,
                startSeconds: resumeTarget,
                externalSubtitles: externalSubsToAttach,
                preferredAudioOrdinal: preferredAudioOrd,
                preferredEmbeddedSubOrdinal: preferredEmbeddedSubOrd
            )
        }

        let startTicks = Int64(resumeTarget * 10_000_000)
        sessionLifecycle.markStartInFlight()

        // Register Cmd+Q safe termination flush hook (uses accuratePlaybackTime even when HUD is hidden!)
        let capturedItem = item
        let capturedMsId = resolved.mediaSource?.Id ?? selectedMediaSourceId
        let capturedPsId = resolved.playSessionId
        let isAV = useAVPlayerMode
        let capturedAV = avPlayer
        let mpvRef = mpvController
        let lifecycleRef = sessionLifecycle
        emby.activeSessionHook = EmbyService.ActivePlaybackSessionHook(
            item: capturedItem,
            mediaSourceId: capturedMsId,
            playSessionId: capturedPsId,
            stamp: capturedStamp,
            playMethod: resolved.playMethod,
            hasReportedStart: { lifecycleRef.hasReportedStart || lifecycleRef.startPendingOrSent },
            currentPositionProvider: { [weak mpvRef, weak capturedAV] in
                let pos = isAV ? (capturedAV?.currentTime().seconds ?? 0) : (mpvRef?.accuratePlaybackTime ?? 0)
                let dur = (mpvRef?.timeline.duration ?? 0) > 0 ? (mpvRef?.timeline.duration ?? 0) : capturedItem.durationSeconds
                return (pos, dur)
            },
            pauseForBackground: { [weak mpvRef, weak capturedAV] in
                if isAV { capturedAV?.pause() } else { mpvRef?.setPaused(true) }
            },
            engineShutdown: { [weak mpvRef, weak capturedAV] in
                capturedAV?.pause()
                mpvRef?.shutdown()
            }
        )

        let npSubtitle: String? = {
            if item.isEpisode {
                if let code = item.episodeShortCode { return "\(item.displayTitle) · \(code)" }
                return item.displayTitle
            }
            return item.ProductionYear.map(String.init)
        }()
        let hasNext = (nextEpisodeInQueue != nil)
        NowPlayingManager.shared.activate(
            title: item.Name,
            subtitle: npSubtitle,
            artworkURL: emby.posterURL(for: item, maxWidth: 600),
            duration: item.durationSeconds,
            elapsed: resumeTarget,
            rate: useAVPlayerMode ? avRate : mpvController.playbackSpeed,
            isPlaying: true,
            handlers: NowPlayingManager.Handlers(
                onPlay: {
                    if isAV { capturedAV?.play() } else { mpvRef.setPaused(false) }
                },
                onPause: {
                    if isAV { capturedAV?.pause() } else { mpvRef.setPaused(true) }
                },
                onTogglePlayPause: {
                    if isAV {
                        if (capturedAV?.rate ?? 0) > 0 { capturedAV?.pause() } else { capturedAV?.play() }
                    } else {
                        mpvRef.togglePlayPause()
                    }
                },
                onSkipForward: { delta in
                    if isAV, let p = capturedAV {
                        p.seek(to: CMTime(seconds: p.currentTime().seconds + delta, preferredTimescale: 600))
                    } else {
                        mpvRef.seekRelative(by: delta)
                    }
                },
                onSkipBackward: { delta in
                    if isAV, let p = capturedAV {
                        p.seek(to: CMTime(seconds: max(p.currentTime().seconds - delta, 0), preferredTimescale: 600))
                    } else {
                        mpvRef.seekRelative(by: -delta)
                    }
                },
                onSeekTo: { targetSec in
                    if isAV, let p = capturedAV {
                        p.seek(to: CMTime(seconds: max(targetSec, 0), preferredTimescale: 600))
                    } else {
                        mpvRef.seekAbsolute(to: targetSec)
                    }
                },
                onNextTrack: hasNext ? {
                    if let nextEp = nextEpisodeInQueue {
                        switchToEpisode(nextEp)
                    }
                } : nil
            )
        )

        let reportMethod = resolved.playMethod
        Task {
            let started = await emby.reportPlaybackStart(
                itemId: item.Id,
                mediaSourceId: resolved.mediaSource?.Id ?? selectedMediaSourceId,
                playSessionId: resolved.playSessionId,
                positionTicks: startTicks,
                playMethod: reportMethod,
                stamp: capturedStamp
            )
            if started && sessionLifecycle.isCurrent(activeGen) {
                sessionLifecycle.markStartConfirmed()
            }
        }
    }

    private func startAVPlayer(resolved: ResolvedPlaybackStream, resumeSeconds: Double, sessionGeneration: UInt64) async {
        let asset = AVURLAsset(
            url: resolved.url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": resolved.headers]
        )
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.volume = Float(min(max(avVolume / 100.0, 0), 1))
        self.avPlayer = player

        if resumeSeconds > 3 {
            let target = CMTime(seconds: resumeSeconds, preferredTimescale: 600)
            await player.seek(to: target)
            guard sessionLifecycle.isCurrent(sessionGeneration) else {
                player.pause()
                return
            }
        }

        if let preLocalPath = request.preferredLocalSubtitlePath,
           let text = try? String(contentsOfFile: preLocalPath, encoding: .utf8) {
            self.externalCues = SubtitleParser.parse(text)
        } else if request.preferredSubtitleStreamIndex == nil,
                  !request.inheritedSubDisabled,
                  let saved = OnlineSubtitleService.shared.savedSubtitles(for: item.Id, profileID: emby.activeProfileId).first(where: \.isSelectedDefault),
                  let savedURL = OnlineSubtitleService.shared.localFileURL(for: saved, itemId: item.Id, profileID: emby.activeProfileId),
                  let text = try? String(contentsOf: savedURL, encoding: .utf8) {
            self.externalCues = SubtitleParser.parse(text)
        } else if let ms = resolved.mediaSource,
                  let sub = ms.MediaStreams?.first(where: { $0.Type == "Subtitle" && $0.isTextSubtitle }),
                  request.preferredSubtitleStreamIndex != -1 && !request.inheritedSubDisabled,
                  let vttURL = emby.externalSubtitleURL(itemId: item.Id, mediaSourceId: ms.Id, stream: sub) {
            if let (data, _) = try? await emby.session.data(from: vttURL) {
                guard sessionLifecycle.isCurrent(sessionGeneration) else {
                    player.pause()
                    return
                }
                if let text = OnlineSubtitleService.decodeSubtitleBytesToUTF8(data) {
                    self.externalCues = SubtitleParser.parse(text)
                }
            }
        }
        guard sessionLifecycle.isCurrent(sessionGeneration) else {
            player.pause()
            return
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak player] time in
            MainActor.assumeIsolated {
                guard let player, self.sessionLifecycle.isCurrent(sessionGeneration) else { return }
                let sec = time.seconds
                guard sec.isFinite && sec >= 0 else { return }
                self.avIsPlaying = player.rate > 0
                if !self.externalCues.isEmpty {
                    let nextCue = Self.lookupCueText(in: self.externalCues, at: sec)
                    if self.activeCueText != nextCue {
                        self.activeCueText = nextCue
                    }
                }
                self.handlePlaybackTick(seconds: sec, paused: player.rate == 0)
            }
        }

        avStatusObservation = playerItem.observe(\.status, options: [.new]) { observedItem, _ in
            guard observedItem.status == .failed else { return }
            let rawMsg = observedItem.error?.localizedDescription ?? "AVPlayer item failed"
            DispatchQueue.main.async {
                guard self.sessionLifecycle.isCurrent(sessionGeneration) else { return }
                self.avIsPlaying = false
                self.streamError = EmbyService.sanitizePlayerErrorMessage(rawMsg)
            }
        }

        avFailedEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { note in
            let errDesc = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard self.sessionLifecycle.isCurrent(sessionGeneration) else { return }
                self.avIsPlaying = false
                self.streamError = EmbyService.sanitizePlayerErrorMessage(
                    errDesc ?? "AVPlayer playback failed to complete"
                )
            }
        }

        avEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                guard self.sessionLifecycle.isCurrent(sessionGeneration) else { return }
                self.avIsPlaying = false
                self.avDidReachEOF = true
                if let nextEp = nextEpisodeInQueue {
                    switchToEpisode(nextEp)
                }
            }
        }

        player.play()
        if avRate != 1.0 {
            player.rate = Float(avRate)
        }
    }

    private func hydrateEpisodeQueueIfNeeded() async {
        guard request.episodeQueue.isEmpty, request.item.isEpisode else { return }
        var targetItem = fullDetailItem ?? request.item
        if targetItem.SeriesId == nil {
            if let det = await emby.fetchItemDetail(itemId: targetItem.Id) {
                self.fullDetailItem = det
                targetItem = det
            }
        }
        let hydrated = await emby.resolveEpisodeQueue(
            for: targetItem,
            stamp: sessionLifecycle.sessionStamp ?? emby.currentStamp()
        )
        if hydrated.count > 1 {
            withAnimation(.easeOut(duration: 0.2)) {
                self.resolvedEpisodeQueue = hydrated
            }
            NowPlayingManager.shared.updateNextTrackHandler(
                nextEpisodeInQueue != nil ? {
                    if let nextEp = nextEpisodeInQueue {
                        switchToEpisode(nextEp)
                    }
                } : nil
            )
        }
    }

    private func handlePlaybackTick(seconds: Double, paused: Bool) {
        if let bounds = introChapterBounds, seconds >= bounds.start && seconds <= bounds.end - 3 {
            let shouldAutoSkip = item.isEpisode &&
                (seriesMemory.profile(for: item.SeriesId, profileID: emby.activeProfileId)?.autoSkipIntro == true) &&
                !didAutoSkipIntroThisEpisode &&
                !paused &&
                seconds <= min(bounds.start + 6.5, bounds.end - 4.0)

            if shouldAutoSkip {
                didAutoSkipIntroThisEpisode = true
                dismissedIntroSkip = true
                activeIntroEndSeconds = nil
                if useAVPlayerMode, let p = avPlayer {
                    p.seek(to: CMTime(seconds: bounds.end, preferredTimescale: 600))
                } else {
                    mpvController.seekAbsolute(to: bounds.end)
                }
                triggerSubtitleLoadedToast("已自动跳过片头")
            } else if activeIntroEndSeconds != bounds.end {
                withAnimation(.easeInOut(duration: 0.22)) {
                    activeIntroEndSeconds = bounds.end
                }
            }
        } else if activeIntroEndSeconds != nil {
            withAnimation(.easeInOut(duration: 0.22)) {
                activeIntroEndSeconds = nil
            }
        }

        if let nextEp = nextEpisodeInQueue {
            let total = activeDurationSeconds
            let outroStart = resolvedOutroStartSeconds(totalDuration: total)
            let remaining = total - seconds
            let wantUpNext = total > 180 && seconds >= outroStart && remaining > 0.5
            if showUpNextPill != wantUpNext {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showUpNextPill = wantUpNext
                }
            }
            // Compliant single-shot PlaybackInfo metadata pre-resolution in the final 15s (opens zero video byte streams!)
            if total > 120,
               remaining <= 15.0,
               remaining > 0.4,
               preResolvedNextCache?.key.itemId != nextEp.Id,
               inFlightPreResolveNextId != nextEp.Id {
                preResolveNextEpisodeMetadataOnce(nextEp)
            }
        } else if showUpNextPill {
            showUpNextPill = false
        }

        let now = CFAbsoluteTimeGetCurrent()
        let knownDur = activeDurationSeconds
        NowPlayingManager.shared.updateProgress(
            duration: knownDur,
            elapsed: seconds,
            rate: useAVPlayerMode ? avRate : mpvController.playbackSpeed,
            isPlaying: !paused
        )

        guard !clock.isMenuOpen, seconds > 1, now - clock.lastProgressReport >= 12 else { return }
        clock.lastProgressReport = now
        let capturedStamp = sessionLifecycle.sessionStamp
        emby.recordLocalPlaybackProgress(item: item, seconds: seconds, knownDuration: knownDur, stamp: capturedStamp)

        let ticks = Int64(seconds * 10_000_000)
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId
        let reportMethod = resolvedStream?.playMethod ?? .directPlay
        Task {
            await emby.reportPlaybackProgress(
                itemId: item.Id,
                mediaSourceId: msId,
                playSessionId: psId,
                positionTicks: ticks,
                isPaused: paused,
                playMethod: reportMethod,
                stamp: capturedStamp
            )
        }
    }

    private func closeAndSyncProgress() {
        emby.activeSessionHook = nil
        NSCursor.setHiddenUntilMouseMoves(false)
        if isMiniPlayerBinding, let win = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first {
            isMiniPlayerBinding = false
            MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: true, restoreTrafficLightsVisible: true)
        } else {
            setWindowTrafficLightsVisible(true, animated: false)
        }
        let finalPos = activeCurrentTime
        let knownDur = activeDurationSeconds
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId

        let capturedStamp = sessionLifecycle.sessionStamp
        if finalPos > 2 {
            emby.recordLocalPlaybackProgress(item: item, seconds: finalPos, knownDuration: knownDur, stamp: capturedStamp)
        }

        if enteredFullscreenInPlayer,
           let win = NSApplication.shared.keyWindow,
           win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
        }

        let didStart = sessionLifecycle.consumeStopEligibility()
        teardownEngines()
        onClose()

        Task {
            if didStart {
                await emby.reportPlaybackStopped(
                    itemId: item.Id,
                    mediaSourceId: msId,
                    playSessionId: psId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000),
                    stamp: capturedStamp
                )
            }
            await emby.refreshContinueWatchingAfterPlayback(stamp: capturedStamp)
        }
    }

    private func switchToEpisode(_ nextEp: EmbyItem) {
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        MiniPlayerWindowCoordinator.isTransitioningEpisode = true
        emby.activeSessionHook = nil
        let finalPos = activeCurrentTime
        let knownDur = activeDurationSeconds
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId

        let capturedStamp = sessionLifecycle.sessionStamp
        if finalPos > 2 {
            emby.recordLocalPlaybackProgress(item: item, seconds: finalPos, knownDuration: knownDur, stamp: capturedStamp)
        }

        let currentSpeed = useAVPlayerMode ? avRate : mpvController.playbackSpeed
        let currentAudioLang = mpvController.audioTracks.first(where: \.isSelected)?.lang
        let currentSubOff = !useAVPlayerMode && mpvController.selectedSubtitleId == 0
        let currentSubLang = mpvController.subtitleTracks.first(where: \.isSelected)?.lang

        let validPreResolved: (detail: EmbyItem, stream: ResolvedPlaybackStream)? = {
            guard let pre = preResolvedNextCache else { return nil }
            let useUniversal = !useAVPlayerMode
            guard PlayerSessionLifecycle.canUsePreResolvedCache(
                cachedKey: pre.key,
                cachedAt: pre.resolvedAt,
                targetItemId: nextEp.Id,
                preferredMediaSourceId: pre.key.mediaSourceId,
                stamp: capturedStamp,
                useUniversalEngine: useUniversal
            ) else {
                return nil
            }
            return (pre.detail, pre.stream)
        }()

        let didStart = sessionLifecycle.consumeStopEligibility()
        teardownEngines()

        Task {
            if didStart {
                await emby.reportPlaybackStopped(
                    itemId: item.Id,
                    mediaSourceId: msId,
                    playSessionId: psId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000),
                    stamp: capturedStamp
                )
            }
        }

        onSwitchEpisode(PlaybackLaunchRequest(
            item: nextEp,
            episodeQueue: effectiveEpisodeQueue,
            inheritedSpeed: currentSpeed,
            inheritedAudioLang: currentAudioLang,
            inheritedSubLang: currentSubLang,
            inheritedSubDisabled: currentSubOff,
            preResolvedDetail: validPreResolved?.detail,
            preResolvedStream: validPreResolved?.stream
        ))
    }

    private func preResolveNextEpisodeMetadataOnce(_ nextEp: EmbyItem) {
        inFlightPreResolveNextId = nextEp.Id
        preResolveGeneration &+= 1
        let capturedPreResolveGen = preResolveGeneration
        let capturedStamp = sessionLifecycle.sessionStamp
        let sessionGen = sessionLifecycle.sessionGeneration
        let useUniversal = !useAVPlayerMode
        let rememberedSig = nextEp.isEpisode ? seriesMemory.profile(for: nextEp.SeriesId, profileID: emby.activeProfileId)?.preferredVideoSpecSignature : nil

        preResolveTask?.cancel()
        preResolveTask = Task {
            defer {
                if self.inFlightPreResolveNextId == nextEp.Id {
                    self.inFlightPreResolveNextId = nil
                }
            }
            let detail: EmbyItem
            if nextEp.MediaSources != nil {
                detail = nextEp
            } else if let fetched = await emby.fetchItemDetail(itemId: nextEp.Id) {
                detail = fetched
            } else {
                detail = nextEp
            }

            let chosenSourceId: String? = {
                guard let sources = detail.MediaSources, !sources.isEmpty else { return nil }
                return (EmbyMediaSource.preferredSource(in: sources, matchingSignature: rememberedSig) ?? sources[0]).Id
            }()

            if let stream = await emby.resolvePlaybackStream(
                for: detail,
                preferredMediaSourceId: chosenSourceId,
                useUniversalEngine: useUniversal
            ),
               !Task.isCancelled,
               self.sessionLifecycle.isCurrent(sessionGen),
               self.preResolveGeneration == capturedPreResolveGen,
               capturedStamp == nil || self.emby.isCurrent(capturedStamp!) {
                let key = PreResolvedStreamCacheKey(
                    itemId: nextEp.Id,
                    mediaSourceId: chosenSourceId,
                    stamp: capturedStamp,
                    useUniversalEngine: useUniversal
                )
                self.preResolvedNextCache = (
                    key: key,
                    detail: detail,
                    stream: stream,
                    resolvedAt: Date()
                )
            }
        }
    }

    private func cleanupAVPlayer() {
        avStatusObservation?.invalidate()
        avStatusObservation = nil
        if let failedObs = avFailedEndObserver {
            NotificationCenter.default.removeObserver(failedObs)
            avFailedEndObserver = nil
        }
        if let endObs = avEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            avEndObserver = nil
        }
        if let player = avPlayer {
            player.pause()
            if let obs = avTimeObserver {
                player.removeTimeObserver(obs)
                avTimeObserver = nil
            }
        }
        avPlayer = nil
        avIsPlaying = false
        externalCues = []
        activeCueText = ""
    }

    private func teardownEngines() {
        guard sessionLifecycle.markTeardownIfNeeded() else { return }
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        preResolveTask?.cancel()
        preResolveTask = nil
        preResolveGeneration &+= 1
        preResolvedNextCache = nil
        inFlightPreResolveNextId = nil
        pendingMiniPlayerAfterFullscreenExit = false
        restoreHoldFastForwardIfActive()
        emby.activeSessionHook = nil
        NowPlayingManager.shared.deactivate()
        sleepBlocker.release()
        trickplay.reset()
        cleanupAVPlayer()
        mpvController.shutdown()
    }

    private func restoreHoldFastForwardIfActive() {
        guard clock.isRightArrowDown || clock.didEnterHoldFastForward || isHoldingFastForward else { return }
        clock.isRightArrowDown = false
        if clock.didEnterHoldFastForward || isHoldingFastForward {
            clock.didEnterHoldFastForward = false
            let restore = clock.preHoldSpeed
            if useAVPlayerMode {
                avRate = restore
                if avIsPlaying { avPlayer?.rate = Float(restore) }
            } else {
                mpvController.setSpeed(restore)
            }
            withAnimation(.easeOut(duration: 0.14)) {
                isHoldingFastForward = false
            }
        }
    }

    private static func lookupCueText(in cues: [SubtitleCue], at seconds: Double) -> String {
        var lo = 0
        var hi = cues.count - 1
        var candidate = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].startTime <= seconds {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard candidate >= 0 else { return "" }
        var idx = candidate
        while idx >= 0 && seconds - cues[idx].startTime <= 15 {
            if seconds <= cues[idx].endTime {
                return cues[idx].text
            }
            idx -= 1
        }
        return ""
    }

    private func openOnlineSubtitleDrawer() {
        if isMiniPlayerBinding, let win = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first {
            isMiniPlayerBinding = false
            MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: true, restoreTrafficLightsVisible: showHUD)
        }
        showEpisodeDrawer = false
        wakeFullHUD()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) {
            showSubtitleSearchDrawer = true
        }
    }

    private func applyDownloadedSubtitle(saved: SavedLocalSubtitle, localURL: URL, utf8Content: String) {
        if useAVPlayerMode {
            externalCues = SubtitleParser.parse(utf8Content)
        } else {
            mpvController.addExternalSubtitle(
                fileOrURL: localURL.path,
                title: saved.displayTitle,
                lang: saved.langCode
            )
        }
        NSApplication.shared.keyWindow?.makeFirstResponder(nil)
        triggerSubtitleLoadedToast("已加载：\(saved.displayTitle)")
    }

    private func triggerSubtitleLoadedToast(_ message: String) {
        let now = CFAbsoluteTimeGetCurrent()
        clock.lastSubtitleToastTime = now
        withAnimation(.easeOut(duration: 0.18)) {
            subtitleToastText = message
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if CFAbsoluteTimeGetCurrent() - clock.lastSubtitleToastTime >= 2.3 {
                withAnimation(.easeOut(duration: 0.24)) {
                    subtitleToastText = nil
                }
            }
        }
    }

    private func pickLocalSubtitleFile() {
        let panel = NSOpenPanel()
        panel.title = "选择本地字幕文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "ass"),
            UTType(filenameExtension: "ssa"),
            UTType(filenameExtension: "vtt"),
            UTType(filenameExtension: "sub")
        ].compactMap { $0 }

        if panel.runModal() == .OK, let url = panel.url {
            let profileID = emby.activeProfileId
            let name = url.deletingPathExtension().lastPathComponent
            let isAV = useAVPlayerMode
            let gen = sessionLifecycle.sessionGeneration
            Task {
                let utf8URL = await OnlineSubtitleService.shared.normalizeLocalSubtitleFileToUTF8Async(sourceURL: url, profileID: profileID)
                guard sessionLifecycle.isCurrent(gen) else { return }
                if isAV, let text = try? String(contentsOf: utf8URL, encoding: .utf8) {
                    externalCues = SubtitleParser.parse(text)
                } else {
                    mpvController.addExternalSubtitle(fileOrURL: utf8URL.path, title: "本地 · \(name)", lang: "chi")
                }
                triggerSubtitleLoadedToast("已挂载本地字幕：\(name)")
            }
        }
    }

    private func toggleWindowFullscreen() {
        guard let win = NSApplication.shared.keyWindow else { return }
        if isMiniPlayerBinding {
            isMiniPlayerBinding = false
            MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: false, restoreTrafficLightsVisible: showHUD)
        }
        if !win.styleMask.contains(.fullScreen) {
            enteredFullscreenInPlayer = true
        }
        win.toggleFullScreen(nil)
    }

    private func toggleMiniPlayerMode() {
        guard let win = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first else { return }
        if isMiniPlayerBinding {
            isMiniPlayerBinding = false
            MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: true, restoreTrafficLightsVisible: showHUD)
        } else {
            if win.styleMask.contains(.fullScreen) {
                pendingMiniPlayerAfterFullscreenExit = true
                win.toggleFullScreen(nil)
            } else {
                isMiniPlayerBinding = true
                MiniPlayerWindowCoordinator.enterMiniPlayer(window: win)
            }
        }
    }

    private func applyUnifiedVolume(_ newVol: Double) {
        if useAVPlayerMode {
            let clamped = min(max(newVol, 0), 100)
            avVolume = clamped
            avPlayer?.volume = Float(clamped / 100.0)
            UserDefaults.standard.set(clamped, forKey: "emby_player_volume")
        } else {
            let clamped = min(max(newVol, 0), 130)
            mpvController.setVolume(clamped)
        }
        if newVol > 5 {
            clock.preMuteVolume = newVol
        }
    }

    private func toggleMuteShortcut() {
        let cur = activeVolumePercentage
        if cur > 1 {
            clock.preMuteVolume = cur
            if useAVPlayerMode {
                avVolume = 0
                avPlayer?.volume = 0
            } else {
                mpvController.setVolume(0)
            }
        } else {
            let restore = clock.preMuteVolume > 5 ? clock.preMuteVolume : 100
            applyUnifiedVolume(restore)
        }
        triggerVolumeScrollToast()
    }

    private func triggerVolumeScrollToast() {
        let now = CFAbsoluteTimeGetCurrent()
        clock.lastVolumeToastTime = now
        if !showVolumeToast {
            withAnimation(.easeOut(duration: 0.14)) {
                showVolumeToast = true
            }
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_050_000_000)
            if CFAbsoluteTimeGetCurrent() - clock.lastVolumeToastTime >= 0.98 {
                withAnimation(.easeOut(duration: 0.22)) {
                    showVolumeToast = false
                }
            }
        }
    }

    // MARK: - Ground-Truth AppKit Coordinate HUD State Machine

    private func wakeFullHUD() {
        let now = CFAbsoluteTimeGetCurrent()
        clock.lastActiveTime = now
        manuallyHiddenWhilePaused = false
        if !showHUD {
            NSCursor.setHiddenUntilMouseMoves(false)
            clock.hudShownAt = now
            showHUD = true
        }
    }

    private func autoHideLoop() async {
        while !Task.isCancelled {
            let sleepNs: UInt64 = (showHUD && isCurrentlyPlaying) ? 180_000_000 : 360_000_000
            try? await Task.sleep(nanoseconds: sleepNs)
            let now = CFAbsoluteTimeGetCurrent()
            let videoReady = useAVPlayerMode || mpvController.hasFirstFrame
            let hasContextPill = (showUpNextPill && !dismissedUpNextPrompt && nextEpisodeInQueue != nil)
                || (activeIntroEndSeconds != nil && !dismissedIntroSkip)

            let cursor = clock.evaluateCursorState(
                hasStatsCard: showPlaybackStats,
                hasDrawer: (showEpisodeDrawer && hasEpisodeList) || showSubtitleSearchDrawer,
                hasContextAction: hasContextPill
            )

            if cursor.movedSignificantly {
                wakeFullHUD()
            }

            if clock.wasInsideWindow && !cursor.insideWindow {
                clock.lastWindowExitTime = now
            }
            clock.wasInsideWindow = cursor.insideWindow

            if !isCurrentlyPlaying {
                clock.lastActiveTime = now
                if !manuallyHiddenWhilePaused && !showHUD {
                    wakeFullHUD()
                }
                continue
            }

            let isInMenuRunLoop = (RunLoop.main.currentMode == .eventTracking)
            if !videoReady || showEpisodeDrawer || showSubtitleSearchDrawer || clock.isMenuOpen || isInMenuRunLoop || clock.isDraggingControl {
                clock.lastActiveTime = now
                NSCursor.setHiddenUntilMouseMoves(false)
                continue
            }

            if showHUD && cursor.onHUDComponent {
                clock.wasOnHUDComponent = true
                clock.lastActiveTime = now
                NSCursor.setHiddenUntilMouseMoves(false)
                continue
            }

            if clock.wasOnHUDComponent && !cursor.onHUDComponent {
                clock.wasOnHUDComponent = false
                clock.lastActiveTime = now
            }

            if showHUD {
                if cursor.insideWindow {
                    if now - clock.hudShownAt >= 3.5 && now - clock.lastActiveTime >= 3.5 {
                        showHUD = false
                        NSCursor.setHiddenUntilMouseMoves(true)
                    }
                } else {
                    let sinceExit = clock.lastWindowExitTime > 0 ? (now - clock.lastWindowExitTime) : (now - clock.lastActiveTime)
                    if sinceExit >= 1.5 && now - clock.hudShownAt >= 1.5 {
                        showHUD = false
                    }
                }
            }
        }
    }

    // MARK: - Keyboard & Window-Wide Mouse Monitors

    private func installKeyboardShortcuts() {
        removeKeyboardShortcuts()
        mouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { event in
            guard !clock.isMenuOpen,
                  let win = event.window,
                  win == (clock.canvasNSView?.window ?? NSApplication.shared.keyWindow) else {
                return event
            }
            let pt = event.locationInWindow
            if let prev = clock.lastMonitorWindowPt {
                if hypot(pt.x - prev.x, pt.y - prev.y) >= 2.5 {
                    clock.lastMonitorWindowPt = pt
                    wakeFullHUD()
                }
            } else {
                clock.lastMonitorWindowPt = pt
                wakeFullHUD()
            }
            return event
        }

        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard let win = event.window,
                  win == (clock.canvasNSView?.window ?? NSApplication.shared.keyWindow) else {
                return event
            }
            if (showEpisodeDrawer || showSubtitleSearchDrawer), let nsView = clock.canvasNSView {
                let local = nsView.convert(event.locationInWindow, from: nil)
                let topDown = CGPoint(x: local.x, y: nsView.isFlipped ? local.y : (nsView.bounds.height - local.y))
                if clock.drawerFrame.insetBy(dx: -8, dy: -8).contains(topDown) {
                    return event
                }
            }
            let dy = event.scrollingDeltaY
            let dx = event.scrollingDeltaX
            guard abs(dy) > max(abs(dx) * 1.2, 0.25) else { return event }
            let delta = event.hasPreciseScrollingDeltas ? Double(dy) * 0.22 : Double(dy) * 2.4
            let maxVol = useAVPlayerMode ? 100.0 : 130.0
            let nextVol = min(max(activeVolumePercentage + delta, 0), maxVol)
            if abs(nextVol - activeVolumePercentage) > 0.05 {
                applyUnifiedVolume(nextVol)
                triggerVolumeScrollToast()
            }
            return nil
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let targetWin = clock.canvasNSView?.window ?? NSApplication.shared.keyWindow,
               event.window !== targetWin {
                return event
            }
            if event.window?.firstResponder is NSText {
                if event.keyCode == 53 {
                    event.window?.makeFirstResponder(nil)
                    if showSubtitleSearchDrawer {
                        withAnimation(.easeOut(duration: 0.2)) { showSubtitleSearchDrawer = false }
                    }
                    return nil
                }
                return event
            }

            let cleanMods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            switch event.keyCode {
            case 1: // S (Toggle Online Subtitle Search Drawer) / Shift+S (Save Screenshot)
                if cleanMods == .shift && !useAVPlayerMode {
                    mpvController.captureVideoScreenshot(suggestedTitle: item.Name) { result in
                        switch result {
                        case .success(let url):
                            triggerSubtitleLoadedToast("已保存截图：\(url.lastPathComponent)")
                        case .failure(let err):
                            triggerSubtitleLoadedToast(err.localizedDescription)
                        }
                    }
                    return nil
                }
                if cleanMods.isEmpty {
                    if showSubtitleSearchDrawer {
                        withAnimation(.easeOut(duration: 0.2)) { showSubtitleSearchDrawer = false }
                    } else {
                        openOnlineSubtitleDrawer()
                    }
                    return nil
                }
                return event

            case 8: // C (Cycle Subtitle Track)
                if !useAVPlayerMode && cleanMods.isEmpty {
                    let result = mpvController.cycleSubtitleTrack()
                    if item.isEpisode, let sid = item.SeriesId {
                        seriesMemory.update(for: sid, profileID: emby.activeProfileId) {
                            if let tr = result.selectedTrack {
                                $0.isSubDisabled = false
                                if !tr.lang.isEmpty { $0.preferredSubLang = tr.lang }
                            } else if mpvController.selectedSubtitleId == 0 {
                                $0.isSubDisabled = true
                            }
                        }
                    }
                    triggerSubtitleLoadedToast(result.toastMessage)
                    return nil
                }
                return event

            case 46: // M (Toggle Mute)
                if cleanMods.isEmpty {
                    toggleMuteShortcut()
                    return nil
                }
                return event

            case 43: // , (Frame Step Backward)
                if cleanMods.isEmpty {
                    if useAVPlayerMode {
                        avPlayer?.pause()
                        avIsPlaying = false
                        avPlayer?.currentItem?.step(byCount: -1)
                    } else {
                        mpvController.stepFrame(forward: false)
                    }
                    wakeFullHUD()
                    triggerSubtitleLoadedToast("逐帧后退")
                    return nil
                }
                return event

            case 47: // . (Frame Step Forward)
                if cleanMods.isEmpty {
                    if useAVPlayerMode {
                        avPlayer?.pause()
                        avIsPlaying = false
                        avPlayer?.currentItem?.step(byCount: 1)
                    } else {
                        mpvController.stepFrame(forward: true)
                    }
                    wakeFullHUD()
                    triggerSubtitleLoadedToast("逐帧前进")
                    return nil
                }
                return event

            case 6: // Z (Subtitle Sync Earlier: -0.1s, or Shift+Z = -0.5s)
                if !useAVPlayerMode && cleanMods.subtracting(.shift).isEmpty {
                    let step = cleanMods.contains(.shift) ? -0.5 : -0.1
                    mpvController.adjustSubtitleDelay(by: step)
                    triggerSubtitleLoadedToast(String(format: "字幕同步：%+.1fs", mpvController.subtitleDelay))
                    return nil
                }
                return event

            case 7: // X (Subtitle Sync Later: +0.1s, or Shift+X = +0.5s)
                if !useAVPlayerMode && cleanMods.subtracting(.shift).isEmpty {
                    let step = cleanMods.contains(.shift) ? 0.5 : 0.1
                    mpvController.adjustSubtitleDelay(by: step)
                    triggerSubtitleLoadedToast(String(format: "字幕同步：%+.1fs", mpvController.subtitleDelay))
                    return nil
                }
                return event

            case 49: // Space
                wakeFullHUD()
                if useAVPlayerMode {
                    if avIsPlaying { avPlayer?.pause() } else { avPlayer?.play() }
                } else {
                    mpvController.togglePlayPause()
                }
                return nil

            case 123: // Left Arrow (-10s)
                wakeFullHUD()
                let step = PlayerSessionLifecycle.defaultSeekStepSeconds
                if useAVPlayerMode, let p = avPlayer {
                    let t = max(p.currentTime().seconds - step, 0)
                    p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
                } else {
                    mpvController.seekRelative(by: -step)
                }
                return nil

            case 124: // Right Arrow (Tap = +10s; Hold = Temporary 2.0x Fast-Forward)
                if !event.isARepeat {
                    clock.isRightArrowDown = true
                    clock.didEnterHoldFastForward = false
                    clock.preHoldSpeed = useAVPlayerMode ? avRate : mpvController.playbackSpeed
                } else if clock.isRightArrowDown && !clock.didEnterHoldFastForward {
                    clock.didEnterHoldFastForward = true
                    let boostSpeed = max(clock.preHoldSpeed, 2.0)
                    if useAVPlayerMode {
                        avRate = boostSpeed
                        avPlayer?.rate = Float(boostSpeed)
                    } else {
                        mpvController.setSpeed(boostSpeed)
                    }
                    withAnimation(.easeOut(duration: 0.14)) {
                        isHoldingFastForward = true
                    }
                }
                return nil

            case 126: // Up Arrow
                applyUnifiedVolume(activeVolumePercentage + 8)
                triggerVolumeScrollToast()
                return nil

            case 125: // Down Arrow
                applyUnifiedVolume(activeVolumePercentage - 8)
                triggerVolumeScrollToast()
                return nil

            case 3: // F
                if cleanMods.isEmpty {
                    wakeFullHUD()
                    toggleWindowFullscreen()
                    return nil
                }
                return event

            case 35: // P (Toggle Always-on-Top Mini Player PiP)
                if cleanMods.isEmpty {
                    wakeFullHUD()
                    toggleMiniPlayerMode()
                    return nil
                }
                return event

            case 53: // Esc
                if showSubtitleSearchDrawer {
                    NSApplication.shared.keyWindow?.makeFirstResponder(nil)
                    withAnimation(.easeOut(duration: 0.2)) { showSubtitleSearchDrawer = false }
                } else if showEpisodeDrawer {
                    withAnimation(.easeOut(duration: 0.2)) { showEpisodeDrawer = false }
                } else if isMiniPlayerBinding {
                    toggleMiniPlayerMode()
                } else if let win = NSApplication.shared.keyWindow, win.styleMask.contains(.fullScreen) {
                    win.toggleFullScreen(nil)
                } else {
                    closeAndSyncProgress()
                }
                return nil

            default:
                return event
            }
        }

        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            if event.keyCode == 124 && clock.isRightArrowDown {
                clock.isRightArrowDown = false
                if clock.didEnterHoldFastForward {
                    clock.didEnterHoldFastForward = false
                    let restore = clock.preHoldSpeed
                    if useAVPlayerMode {
                        avRate = restore
                        avPlayer?.rate = Float(restore)
                    } else {
                        mpvController.setSpeed(restore)
                    }
                    withAnimation(.easeOut(duration: 0.16)) {
                        isHoldingFastForward = false
                    }
                } else {
                    wakeFullHUD()
                    let step = PlayerSessionLifecycle.defaultSeekStepSeconds
                    if useAVPlayerMode, let p = avPlayer {
                        let t = p.currentTime().seconds + step
                        p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
                    } else {
                        mpvController.seekRelative(by: step)
                    }
                }
                return nil
            }
            return event
        }
    }

    private func removeKeyboardShortcuts() {
        if let m = mouseMoveMonitor {
            NSEvent.removeMonitor(m)
            mouseMoveMonitor = nil
        }
        if let m = scrollWheelMonitor {
            NSEvent.removeMonitor(m)
            scrollWheelMonitor = nil
        }
        if let m = keyDownMonitor {
            NSEvent.removeMonitor(m)
            keyDownMonitor = nil
        }
        if let m = keyUpMonitor {
            NSEvent.removeMonitor(m)
            keyUpMonitor = nil
        }
    }

    static func formatTime(_ sec: Double) -> String {
        guard sec.isFinite && sec > 0 else { return "00:00" }
        let total = Int(sec)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    static func formatNetSpeed(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSec / 1_048_576)
        }
        return String(format: "%.0f KB/s", bytesPerSec / 1024)
    }
}

import SwiftUI
import AppKit
import AVFoundation
import CoreMedia
import UniformTypeIdentifiers
import IOKit.pwr_mgt

/// Acquires macOS IOKit `PreventUserIdleDisplaySleep` + `ProcessInfo` activity while video is actively playing,
/// and releases immediately on pause, EOF, error, or player exit so display never auto-locks mid-movie.
private final class DisplaySleepBlocker {
    private var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private var activityToken: NSObjectProtocol?
    private var isHolding: Bool = false

    func update(preventSleep: Bool) {
        guard preventSleep != isHolding else { return }
        if preventSleep {
            var id: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Lutra Active Video Playback" as CFString,
                &id
            )
            if status == kIOReturnSuccess {
                assertionID = id
            }
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                reason: "Lutra Active Video Playback"
            )
            isHolding = true
        } else {
            release()
        }
    }

    func release() {
        if assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
            IOPMAssertionRelease(assertionID)
            assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        isHolding = false
    }

    deinit {
        release()
    }
}

@MainActor
private enum MiniPlayerWindowCoordinator {
    static var savedNormalFrame: NSRect?
    static var isTransitioningEpisode: Bool = false

    static func enterMiniPlayer(window win: NSWindow) {
        if savedNormalFrame == nil {
            savedNormalFrame = win.frame
        }
        win.contentMinSize = NSSize(width: 360, height: 202)
        win.level = .floating
        win.collectionBehavior.insert(.canJoinAllSpaces)
        win.aspectRatio = NSSize(width: 16, height: 9)

        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            win.standardWindowButton(type)?.alphaValue = 0.0
            win.standardWindowButton(type)?.isHidden = true
        }

        let visible = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let pipW: CGFloat = 480
        let pipH: CGFloat = 270
        let targetFrame = NSRect(
            x: visible.maxX - pipW - 24,
            y: visible.minY + 28,
            width: pipW,
            height: pipH
        )
        win.setFrame(targetFrame, display: true, animate: true)
    }

    static func exitMiniPlayer(window win: NSWindow, animate: Bool, restoreTrafficLightsVisible: Bool) {
        win.level = .normal
        win.collectionBehavior.remove(.canJoinAllSpaces)
        win.resizeIncrements = NSSize(width: 1, height: 1)

        if let saved = savedNormalFrame {
            win.setFrame(saved, display: true, animate: animate)
            savedNormalFrame = nil
        }
        win.contentMinSize = NSSize(width: 1060, height: 680)

        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let btn = win.standardWindowButton(type) {
                btn.isHidden = false
                btn.alphaValue = restoreTrafficLightsVisible ? 1.0 : 0.0
            }
        }
    }
}

private final class InteractionClock {
    var hudShownAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    var lastActiveTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    var lastWindowExitTime: CFAbsoluteTime = 0
    var lastProgressReport: CFAbsoluteTime = 0
    var lastVolumeToastTime: CFAbsoluteTime = 0
    var lastSubtitleToastTime: CFAbsoluteTime = 0

    weak var canvasNSView: PlayerCanvasInteractionOverlay.CanvasGestureNSView?
    var bottomPodFrame: CGRect = .zero
    var topLeftFrame: CGRect = .zero
    var topRightFrame: CGRect = .zero
    var drawerFrame: CGRect = .zero
    var contextActionFrame: CGRect = .zero

    var isMenuOpen: Bool = false
    var isDraggingScrubber: Bool = false
    var isDraggingVolume: Bool = false
    var wasInsideWindow: Bool = true
    var wasOnHUDComponent: Bool = false
    var lastSampledCursorPt: CGPoint?
    var lastMonitorWindowPt: NSPoint?

    var preHoldSpeed: Double = 1.0
    var isRightArrowDown: Bool = false
    var didEnterHoldFastForward: Bool = false
    var preMuteVolume: Double = 100

    var isDraggingControl: Bool {
        isDraggingScrubber || isDraggingVolume
    }

    /// Ground-truth AppKit physical cursor check in `"PlayerRootSpace"` top-down coordinates.
    /// Works 100% even when cursor is stationary as HUD appears beneath it or hovering over native NSPopUpButton menus!
    func evaluateCursorState(
        hasStatsCard: Bool,
        hasDrawer: Bool,
        hasContextAction: Bool
    ) -> (insideWindow: Bool, onHUDComponent: Bool, movedSignificantly: Bool) {
        guard let nsView = canvasNSView ?? NSApplication.shared.keyWindow?.contentView,
              let win = nsView.window,
              nsView.bounds.width > 10,
              nsView.bounds.height > 10 else {
            return (false, false, false)
        }

        let winPt = win.mouseLocationOutsideOfEventStream
        let localPt = nsView.convert(winPt, from: nil)
        let rawInBounds = nsView.bounds.contains(localPt)
        let topWindowNum = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        let isFrontAtCursor = win.isKeyWindow || (topWindowNum == win.windowNumber)
        let insideWindow = rawInBounds && isFrontAtCursor

        let topDownPt = CGPoint(
            x: localPt.x,
            y: nsView.isFlipped ? localPt.y : (nsView.bounds.height - localPt.y)
        )

        var moved = false
        if insideWindow {
            if let prev = lastSampledCursorPt {
                moved = hypot(topDownPt.x - prev.x, topDownPt.y - prev.y) >= 2.5
            }
            lastSampledCursorPt = topDownPt
        } else {
            lastSampledCursorPt = nil
        }

        guard insideWindow else {
            return (false, false, false)
        }

        let onPod = bottomPodFrame.width > 10 && bottomPodFrame.insetBy(dx: -14, dy: -22).contains(topDownPt)
        let onTopLeft = topLeftFrame.width > 10 && topLeftFrame.insetBy(dx: -10, dy: -10).contains(topDownPt)
        let onTopRight = hasStatsCard && topRightFrame.width > 10 && topRightFrame.insetBy(dx: -10, dy: -10).contains(topDownPt)
        let onDrawer = hasDrawer && drawerFrame.width > 10 && drawerFrame.insetBy(dx: -12, dy: -12).contains(topDownPt)
        let onContext = hasContextAction && contextActionFrame.width > 10 && contextActionFrame.insetBy(dx: -10, dy: -10).contains(topDownPt)

        return (true, onPod || onTopLeft || onTopRight || onDrawer || onContext, moved)
    }
}

// MARK: - Apple HIG Native Liquid Glass Cinema Player
// Features:
// 1. Hard Viewport Geometry Lock (zero off-screen button overflow at any window size/aspect ratio)
// 2. Two-Zone Intent Wake (upper 75% wakes top bar only without disturbing subtitles; bottom 25% / click / keys wake pod)
// 3. Pixel-Exact Dynamic `sub-pos` (computed from live viewport height, integer-deduplicated & resize-debounced)
// 4. Zero-Latency Local Progress Snapshot Sync & Same-Series Cross-Episode Speed/Track Inheritance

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
    @ViewState private var avRate: Double = 1.0
    @ViewState private var useAVPlayerMode: Bool = false

    @ViewState private var resolvedStream: ResolvedPlaybackStream?
    @ViewState private var fullDetailItem: EmbyItem?
    @ViewState private var selectedMediaSourceId: String?
    @ViewState private var isResolvingStream: Bool = true
    @ViewState private var streamError: String?

    @ViewState private var avIsPlaying: Bool = true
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
    @ViewState private var showPlaybackStats: Bool = true
    @ViewState private var isHoldingFastForward: Bool = false
    @ViewState private var showVolumeToast: Bool = false
    @ViewState private var autoReconnectCount: Int = 0
    @ViewState private var isAutoReconnecting: Bool = false

    @ViewState private var hasReportedStart: Bool = false
    @ViewState private var keyDownMonitor: Any?
    @ViewState private var keyUpMonitor: Any?
    @ViewState private var mouseMoveMonitor: Any?
    @ViewState private var scrollWheelMonitor: Any?

    private let clock = InteractionClock()
    private let sleepBlocker = DisplaySleepBlocker()

    private var shouldPreventDisplaySleep: Bool {
        isCurrentlyPlaying && !mpvController.didReachEOF && streamError == nil && mpvController.playerError == nil
    }

    private var item: EmbyItem { fullDetailItem ?? request.item }

    private var availableSources: [EmbyMediaSource] {
        if let pbSources = resolvedStream?.allMediaSources, !pbSources.isEmpty {
            return pbSources
        }
        return item.MediaSources ?? []
    }

    private var isCurrentlyPlaying: Bool {
        useAVPlayerMode ? avIsPlaying : mpvController.isPlaying
    }

    private var effectiveEpisodeQueue: [EmbyItem] {
        !resolvedEpisodeQueue.isEmpty ? resolvedEpisodeQueue : request.episodeQueue
    }

    private var hasEpisodeList: Bool {
        effectiveEpisodeQueue.count > 1
    }

    private var nextEpisodeInQueue: EmbyItem? {
        let queue = effectiveEpisodeQueue
        guard !queue.isEmpty,
              let idx = queue.firstIndex(where: { $0.Id == request.item.Id }),
              idx + 1 < queue.count else {
            return nil
        }
        return queue[idx + 1]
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
           let customEnd = seriesMemory.profile(for: item.SeriesId)?.customIntroEndSeconds,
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

    /// Detects Credits / Outro start timestamp for surfacing the "Next Episode" prompt early during ending credits
    private func resolvedOutroStartSeconds(totalDuration: Double) -> Double {
        guard totalDuration > 180 else { return max(totalDuration - 20, 0) }

        if item.isEpisode,
           let customLead = seriesMemory.profile(for: item.SeriesId)?.customOutroLeadSeconds,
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
        // Top-level GeometryReader locks EVERY subview strictly inside physical window bounds!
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

            // Apple TV / Infuse Synchronized Bottom Stack Geometry:
            // Idle: subtitles sit cleanly at bottom (24pt / 28pt, or 14pt in Mini Player).
            // Active: control pod sits at bottom and smoothly lifts subtitles to `podTop + 14pt` on the exact same curve!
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

                // 2. Pre-Roll Startup Curtain (Strictly Clipped to Viewport Size so .fill Artwork NEVER Overflows!)
                let isPreRollActive = streamError == nil && mpvController.playerError == nil &&
                    (isResolvingStream || (!useAVPlayerMode && !mpvController.hasFirstFrame))
                StartupPreRollCurtain(
                    item: item,
                    emby: emby,
                    viewportSize: CGSize(width: vw, height: vh),
                    isResolvingStream: isResolvingStream,
                    timeline: mpvController.timeline
                )
                .frame(width: vw, height: vh)
                .clipped()
                .opacity(isPreRollActive ? 1.0 : 0.0)
                .animation(.easeOut(duration: 0.48), value: isPreRollActive)
                .allowsHitTesting(false)

                // 3. Mid-Stream Buffering Indicator
                if !useAVPlayerMode && mpvController.hasFirstFrame && mpvController.isBuffering && streamError == nil {
                    MidPlaybackBufferBadge(timeline: mpvController.timeline)
                        .allowsHitTesting(false)
                }

                // 4. Top-Center Transient Pills (Hold-to-2x Speed · Scroll Volume · Subtitle Loaded · Silent Reconnect)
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
                            let volInt = Int(round(mpvController.volume))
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

                // 6. Contextual Bottom-Right Single Action Anchor (Skip Intro OR Next Episode)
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

                // 6B. Native SwiftUI Dual-Slot Subtitle Layer (Top Annotations + Synchronously Lifted Bottom Dialogue)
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

                // 7. Floating Right-Side Drawers (Episode Picker OR Online Subtitle Search)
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
                            seriesId: item.isEpisode ? item.SeriesId : nil,
                            seriesProfile: item.isEpisode ? seriesMemory.profile(for: item.SeriesId) : nil,
                            hasEpisodeList: hasEpisodeList,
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
                                selectedMediaSourceId = newSourceId
                                Task { await prepareAndStartPlayback(preserveCurrentPosition: true) }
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
            .onChange(of: mpvController.chapters) { _, newChs in
                trickplay.updateChapters(item: item, mpvChapters: newChs, emby: emby)
            }
            .onChange(of: mpvController.subtitleDelay) { _, newDelay in
                if item.isEpisode, let sid = item.SeriesId {
                    seriesMemory.update(for: sid) { $0.subtitleDelaySeconds = newDelay }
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
            let curPos = useAVPlayerMode ? (avPlayer?.currentTime().seconds ?? 0) : mpvController.timeline.currentTime
            let dur = mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds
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
            // Automatic silent reconnect on mid-movie transient proxy/CDN drop (up to 2 attempts)
            if mpvController.timeline.currentTime > 3 && autoReconnectCount < 2 {
                autoReconnectCount += 1
                isAutoReconnecting = true
                mpvController.playerError = nil
                Task {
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
            MiniPlayerWindowCoordinator.isTransitioningEpisode = false
            ImagePipeline.shared.trimMemoryCache()
            isWindowFullscreen = NSApplication.shared.keyWindow?.styleMask.contains(.fullScreen) == true
            selectedMediaSourceId = request.mediaSourceId ?? request.item.MediaSources?.first?.Id
            useAVPlayerMode = (emby.enginePreference == .nativeAVKit)
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)

            let rememberedSeriesProfile = request.item.isEpisode ? seriesMemory.profile(for: request.item.SeriesId) : nil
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

    // MARK: - Top Bar: Left Back + Title | Top-Right 3-Tier Floating Playback Info Card (Generous Edge Margins!)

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

            if !isCompactMini {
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
                .opacity(isInfoCardVisible ? 1.0 : 0.0)
                .offset(y: isInfoCardVisible ? 0 : -6)
                .allowsHitTesting(isInfoCardVisible)
                .animation(
                    isInfoCardVisible ? .easeOut(duration: 0.32) : .easeInOut(duration: 0.50),
                    value: isInfoCardVisible
                )
            }
        }
        // Generous edge margins in Windowed, Maximized Windowed, Fullscreen, and Mini-Player PiP modes:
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

                        Text("下一集 · \(nextEp.episodeShortCode ?? nextEp.Name)")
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
        } else if let introEnd = activeIntroEndSeconds, !dismissedIntroSkip, !useAVPlayerMode {
            Button {
                wakeFullHUD()
                mpvController.seekAbsolute(to: introEnd)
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

    private func prepareAndStartPlayback(preserveCurrentPosition: Bool = false) async {
        isResolvingStream = true
        streamError = nil
        dismissedUpNextPrompt = false
        dismissedIntroSkip = false
        activeIntroEndSeconds = nil
        showUpNextPill = false

        if fullDetailItem == nil && request.item.MediaSources == nil {
            if let det = await emby.fetchItemDetail(itemId: request.item.Id) {
                self.fullDetailItem = det
                if self.selectedMediaSourceId == nil {
                    self.selectedMediaSourceId = det.MediaSources?.first?.Id
                }
            }
        }

        let currentPos = mpvController.timeline.currentTime
        let resumeTarget: Double = {
            if preserveCurrentPosition && currentPos > 3 {
                return currentPos
            }
            if request.startFromBeginning {
                return 0
            }
            return max(item.resumeSeconds - 2.0, 0)
        }()

        cleanupAVPlayer()

        guard let resolved = await emby.resolvePlaybackStream(
            for: item,
            preferredMediaSourceId: selectedMediaSourceId,
            useUniversalEngine: !useAVPlayerMode,
            audioStreamIndex: request.preferredAudioStreamIndex,
            subtitleStreamIndex: request.preferredSubtitleStreamIndex
        ) else {
            streamError = "无法解析视频流地址，请检查网络或切换备用线路"
            isResolvingStream = false
            return
        }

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
            mpvController.setPaused(true)
            await startAVPlayer(resolved: resolved, resumeSeconds: resumeTarget)
        } else {
            let activeSource = resolved.mediaSource
            let allStreams = activeSource?.MediaStreams ?? item.MediaStreams ?? []
            let audioStreams = allStreams.filter { $0.Type == "Audio" }
            let embeddedSubStreams = allStreams.filter { $0.Type == "Subtitle" && $0.IsExternal != true }
            let externalSubStreams = allStreams.filter { $0.Type == "Subtitle" && $0.IsExternal == true }
            let rememberedSeries = item.isEpisode ? seriesMemory.profile(for: item.SeriesId) : nil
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

            let savedOnlineSubs = OnlineSubtitleService.shared.savedSubtitles(for: item.Id)
            let prechosenLocalPath = request.preferredLocalSubtitlePath
            let hasAutoSelectedSavedSub = !effectiveSubOff && (
                prechosenLocalPath != nil ||
                (request.preferredSubtitleStreamIndex == nil && savedOnlineSubs.contains(where: \.isSelectedDefault))
            )

            var externalSubsToAttach: [ExternalServerSubtitle] = []
            for saved in savedOnlineSubs {
                let path = OnlineSubtitleService.shared.localFileURL(for: saved, itemId: item.Id).path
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
                for (i, sub) in externalSubStreams.enumerated() {
                    if let subURL = emby.externalSubtitleURL(itemId: item.Id, mediaSourceId: ms.Id, stream: sub) {
                        let shouldAutoSelect: Bool = {
                            if effectiveSubOff || hasAutoSelectedSavedSub { return false }
                            if let wanted = request.preferredSubtitleStreamIndex {
                                return wanted == sub.Index
                            }
                            if let subLang = effectiveSubLang, !subLang.isEmpty {
                                return (sub.Language ?? "").localizedCaseInsensitiveContains(subLang) && i == 0
                            }
                            return embeddedSubStreams.isEmpty && i == 0
                        }()
                        externalSubsToAttach.append(ExternalServerSubtitle(
                            url: subURL.absoluteString,
                            title: sub.readableTitle,
                            lang: sub.Language ?? "chi",
                            autoSelect: shouldAutoSelect
                        ))
                    }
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
        hasReportedStart = true

        // Register Cmd+Q safe termination flush hook
        let capturedItem = item
        let capturedMsId = resolved.mediaSource?.Id ?? selectedMediaSourceId
        let capturedPsId = resolved.playSessionId
        let isAV = useAVPlayerMode
        let capturedAV = avPlayer
        let mpvRef = mpvController
        emby.activeSessionHook = EmbyService.ActivePlaybackSessionHook(
            item: capturedItem,
            mediaSourceId: capturedMsId,
            playSessionId: capturedPsId,
            hasReportedStart: { true },
            currentPositionProvider: { [weak mpvRef, weak capturedAV] in
                let pos = isAV ? (capturedAV?.currentTime().seconds ?? 0) : (mpvRef?.timeline.currentTime ?? 0)
                let dur = (mpvRef?.timeline.duration ?? 0) > 0 ? (mpvRef?.timeline.duration ?? 0) : capturedItem.durationSeconds
                return (pos, dur)
            },
            engineShutdown: { [weak mpvRef, weak capturedAV] in
                capturedAV?.pause()
                mpvRef?.shutdown()
            }
        )

        // Activate macOS System Media Center (AirPods, Physical F7/F8/F9 Media Keys & Control Center Now Playing)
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

        Task {
            await emby.reportPlaybackStart(
                itemId: item.Id,
                mediaSourceId: resolved.mediaSource?.Id ?? selectedMediaSourceId,
                playSessionId: resolved.playSessionId,
                positionTicks: startTicks
            )
        }
    }

    private func startAVPlayer(resolved: ResolvedPlaybackStream, resumeSeconds: Double) async {
        let asset = AVURLAsset(
            url: resolved.url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": resolved.headers]
        )
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        self.avPlayer = player

        if resumeSeconds > 3 {
            let target = CMTime(seconds: resumeSeconds, preferredTimescale: 600)
            await player.seek(to: target)
        }

        if let preLocalPath = request.preferredLocalSubtitlePath,
           let text = try? String(contentsOfFile: preLocalPath, encoding: .utf8) {
            self.externalCues = SubtitleParser.parse(text)
        } else if request.preferredSubtitleStreamIndex == nil,
                  !request.inheritedSubDisabled,
                  let saved = OnlineSubtitleService.shared.savedSubtitles(for: item.Id).first(where: \.isSelectedDefault),
                  let text = try? String(contentsOf: OnlineSubtitleService.shared.localFileURL(for: saved, itemId: item.Id), encoding: .utf8) {
            self.externalCues = SubtitleParser.parse(text)
        } else if let ms = resolved.mediaSource,
                  let sub = ms.MediaStreams?.first(where: { $0.Type == "Subtitle" && $0.isTextSubtitle }),
                  request.preferredSubtitleStreamIndex != -1 && !request.inheritedSubDisabled,
                  let vttURL = emby.externalSubtitleURL(itemId: item.Id, mediaSourceId: ms.Id, stream: sub) {
            if let (data, _) = try? await URLSession.shared.data(from: vttURL),
               let text = OnlineSubtitleService.decodeSubtitleBytesToUTF8(data) {
                self.externalCues = SubtitleParser.parse(text)
            }
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let sec = time.seconds
            guard sec.isFinite && sec >= 0 else { return }
            self.avIsPlaying = player.rate > 0
            if !self.externalCues.isEmpty {
                let nextCue = self.externalCues.first(where: { sec >= $0.startTime && sec <= $0.endTime })?.text ?? ""
                if self.activeCueText != nextCue {
                    self.activeCueText = nextCue
                }
            }
            self.handlePlaybackTick(seconds: sec, paused: player.rate == 0)
        }

        player.play()
        if avRate != 1.0 {
            player.rate = Float(avRate)
        }
    }

    /// Automatically populates same-season episode list when playback was launched directly from Home / Search / Favorites!
    private func hydrateEpisodeQueueIfNeeded() async {
        guard request.episodeQueue.isEmpty, request.item.isEpisode else { return }
        var targetItem = fullDetailItem ?? request.item
        if targetItem.SeriesId == nil {
            if let det = await emby.fetchItemDetail(itemId: targetItem.Id) {
                self.fullDetailItem = det
                targetItem = det
            }
        }
        guard let seriesId = targetItem.SeriesId, !seriesId.isEmpty else { return }
        let fetched = await emby.fetchEpisodes(seriesId: seriesId, seasonId: targetItem.SeasonId)
        let filtered: [EmbyItem] = {
            if targetItem.SeasonId == nil, let sNum = targetItem.ParentIndexNumber {
                let matchingSeason = fetched.filter { $0.ParentIndexNumber == sNum }
                if !matchingSeason.isEmpty { return matchingSeason }
            }
            return fetched
        }()
        if filtered.count > 1 {
            withAnimation(.easeOut(duration: 0.2)) {
                self.resolvedEpisodeQueue = filtered
            }
        }
    }

    private func handlePlaybackTick(seconds: Double, paused: Bool) {
        if let bounds = introChapterBounds, seconds >= bounds.start && seconds <= bounds.end - 3 {
            let shouldAutoSkip = item.isEpisode &&
                (seriesMemory.profile(for: item.SeriesId)?.autoSkipIntro == true) &&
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

        if nextEpisodeInQueue != nil {
            let total = mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds
            let outroStart = resolvedOutroStartSeconds(totalDuration: total)
            let wantUpNext = total > 180 && seconds >= outroStart && (total - seconds) > 0.5
            if showUpNextPill != wantUpNext {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showUpNextPill = wantUpNext
                }
            }
        } else if showUpNextPill {
            showUpNextPill = false
        }

        let now = CFAbsoluteTimeGetCurrent()
        let knownDur = mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds
        NowPlayingManager.shared.updateProgress(
            duration: knownDur,
            elapsed: seconds,
            rate: useAVPlayerMode ? avRate : mpvController.playbackSpeed,
            isPlaying: !paused
        )

        guard !clock.isMenuOpen, seconds > 1, now - clock.lastProgressReport >= 12 else { return }
        clock.lastProgressReport = now
        emby.recordLocalPlaybackProgress(item: item, seconds: seconds, knownDuration: knownDur)

        let ticks = Int64(seconds * 10_000_000)
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId
        Task {
            await emby.reportPlaybackProgress(
                itemId: item.Id,
                mediaSourceId: msId,
                playSessionId: psId,
                positionTicks: ticks,
                isPaused: paused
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
        let finalPos = useAVPlayerMode ? (avPlayer?.currentTime().seconds ?? 0) : mpvController.timeline.currentTime
        let knownDur = mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId

        // Synchronously commit local progress BEFORE unmounting player so Detail Page shows 100% fresh progress on Frame 1!
        if finalPos > 2 {
            emby.recordLocalPlaybackProgress(item: item, seconds: finalPos, knownDuration: knownDur)
        }

        if enteredFullscreenInPlayer,
           let win = NSApplication.shared.keyWindow,
           win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
        }

        teardownEngines()
        onClose()

        Task {
            if hasReportedStart {
                await emby.reportPlaybackStopped(
                    itemId: item.Id,
                    mediaSourceId: msId,
                    playSessionId: psId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000)
                )
            }
            await emby.fetchHomeContent(force: true)
        }
    }

    private func switchToEpisode(_ nextEp: EmbyItem) {
        MiniPlayerWindowCoordinator.isTransitioningEpisode = true
        emby.activeSessionHook = nil
        let finalPos = mpvController.timeline.currentTime
        let knownDur = mpvController.timeline.duration > 0 ? mpvController.timeline.duration : item.durationSeconds
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId

        if finalPos > 2 {
            emby.recordLocalPlaybackProgress(item: item, seconds: finalPos, knownDuration: knownDur)
        }

        // Capture current playback preferences to inherit seamlessly into the next episode!
        let currentSpeed = useAVPlayerMode ? avRate : mpvController.playbackSpeed
        let currentAudioLang = mpvController.audioTracks.first(where: \.isSelected)?.lang
        let currentSubOff = !useAVPlayerMode && mpvController.selectedSubtitleId == 0
        let currentSubLang = mpvController.subtitleTracks.first(where: \.isSelected)?.lang

        teardownEngines()

        Task {
            if hasReportedStart {
                await emby.reportPlaybackStopped(
                    itemId: item.Id,
                    mediaSourceId: msId,
                    playSessionId: psId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000)
                )
            }
        }

        onSwitchEpisode(PlaybackLaunchRequest(
            item: nextEp,
            episodeQueue: effectiveEpisodeQueue,
            inheritedSpeed: currentSpeed,
            inheritedAudioLang: currentAudioLang,
            inheritedSubLang: currentSubLang,
            inheritedSubDisabled: currentSubOff
        ))
    }

    private func cleanupAVPlayer() {
        if let player = avPlayer {
            player.pause()
            if let obs = avTimeObserver {
                player.removeTimeObserver(obs)
                avTimeObserver = nil
            }
        }
        avPlayer = nil
    }

    private func teardownEngines() {
        emby.activeSessionHook = nil
        NowPlayingManager.shared.deactivate()
        sleepBlocker.release()
        trickplay.reset()
        cleanupAVPlayer()
        mpvController.shutdown()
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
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
            let utf8URL = OnlineSubtitleService.normalizeLocalSubtitleFileToUTF8(sourceURL: url)
            let name = url.deletingPathExtension().lastPathComponent
            if useAVPlayerMode, let text = try? String(contentsOf: utf8URL, encoding: .utf8) {
                externalCues = SubtitleParser.parse(text)
            } else {
                mpvController.addExternalSubtitle(fileOrURL: utf8URL.path, title: "本地 · \(name)", lang: "chi")
            }
            triggerSubtitleLoadedToast("已挂载本地字幕：\(name)")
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
                win.toggleFullScreen(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.68) {
                    isMiniPlayerBinding = true
                    MiniPlayerWindowCoordinator.enterMiniPlayer(window: win)
                }
            } else {
                isMiniPlayerBinding = true
                MiniPlayerWindowCoordinator.enterMiniPlayer(window: win)
            }
        }
    }

    private func triggerVolumeScrollToast() {
        let now = CFAbsoluteTimeGetCurrent()
        clock.lastVolumeToastTime = now
        if !showVolumeToast {
            withAnimation(.easeOut(duration: 0.14)) {
                showVolumeToast = true
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
            if CFAbsoluteTimeGetCurrent() - clock.lastVolumeToastTime >= 0.98 {
                withAnimation(.easeOut(duration: 0.22)) {
                    showVolumeToast = false
                }
            }
        }
    }

    // MARK: - Ground-Truth AppKit Coordinate HUD State Machine (6-Scenario Precision)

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
            try? await Task.sleep(nanoseconds: 120_000_000)
            let now = CFAbsoluteTimeGetCurrent()
            let videoReady = useAVPlayerMode || mpvController.hasFirstFrame
            let hasContextPill = (showUpNextPill && !dismissedUpNextPrompt && nextEpisodeInQueue != nil)
                || (activeIntroEndSeconds != nil && !dismissedIntroSkip && !useAVPlayerMode)

            let cursor = clock.evaluateCursorState(
                hasStatsCard: showPlaybackStats,
                hasDrawer: (showEpisodeDrawer && hasEpisodeList) || showSubtitleSearchDrawer,
                hasContextAction: hasContextPill
            )

            // Wake immediately if physical cursor moved >= 2.5pt inside window
            if cursor.movedSignificantly {
                wakeFullHUD()
            }

            // Track window exit timestamp so leaving the window starts a clean 1.5s tidy countdown
            if clock.wasInsideWindow && !cursor.insideWindow {
                clock.lastWindowExitTime = now
            }
            clock.wasInsideWindow = cursor.insideWindow

            // 1. Paused State: Keep HUD permanently visible unless user explicitly single-clicked canvas to clear
            if !isCurrentlyPlaying {
                clock.lastActiveTime = now
                if !manuallyHiddenWhilePaused && !showHUD {
                    wakeFullHUD()
                }
                continue
            }

            // 2. Loading, Episode/Subtitle Drawer, Open NSMenu Dropdown, or Active Scrubber/Volume Drag: 100% Locked Open!
            let isInMenuRunLoop = (RunLoop.main.currentMode == .eventTracking)
            if !videoReady || showEpisodeDrawer || showSubtitleSearchDrawer || clock.isMenuOpen || isInMenuRunLoop || clock.isDraggingControl {
                clock.lastActiveTime = now
                NSCursor.setHiddenUntilMouseMoves(false)
                continue
            }

            // 3. Cursor Resting on ANY HUD Component (Pod + Hover Bubble, Top-Left, Top-Right Card, Context Pill):
            // 100% Permanently Locked Open — even if cursor hasn't moved 1px since HUD appeared!
            if showHUD && cursor.onHUDComponent {
                clock.wasOnHUDComponent = true
                clock.lastActiveTime = now
                NSCursor.setHiddenUntilMouseMoves(false)
                continue
            }

            // 4. Exact Moment Cursor Moves OFF a HUD Component onto Video Canvas:
            // Reset countdown to a fresh full 3.5s starting right now!
            if clock.wasOnHUDComponent && !cursor.onHUDComponent {
                clock.wasOnHUDComponent = false
                clock.lastActiveTime = now
            }

            // 5. Idle Countdown (3.5s inside window; 1.5s after leaving window)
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
        // Window-wide mouse move monitor catches movement over EVERY SwiftUI button & AppKit NSPopUpButton!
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

        // Vertical two-finger trackpad scroll / mouse wheel smooth volume adjustment
        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard !useAVPlayerMode,
                  let win = event.window,
                  win == (clock.canvasNSView?.window ?? NSApplication.shared.keyWindow) else {
                return event
            }
            // Allow EpisodeQuickDrawer / OnlineSubtitleSearchPanel to scroll normally when cursor is over the drawer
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
            let nextVol = min(max(mpvController.volume + delta, 0), 130)
            if abs(nextVol - mpvController.volume) > 0.05 {
                if nextVol > 5 { clock.preMuteVolume = nextVol }
                mpvController.setVolume(nextVol)
                triggerVolumeScrollToast()
            }
            return nil
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Pass all typing keys straight through when user is editing text inside the Online Subtitle Search field!
            if event.window?.firstResponder is NSText {
                if event.keyCode == 53 { // Esc exits text focus & closes subtitle drawer
                    event.window?.makeFirstResponder(nil)
                    if showSubtitleSearchDrawer {
                        withAnimation(.easeOut(duration: 0.2)) { showSubtitleSearchDrawer = false }
                    }
                    return nil
                }
                return event
            }

            switch event.keyCode {
            case 1: // S (Toggle Online Subtitle Search Drawer)
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                    if showSubtitleSearchDrawer {
                        withAnimation(.easeOut(duration: 0.2)) { showSubtitleSearchDrawer = false }
                    } else {
                        openOnlineSubtitleDrawer()
                    }
                    return nil
                }
                return event

            case 6: // Z (Subtitle Sync Earlier: -0.1s, or Shift+Z = -0.5s)
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if !useAVPlayerMode && mods.subtracting(.shift).isEmpty {
                    let step = mods.contains(.shift) ? -0.5 : -0.1
                    mpvController.adjustSubtitleDelay(by: step)
                    triggerSubtitleLoadedToast(String(format: "字幕同步：%+.1fs", mpvController.subtitleDelay))
                    return nil
                }
                return event

            case 7: // X (Subtitle Sync Later: +0.1s, or Shift+X = +0.5s)
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if !useAVPlayerMode && mods.subtracting(.shift).isEmpty {
                    let step = mods.contains(.shift) ? 0.5 : 0.1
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
                if useAVPlayerMode, let p = avPlayer {
                    let t = max(p.currentTime().seconds - 10, 0)
                    p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
                } else {
                    mpvController.seekRelative(by: -10)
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
                if !useAVPlayerMode {
                    wakeFullHUD()
                    mpvController.setVolume(mpvController.volume + 8)
                    return nil
                }
                return event

            case 125: // Down Arrow
                if !useAVPlayerMode {
                    wakeFullHUD()
                    mpvController.setVolume(mpvController.volume - 8)
                    return nil
                }
                return event

            case 3: // F
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                    wakeFullHUD()
                    toggleWindowFullscreen()
                    return nil
                }
                return event

            case 35: // P (Toggle Always-on-Top Mini Player PiP)
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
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
                    if useAVPlayerMode, let p = avPlayer {
                        let t = p.currentTime().seconds + 10
                        p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
                    } else {
                        mpvController.seekRelative(by: 10)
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

// MARK: - AppKit Canvas Click, Double-Click & Window-Drag Overlay

private struct PlayerCanvasInteractionOverlay: NSViewRepresentable {
    let onAttachView: (CanvasGestureNSView) -> Void
    let onSingleClick: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> CanvasGestureNSView {
        let v = CanvasGestureNSView()
        v.onSingleClick = onSingleClick
        v.onDoubleClick = onDoubleClick
        DispatchQueue.main.async {
            onAttachView(v)
        }
        return v
    }

    func updateNSView(_ nsView: CanvasGestureNSView, context: Context) {
        nsView.onSingleClick = onSingleClick
        nsView.onDoubleClick = onDoubleClick
        onAttachView(nsView)
    }

    final class CanvasGestureNSView: NSView {
        var onSingleClick: (() -> Void)?
        var onDoubleClick: (() -> Void)?

        private var downEvent: NSEvent?
        private var didDragWindow: Bool = false

        override func mouseDown(with event: NSEvent) {
            downEvent = event
            didDragWindow = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let win = window, !win.styleMask.contains(.fullScreen), let initial = downEvent else { return }
            let dx = abs(event.locationInWindow.x - initial.locationInWindow.x)
            let dy = abs(event.locationInWindow.y - initial.locationInWindow.y)
            if dx > 3 || dy > 3 {
                didDragWindow = true
                win.performDrag(with: initial)
            }
        }

        override func mouseUp(with event: NSEvent) {
            defer { downEvent = nil }
            guard !didDragWindow else { return }
            if event.clickCount == 2 {
                onDoubleClick?()
            } else if event.clickCount == 1 {
                onSingleClick?()
            }
        }
    }
}

// MARK: - Apple TV Adaptive Proportional Floating Liquid Glass Control Pod

private struct AppleTVFloatingControlPod: View {
    let podWidth: CGFloat
    let bottomMargin: CGFloat
    let isMiniPlayer: Bool
    @ObservedObject var controller: MPVPlayerController
    let timeline: MPVTimelineState // Intentionally NOT @ObservedObject here so Row 1 & Menus never rebuild on 3Hz time ticks!
    @ObservedObject var trickplay: TrickplayController
    let availableSources: [EmbyMediaSource]
    let selectedMediaSourceId: String?
    let fallbackDuration: Double
    let seriesId: String?
    let seriesProfile: SeriesPlaybackProfile?
    let hasEpisodeList: Bool
    @Binding var showEpisodeDrawer: Bool
    @Binding var showPlaybackStats: Bool
    let preMuteVolumeProvider: () -> Double
    let onSavePreMuteVolume: (Double) -> Void
    let onScrubberDragActiveChanged: (Bool) -> Void
    let onVolumeDragActiveChanged: (Bool) -> Void
    let onCardFrameChanged: (CGRect) -> Void
    let onUserInteract: () -> Void
    let onToggleMiniPlayer: () -> Void
    let onSelectMediaSource: (String) -> Void
    let onOpenOnlineSubtitleSearch: () -> Void
    let onPickLocalSubtitle: () -> Void
    let onShowSubtitleToast: (String) -> Void

    private var uiScale: CGFloat {
        min(max(podWidth / 640.0, 0.78), 1.14)
    }

    private var activeSpeed: Double {
        controller.playbackSpeed
    }

    private static func formatSpeed(_ spd: Double) -> String {
        let rounded = round(spd * 100.0) / 100.0
        let centi = Int(round(rounded * 100.0))
        if centi % 10 == 0 {
            return String(format: "%.1fx", rounded)
        }
        return String(format: "%.2fx", rounded)
    }

    private var speakerIconName: String {
        if controller.volume <= 1 { return "speaker.slash.fill" }
        if controller.volume < 45 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    var body: some View {
        VStack(spacing: round(15 * uiScale)) {
            // Row 1: Symmetrical ZStack ensuring Play/Pause sits at 100% exact center of the adaptive pod
            ZStack {
                HStack(spacing: 0) {
                    // Left Wing: Mute Toggle + Proportional Continuous Volume Track
                    HStack(spacing: 8) {
                        Button {
                            onUserInteract()
                            if controller.volume > 1 {
                                onSavePreMuteVolume(controller.volume)
                                controller.setVolume(0)
                            } else {
                                let restore = preMuteVolumeProvider()
                                controller.setVolume(restore > 5 ? restore : 100)
                            }
                        } label: {
                            Image(systemName: speakerIconName)
                                .font(.system(size: round(13.5 * uiScale), weight: .semibold))
                                .foregroundStyle(.white.opacity(0.86))
                                .frame(width: 20, height: 24)
                        }
                        .buttonStyle(.plain)

                        if podWidth >= 470 {
                            AppleTVMiniVolumeSlider(
                                volume: controller.volume,
                                onDragActiveChanged: onVolumeDragActiveChanged,
                                onChange: { newVol in
                                    onUserInteract()
                                    if newVol > 5 { onSavePreMuteVolume(newVol) }
                                    controller.setVolume(newVol)
                                }
                            )
                            .frame(width: round(70 * uiScale), height: 18)
                        }
                    }

                    Spacer(minLength: 0)

                    // Right Wing: Pure Native AppKit NSMenu Controls (Zero Submenu Flicker During Live Playback!)
                    HStack(spacing: podWidth < 470 ? 6 : 9) {
                        let isCustomSpeed = abs(activeSpeed - 1.0) > 0.01
                        Text(Self.formatSpeed(activeSpeed))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(isCustomSpeed ? .black : .white.opacity(0.88))
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 4)
                            .background(
                                isCustomSpeed ? Color.white.opacity(0.95) : Color.white.opacity(0.10),
                                in: Capsule()
                            )
                            .overlay {
                                NativeAppKitMenuHitTarget(tooltip: "播放倍速") { builder in
                                    for spd in [2.0, 1.75, 1.5, 1.25, 1.0] {
                                        builder.addItem(
                                            title: Self.formatSpeed(spd),
                                            checked: abs(activeSpeed - spd) < 0.01
                                        ) {
                                            onUserInteract()
                                            controller.setSpeed(spd)
                                            if let seriesId {
                                                SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                    $0.preferredSpeed = spd
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                        Image(systemName: controller.selectedSubtitleId > 0 ? "captions.bubble.fill" : "captions.bubble")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(controller.selectedSubtitleId > 0 ? 0.96 : 0.78))
                            .frame(width: 28, height: 28)
                            .overlay {
                                NativeAppKitMenuHitTarget(tooltip: "音轨与字幕") { builder in
                                    builder.addHeader("音轨")
                                    if controller.audioTracks.isEmpty {
                                        builder.addDisabledItem("默认音轨")
                                    } else {
                                        for track in controller.audioTracks {
                                            builder.addItem(
                                                title: track.displayLabel,
                                                checked: track.isSelected
                                            ) {
                                                onUserInteract()
                                                controller.selectAudioTrack(id: track.id)
                                                if let seriesId, !track.lang.isEmpty {
                                                    SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                        $0.preferredAudioLang = track.lang
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    builder.addSeparator()
                                    builder.addHeader("字幕")
                                    builder.addItem(
                                        title: "关闭",
                                        checked: controller.selectedSubtitleId == 0
                                    ) {
                                        onUserInteract()
                                        controller.selectSubtitleTrack(id: 0)
                                        if let seriesId {
                                            SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                $0.isSubDisabled = true
                                            }
                                        }
                                    }
                                    for sub in controller.subtitleTracks {
                                        builder.addItem(
                                            title: sub.displayLabel,
                                            checked: sub.isSelected
                                        ) {
                                            onUserInteract()
                                            controller.selectSubtitleTrack(id: sub.id)
                                            if let seriesId {
                                                SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                    $0.isSubDisabled = false
                                                    if !sub.lang.isEmpty {
                                                        $0.preferredSubLang = sub.lang
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    builder.addSeparator()
                                    builder.addItem(
                                        title: "在线搜索字幕...",
                                        symbolName: "magnifyingglass"
                                    ) {
                                        onUserInteract()
                                        onOpenOnlineSubtitleSearch()
                                    }
                                    builder.addItem(
                                        title: "挂载本地字幕...",
                                        symbolName: "plus.circle"
                                    ) {
                                        onUserInteract()
                                        onPickLocalSubtitle()
                                    }
                                }
                            }

                        if hasEpisodeList {
                            Button {
                                onUserInteract()
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) {
                                    showEpisodeDrawer.toggle()
                                }
                            } label: {
                                Image(systemName: showEpisodeDrawer ? "rectangle.stack.fill" : "rectangle.stack")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white.opacity(showEpisodeDrawer ? 1.0 : 0.80))
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                            .help("选集")
                        }

                        Button {
                            onUserInteract()
                            onToggleMiniPlayer()
                        } label: {
                            Image(systemName: isMiniPlayer ? "pip.exit" : "pip.enter")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(isMiniPlayer ? 1.0 : 0.80))
                                .frame(width: 26, height: 28)
                        }
                        .buttonStyle(.plain)
                        .help(isMiniPlayer ? "退出置顶小窗 (P)" : "置顶悬浮小窗 (P)")

                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.84))
                            .frame(width: 28, height: 28)
                            .overlay {
                                NativeAppKitMenuHitTarget(tooltip: "更多选项") { builder in
                                    if !availableSources.isEmpty {
                                        builder.addSubmenu(title: "视频源", symbolName: "film.stack") { sub in
                                            for src in availableSources {
                                                sub.addItem(
                                                    title: src.displayLabel,
                                                    checked: src.Id == selectedMediaSourceId
                                                ) {
                                                    onUserInteract()
                                                    onSelectMediaSource(src.Id)
                                                }
                                            }
                                        }
                                        builder.addSeparator()
                                    }

                                    builder.addSubmenu(title: "字幕外观与同步", symbolName: "captions.bubble") { sub in
                                        sub.addItem(
                                            title: "在线搜索字幕...",
                                            symbolName: "magnifyingglass"
                                        ) {
                                            onUserInteract()
                                            onOpenOnlineSubtitleSearch()
                                        }
                                        sub.addSeparator()
                                        sub.addHeader("ASS 样式")
                                        for mode in ASSRenderMode.allCases {
                                            sub.addItem(
                                                title: mode.menuTitle,
                                                checked: controller.assRenderMode == mode
                                            ) {
                                                onUserInteract()
                                                controller.setASSRenderMode(mode)
                                            }
                                        }

                                        sub.addSeparator()
                                        sub.addHeader("字幕字号")
                                        for (label, scale) in [("紧凑", 0.82), ("标准", 1.0), ("大号", 1.22), ("特大", 1.45)] {
                                            sub.addItem(
                                                title: label,
                                                checked: abs(controller.subtitleScale - scale) < 0.05
                                            ) {
                                                onUserInteract()
                                                controller.setSubtitleScale(scale)
                                            }
                                        }

                                        sub.addSeparator()
                                        sub.addHeader("平时贴底高度")
                                        for (label, liftPt) in [("贴底默认", 0.0), ("微距抬升", 16.0), ("适中偏上", 34.0)] {
                                            sub.addItem(
                                                title: label,
                                                checked: abs(controller.subtitleExtraLiftPt - liftPt) < 1.5
                                            ) {
                                                onUserInteract()
                                                controller.setSubtitleIdleLift(liftPt)
                                            }
                                        }

                                        sub.addSeparator()
                                        sub.addHeader("时间轴微调 (\(String(format: "%+.1fs", controller.subtitleDelay)))")
                                        sub.addItem(title: "提前 0.5 秒 (-0.5s)") { controller.adjustSubtitleDelay(by: -0.5) }
                                        sub.addItem(title: "提前 0.1 秒 (-0.1s)") { controller.adjustSubtitleDelay(by: -0.1) }
                                        sub.addItem(title: "重置同步 (0.0s)") { controller.adjustSubtitleDelay(by: 0) }
                                        sub.addItem(title: "延后 0.1 秒 (+0.1s)") { controller.adjustSubtitleDelay(by: 0.1) }
                                        sub.addItem(title: "延后 0.5 秒 (+0.5s)") { controller.adjustSubtitleDelay(by: 0.5) }
                                    }

                                    if let seriesId {
                                        let curPos = timeline.currentTime
                                        let totalDur = timeline.duration > 0 ? timeline.duration : fallbackDuration
                                        let remSec = max(totalDur - curPos, 0)
                                        let savedIntro = seriesProfile?.customIntroEndSeconds
                                        let savedOutro = seriesProfile?.customOutroLeadSeconds
                                        let autoSkip = seriesProfile?.autoSkipIntro == true

                                        builder.addSubmenu(title: "片头与片尾", symbolName: "forward.end") { sub in
                                            sub.addItem(
                                                title: "自动跳过本剧片头",
                                                checked: autoSkip
                                            ) {
                                                onUserInteract()
                                                SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                    $0.autoSkipIntro = !autoSkip
                                                }
                                                onShowSubtitleToast(!autoSkip ? "已开启本剧自动跳片头" : "已改为手动跳过片头")
                                            }

                                            sub.addSeparator()
                                            sub.addHeader("本剧片头时长")
                                            sub.addItem(
                                                title: "自动识别",
                                                checked: savedIntro == nil
                                            ) {
                                                onUserInteract()
                                                SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                    $0.customIntroEndSeconds = nil
                                                }
                                            }
                                            if curPos >= 10 && curPos <= 260 {
                                                sub.addItem(
                                                    title: "设当前位置为片头结束 (\(CinemaPlayerView.formatTime(curPos)))",
                                                    symbolName: "pin"
                                                ) {
                                                    onUserInteract()
                                                    let pinned = round(curPos)
                                                    SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                        $0.customIntroEndSeconds = pinned
                                                    }
                                                    onShowSubtitleToast("已记下本剧片头结束：\(CinemaPlayerView.formatTime(pinned))")
                                                }
                                            }
                                            for sec in [60.0, 85.0, 90.0, 120.0] {
                                                sub.addItem(
                                                    title: "固定 \(Int(sec)) 秒",
                                                    checked: savedIntro.map { abs($0 - sec) < 1.5 } ?? false
                                                ) {
                                                    onUserInteract()
                                                    SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                        $0.customIntroEndSeconds = sec
                                                    }
                                                }
                                            }

                                            sub.addSeparator()
                                            sub.addHeader("片尾下一集提示")
                                            sub.addItem(
                                                title: "自动识别（默认 20 秒）",
                                                checked: savedOutro == nil
                                            ) {
                                                onUserInteract()
                                                SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                    $0.customOutroLeadSeconds = nil
                                                }
                                            }
                                            if totalDur > 240 && remSec >= 15 && remSec <= 260 {
                                                sub.addItem(
                                                    title: "设当前位置为片尾起点 (剩余 \(CinemaPlayerView.formatTime(remSec)))",
                                                    symbolName: "pin"
                                                ) {
                                                    onUserInteract()
                                                    let pinnedLead = round(remSec)
                                                    SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                        $0.customOutroLeadSeconds = pinnedLead
                                                    }
                                                    onShowSubtitleToast("已记下本剧片尾提前 \(Int(pinnedLead)) 秒切集")
                                                }
                                            }
                                            for lead in [45.0, 60.0, 90.0, 120.0] {
                                                sub.addItem(
                                                    title: "剩余 \(Int(lead)) 秒",
                                                    checked: savedOutro.map { abs($0 - lead) < 1.5 } ?? false
                                                ) {
                                                    onUserInteract()
                                                    SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                        $0.customOutroLeadSeconds = lead
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    if !controller.chapters.isEmpty {
                                        builder.addSubmenu(title: "章节跳转", symbolName: "list.bullet.indent") { sub in
                                            for ch in controller.chapters {
                                                sub.addItem(
                                                    title: "\(CinemaPlayerView.formatTime(ch.timeSeconds)) · \(ch.title)"
                                                ) {
                                                    onUserInteract()
                                                    controller.seekAbsolute(to: ch.timeSeconds)
                                                }
                                            }
                                        }
                                    }

                                    builder.addSeparator()
                                    builder.addItem(
                                        title: showPlaybackStats ? "隐藏右上角播放信息" : "显示右上角播放信息",
                                        checked: showPlaybackStats
                                    ) {
                                        onUserInteract()
                                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                                            showPlaybackStats.toggle()
                                        }
                                    }
                                }
                            }
                    }
                }

                // Center Transport: Geometrically Locked at Dead-Center of Pod
                HStack(spacing: round(26 * uiScale)) {
                    Button {
                        onUserInteract()
                        controller.seekRelative(by: -10)
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: round(18 * uiScale), weight: .medium))
                            .foregroundStyle(.white.opacity(0.90))
                    }
                    .buttonStyle(.plain)
                    .help("快退 10 秒")

                    Button {
                        onUserInteract()
                        controller.togglePlayPause()
                    } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: round(24 * uiScale), weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: round(34 * uiScale), height: round(30 * uiScale))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(controller.isPlaying ? "暂停 (Space)" : "播放 (Space)")

                    Button {
                        onUserInteract()
                        controller.seekRelative(by: 10)
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: round(18 * uiScale), weight: .medium))
                            .foregroundStyle(.white.opacity(0.90))
                    }
                    .buttonStyle(.plain)
                    .help("快进 10 秒")
                }
            }

            // Row 2: Isolated High-Frequency Timeline Scrubber Subview
            PodTimelineScrubberRow(
                uiScale: uiScale,
                isMiniPlayer: isMiniPlayer,
                timeline: timeline,
                trickplay: trickplay,
                fallbackDuration: fallbackDuration,
                onScrubberDragActiveChanged: onScrubberDragActiveChanged,
                onUserInteract: onUserInteract,
                onSeekCommitted: { sec in
                    controller.seekAbsolute(to: sec)
                }
            )
        }
        .padding(.horizontal, round(21 * uiScale))
        .padding(.top, round(13 * uiScale))
        .padding(.bottom, round(11 * uiScale))
        .frame(width: podWidth)
        .liquidGlassRounded(cornerRadius: round(22 * uiScale))
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("PlayerRootSpace"))
        } action: { rect in
            onCardFrameChanged(rect)
        }
        .shadow(color: .black.opacity(0.50), radius: 22, y: 8)
        .padding(.bottom, bottomMargin)
    }
}

private struct PodTimelineScrubberRow: View {
    let uiScale: CGFloat
    let isMiniPlayer: Bool
    @ObservedObject var timeline: MPVTimelineState
    @ObservedObject var trickplay: TrickplayController
    let fallbackDuration: Double
    let onScrubberDragActiveChanged: (Bool) -> Void
    let onUserInteract: () -> Void
    let onSeekCommitted: (Double) -> Void

    @ViewState private var isDragging: Bool = false
    @ViewState private var dragPreviewSeconds: Double = 0

    private var shownPos: Double {
        isDragging ? dragPreviewSeconds : timeline.currentTime
    }

    private var shownDur: Double {
        timeline.duration > 0 ? timeline.duration : fallbackDuration
    }

    var body: some View {
        HStack(spacing: 11) {
            Text(CinemaPlayerView.formatTime(shownPos))
                .font(.system(size: round(11 * uiScale), weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: true, vertical: false)

            AppleTVTimelineScrubber(
                uiScale: uiScale,
                isMiniPlayer: isMiniPlayer,
                currentTime: shownPos,
                bufferedTime: timeline.cachedUntilTime,
                duration: shownDur,
                trickplay: trickplay,
                isDragging: $isDragging,
                onDragChanged: { sec in
                    onScrubberDragActiveChanged(true)
                    onUserInteract()
                    dragPreviewSeconds = sec
                },
                onSeekCommitted: { sec in
                    onScrubberDragActiveChanged(false)
                    onUserInteract()
                    onSeekCommitted(sec)
                }
            )
            .frame(maxWidth: .infinity)

            Text("-\(CinemaPlayerView.formatTime(max(shownDur - shownPos, 0)))")
                .font(.system(size: round(11 * uiScale), weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Native SwiftUI Cinema Subtitle Renderers (Top Annotation Slot + Bilingual Bottom Dialogue)

private struct AppleTVTopAnnotationSubtitleOverlay: View {
    @ObservedObject var subtitleState: MPVSubtitleState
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

private struct AppleTVSubtitleOverlay: View {
    @ObservedObject var subtitleState: MPVSubtitleState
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
                            // Multi-pass optical cinema stroke + halo: crisp over bright snow/sky without ugly black boxes!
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

// MARK: - Sleek Custom Monochrome Volume Slider

private struct AppleTVMiniVolumeSlider: View {
    let volume: Double // 0...100
    let onDragActiveChanged: (Bool) -> Void
    let onChange: (Double) -> Void

    @ViewState private var isHovered: Bool = false
    @ViewState private var isDragging: Bool = false

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let ratio = min(max(volume / 100.0, 0), 1)
            let trackH: CGFloat = (isHovered || isDragging) ? 5.5 : 4.0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(height: trackH)

                Capsule()
                    .fill(Color.white.opacity(0.94))
                    .frame(width: max(w * ratio, ratio > 0.01 ? trackH : 0), height: trackH)

                if isHovered || isDragging {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 11, height: 11)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .offset(x: min(max(w * ratio - 5.5, 0), max(w - 11, 0)))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        if !isDragging {
                            isDragging = true
                            onDragActiveChanged(true)
                        }
                        let pct = min(max(val.location.x / w, 0), 1) * 100.0
                        onChange(pct)
                    }
                    .onEnded { _ in
                        isDragging = false
                        onDragActiveChanged(false)
                    }
            )
        }
    }
}

// MARK: - Continuous Timeline Scrubber with Trickplay BIF / Chapter Thumbnail Card & Chapter Tick Anchors

private struct AppleTVTimelineScrubber: View {
    let uiScale: CGFloat
    let isMiniPlayer: Bool
    let currentTime: Double
    let bufferedTime: Double
    let duration: Double
    @ObservedObject var trickplay: TrickplayController
    @Binding var isDragging: Bool
    let onDragChanged: (Double) -> Void
    let onSeekCommitted: (Double) -> Void

    @ViewState private var isHovered = false
    @ViewState private var hoverX: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let safeDur = max(duration, 1)
            let progressRatio = min(max(currentTime / safeDur, 0), 1)
            let bufferedRatio = min(max(bufferedTime / safeDur, 0), 1)
            let hoverRatio = min(max(hoverX / width, 0), 1)
            let hoverTime = hoverRatio * safeDur
            let barHeight: CGFloat = (isHovered || isDragging) ? 6.0 : 4.0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: barHeight)

                if bufferedRatio > progressRatio {
                    Capsule()
                        .fill(Color.white.opacity(0.38))
                        .frame(width: width * bufferedRatio, height: barHeight)
                }

                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: max(width * progressRatio, barHeight), height: barHeight)

                // Chapter tick markers along the timeline bar
                if safeDur > 60 && width > 180 {
                    ForEach(trickplay.chapterMarkers) { ch in
                        let r = ch.startSeconds / safeDur
                        if r > 0.015 && r < 0.985 {
                            let overPlayed = r <= progressRatio
                            RoundedRectangle(cornerRadius: 1)
                                .fill(overPlayed ? Color.black.opacity(0.52) : Color.white.opacity(0.68))
                                .frame(width: 2, height: barHeight)
                                .offset(x: round(width * r) - 1)
                        }
                    }
                }

                if isHovered || isDragging {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.42), radius: 4, y: 1)
                        .offset(x: min(max(width * progressRatio - 6, 0), max(width - 12, 0)))
                }
            }
            .frame(height: 16)
            .overlay(alignment: .topLeading) {
                if isHovered || isDragging {
                    let targetSec = isDragging ? currentTime : hoverTime
                    let rawX = isDragging ? (width * progressRatio) : hoverX
                    let activeCh = trickplay.activeChapter(at: targetSec)
                    let bifImg = isMiniPlayer ? nil : trickplay.bifThumbnail(at: targetSec)
                    let chapterImgURL = (bifImg == nil && !isMiniPlayer) ? activeCh?.imageURL : nil
                    let hasRichPreview = !isMiniPlayer && (bifImg != nil || chapterImgURL != nil)
                    let podTopY = -round(58 * uiScale)

                    if hasRichPreview {
                        let cardW: CGFloat = 168
                        let clampedX = min(max(rawX, cardW * 0.5 - 6), max(width - cardW * 0.5 + 6, cardW * 0.5))
                        let hasChTitle = (activeCh?.title.isEmpty == false)
                        let cardHalfH: CGFloat = hasChTitle ? 66 : 58

                        VStack(spacing: 5) {
                            ZStack {
                                if let bifImg {
                                    Image(nsImage: bifImg)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else if let chapterImgURL {
                                    CachedRemoteImage(url: chapterImgURL, maxPixelSize: 360) {
                                        Color.white.opacity(0.08)
                                    }
                                }
                            }
                            .frame(width: cardW, height: 94)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                            )

                            VStack(spacing: 1.5) {
                                if let chTitle = activeCh?.title, !chTitle.isEmpty {
                                    Text(chTitle)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.78))
                                        .lineLimit(1)
                                        .frame(maxWidth: cardW - 8)
                                }
                                Text(CinemaPlayerView.formatTime(targetSec))
                                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(5)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(Color.black.opacity(0.84))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6)
                                )
                        )
                        .shadow(color: .black.opacity(0.55), radius: 14, y: 5)
                        .fixedSize()
                        .position(x: clampedX, y: podTopY - 12 - cardHalfH)
                        .allowsHitTesting(false)
                    } else if !isMiniPlayer, let chTitle = activeCh?.title, !chTitle.isEmpty {
                        let clampedX = min(max(rawX, 58), max(width - 58, 58))
                        HStack(spacing: 5) {
                            Text(chTitle)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.80))
                                .lineLimit(1)
                                .frame(maxWidth: 130)
                            Text("·")
                                .foregroundStyle(.white.opacity(0.45))
                            Text(CinemaPlayerView.formatTime(targetSec))
                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(Color.black.opacity(0.84), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                        .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
                        .fixedSize()
                        .position(x: clampedX, y: podTopY - 18)
                        .allowsHitTesting(false)
                    } else {
                        let clampedCenterX = min(max(rawX, 30), max(width - 30, 30))
                        Text(CinemaPlayerView.formatTime(targetSec))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 2.5)
                            .background(Color.black.opacity(0.82), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                            .fixedSize()
                            .position(x: clampedCenterX, y: -9)
                            .allowsHitTesting(false)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    if !isHovered { isHovered = true }
                    if abs(hoverX - loc.x) > 1.5 { hoverX = loc.x }
                case .ended:
                    isHovered = false
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let ratio = min(max(val.location.x / width, 0), 1)
                        if !isDragging { isDragging = true }
                        onDragChanged(ratio * safeDur)
                    }
                    .onEnded { val in
                        let ratio = min(max(val.location.x / width, 0), 1)
                        isDragging = false
                        onSeekCommitted(ratio * safeDur)
                    }
            )
        }
        .frame(height: 16)
    }
}

// MARK: - In-Player Floating Liquid Glass Episode Picker Drawer

private struct EpisodeQuickDrawer: View {
    let episodes: [EmbyItem]
    let currentEpisodeId: String
    @ObservedObject var emby: EmbyService
    let onSelectEpisode: (EmbyItem) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("选集（\(episodes.count)）")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(episodes) { ep in
                            let isPlaying = (ep.Id == currentEpisodeId)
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
                                            if !isPlaying && !ep.isPlayed && ep.progressRatio <= 0.005 {
                                                Circle()
                                                    .fill(Color.white.opacity(0.92))
                                                    .frame(width: 5.5, height: 5.5)
                                            }
                                            Text(ep.IndexNumber.map { "第 \($0) 集" } ?? (ep.episodeShortCode ?? ""))
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.60))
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
                                        .fill(isPlaying ? Color.white.opacity(0.16) : Color.white.opacity(0.03))
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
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

private struct TopRightPlaybackInfoCard: View {
    let sourceFileName: String
    let modeDescription: String
    let specBadges: [String]
    @ObservedObject var timeline: MPVTimelineState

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

private struct StartupPreRollCurtain: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    let viewportSize: CGSize
    let isResolvingStream: Bool
    @ObservedObject var timeline: MPVTimelineState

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

private struct MidPlaybackBufferBadge: View {
    @ObservedObject var timeline: MPVTimelineState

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

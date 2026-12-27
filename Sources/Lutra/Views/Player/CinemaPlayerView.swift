import SwiftUI
import AppKit
import AVFoundation
import Combine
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
    weak var playerWindow: NSWindow?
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
    func evaluateCursorState(
        hasStatsCard: Bool,
        hasDrawer: Bool,
        hasContextAction: Bool
    ) -> (insideWindow: Bool, onHUDComponent: Bool, movedSignificantly: Bool) {
        guard let nsView = canvasNSView ?? playerWindow?.contentView ?? NSApplication.shared.keyWindow?.contentView,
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

@MainActor
private final class PlayerEngineHolder: ObservableObject {
    private(set) var mpv: MPVPlayerController?
    private var mpvCancellable: AnyCancellable?
    let fallbackTimeline = MPVTimelineState()
    let fallbackSubtitleState = MPVSubtitleState()

    @discardableResult
    func ensureMPV() -> MPVPlayerController {
        if let existing = mpv { return existing }
        let ctrl = MPVPlayerController()
        self.mpv = ctrl
        self.mpvCancellable = ctrl.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        return ctrl
    }

    func shutdownMPV() {
        mpvCancellable?.cancel()
        mpvCancellable = nil
        mpv?.shutdown()
        mpv = nil
    }
}

private final class PlayerSessionBox {
    var lifecycle = PlayerSessionLifecycle()
    var nowPlayingOwnerToken: UUID?
    var preResolveTask: Task<Void, Never>?
    var reconnectTask: Task<Void, Never>?
    var activePlayMethod: EmbyPlayMethod = .directPlay
    var hasShutdown: Bool = false
}

// MARK: - Apple HIG Native Liquid Glass Cinema Player

struct CinemaPlayerView: View {
    let request: PlaybackLaunchRequest
    @ObservedObject var emby: EmbyService
    @Binding var isMiniPlayerBinding: Bool
    let onClose: () -> Void
    let onSwitchEpisode: (PlaybackLaunchRequest) -> Void

    @StateObject private var engineHolder = PlayerEngineHolder()
    @StateObject private var trickplay = TrickplayController()
    @ObservedObject private var seriesMemory = SeriesPlaybackMemoryStore.shared
    @ViewState private var avPlayer: AVPlayer?
    @ViewState private var avTimeObserver: Any?
    @ViewState private var avEndObserver: NSObjectProtocol?
    @ViewState private var avRate: Double = 1.0
    @ViewState private var avVolume: Double = 100.0
    @ViewState private var useAVPlayerMode: Bool = false

    private var mpvController: MPVPlayerController? { engineHolder.mpv }
    private var activeTimeline: MPVTimelineState { mpvController?.timeline ?? engineHolder.fallbackTimeline }
    private var activeSubtitleState: MPVSubtitleState { mpvController?.subtitleState ?? engineHolder.fallbackSubtitleState }
    private var mpvHasFirstFrame: Bool { mpvController?.hasFirstFrame ?? false }
    private var mpvPlayerError: String? { mpvController?.playerError }
    private var mpvIsBuffering: Bool { mpvController?.isBuffering ?? false }
    private var mpvDidReachEOF: Bool { mpvController?.didReachEOF ?? false }
    private var mpvSubtitleScale: Double { mpvController?.subtitleScale ?? 1.0 }
    private var mpvSubtitleExtraLiftPt: Double { mpvController?.subtitleExtraLiftPt ?? 0.0 }
    private var mpvPlaybackSpeed: Double { mpvController?.playbackSpeed ?? 1.0 }
    private var mpvChapters: [MPVChapterItem] { mpvController?.chapters ?? [] }
    private var mpvSubtitleDelay: Double { mpvController?.subtitleDelay ?? 0.0 }
    private var mpvVideoSpecBadges: [String] { mpvController?.videoSpecBadges ?? [] }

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
    @ViewState private var preResolvedNextCache: (itemId: String, detail: EmbyItem, stream: ResolvedPlaybackStream, resolvedAt: Date)? = nil
    @ViewState private var inFlightPreResolveNextId: String? = nil

    @ViewState private var keyDownMonitor: Any?
    @ViewState private var keyUpMonitor: Any?
    @ViewState private var mouseMoveMonitor: Any?
    @ViewState private var scrollWheelMonitor: Any?

    private let clock = InteractionClock()
    private let sessionBox = PlayerSessionBox()
    private let sleepBlocker = DisplaySleepBlocker()

    private var shouldPreventDisplaySleep: Bool {
        isCurrentlyPlaying && !mpvDidReachEOF && streamError == nil && mpvPlayerError == nil
    }

    private var item: EmbyItem { fullDetailItem ?? request.item }

    private var availableSources: [EmbyMediaSource] {
        if let pbSources = resolvedStream?.allMediaSources, !pbSources.isEmpty {
            return pbSources
        }
        return item.MediaSources ?? []
    }

    private var isCurrentlyPlaying: Bool {
        useAVPlayerMode ? avIsPlaying : (mpvController?.isPlaying ?? false)
    }

    private var activeCurrentTime: Double {
        if useAVPlayerMode {
            let sec = avPlayer?.currentTime().seconds ?? 0
            return sec.isFinite && sec >= 0 ? sec : 0
        }
        return mpvController?.accuratePlaybackTime ?? 0
    }

    private var activeDuration: Double {
        if useAVPlayerMode {
            if let dur = avPlayer?.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                return dur
            }
            return item.durationSeconds
        }
        if let mpvDur = mpvController?.timeline.duration, mpvDur.isFinite, mpvDur > 0 {
            return mpvDur
        }
        return item.durationSeconds
    }

    private var activeVolumePercentage: Double {
        useAVPlayerMode ? avVolume : (mpvController?.volume ?? avVolume)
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

        if !mpvChapters.isEmpty {
            let chs = mpvChapters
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

        for ch in mpvChapters where ch.timeSeconds > totalDuration * 0.62 && ch.timeSeconds < totalDuration - 5 {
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
            let isVideoReady = (useAVPlayerMode || mpvHasFirstFrame) &&
                streamError == nil && mpvPlayerError == nil
            let effectiveBottomPodVisible = showHUD && isVideoReady

            let idleSubtitleBottom: CGFloat = (isCompactMini ? 14 : (isWindowFullscreen ? 28 : 24)) +
                (isCompactMini ? 0 : CGFloat(mpvSubtitleExtraLiftPt))
            let liftedSubtitleBottom: CGFloat = max(measuredPodTotalHeight + (isCompactMini ? 10 : 16), idleSubtitleBottom)
            let bottomSyncAnimation: Animation = effectiveBottomPodVisible
                ? .spring(response: 0.34, dampingFraction: 0.88)
                : .easeInOut(duration: 0.50)

            ZStack {
                // 1. Edge-to-Edge Black Backing & Video Surface
                Color.black
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !useAVPlayerMode, let mpv = mpvController {
                    MPVVideoSurface(controller: mpv)
                        .equatable()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    PlayerCanvasInteractionOverlay(
                        onAttachView: { nsView in
                            clock.canvasNSView = nsView
                            if let win = nsView.window {
                                clock.playerWindow = win
                            }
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
                let isPreRollActive = streamError == nil && mpvPlayerError == nil &&
                    (isResolvingStream || (!useAVPlayerMode && !mpvHasFirstFrame))
                StartupPreRollCurtain(
                    item: item,
                    emby: emby,
                    viewportSize: CGSize(width: vw, height: vh),
                    isResolvingStream: isResolvingStream,
                    timeline: activeTimeline
                )
                .frame(width: vw, height: vh)
                .clipped()
                .opacity(isPreRollActive ? 1.0 : 0.0)
                .animation(.easeOut(duration: 0.48), value: isPreRollActive)
                .allowsHitTesting(false)

                // 3. Mid-Stream Buffering Indicator
                if !useAVPlayerMode && mpvHasFirstFrame && mpvIsBuffering && streamError == nil {
                    MidPlaybackBufferBadge(timeline: activeTimeline)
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
                                Text(String(format: "%.1fx", useAVPlayerMode ? avRate : mpvPlaybackSpeed))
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
                if !isAutoReconnecting, let err = streamError ?? mpvPlayerError {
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
                if streamError == nil && mpvPlayerError == nil {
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

                // 6B. Native SwiftUI Dual-Slot Subtitle Layer
                if streamError == nil && mpvPlayerError == nil {
                    VStack(spacing: 0) {
                        AppleTVTopAnnotationSubtitleOverlay(
                            subtitleState: activeSubtitleState,
                            scale: mpvSubtitleScale,
                            viewportHeight: vh
                        )
                        .padding(.horizontal, max(round(vw * 0.12), 64))
                        .padding(.top, isCompactMini ? 16 : (showHUD ? (isWindowFullscreen ? 104 : 92) : (isWindowFullscreen ? 42 : 32)))
                        .animation(.easeOut(duration: 0.28), value: showHUD)

                        Spacer(minLength: 0)

                        AppleTVSubtitleOverlay(
                            subtitleState: activeSubtitleState,
                            avFallbackText: useAVPlayerMode ? activeCueText : nil,
                            scale: mpvSubtitleScale,
                            viewportHeight: vh
                        )
                        .padding(.horizontal, max(round(vw * 0.08), 48))
                        .padding(.bottom, effectiveBottomPodVisible ? liftedSubtitleBottom : idleSubtitleBottom)
                        .animation(bottomSyncAnimation, value: effectiveBottomPodVisible)
                        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: mpvSubtitleExtraLiftPt)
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
                            targetDurationSeconds: activeDuration,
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

                    if !useAVPlayerMode, let mpv = mpvController {
                        AppleTVFloatingControlPod(
                            podWidth: adaptivePodWidth,
                            bottomMargin: isCompactMini ? 12 : (isWindowFullscreen ? 26 : 22),
                            isMiniPlayer: isMiniPlayerBinding,
                            controller: mpv,
                            timeline: mpv.timeline,
                            trickplay: trickplay,
                            availableSources: availableSources,
                            selectedMediaSourceId: selectedMediaSourceId ?? resolvedStream?.mediaSource?.Id,
                            fallbackDuration: item.durationSeconds,
                            seriesId: item.isEpisode ? item.SeriesId : nil,
                            seriesProfile: item.isEpisode ? seriesMemory.profile(for: item.SeriesId) : nil,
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
                mpvController?.setTelemetryVisible(vis)
                setWindowTrafficLightsVisible(vis, animated: true)
            }
            .onChange(of: showEpisodeDrawer) { _, open in
                if open { showSubtitleSearchDrawer = false }
            }
            .onChange(of: mpvChapters) { _, newChs in
                trickplay.updateChapters(item: item, mpvChapters: newChs, emby: emby)
            }
            .onChange(of: mpvSubtitleDelay) { _, newDelay in
                if item.isEpisode, let sid = item.SeriesId {
                    seriesMemory.update(for: sid) { $0.subtitleDelaySeconds = newDelay }
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: mpvHasFirstFrame) { _, ready in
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
            let dur = activeDuration
            let rate = useAVPlayerMode ? avRate : mpvPlaybackSpeed
            NowPlayingManager.shared.updateProgress(
                duration: dur,
                elapsed: curPos,
                rate: rate,
                isPlaying: playing,
                ownerToken: sessionBox.nowPlayingOwnerToken
            )
            if !playing {
                manuallyHiddenWhilePaused = false
                wakeFullHUD()
            } else {
                manuallyHiddenWhilePaused = false
                clock.lastActiveTime = CFAbsoluteTimeGetCurrent()
            }
        }
        .onChange(of: mpvPlayerError) { _, newErr in
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)
            guard let newErr, !newErr.isEmpty else { return }
            let gen = sessionBox.lifecycle.generation
            let stamp = sessionBox.lifecycle.stamp
            if (mpvController?.accuratePlaybackTime ?? 0) > 3 && autoReconnectCount < 2 {
                autoReconnectCount += 1
                isAutoReconnecting = true
                mpvController?.playerError = nil
                sessionBox.reconnectTask?.cancel()
                sessionBox.reconnectTask = Task {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled,
                          sessionBox.lifecycle.isCurrent(generation: gen, stamp: stamp),
                          emby.isCurrentSession(stamp) else { return }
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
            mpvController?.setMenuTrackingActive(true)
            wakeFullHUD()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            clock.isMenuOpen = false
            mpvController?.setMenuTrackingActive(false)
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
            sessionBox.hasShutdown = false
            MiniPlayerWindowCoordinator.isTransitioningEpisode = false
            ImagePipeline.shared.trimMemoryCache()
            let keyWin = NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow
            clock.playerWindow = keyWin
            isWindowFullscreen = keyWin?.styleMask.contains(.fullScreen) == true
            selectedMediaSourceId = request.mediaSourceId
            useAVPlayerMode = (emby.enginePreference == .nativeAVKit)
            let savedVol = UserDefaults.standard.object(forKey: "emby_player_volume") as? Double ?? 100.0
            avVolume = min(max(savedVol, 0), 100)

            let rememberedSeriesProfile = request.item.isEpisode ? seriesMemory.profile(for: request.item.SeriesId) : nil
            if !useAVPlayerMode {
                let mpv = engineHolder.ensureMPV()
                clock.preMuteVolume = max(mpv.volume, 50)
                if let initialSpd = request.inheritedSpeed ?? rememberedSeriesProfile?.preferredSpeed,
                   abs(initialSpd - 1.0) > 0.01 {
                    avRate = initialSpd
                    mpv.setSpeed(initialSpd)
                }
                if let rememberedDelay = rememberedSeriesProfile?.subtitleDelaySeconds,
                   abs(rememberedDelay) >= 0.05 {
                    mpv.setSubtitleDelay(rememberedDelay)
                }
                mpv.onPeriodicProgressTick = { pos, paused in
                    handlePlaybackTick(seconds: pos, paused: paused)
                }
            } else {
                clock.preMuteVolume = max(avVolume, 50)
                if let initialSpd = request.inheritedSpeed ?? rememberedSeriesProfile?.preferredSpeed,
                   abs(initialSpd - 1.0) > 0.01 {
                    avRate = initialSpd
                }
            }
            sleepBlocker.update(preventSleep: shouldPreventDisplaySleep)

            installKeyboardShortcuts()
            Task { await hydrateEpisodeQueueIfNeeded() }
            await prepareAndStartPlayback()
            await autoHideLoop()
        }
        .onChange(of: mpvDidReachEOF) { _, reached in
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
                if isMiniPlayerBinding, let win = clock.playerWindow ?? NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first {
                    isMiniPlayerBinding = false
                    MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: false, restoreTrafficLightsVisible: true)
                } else {
                    setWindowTrafficLightsVisible(true, animated: false)
                }
            }
            removeKeyboardShortcuts()
            let stopPayload = sessionBox.lifecycle.consumeStopIntent()
            let finalPos = activeCurrentTime
            teardownEngines()
            if let stopPayload, stopPayload.shouldReportStop, emby.isCurrentSession(stopPayload.stamp) {
                Task {
                    await emby.reportPlaybackStopped(
                        itemId: stopPayload.itemId,
                        mediaSourceId: stopPayload.mediaSourceId,
                        playSessionId: stopPayload.playSessionId,
                        positionTicks: Int64(max(finalPos, 0) * 10_000_000),
                        stamp: stopPayload.stamp
                    )
                }
            }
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

            if !isCompactMini {
                HStack(spacing: 10) {
                    if useAVPlayerMode {
                        Button {
                            openOnlineSubtitleDrawer()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "captions.bubble")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("字幕")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .help("在线搜索字幕 (S)")
                    }

                    TopRightPlaybackInfoCard(
                        sourceFileName: activeSourceFileName,
                        playMethod: resolvedStream?.playMethod,
                        modeDescription: resolvedStream?.modeDescription ?? "Direct Play",
                        specBadges: mpvVideoSpecBadges,
                        timeline: activeTimeline
                    )
                }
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
                    mpvController?.seekAbsolute(to: introEnd)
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

    private func prepareAndStartPlayback(preserveCurrentPosition: Bool = false) async {
        let stamp = request.sessionStamp ?? emby.currentSessionStamp
        guard let stamp, emby.isCurrentSession(stamp) else {
            streamError = "当前登录会话已失效，请返回重试"
            isResolvingStream = false
            return
        }

        isResolvingStream = true
        streamError = nil
        dismissedUpNextPrompt = false
        dismissedIntroSkip = false
        activeIntroEndSeconds = nil
        showUpNextPill = false

        if !preserveCurrentPosition, fullDetailItem == nil, let preDetail = request.preResolvedDetail {
            self.fullDetailItem = preDetail
        } else if fullDetailItem == nil && request.item.MediaSources == nil {
            if let det = await emby.fetchItemDetail(itemId: request.item.Id, stamp: stamp),
               !Task.isCancelled, emby.isCurrentSession(stamp) {
                self.fullDetailItem = det
            }
        }
        guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }

        // Apply per-series remembered multi-version video quality spec if user hasn't locked a specific MediaSourceId
        if self.selectedMediaSourceId == nil, let sources = item.MediaSources, !sources.isEmpty {
            let rememberedSig = item.isEpisode ? seriesMemory.profile(for: item.SeriesId)?.preferredVideoSpecSignature : nil
            let chosen = EmbyMediaSource.preferredSource(in: sources, matchingSignature: rememberedSig) ?? sources[0]
            self.selectedMediaSourceId = chosen.Id
        }

        let currentPos = activeCurrentTime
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

        let preStreamMatch: ResolvedPlaybackStream? = {
            guard !preserveCurrentPosition, let pre = request.preResolvedStream else { return nil }
            if selectedMediaSourceId == nil || selectedMediaSourceId == pre.mediaSource?.Id {
                return pre
            }
            return nil
        }()

        let resolvedOpt: ResolvedPlaybackStream?
        if let preStreamMatch {
            resolvedOpt = preStreamMatch
        } else {
            resolvedOpt = await emby.resolvePlaybackStream(
                for: item,
                preferredMediaSourceId: selectedMediaSourceId,
                useUniversalEngine: !useAVPlayerMode,
                audioStreamIndex: request.preferredAudioStreamIndex,
                subtitleStreamIndex: request.preferredSubtitleStreamIndex,
                stamp: stamp
            )
        }

        guard !Task.isCancelled, !sessionBox.hasShutdown, emby.isCurrentSession(stamp) else { return }

        guard let resolved = resolvedOpt else {
            streamError = "无法解析视频流地址，请检查网络或切换备用线路"
            isResolvingStream = false
            return
        }

        self.preResolvedNextCache = nil
        self.inFlightPreResolveNextId = nil

        self.resolvedStream = resolved
        if self.selectedMediaSourceId == nil {
            self.selectedMediaSourceId = resolved.mediaSource?.Id
        }
        isResolvingStream = false
        didAutoSkipIntroThisEpisode = false

        let sessionGen = sessionBox.lifecycle.beginSession(
            stamp: stamp,
            itemId: item.Id,
            mediaSourceId: resolved.mediaSource?.Id ?? selectedMediaSourceId,
            playSessionId: resolved.playSessionId
        )
        sessionBox.activePlayMethod = resolved.playMethod

        trickplay.configure(
            item: item,
            mediaSourceId: resolved.mediaSource?.Id,
            mpvChapters: mpvChapters,
            emby: emby
        )

        if useAVPlayerMode {
            mpvController?.setPaused(true)
            await startAVPlayer(resolved: resolved, resumeSeconds: resumeTarget, generation: sessionGen, stamp: stamp)
        } else {
            let mpv = engineHolder.ensureMPV()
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

            let savedOnlineSubs = OnlineSubtitleService.shared.savedSubtitles(for: item.Id, profileId: stamp.profileId)
            let prechosenLocalPath = request.preferredLocalSubtitlePath
            let hasAutoSelectedSavedSub = !effectiveSubOff && (
                prechosenLocalPath != nil ||
                (request.preferredSubtitleStreamIndex == nil && savedOnlineSubs.contains(where: \.isSelectedDefault))
            )

            var externalSubsToAttach: [ExternalServerSubtitle] = []
            for saved in savedOnlineSubs {
                guard let path = OnlineSubtitleService.shared.localFileURL(for: saved, itemId: item.Id, profileId: stamp.profileId)?.path else {
                    continue
                }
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

            mpv.loadStream(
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

        // Register Cmd+Q safe termination flush hook (uses idempotent lifecycle.consumeStopIntent!)
        let capturedItem = item
        let capturedMsId = resolved.mediaSource?.Id ?? selectedMediaSourceId
        let capturedPsId = resolved.playSessionId
        let isAV = useAVPlayerMode
        let capturedAV = avPlayer
        let mpvRef = mpvController
        let boxRef = sessionBox
        emby.activeSessionHook = EmbyService.ActivePlaybackSessionHook(
            stamp: stamp,
            item: capturedItem,
            mediaSourceId: capturedMsId,
            playSessionId: capturedPsId,
            playMethod: resolved.playMethod,
            hasReportedStart: { boxRef.lifecycle.canSendProgress || boxRef.lifecycle.startState == .pending },
            currentPositionProvider: { [weak mpvRef, weak capturedAV] in
                let pos: Double = {
                    if isAV {
                        let s = capturedAV?.currentTime().seconds ?? 0
                        return s.isFinite && s >= 0 ? s : 0
                    }
                    return mpvRef?.accuratePlaybackTime ?? 0
                }()
                let dur: Double = {
                    if isAV {
                        let d = capturedAV?.currentItem?.duration.seconds ?? 0
                        return d.isFinite && d > 0 ? d : capturedItem.durationSeconds
                    }
                    let d = mpvRef?.timeline.duration ?? 0
                    return d.isFinite && d > 0 ? d : capturedItem.durationSeconds
                }()
                return (pos, dur)
            },
            consumeStopIntent: {
                boxRef.lifecycle.consumeStopIntent(for: sessionGen)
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
        sessionBox.nowPlayingOwnerToken = NowPlayingManager.shared.activate(
            title: item.Name,
            subtitle: npSubtitle,
            artworkURL: emby.posterURL(for: item, maxWidth: 600),
            duration: activeDuration,
            elapsed: resumeTarget,
            rate: useAVPlayerMode ? avRate : mpvPlaybackSpeed,
            isPlaying: true,
            handlers: NowPlayingManager.Handlers(
                onPlay: {
                    if isAV { capturedAV?.play() } else { mpvRef?.setPaused(false) }
                },
                onPause: {
                    if isAV { capturedAV?.pause() } else { mpvRef?.setPaused(true) }
                },
                onTogglePlayPause: {
                    if isAV {
                        if (capturedAV?.rate ?? 0) > 0 { capturedAV?.pause() } else { capturedAV?.play() }
                    } else {
                        mpvRef?.togglePlayPause()
                    }
                },
                onSkipForward: { delta in
                    if isAV, let p = capturedAV {
                        p.seek(to: CMTime(seconds: p.currentTime().seconds + delta, preferredTimescale: 600))
                    } else {
                        mpvRef?.seekRelative(by: delta)
                    }
                },
                onSkipBackward: { delta in
                    if isAV, let p = capturedAV {
                        p.seek(to: CMTime(seconds: max(p.currentTime().seconds - delta, 0), preferredTimescale: 600))
                    } else {
                        mpvRef?.seekRelative(by: -delta)
                    }
                },
                onSeekTo: { targetSec in
                    if isAV, let p = capturedAV {
                        p.seek(to: CMTime(seconds: max(targetSec, 0), preferredTimescale: 600))
                    } else {
                        mpvRef?.seekAbsolute(to: targetSec)
                    }
                },
                onNextTrack: hasNext ? {
                    if let nextEp = nextEpisodeInQueue {
                        switchToEpisode(nextEp)
                    }
                } : nil
            )
        )

        if sessionBox.lifecycle.markStartPending(for: sessionGen) {
            Task {
                guard sessionBox.lifecycle.isCurrent(generation: sessionGen, stamp: stamp),
                      emby.isCurrentSession(stamp) else { return }
                sessionBox.lifecycle.markStartSent(for: sessionGen)
                await emby.reportPlaybackStart(
                    itemId: item.Id,
                    mediaSourceId: resolved.mediaSource?.Id ?? selectedMediaSourceId,
                    playSessionId: resolved.playSessionId,
                    positionTicks: startTicks,
                    playMethod: resolved.playMethod,
                    stamp: stamp
                )
                sessionBox.lifecycle.markStartConfirmed(for: sessionGen)
            }
        }
    }

    private func startAVPlayer(
        resolved: ResolvedPlaybackStream,
        resumeSeconds: Double,
        generation: UInt64,
        stamp: SessionStamp
    ) async {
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
        }
        guard !Task.isCancelled, sessionBox.lifecycle.isCurrent(generation: generation, stamp: stamp) else {
            player.pause()
            return
        }

        if let preLocalPath = request.preferredLocalSubtitlePath,
           let text = try? String(contentsOfFile: preLocalPath, encoding: .utf8) {
            self.externalCues = SubtitleParser.parse(text)
        } else if request.preferredSubtitleStreamIndex == nil,
                  !request.inheritedSubDisabled,
                  let saved = OnlineSubtitleService.shared.savedSubtitles(for: item.Id, profileId: stamp.profileId).first(where: \.isSelectedDefault),
                  let savedURL = OnlineSubtitleService.shared.localFileURL(for: saved, itemId: item.Id, profileId: stamp.profileId),
                  let text = try? String(contentsOf: savedURL, encoding: .utf8) {
            self.externalCues = SubtitleParser.parse(text)
        } else if let ms = resolved.mediaSource,
                  let sub = ms.MediaStreams?.first(where: { $0.Type == "Subtitle" && $0.isTextSubtitle }),
                  request.preferredSubtitleStreamIndex != -1 && !request.inheritedSubDisabled,
                  let vttURL = emby.externalSubtitleURL(itemId: item.Id, mediaSourceId: ms.Id, stream: sub),
                  NetworkSessionFactory.isAllowedDownloadURL(vttURL, allowedOrigin: emby.activeServerOriginURL) {
            let subSession = NetworkSessionFactory.makeEphemeralSession(
                timeout: 10,
                resourceTimeout: 15,
                userAgent: ClientIdentity.userAgent
            )
            defer { subSession.invalidateAndCancel() }
            if let (data, res) = try? await subSession.data(from: vttURL),
               sessionBox.lifecycle.isCurrent(generation: generation, stamp: stamp),
               (res as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true,
               let text = OnlineSubtitleService.decodeSubtitleBytesToUTF8(data) {
                self.externalCues = SubtitleParser.parse(text)
            }
        }

        guard sessionBox.lifecycle.isCurrent(generation: generation, stamp: stamp) else {
            player.pause()
            return
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            MainActor.assumeIsolated {
                guard sessionBox.lifecycle.isCurrent(generation: generation, stamp: stamp),
                      emby.isCurrentSession(stamp) else { return }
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
        }

        avEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                guard sessionBox.lifecycle.isCurrent(generation: generation, stamp: stamp),
                      emby.isCurrentSession(stamp) else { return }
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
        let stamp = request.sessionStamp ?? emby.currentSessionStamp
        guard let stamp, emby.isCurrentSession(stamp) else { return }
        var targetItem = fullDetailItem ?? request.item
        if targetItem.SeriesId == nil {
            if let det = await emby.fetchItemDetail(itemId: targetItem.Id, stamp: stamp),
               !Task.isCancelled, emby.isCurrentSession(stamp) {
                self.fullDetailItem = det
                targetItem = det
            }
        }
        guard !Task.isCancelled, emby.isCurrentSession(stamp),
              let seriesId = targetItem.SeriesId, !seriesId.isEmpty else { return }
        let fetched = await emby.fetchEpisodes(seriesId: seriesId, seasonId: targetItem.SeasonId, stamp: stamp)
        guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }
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
        guard sessionBox.lifecycle.canSendProgress || !sessionBox.lifecycle.didConsumeStop else { return }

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
                    mpvController?.seekAbsolute(to: bounds.end)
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

        let total = activeDuration
        if let nextEp = nextEpisodeInQueue {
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
               preResolvedNextCache?.itemId != nextEp.Id,
               inFlightPreResolveNextId != nextEp.Id {
                preResolveNextEpisodeMetadataOnce(nextEp)
            }
        } else if showUpNextPill {
            showUpNextPill = false
        }

        let now = CFAbsoluteTimeGetCurrent()
        NowPlayingManager.shared.updateProgress(
            duration: total,
            elapsed: seconds,
            rate: useAVPlayerMode ? avRate : mpvPlaybackSpeed,
            isPlaying: !paused,
            ownerToken: sessionBox.nowPlayingOwnerToken
        )

        guard !clock.isMenuOpen,
              sessionBox.lifecycle.canSendProgress,
              emby.isCurrentSession(sessionBox.lifecycle.stamp),
              seconds > 1,
              now - clock.lastProgressReport >= 12 else { return }
        clock.lastProgressReport = now
        emby.recordLocalPlaybackProgress(item: item, seconds: seconds, knownDuration: total)

        let ticks = Int64(seconds * 10_000_000)
        let msId = resolvedStream?.mediaSource?.Id ?? selectedMediaSourceId
        let psId = resolvedStream?.playSessionId
        let playMethod = sessionBox.activePlayMethod
        let stamp = sessionBox.lifecycle.stamp
        let gen = sessionBox.lifecycle.generation
        Task {
            guard sessionBox.lifecycle.isCurrent(generation: gen, stamp: stamp),
                  emby.isCurrentSession(stamp) else { return }
            _ = await emby.reportPlaybackProgress(
                itemId: item.Id,
                mediaSourceId: msId,
                playSessionId: psId,
                positionTicks: ticks,
                isPaused: paused,
                playMethod: playMethod,
                stamp: stamp
            )
        }
    }

    private func closeAndSyncProgress() {
        emby.activeSessionHook = nil
        NSCursor.setHiddenUntilMouseMoves(false)
        if isMiniPlayerBinding, let win = clock.playerWindow ?? NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first {
            isMiniPlayerBinding = false
            MiniPlayerWindowCoordinator.exitMiniPlayer(window: win, animate: true, restoreTrafficLightsVisible: true)
        } else {
            setWindowTrafficLightsVisible(true, animated: false)
        }
        let finalPos = activeCurrentTime
        let knownDur = activeDuration
        let stopPayload = sessionBox.lifecycle.consumeStopIntent()

        if finalPos > 2 && emby.isCurrentSession(stopPayload?.stamp) {
            emby.recordLocalPlaybackProgress(item: item, seconds: finalPos, knownDuration: knownDur)
        }

        if enteredFullscreenInPlayer,
           let win = clock.playerWindow ?? NSApplication.shared.keyWindow,
           win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
        }

        teardownEngines()
        onClose()

        Task {
            if let stopPayload, stopPayload.shouldReportStop, emby.isCurrentSession(stopPayload.stamp) {
                await emby.reportPlaybackStopped(
                    itemId: stopPayload.itemId,
                    mediaSourceId: stopPayload.mediaSourceId,
                    playSessionId: stopPayload.playSessionId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000),
                    stamp: stopPayload.stamp
                )
            }
            if emby.isCurrentSession(stopPayload?.stamp) {
                await emby.refreshContinueWatchingAfterPlayback()
            }
        }
    }

    private func switchToEpisode(_ nextEp: EmbyItem) {
        MiniPlayerWindowCoordinator.isTransitioningEpisode = true
        emby.activeSessionHook = nil
        let finalPos = activeCurrentTime
        let knownDur = activeDuration
        let stopPayload = sessionBox.lifecycle.consumeStopIntent()

        if finalPos > 2 && emby.isCurrentSession(stopPayload?.stamp) {
            emby.recordLocalPlaybackProgress(item: item, seconds: finalPos, knownDuration: knownDur)
        }

        let currentSpeed = useAVPlayerMode ? avRate : mpvPlaybackSpeed
        let currentAudioLang = mpvController?.audioTracks.first(where: \.isSelected)?.lang
        let currentSubOff = !useAVPlayerMode && (mpvController?.selectedSubtitleId == 0)
        let currentSubLang = mpvController?.subtitleTracks.first(where: \.isSelected)?.lang

        let validPreResolved: (detail: EmbyItem, stream: ResolvedPlaybackStream)? = {
            guard let pre = preResolvedNextCache,
                  pre.itemId == nextEp.Id,
                  Date().timeIntervalSince(pre.resolvedAt) < 90 else {
                return nil
            }
            return (pre.detail, pre.stream)
        }()

        teardownEngines()

        Task {
            if let stopPayload, stopPayload.shouldReportStop, emby.isCurrentSession(stopPayload.stamp) {
                await emby.reportPlaybackStopped(
                    itemId: stopPayload.itemId,
                    mediaSourceId: stopPayload.mediaSourceId,
                    playSessionId: stopPayload.playSessionId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000),
                    stamp: stopPayload.stamp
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
            preResolvedStream: validPreResolved?.stream,
            sessionStamp: stopPayload?.stamp ?? emby.currentSessionStamp
        ))
    }

    private func preResolveNextEpisodeMetadataOnce(_ nextEp: EmbyItem) {
        let gen = sessionBox.lifecycle.generation
        let stamp = sessionBox.lifecycle.stamp
        guard let stamp, emby.isCurrentSession(stamp) else { return }
        inFlightPreResolveNextId = nextEp.Id
        let useUniversal = !useAVPlayerMode
        let rememberedSig = nextEp.isEpisode ? seriesMemory.profile(for: nextEp.SeriesId)?.preferredVideoSpecSignature : nil

        sessionBox.preResolveTask?.cancel()
        sessionBox.preResolveTask = Task {
            let detail: EmbyItem
            if nextEp.MediaSources != nil {
                detail = nextEp
            } else if let fetched = await emby.fetchItemDetail(itemId: nextEp.Id, stamp: stamp),
                      !Task.isCancelled, emby.isCurrentSession(stamp) {
                detail = fetched
            } else {
                detail = nextEp
            }
            guard !Task.isCancelled,
                  sessionBox.lifecycle.isCurrent(generation: gen, stamp: stamp),
                  emby.isCurrentSession(stamp) else { return }

            let chosenSourceId: String? = {
                guard let sources = detail.MediaSources, !sources.isEmpty else { return nil }
                return (EmbyMediaSource.preferredSource(in: sources, matchingSignature: rememberedSig) ?? sources[0]).Id
            }()

            if let stream = await emby.resolvePlaybackStream(
                for: detail,
                preferredMediaSourceId: chosenSourceId,
                useUniversalEngine: useUniversal,
                stamp: stamp
            ),
               !Task.isCancelled,
               sessionBox.lifecycle.isCurrent(generation: gen, stamp: stamp),
               emby.isCurrentSession(stamp) {
                self.preResolvedNextCache = (
                    itemId: nextEp.Id,
                    detail: detail,
                    stream: stream,
                    resolvedAt: Date()
                )
            }
        }
    }

    private func cleanupAVPlayer() {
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
    }

    private func teardownEngines() {
        sessionBox.hasShutdown = true
        sessionBox.preResolveTask?.cancel()
        sessionBox.preResolveTask = nil
        sessionBox.reconnectTask?.cancel()
        sessionBox.reconnectTask = nil
        emby.activeSessionHook = nil
        NowPlayingManager.shared.deactivate(ownerToken: sessionBox.nowPlayingOwnerToken)
        sessionBox.nowPlayingOwnerToken = nil
        sleepBlocker.release()
        trickplay.reset()
        cleanupAVPlayer()
        engineHolder.shutdownMPV()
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
            mpvController?.addExternalSubtitle(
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
                mpvController?.addExternalSubtitle(fileOrURL: utf8URL.path, title: "本地 · \(name)", lang: "chi")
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

    private func applyUnifiedVolume(_ newVol: Double) {
        if useAVPlayerMode {
            let clamped = min(max(newVol, 0), 100)
            avVolume = clamped
            avPlayer?.volume = Float(clamped / 100.0)
            UserDefaults.standard.set(clamped, forKey: "emby_player_volume")
        } else {
            let clamped = min(max(newVol, 0), 130)
            mpvController?.setVolume(clamped)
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
                mpvController?.setVolume(0)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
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
            try? await Task.sleep(nanoseconds: 120_000_000)
            let now = CFAbsoluteTimeGetCurrent()
            let videoReady = useAVPlayerMode || mpvHasFirstFrame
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
        mouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { event in
            guard !clock.isMenuOpen,
                  let hostWin = clock.playerWindow ?? clock.canvasNSView?.window ?? NSApplication.shared.keyWindow,
                  event.window === hostWin else {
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
            guard let hostWin = clock.playerWindow ?? clock.canvasNSView?.window ?? NSApplication.shared.keyWindow,
                  event.window === hostWin else {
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
            guard let hostWin = clock.playerWindow ?? clock.canvasNSView?.window ?? NSApplication.shared.keyWindow,
                  event.window === hostWin else {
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
            case 1: // S (Toggle Online Subtitle Search Drawer)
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
                if !useAVPlayerMode, let mpv = mpvController, cleanMods.isEmpty {
                    let result = mpv.cycleSubtitleTrack()
                    if item.isEpisode, let sid = item.SeriesId {
                        seriesMemory.update(for: sid) {
                            if let tr = result.selectedTrack {
                                $0.isSubDisabled = false
                                if !tr.lang.isEmpty { $0.preferredSubLang = tr.lang }
                            } else if mpv.selectedSubtitleId == 0 {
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
                        mpvController?.stepFrame(forward: false)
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
                        mpvController?.stepFrame(forward: true)
                    }
                    wakeFullHUD()
                    triggerSubtitleLoadedToast("逐帧前进")
                    return nil
                }
                return event

            case 6: // Z (Subtitle Sync Earlier: -0.1s, or Shift+Z = -0.5s)
                if !useAVPlayerMode, let mpv = mpvController, cleanMods.subtracting(.shift).isEmpty {
                    let step = cleanMods.contains(.shift) ? -0.5 : -0.1
                    mpv.adjustSubtitleDelay(by: step)
                    triggerSubtitleLoadedToast(String(format: "字幕同步：%+.1fs", mpv.subtitleDelay))
                    return nil
                }
                return event

            case 7: // X (Subtitle Sync Later: +0.1s, or Shift+X = +0.5s)
                if !useAVPlayerMode, let mpv = mpvController, cleanMods.subtracting(.shift).isEmpty {
                    let step = cleanMods.contains(.shift) ? 0.5 : 0.1
                    mpv.adjustSubtitleDelay(by: step)
                    triggerSubtitleLoadedToast(String(format: "字幕同步：%+.1fs", mpv.subtitleDelay))
                    return nil
                }
                return event

            case 49: // Space
                wakeFullHUD()
                if useAVPlayerMode {
                    if avIsPlaying { avPlayer?.pause() } else { avPlayer?.play() }
                } else {
                    mpvController?.togglePlayPause()
                }
                return nil

            case 123: // Left Arrow (-10s)
                wakeFullHUD()
                if useAVPlayerMode, let p = avPlayer {
                    let t = max(p.currentTime().seconds - 10, 0)
                    p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
                } else {
                    mpvController?.seekRelative(by: -10)
                }
                return nil

            case 124: // Right Arrow (Tap = +10s; Hold = Temporary 2.0x Fast-Forward)
                if !event.isARepeat {
                    clock.isRightArrowDown = true
                    clock.didEnterHoldFastForward = false
                    clock.preHoldSpeed = useAVPlayerMode ? avRate : mpvPlaybackSpeed
                } else if clock.isRightArrowDown && !clock.didEnterHoldFastForward {
                    clock.didEnterHoldFastForward = true
                    let boostSpeed = max(clock.preHoldSpeed, 2.0)
                    if useAVPlayerMode {
                        avRate = boostSpeed
                        avPlayer?.rate = Float(boostSpeed)
                    } else {
                        mpvController?.setSpeed(boostSpeed)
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
                    hostWin.makeFirstResponder(nil)
                    withAnimation(.easeOut(duration: 0.2)) { showSubtitleSearchDrawer = false }
                } else if showEpisodeDrawer {
                    withAnimation(.easeOut(duration: 0.2)) { showEpisodeDrawer = false }
                } else if isMiniPlayerBinding {
                    toggleMiniPlayerMode()
                } else if hostWin.styleMask.contains(.fullScreen) {
                    hostWin.toggleFullScreen(nil)
                } else {
                    closeAndSyncProgress()
                }
                return nil

            default:
                return event
            }
        }

        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            guard let hostWin = clock.playerWindow ?? clock.canvasNSView?.window ?? NSApplication.shared.keyWindow,
                  event.window === hostWin else {
                return event
            }
            if event.window?.firstResponder is NSText {
                return event
            }
            if event.keyCode == 124 && clock.isRightArrowDown {
                clock.isRightArrowDown = false
                if clock.didEnterHoldFastForward {
                    clock.didEnterHoldFastForward = false
                    let restore = clock.preHoldSpeed
                    if useAVPlayerMode {
                        avRate = restore
                        avPlayer?.rate = Float(restore)
                    } else {
                        mpvController?.setSpeed(restore)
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
                        mpvController?.seekRelative(by: 10)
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

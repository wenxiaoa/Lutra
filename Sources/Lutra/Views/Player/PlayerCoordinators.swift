import AppKit
import Combine
import IOKit.pwr_mgt
import SwiftUI

// MARK: - Playback Policy Helpers (Pure & Unit-Testable)

struct MediaVersionSwitchResolution: Equatable, Sendable {
    let targetSeconds: Double
    let wasAdjustedForDurationMismatch: Bool
    let noticeMessage: String?
}

enum MediaVersionSwitchPolicy {
    static func resolvePosition(
        currentSeconds: Double,
        oldDuration: Double,
        newDuration: Double
    ) -> MediaVersionSwitchResolution {
        guard currentSeconds.isFinite, currentSeconds > 3 else {
            return MediaVersionSwitchResolution(targetSeconds: 0, wasAdjustedForDurationMismatch: false, noticeMessage: nil)
        }
        guard newDuration.isFinite, newDuration > 1 else {
            return MediaVersionSwitchResolution(targetSeconds: currentSeconds, wasAdjustedForDurationMismatch: false, noticeMessage: nil)
        }

        let hasSignificantMismatch = oldDuration.isFinite
            && oldDuration > 60
            && newDuration > 60
            && abs(newDuration - oldDuration) > max(30.0, oldDuration * 0.05)

        if hasSignificantMismatch {
            if currentSeconds >= newDuration - 5 {
                let clamped = newDuration > 15 ? max(newDuration - 10, 0) : 0
                return MediaVersionSwitchResolution(
                    targetSeconds: clamped,
                    wasAdjustedForDurationMismatch: true,
                    noticeMessage: "新版本时长较短，已自动调整播放进度"
                )
            }
            return MediaVersionSwitchResolution(
                targetSeconds: currentSeconds,
                wasAdjustedForDurationMismatch: true,
                noticeMessage: "所选版本与原片源时长差异较大，进度可能存在偏移"
            )
        }

        if currentSeconds >= newDuration - 5 {
            return MediaVersionSwitchResolution(
                targetSeconds: max(newDuration - 5, 0),
                wasAdjustedForDurationMismatch: true,
                noticeMessage: nil
            )
        }

        return MediaVersionSwitchResolution(
            targetSeconds: currentSeconds,
            wasAdjustedForDurationMismatch: false,
            noticeMessage: nil
        )
    }
}

enum CrossSeasonResolver {
    static func nextRegularSeason(after currentSeasonNumber: Int, in seasons: [EmbyItem]) -> EmbyItem? {
        let floorSeason = max(currentSeasonNumber, 0)
        return seasons
            .filter { ($0.IndexNumber ?? 0) > floorSeason }
            .sorted { ($0.IndexNumber ?? 0) < ($1.IndexNumber ?? 0) }
            .first
    }
}

// MARK: - Display Sleep Blocker

/// Acquires macOS IOKit `PreventUserIdleDisplaySleep` + `ProcessInfo` activity while video is actively playing,
/// and releases immediately on pause, EOF, error, or player exit so display never auto-locks mid-movie.
final class DisplaySleepBlocker {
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

// MARK: - Mini-Player Window Coordinator (Protects Main Window Autosave Frame)

@MainActor
enum MiniPlayerWindowCoordinator {
    static var savedNormalFrame: NSRect?
    static var isTransitioningEpisode: Bool = false
    static var isMiniPlayerActive: Bool = false
    static var isPlayerViewActive: Bool = false

    static func enterMiniPlayer(window win: NSWindow) {
        isMiniPlayerActive = true
        if savedNormalFrame == nil {
            savedNormalFrame = win.frame
        }
        // Detach autosave while in floating PiP so the small PiP frame never overwrites the normal window frame.
        win.setFrameAutosaveName("")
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
        isMiniPlayerActive = false
        win.level = .normal
        win.collectionBehavior.remove(.canJoinAllSpaces)
        win.resizeIncrements = NSSize(width: 1, height: 1)

        if let saved = savedNormalFrame {
            win.setFrame(saved, display: true, animate: animate)
            savedNormalFrame = nil
        }
        win.contentMinSize = NSSize(width: 1060, height: 680)
        if !win.styleMask.contains(.fullScreen) {
            // Save the restored normal frame FIRST before re-attaching autosave, otherwise AppKit
            // immediately snaps the window back to the previous cached frame on setFrameAutosaveName.
            win.saveFrame(usingName: LutraAppDelegate.mainWindowAutosaveName)
            win.setFrameAutosaveName(LutraAppDelegate.mainWindowAutosaveName)
        }

        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let btn = win.standardWindowButton(type) {
                btn.isHidden = false
                btn.alphaValue = restoreTrafficLightsVisible ? 1.0 : 0.0
            }
        }
    }
}

// MARK: - HUD Interaction Clock & Geometry Cache

final class InteractionClock {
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

// MARK: - Player Engine Holder & Session Box

@MainActor
final class PlayerEngineHolder: ObservableObject {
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

final class PlayerSessionBox {
    var lifecycle = PlayerSessionLifecycle()
    var nowPlayingOwnerToken: UUID?
    var preResolveTask: Task<Void, Never>?
    var reconnectTask: Task<Void, Never>?
    var subtitleToastTask: Task<Void, Never>?
    var volumeToastTask: Task<Void, Never>?
    var miniPlayerTransitionTask: Task<Void, Never>?
    var episodeHydrationTask: Task<Void, Never>?
    var activePlayMethod: EmbyPlayMethod = .directPlay
    var hasShutdown: Bool = false

    func cancelAllTasks() {
        preResolveTask?.cancel()
        preResolveTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        subtitleToastTask?.cancel()
        subtitleToastTask = nil
        volumeToastTask?.cancel()
        volumeToastTask = nil
        miniPlayerTransitionTask?.cancel()
        miniPlayerTransitionTask = nil
        episodeHydrationTask?.cancel()
        episodeHydrationTask = nil
    }
}

// MARK: - AppKit Canvas Click, Double-Click & Window-Drag Overlay

struct PlayerCanvasInteractionOverlay: NSViewRepresentable {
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

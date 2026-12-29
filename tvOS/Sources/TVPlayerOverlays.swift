import SwiftUI
import UIKit

// MARK: - Apple TV+ Minimalist OSD (Bottom Title + Circular Glass Buttons + Scrubber)

struct TVMinimalistPlayerHUDView: View {
    enum HUDControl: Hashable {
        case episodes
        case subtitles
        case speed
        case more
    }

    let timeline: MPVTimelineState
    @ObservedObject var trickplay: TrickplayController
    let currentItem: EmbyItem
    let sourceFileName: String
    let modeDescription: String
    let specBadges: [String]
    let isPlaying: Bool
    let isBuffering: Bool
    let playbackSpeed: Double
    let hasEpisodes: Bool
    let hasActiveSubtitle: Bool
    let scrubPreviewTime: Double?
    let scrubDeltaSeconds: Double?
    let showOSD: Bool
    let isInteractive: Bool
    let activeMenu: TVPlayerQuickMenu?
    var onUserInteraction: () -> Void
    var onOpenMenu: (TVPlayerQuickMenu) -> Void

    private static let actionCircleDiameter: CGFloat = 70

    @FocusState private var focusedButton: HUDControl?
    @State private var lastFocusedControl: HUDControl = .subtitles

    private var effectiveDuration: Double {
        timeline.duration > 0 ? timeline.duration : currentItem.durationSeconds
    }

    private var displayedTime: Double {
        scrubPreviewTime ?? timeline.currentTime
    }

    private var isCustomSpeed: Bool {
        abs(playbackSpeed - 1.0) >= 0.02
    }

    private var primaryTitle: String {
        currentItem.isEpisode ? (currentItem.SeriesName ?? currentItem.Name) : currentItem.Name
    }

    private var secondarySubtitle: String? {
        if currentItem.isEpisode {
            let parts = [currentItem.episodeShortCode, currentItem.Name].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        if let year = currentItem.ProductionYear {
            return String(year)
        }
        return nil
    }

    private var focusedHintText: String {
        switch focusedButton {
        case .episodes:
            return "选集"
        case .subtitles:
            return "字幕"
        case .speed:
            return isCustomSpeed ? "倍速 · \(TVCinemaPlayerView.formatSpeed(playbackSpeed))" : "倍速"
        case .more:
            return "更多"
        case nil:
            return ""
        }
    }

    var body: some View {
        ZStack {
            VStack {
            if showOSD && (!specBadges.isEmpty || !sourceFileName.isEmpty) {
                HStack {
                    Spacer()
                    TVTopRightPlaybackInfoCard(
                        sourceFileName: sourceFileName,
                        modeDescription: modeDescription,
                        specBadges: specBadges,
                        timeline: timeline
                    )
                }
                .padding(.horizontal, 80)
                .padding(.top, 52)
                .padding(.bottom, 20)
                .background(
                    LinearGradient(colors: [.black.opacity(0.52), .clear], startPoint: .top, endPoint: .bottom)
                )
                .allowsHitTesting(false)
            }

            Spacer()

            if showOSD {
                VStack(alignment: .leading, spacing: 22) {
                    if !isInteractive && activeMenu == nil {
                        HStack(alignment: .bottom, spacing: 20) {
                            if let bifImg = trickplay.bifThumbnail(at: displayedTime) {
                                Image(uiImage: bifImg)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(height: 150)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(Color.white.opacity(0.4), lineWidth: 2)
                                    )
                            }
                            if let delta = scrubDeltaSeconds, abs(delta) >= 1 {
                                Text(Self.formatScrubDelta(delta))
                                    .font(.caption)
                                    .fontWeight(.bold)
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                                    .tvLiquidGlassCapsule(interactive: false)
                            }
                        }
                        .allowsHitTesting(false)
                    }

                    HStack(alignment: .bottom, spacing: 32) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(primaryTitle)
                                .font(.title3)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if let subtitle = secondarySubtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .fontWeight(.medium)
                                    .foregroundStyle(.white.opacity(0.76))
                                    .lineLimit(1)
                            }
                        }
                        .allowsHitTesting(false)

                        Spacer(minLength: 24)

                        if isInteractive || activeMenu != nil {
                            VStack(alignment: .trailing, spacing: 10) {
                                Text(activeMenu == nil ? focusedHintText : "")
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.white.opacity(0.84))
                                    .frame(height: 24, alignment: .trailing)
                                    .opacity(activeMenu == nil && !focusedHintText.isEmpty ? 1 : 0)
                                    .animation(.easeInOut(duration: 0.14), value: focusedHintText)
                                    .allowsHitTesting(false)

                                if isInteractive {
                                    TVGlassContainer(spacing: 16) {
                                        HStack(spacing: 16) {
                                            if hasEpisodes {
                                                Button {
                                                    lastFocusedControl = .episodes
                                                    onOpenMenu(.episodes)
                                                } label: {
                                                    Image(systemName: "rectangle.stack")
                                                        .font(.system(size: 22, weight: .semibold))
                                                }
                                                .buttonStyle(TVPlayerHUDCircleButtonStyle(diameter: Self.actionCircleDiameter))
                                                .accessibilityLabel("选集")
                                                .focused($focusedButton, equals: .episodes)
                                            }

                                            Button {
                                                lastFocusedControl = .subtitles
                                                onOpenMenu(.subtitles)
                                            } label: {
                                                Image(systemName: hasActiveSubtitle ? "captions.bubble.fill" : "captions.bubble")
                                                    .font(.system(size: 22, weight: .semibold))
                                            }
                                            .buttonStyle(TVPlayerHUDCircleButtonStyle(diameter: Self.actionCircleDiameter))
                                            .accessibilityLabel("字幕")
                                            .focused($focusedButton, equals: .subtitles)

                                            Button {
                                                lastFocusedControl = .speed
                                                onOpenMenu(.speed)
                                            } label: {
                                                if isCustomSpeed {
                                                    Text(TVCinemaPlayerView.formatSpeed(playbackSpeed))
                                                        .font(.system(size: 18, weight: .bold, design: .rounded))
                                                        .monospacedDigit()
                                                        .minimumScaleFactor(0.75)
                                                        .lineLimit(1)
                                                } else {
                                                    Image(systemName: "gauge.with.dots.needle.67percent")
                                                        .font(.system(size: 22, weight: .semibold))
                                                }
                                            }
                                            .buttonStyle(TVPlayerHUDCircleButtonStyle(diameter: Self.actionCircleDiameter))
                                            .accessibilityLabel("倍速")
                                            .focused($focusedButton, equals: .speed)

                                            Button {
                                                lastFocusedControl = .more
                                                onOpenMenu(.more)
                                            } label: {
                                                Image(systemName: "ellipsis")
                                                    .font(.system(size: 22, weight: .semibold))
                                            }
                                            .buttonStyle(TVPlayerHUDCircleButtonStyle(diameter: Self.actionCircleDiameter))
                                            .accessibilityLabel("更多")
                                            .focused($focusedButton, equals: .more)
                                        }
                                    }
                                    .focusSection()
                                } else if let openMenu = activeMenu {
                                    TVGlassContainer(spacing: 16) {
                                        HStack(spacing: 16) {
                                            if hasEpisodes {
                                                staticActionCircle(isHighlighted: openMenu == .episodes) {
                                                    Image(systemName: "rectangle.stack")
                                                        .font(.system(size: 22, weight: .semibold))
                                                }
                                            }

                                            staticActionCircle(isHighlighted: openMenu == .subtitles) {
                                                Image(systemName: hasActiveSubtitle ? "captions.bubble.fill" : "captions.bubble")
                                                    .font(.system(size: 22, weight: .semibold))
                                            }

                                            staticActionCircle(isHighlighted: openMenu == .speed) {
                                                if isCustomSpeed {
                                                    Text(TVCinemaPlayerView.formatSpeed(playbackSpeed))
                                                        .font(.system(size: 18, weight: .bold, design: .rounded))
                                                        .monospacedDigit()
                                                        .minimumScaleFactor(0.75)
                                                        .lineLimit(1)
                                                } else {
                                                    Image(systemName: "gauge.with.dots.needle.67percent")
                                                        .font(.system(size: 22, weight: .semibold))
                                                }
                                            }

                                            staticActionCircle(isHighlighted: openMenu == .more) {
                                                Image(systemName: "ellipsis")
                                                    .font(.system(size: 22, weight: .semibold))
                                            }
                                        }
                                    }
                                    .allowsHitTesting(false)
                                }
                            }
                        }
                    }

                    VStack(spacing: 10) {
                        GeometryReader { geo in
                            let progress = effectiveDuration > 0 ? min(max(displayedTime / effectiveDuration, 0), 1) : 0
                            let cacheProgress = effectiveDuration > 0 ? min(max(timeline.cachedUntilTime / effectiveDuration, 0), 1) : 0
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.22))
                                Capsule().fill(Color.white.opacity(0.38))
                                    .frame(width: geo.size.width * CGFloat(cacheProgress))
                                Capsule().fill(Color.white)
                                    .frame(width: geo.size.width * CGFloat(progress))

                                ForEach(trickplay.chapterMarkers) { ch in
                                    if effectiveDuration > 0, ch.startSeconds > 0, ch.startSeconds < effectiveDuration {
                                        Circle()
                                            .fill(Color.black.opacity(0.65))
                                            .frame(width: 6, height: 6)
                                            .offset(x: geo.size.width * CGFloat(ch.startSeconds / effectiveDuration) - 3)
                                    }
                                }

                                Capsule()
                                    .fill(Color.white)
                                    .frame(width: scrubPreviewTime != nil ? 5 : 3, height: scrubPreviewTime != nil ? 20 : 14)
                                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                                    .offset(x: max(0, min(geo.size.width - (scrubPreviewTime != nil ? 5 : 3), geo.size.width * CGFloat(progress) - (scrubPreviewTime != nil ? 2.5 : 1.5))))
                            }
                        }
                        .frame(height: 14)

                        HStack(spacing: 10) {
                            Text(Self.formatClock(displayedTime))
                                .font(.caption2)
                                .fontWeight(.semibold)
                                .monospacedDigit()
                            if let iconName = playbackStateIconName {
                                Image(systemName: iconName)
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.88))
                            }
                            if let ch = trickplay.activeChapter(at: displayedTime) {
                                Text("· \(ch.title)")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            Spacer()
                            Text("-" + Self.formatClock(max(effectiveDuration - displayedTime, 0)))
                                .font(.caption2)
                                .fontWeight(.semibold)
                                .monospacedDigit()
                        }
                        .foregroundStyle(.white.opacity(0.92))
                    }
                    .allowsHitTesting(false)
                }
                .padding(.horizontal, 80)
                .padding(.bottom, 58)
                .padding(.top, 44)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .top, endPoint: .bottom)
                )
            }
        }
        }
        .animation(.easeInOut(duration: 0.18), value: isPlaying)
        .onChange(of: showOSD) { _, visible in
            if visible {
                trickplay.requestThumbnail(at: displayedTime)
            }
        }
        .onChange(of: timeline.currentTime) { _, newTime in
            if showOSD && scrubPreviewTime == nil {
                trickplay.requestThumbnail(at: newTime)
            }
        }
        .onChange(of: scrubPreviewTime) { _, preview in
            if let preview, showOSD {
                trickplay.requestThumbnail(at: preview)
            }
        }
        .onChange(of: trickplay.hasBIF) { _, ready in
            if ready && showOSD {
                trickplay.requestThumbnail(at: displayedTime)
            }
        }
        .onChange(of: isInteractive) { _, active in
            if active && showOSD {
                let target: HUDControl = (lastFocusedControl == .episodes && !hasEpisodes) ? .subtitles : lastFocusedControl
                DispatchQueue.main.async {
                    focusedButton = target
                }
            } else {
                focusedButton = nil
            }
        }
        .onChange(of: focusedButton) { _, newValue in
            if let newValue, showOSD && isInteractive {
                lastFocusedControl = newValue
                onUserInteraction()
            }
        }
        .animation(.easeInOut(duration: 0.22), value: showOSD)
        .animation(.easeInOut(duration: 0.18), value: isInteractive)
    }

    @ViewBuilder
    private func staticActionCircle<Icon: View>(isHighlighted: Bool, @ViewBuilder icon: () -> Icon) -> some View {
        icon()
            .foregroundStyle(isHighlighted ? Color.black : Color.white)
            .frame(width: Self.actionCircleDiameter, height: Self.actionCircleDiameter)
            .background(
                Circle()
                    .fill(isHighlighted ? Color.white : Color.white.opacity(0.14))
                    .shadow(color: isHighlighted ? Color.black.opacity(0.28) : .clear, radius: 10, y: 4)
            )
            .tvLiquidGlassCapsule(interactive: false)
    }

    private var playbackStateIconName: String? {
        if let delta = scrubDeltaSeconds, abs(delta) >= 1 {
            return delta >= 0 ? "forward.fill" : "backward.fill"
        }
        return isPlaying ? nil : "pause.circle"
    }

    private static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    private static func formatScrubDelta(_ delta: Double) -> String {
        let sign = delta >= 0 ? "+" : "-"
        let absSec = Int(abs(delta))
        let m = absSec / 60
        let s = absSec % 60
        return m > 0 ? String(format: "%@%d:%02d", sign, m, s) : String(format: "%@%ds", sign, s)
    }
}

// MARK: - Top-Right 3-Tier Floating Liquid Glass Playback Info Card (Aligned with macOS)

struct TVTopRightPlaybackInfoCard: View {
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
        VStack(alignment: .leading, spacing: 12) {
            if !sourceFileName.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "film")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.66))

                    Text(sourceFileName)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)

            HStack(spacing: 8) {
                ForEach(allBadges, id: \.self) { badge in
                    Text(badge)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.14))
                        )
                }
            }

            let bufferAhead = max(Int(round(timeline.cachedUntilTime - timeline.currentTime)), 0)
            HStack(spacing: 20) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white.opacity(0.58))
                    Text(Self.formatNetSpeed(timeline.cacheSpeedBytesPerSec))
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.80))
                }

                Spacer(minLength: 20)

                Text("缓冲 +\(bufferAhead.formatted())s")
                    .font(.system(size: 17, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .frame(minWidth: 380, maxWidth: 520, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.black.opacity(0.38))
        )
        .tvLiquidGlassRounded(cornerRadius: 22, interactive: false)
    }

    private static func formatNetSpeed(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSec / 1_048_576)
        }
        return String(format: "%.0f KB/s", bytesPerSec / 1024)
    }
}

// MARK: - Siri Remote Clickpad Ring & Touchpad Continuous Scrubbing

struct TVRemoteScrubOverlay: UIViewRepresentable {
    let isEnabled: Bool
    let duration: Double
    var cancelToken: UInt64 = 0
    var onScrubBegan: () -> Void
    var onScrubChanged: (Double) -> Void
    var onScrubEnded: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> TVWindowPanAttachmentView {
        let view = TVWindowPanAttachmentView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = context.coordinator
        pan.isEnabled = isEnabled
        view.panRecognizer = pan
        context.coordinator.panRecognizer = pan
        context.coordinator.lastCancelToken = cancelToken
        return view
    }

    func updateUIView(_ uiView: TVWindowPanAttachmentView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastCancelToken != cancelToken {
            context.coordinator.lastCancelToken = cancelToken
            context.coordinator.cancelActiveScrub(reEnable: isEnabled)
        } else {
            context.coordinator.panRecognizer?.isEnabled = isEnabled
        }
    }

    final class TVWindowPanAttachmentView: UIView {
        var panRecognizer: UIPanGestureRecognizer?
        private weak var attachedWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let oldWindow = attachedWindow, let pan = panRecognizer {
                oldWindow.removeGestureRecognizer(pan)
            }
            attachedWindow = window
            if let newWindow = window, let pan = panRecognizer {
                newWindow.addGestureRecognizer(pan)
            }
        }

        deinit {
            if let oldWindow = attachedWindow, let pan = panRecognizer {
                oldWindow.removeGestureRecognizer(pan)
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TVRemoteScrubOverlay
        weak var panRecognizer: UIPanGestureRecognizer?
        var lastCancelToken: UInt64 = 0

        private var didStartScrub = false
        private var isCircularMode = false
        private var startTranslation: CGPoint = .zero
        private var lastTranslation: CGPoint = .zero
        private var lastTangentSample: CGPoint = .zero
        private var prevTangent: CGVector?
        private var cumulativeTurn: CGFloat = 0
        private var accumulatedSeconds: Double = 0

        init(parent: TVRemoteScrubOverlay) {
            self.parent = parent
        }

        func cancelActiveScrub(reEnable: Bool) {
            didStartScrub = false
            isCircularMode = false
            prevTangent = nil
            accumulatedSeconds = 0
            if let pan = panRecognizer {
                pan.isEnabled = false
                pan.isEnabled = reEnable
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 1 else { return }
            let trans = recognizer.translation(in: view)

            switch recognizer.state {
            case .began:
                didStartScrub = false
                isCircularMode = false
                startTranslation = trans
                lastTranslation = trans
                lastTangentSample = trans
                prevTangent = nil
                cumulativeTurn = 0
                accumulatedSeconds = 0

            case .changed:
                let totalDX = trans.x - startTranslation.x
                let totalDY = trans.y - startTranslation.y
                if !didStartScrub {
                    let moved = hypot(totalDX, totalDY)
                    if moved < 26 { return }
                    // Ignore predominantly vertical swipes (reserved for opening HUD)
                    if abs(totalDY) > abs(totalDX) * 1.8 {
                        return
                    }
                    didStartScrub = true
                    lastTranslation = trans
                    lastTangentSample = trans
                    prevTangent = nil
                    parent.onScrubBegan()
                    return
                }

                let dx = trans.x - lastTranslation.x
                lastTranslation = trans

                // Compute center-independent tangent turning angle for Siri Remote outer-ring circular jogging
                let segDX = trans.x - lastTangentSample.x
                let segDY = trans.y - lastTangentSample.y
                let segLen = hypot(segDX, segDY)
                var stepTurn: CGFloat = 0
                if segLen >= 12 {
                    let currentTangent = CGVector(dx: segDX / segLen, dy: segDY / segLen)
                    if let prev = prevTangent {
                        let cross = prev.dx * currentTangent.dy - prev.dy * currentTangent.dx
                        let dot = prev.dx * currentTangent.dx + prev.dy * currentTangent.dy
                        let dTurn = atan2(cross, dot)
                        if abs(dTurn) < 1.4 {
                            stepTurn = dTurn
                            if !isCircularMode {
                                cumulativeTurn += dTurn
                                if abs(cumulativeTurn) > 0.55 {
                                    isCircularMode = true
                                }
                            }
                        }
                    }
                    prevTangent = currentTangent
                    lastTangentSample = trans
                }

                if isCircularMode {
                    if stepTurn != 0 {
                        let secondsPerRevolution = max(90.0, min(parent.duration * 0.12, 300.0))
                        accumulatedSeconds += Double(stepTurn / (2 * .pi)) * secondsPerRevolution
                    }
                } else {
                    let velocityX = abs(recognizer.velocity(in: view).x)
                    let boost = velocityX > 900 ? min(2.4, Double(velocityX / 900.0)) : 1.0
                    let secondsPerFullSwipe = max(120.0, min(parent.duration * 0.22, 480.0))
                    accumulatedSeconds += Double(dx / view.bounds.width) * secondsPerFullSwipe * boost
                }

                parent.onScrubChanged(accumulatedSeconds)

            case .ended:
                if didStartScrub {
                    parent.onScrubEnded(true)
                }
                didStartScrub = false
                isCircularMode = false
                prevTangent = nil

            case .cancelled, .failed:
                if didStartScrub {
                    parent.onScrubEnded(false)
                }
                didStartScrub = false
                isCircularMode = false
                prevTangent = nil

            default:
                break
            }
        }
    }
}

// MARK: - Unified Player HUD Circular Glass Button Style (Matches Static Menu-Open Circle 1:1)

private struct TVPlayerHUDCircleButtonStyle: ButtonStyle {
    let diameter: CGFloat
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFocused ? Color.black : Color.white)
            .frame(width: diameter, height: diameter)
            .background(
                Circle()
                    .fill(isFocused ? Color.white : Color.white.opacity(0.14))
                    .shadow(color: isFocused ? Color.black.opacity(0.32) : .clear, radius: 12, y: 5)
            )
            .tvLiquidGlassCapsule(interactive: false)
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.96 : 1.06) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - Native Apple TV Floating Menu Row Style (Borderless Unfocused -> White Pill Focused)

struct TVAppleMenuRowButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFocused ? Color.black : Color.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isFocused ? Color.white : Color.clear)
                    .shadow(color: isFocused ? Color.black.opacity(0.28) : .clear, radius: 12, y: 5)
            )
            .scaleEffect(isFocused ? (configuration.isPressed ? 0.99 : 1.02) : 1.0)
            .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

// MARK: - Native Apple TV Two-Level Right-Anchored Floating Liquid Glass Menu

struct TVPlayerFloatingMenuCard: View {
    let menu: TVPlayerQuickMenu
    @Binding var subpage: TVPlayerMenuSubpage?
    @ObservedObject var mpv: TVMPVPlayerController
    let currentItem: EmbyItem
    let profileID: String?
    let episodeQueue: [EmbyItem]
    let chapters: [MPVChapterItem]
    let useNativeAVKit: Bool
    var onDismiss: () -> Void
    var onOpenOnlineSubtitles: () -> Void
    var onSelectEpisode: (EmbyItem) -> Void
    var onSelectChapter: (MPVChapterItem) -> Void
    var onSwitchEngine: (Bool) -> Void
    var onSwitchRenderBackend: (TVMPVRenderBackend) -> Void

    @FocusState private var focusedKey: String?
    @State private var returnFocusKey: String?

    private let speeds: [Double] = [2.0, 1.75, 1.5, 1.25, 1.0]
    private let subtitleSizes: [(label: String, scale: Double)] = [
        ("紧凑", 0.82),
        ("标准", 1.0),
        ("大号", 1.22),
        ("特大", 1.45)
    ]

    private var cardWidth: CGFloat {
        if subpage == .playbackEngine {
            return 560
        }
        switch menu {
        case .speed: return 340
        case .episodes: return 560
        case .subtitles: return 500
        case .more: return 480
        }
    }

    private var currentSubtitleSummary: String {
        if mpv.selectedSubtitleId == 0 {
            return "关闭"
        }
        return mpv.subtitleTracks.first(where: { $0.id == mpv.selectedSubtitleId })?.displayLabel ?? "已开启"
    }

    private var currentSubtitleSizeLabel: String {
        subtitleSizes.min(by: { abs($0.scale - mpv.subtitleScale) < abs($1.scale - mpv.subtitleScale) })?.label ?? "标准"
    }

    private var currentSubtitleDelayLabel: String {
        abs(mpv.subtitleDelay) < 0.01 ? "0.0s" : String(format: "%+.1fs", mpv.subtitleDelay)
    }

    private var currentAudioSummary: String {
        mpv.audioTracks.first(where: { $0.isSelected })?.displayLabel
            ?? mpv.audioTracks.first?.displayLabel
            ?? "默认音轨"
    }

    private var currentEngineSummary: String {
        useNativeAVKit ? "AVPlayer" : "MPV · \(mpv.renderBackend.label)"
    }

    private var subpageTitle: String {
        switch subpage {
        case .subtitleTracks: return "字幕轨道"
        case .subtitleSize: return "字号"
        case .subtitleDelay: return "时间同步"
        case .subtitleStyle: return "样式"
        case .chapters: return "章节"
        case .audioTracks: return "音轨"
        case .playbackEngine: return "播放与解码"
        case nil: return menu.rawValue
        }
    }

    private func preferredFocusKey(for targetSubpage: TVPlayerMenuSubpage?) -> String {
        if let targetSubpage {
            switch targetSubpage {
            case .subtitleTracks:
                if mpv.selectedSubtitleId != 0, mpv.subtitleTracks.contains(where: { $0.id == mpv.selectedSubtitleId }) {
                    return "sub-\(mpv.selectedSubtitleId)"
                }
                return "sub-off"
            case .subtitleSize:
                return "sub-size-\(currentSubtitleSizeLabel)"
            case .subtitleDelay:
                return "sub-delay-reset"
            case .subtitleStyle:
                return "sub-style-\(mpv.assRenderMode.id)"
            case .chapters:
                if let first = chapters.first {
                    return "chapter-\(first.id)"
                }
                return "subpage-back"
            case .audioTracks:
                if let active = mpv.audioTracks.first(where: { $0.isSelected }) {
                    return "audio-\(active.id)"
                }
                if let first = mpv.audioTracks.first {
                    return "audio-\(first.id)"
                }
                return "subpage-back"
            case .playbackEngine:
                return useNativeAVKit ? "engine-av" : "engine-mpv"
            }
        }

        if let returnFocusKey {
            return returnFocusKey
        }

        switch menu {
        case .episodes:
            return "ep-\(currentItem.Id)"
        case .speed:
            if let matched = speeds.first(where: { abs(mpv.playbackSpeed - $0) < 0.02 }) {
                return "speed-\(matched)"
            }
            return "speed-1.0"
        case .subtitles:
            return "root-sub-tracks"
        case .more:
            if !chapters.isEmpty { return "root-more-chapters" }
            return "root-more-audio"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            menuHeader
                .padding(.horizontal, 24)
                .padding(.bottom, 4)

            ViewThatFits(in: .vertical) {
                activeMenuBody
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                ScrollView(.vertical, showsIndicators: false) {
                    activeMenuBody
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                }
                .frame(maxHeight: 560)
            }
        }
        .padding(.vertical, 20)
        .frame(width: cardWidth)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color.black.opacity(0.42))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .tvLiquidGlassRounded(cornerRadius: 28, interactive: false)
        .onAppear {
            DispatchQueue.main.async {
                focusedKey = preferredFocusKey(for: subpage)
            }
        }
        .onChange(of: subpage) { _, next in
            DispatchQueue.main.async {
                focusedKey = preferredFocusKey(for: next)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: subpage)
    }

    @ViewBuilder
    private var menuHeader: some View {
        if subpage != nil {
            HStack(spacing: 10) {
                Button {
                    subpage = nil
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.caption2)
                            .fontWeight(.semibold)
                        Text(subpageTitle)
                            .font(.caption2)
                            .fontWeight(.semibold)
                    }
                }
                .buttonStyle(TVAppleMenuRowButtonStyle())
                .focused($focusedKey, equals: "subpage-back")

                Spacer()
            }
        } else {
            Text(menu.rawValue)
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundStyle(.white.opacity(0.58))
        }
    }

    @ViewBuilder
    private var activeMenuBody: some View {
        if let activeSubpage = subpage {
            switch activeSubpage {
            case .subtitleTracks:
                subtitleTracksSubpage
            case .subtitleSize:
                subtitleSizeSubpage
            case .subtitleDelay:
                subtitleDelaySubpage
            case .subtitleStyle:
                subtitleStyleSubpage
            case .chapters:
                chaptersSubpage
            case .audioTracks:
                audioTracksSubpage
            case .playbackEngine:
                playbackEngineSubpage
            }
        } else {
            switch menu {
            case .episodes:
                episodesMenuContent
            case .speed:
                speedMenuContent
            case .subtitles:
                subtitleRootMenuContent
            case .more:
                moreRootMenuContent
            }
        }
    }

    // MARK: Episodes Menu (Right-Anchored Vertical List)

    private var episodesMenuContent: some View {
        VStack(spacing: 10) {
            ForEach(episodeQueue) { ep in
                let isCurrent = ep.Id == currentItem.Id
                let titleParts = [ep.episodeShortCode, ep.Name].compactMap { $0 }.filter { !$0.isEmpty }
                menuCheckRow(
                    title: titleParts.joined(separator: " · "),
                    isSelected: isCurrent
                ) {
                    onSelectEpisode(ep)
                }
                .focused($focusedKey, equals: "ep-\(ep.Id)")
            }
        }
        .focusSection()
    }

    // MARK: Speed Menu

    private var speedMenuContent: some View {
        VStack(spacing: 12) {
            ForEach(speeds, id: \.self) { spd in
                let isSelected = abs(mpv.playbackSpeed - spd) < 0.02
                menuCheckRow(
                    title: TVCinemaPlayerView.formatSpeed(spd),
                    isSelected: isSelected
                ) {
                    mpv.setSpeed(spd)
                    SeriesPlaybackMemoryStore.shared.update(for: currentItem.SeriesId, profileID: profileID) {
                        $0.preferredSpeed = spd
                    }
                    onDismiss()
                }
                .focused($focusedKey, equals: "speed-\(spd)")
            }
        }
        .focusSection()
    }

    // MARK: Subtitle Menu (Level 1 Root -> Level 2 Subpages)

    private var subtitleRootMenuContent: some View {
        VStack(spacing: 12) {
            menuNavigationRow(
                title: "字幕轨道",
                value: currentSubtitleSummary,
                systemImage: "captions.bubble"
            ) {
                returnFocusKey = "root-sub-tracks"
                subpage = .subtitleTracks
            }
            .focused($focusedKey, equals: "root-sub-tracks")

            menuNavigationRow(
                title: "在线搜索字幕",
                value: nil,
                systemImage: "magnifyingglass"
            ) {
                onOpenOnlineSubtitles()
            }
            .focused($focusedKey, equals: "root-sub-online")

            menuNavigationRow(
                title: "字号",
                value: currentSubtitleSizeLabel,
                systemImage: "textformat.size"
            ) {
                returnFocusKey = "root-sub-size"
                subpage = .subtitleSize
            }
            .focused($focusedKey, equals: "root-sub-size")

            menuNavigationRow(
                title: "时间同步",
                value: currentSubtitleDelayLabel,
                systemImage: "clock.arrow.2.circlepath"
            ) {
                returnFocusKey = "root-sub-delay"
                subpage = .subtitleDelay
            }
            .focused($focusedKey, equals: "root-sub-delay")

            menuNavigationRow(
                title: "样式",
                value: mpv.assRenderMode.label,
                systemImage: "sparkles"
            ) {
                returnFocusKey = "root-sub-style"
                subpage = .subtitleStyle
            }
            .focused($focusedKey, equals: "root-sub-style")
        }
        .focusSection()
    }

    private var subtitleTracksSubpage: some View {
        VStack(spacing: 10) {
            menuCheckRow(title: "关闭", isSelected: mpv.selectedSubtitleId == 0) {
                mpv.selectSubtitleTrack(id: nil)
            }
            .focused($focusedKey, equals: "sub-off")

            ForEach(mpv.subtitleTracks) { track in
                let isSelected = track.id == mpv.selectedSubtitleId
                menuCheckRow(title: track.displayLabel, isSelected: isSelected) {
                    mpv.selectSubtitleTrack(id: track.id)
                }
                .focused($focusedKey, equals: "sub-\(track.id)")
            }
        }
        .focusSection()
    }

    private var subtitleSizeSubpage: some View {
        VStack(spacing: 10) {
            ForEach(subtitleSizes, id: \.label) { preset in
                let selected = abs(mpv.subtitleScale - preset.scale) < 0.05
                menuCheckRow(title: preset.label, isSelected: selected) {
                    mpv.setSubtitleScale(preset.scale)
                }
                .focused($focusedKey, equals: "sub-size-\(preset.label)")
            }
        }
        .focusSection()
    }

    private var subtitleDelaySubpage: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("当前偏移")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(currentSubtitleDelayLabel)
                    .font(.title3)
                    .fontWeight(.bold)
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }

            TVGlassContainer(spacing: 12) {
                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            adjustSubDelay(-0.1)
                        } label: {
                            Text("-0.1s")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                        }
                        .tvGlassActionButtonStyle(prominent: false)

                        Button {
                            adjustSubDelay(0.1)
                        } label: {
                            Text("+0.1s")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                        }
                        .tvGlassActionButtonStyle(prominent: false)
                    }

                    HStack(spacing: 12) {
                        Button {
                            adjustSubDelay(-0.5)
                        } label: {
                            Text("-0.5s")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                        }
                        .tvGlassActionButtonStyle(prominent: false)

                        Button {
                            adjustSubDelay(0.5)
                        } label: {
                            Text("+0.5s")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                        }
                        .tvGlassActionButtonStyle(prominent: false)
                    }

                    Button {
                        adjustSubDelay(-mpv.subtitleDelay)
                    } label: {
                        Text("重置偏移")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .tvSelectablePillStyle(selected: abs(mpv.subtitleDelay) >= 0.01)
                    .focused($focusedKey, equals: "sub-delay-reset")
                }
            }
        }
        .focusSection()
    }

    private var subtitleStyleSubpage: some View {
        VStack(spacing: 10) {
            ForEach(ASSRenderMode.allCases) { mode in
                let selected = mpv.assRenderMode == mode
                menuCheckRow(title: mode.label, isSelected: selected) {
                    mpv.setASSRenderMode(mode)
                }
                .focused($focusedKey, equals: "sub-style-\(mode.id)")
            }
        }
        .focusSection()
    }

    // MARK: More Menu (Level 1 Root -> Level 2 Subpages)

    private var moreRootMenuContent: some View {
        VStack(spacing: 12) {
            if !chapters.isEmpty {
                menuNavigationRow(title: "章节", value: "\(chapters.count) 章", systemImage: "list.bullet") {
                    returnFocusKey = "root-more-chapters"
                    subpage = .chapters
                }
                .focused($focusedKey, equals: "root-more-chapters")
            }

            menuNavigationRow(
                title: "音轨",
                value: currentAudioSummary,
                systemImage: "waveform"
            ) {
                returnFocusKey = "root-more-audio"
                subpage = .audioTracks
            }
            .focused($focusedKey, equals: "root-more-audio")

            menuValueToggleRow(
                title: "画面比例",
                value: mpv.isCroppedToFill ? "铺满屏幕" : "原始比例",
                systemImage: "aspectratio"
            ) {
                mpv.toggleCropToFill()
            }
            .focused($focusedKey, equals: "root-more-aspect")

            menuNavigationRow(
                title: "播放与解码",
                value: currentEngineSummary,
                systemImage: "cpu"
            ) {
                returnFocusKey = "root-more-engine"
                subpage = .playbackEngine
            }
            .focused($focusedKey, equals: "root-more-engine")
        }
        .focusSection()
    }

    private var chaptersSubpage: some View {
        VStack(spacing: 4) {
            ForEach(chapters) { ch in
                Button {
                    onSelectChapter(ch)
                } label: {
                    HStack(spacing: 14) {
                        Text(ch.title)
                            .font(.caption2)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%02d:%02d", Int(ch.timeSeconds) / 60, Int(ch.timeSeconds) % 60))
                            .font(.caption2)
                            .monospacedDigit()
                            .opacity(0.65)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(TVAppleMenuRowButtonStyle())
                .focused($focusedKey, equals: "chapter-\(ch.id)")
            }
        }
        .focusSection()
    }

    private var audioTracksSubpage: some View {
        VStack(spacing: 10) {
            if mpv.audioTracks.isEmpty {
                Text("默认音轨")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                ForEach(mpv.audioTracks) { track in
                    menuCheckRow(title: track.displayLabel, isSelected: track.isSelected) {
                        mpv.selectAudioTrack(id: track.id)
                    }
                    .focused($focusedKey, equals: "audio-\(track.id)")
                }
            }
        }
        .focusSection()
    }

    private var playbackEngineSubpage: some View {
        VStack(alignment: .leading, spacing: 24) {
            menuSection("播放引擎") {
                TVGlassContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            onSwitchEngine(false)
                        } label: {
                            Text("MPV")
                                .font(.caption2)
                                .fontWeight(!useNativeAVKit ? .bold : .medium)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                        }
                        .tvSelectablePillStyle(selected: !useNativeAVKit)
                        .focused($focusedKey, equals: "engine-mpv")

                        Button {
                            onSwitchEngine(true)
                        } label: {
                            Text("AVPlayer")
                                .font(.caption2)
                                .fontWeight(useNativeAVKit ? .bold : .medium)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                        }
                        .tvSelectablePillStyle(selected: useNativeAVKit)
                        .focused($focusedKey, equals: "engine-av")
                    }
                }
            }

            if !useNativeAVKit {
                menuSection("渲染管线") {
                    TVGlassContainer(spacing: 12) {
                        HStack(spacing: 12) {
                            ForEach(TVMPVRenderBackend.allCases) { backend in
                                let selected = mpv.renderBackend == backend
                                Button {
                                    onSwitchRenderBackend(backend)
                                } label: {
                                    Text(backend.label)
                                        .font(.caption2)
                                        .fontWeight(selected ? .bold : .medium)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                        .frame(maxWidth: .infinity)
                                }
                                .tvSelectablePillStyle(selected: selected)
                            }
                        }
                    }
                }

                menuSection("缓冲大小") {
                    TVGlassContainer(spacing: 12) {
                        HStack(spacing: 12) {
                            ForEach(PlaybackBufferProfile.allCases) { profile in
                                let selected = mpv.bufferProfile == profile
                                Button {
                                    mpv.setBufferProfile(profile)
                                } label: {
                                    Text(profile.label)
                                        .font(.caption2)
                                        .fontWeight(selected ? .bold : .medium)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                        .frame(maxWidth: .infinity)
                                }
                                .tvSelectablePillStyle(selected: selected)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func menuSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            content()
        }
        .focusSection()
    }

    @ViewBuilder
    private func menuCheckRow(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark")
                    .font(.caption2)
                    .fontWeight(.bold)
                    .frame(width: 22, alignment: .center)
                    .opacity(isSelected ? 1 : 0)
                Text(title)
                    .font(.caption2)
                    .fontWeight(isSelected ? .semibold : .medium)
                    .lineLimit(1)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(TVAppleMenuRowButtonStyle())
    }

    @ViewBuilder
    private func menuNavigationRow(title: String, value: String?, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    if let value, !value.isEmpty {
                        Text(value)
                            .font(.system(size: 20, weight: .regular))
                            .opacity(0.65)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 12)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .opacity(0.6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(TVAppleMenuRowButtonStyle())
    }

    @ViewBuilder
    private func menuValueToggleRow(title: String, value: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(value)
                        .font(.system(size: 20, weight: .regular))
                        .opacity(0.65)
                        .lineLimit(1)
                }
                Spacer(minLength: 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(TVAppleMenuRowButtonStyle())
    }

    private func adjustSubDelay(_ delta: Double) {
        let next = abs(delta) < 0.001 ? 0 : (mpv.subtitleDelay + delta)
        mpv.setSubtitleDelay(next)
        SeriesPlaybackMemoryStore.shared.update(for: currentItem.SeriesId, profileID: profileID) {
            $0.subtitleDelaySeconds = next
        }
    }
}



// MARK: - Native tvOS 4K Cinema Subtitle Overlays (Aligned with macOS AppleTVSubtitleOverlay)

struct TVTopAnnotationSubtitleOverlay: View {
    let subtitleState: MPVSubtitleState
    let scale: Double

    var body: some View {
        if !subtitleState.usesNativeRenderer && !subtitleState.topLines.isEmpty {
            VStack(spacing: 4) {
                ForEach(Array(subtitleState.topLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: round(32 * CGFloat(scale)), weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 1)
                        .shadow(color: .black.opacity(0.85), radius: 4, x: 0, y: 2)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

struct TVNativeSubtitleOverlay: View {
    let subtitleState: MPVSubtitleState
    let scale: Double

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
        let lines = subtitleState.usesNativeRenderer ? [] : subtitleState.bottomLines
        let isBilingualPair = (lines.count == 2) && (Self.containsCJK(lines[0]) != Self.containsCJK(lines[1]))
        let baseSize = round(48 * CGFloat(scale))

        if !lines.isEmpty {
            VStack(spacing: 6) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    let isSecondaryEnglish = isBilingualPair && !Self.containsCJK(line)
                    Text(line)
                        .font(.system(
                            size: isSecondaryEnglish ? round(baseSize * 0.78) : baseSize,
                            weight: isSecondaryEnglish ? .medium : .semibold,
                            design: .rounded
                        ))
                        .foregroundStyle(.white.opacity(isSecondaryEnglish ? 0.90 : 0.99))
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                        .shadow(color: .black.opacity(0.96), radius: 1.5, x: 0, y: 1)
                        .shadow(color: .black.opacity(0.90), radius: 3.5, x: 0, y: 2)
                        .shadow(color: .black.opacity(0.65), radius: 8.0, x: 0, y: 3)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(nil, value: lines)
        }
    }
}

// MARK: - tvOS Online Subtitle Search Sheet

struct TVOnlineSubtitleSheet: View {
    let item: EmbyItem
    let duration: Double
    @ObservedObject var emby: EmbyService
    @ObservedObject var subtitleService: OnlineSubtitleService
    var onSubtitleReady: (URL, String) -> Void

    @State private var queryText: String
    @State private var candidates: [OnlineSubtitleCandidate] = []
    @State private var isSearching = false
    @State private var downloadingId: String?
    @State private var statusMessage: String?

    init(
        item: EmbyItem,
        duration: Double,
        emby: EmbyService,
        subtitleService: OnlineSubtitleService,
        onSubtitleReady: @escaping (URL, String) -> Void
    ) {
        self.item = item
        self.duration = duration
        self.emby = emby
        self.subtitleService = subtitleService
        self.onSubtitleReady = onSubtitleReady
        _queryText = State(initialValue: OnlineSubtitleService.defaultQuery(for: item))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("关键词") {
                    TextField("片名或季集号", text: $queryText)
                    Button {
                        Task { await runSearch() }
                    } label: {
                        HStack {
                            if isSearching { ProgressView() }
                            Text(isSearching ? "搜索中..." : "搜索")
                        }
                    }
                    if let msg = statusMessage {
                        Text(msg)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("搜索结果（\(candidates.count)）") {
                    ForEach(candidates) { cand in
                        Button {
                            Task { await download(cand) }
                        } label: {
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(cand.title)
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                        .lineLimit(1)
                                    HStack(spacing: 12) {
                                        Text(cand.languageBadge)
                                        Text(cand.formatExt.uppercased())
                                        Text(cand.providerBadge)
                                        if cand.isDurationMatch {
                                            Text("时长匹配")
                                                .foregroundStyle(.primary)
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if downloadingId == cand.id {
                                    ProgressView()
                                } else {
                                    Image(systemName: "arrow.down.circle")
                                }
                            }
                        }
                        .disabled(downloadingId != nil)
                    }
                }
            }
            .navigationTitle("在线字幕")
            .task {
                await runSearch()
            }
        }
    }

    private func runSearch() async {
        isSearching = true
        statusMessage = nil
        candidates = await subtitleService.searchSubtitles(
            for: item,
            rawSourceFileName: item.primaryMediaSource?.Name,
            targetDurationSeconds: duration,
            customQuery: queryText,
            emby: emby
        )
        isSearching = false
        if candidates.isEmpty {
            statusMessage = "未找到匹配字幕"
        }
    }

    private func download(_ cand: OnlineSubtitleCandidate) async {
        downloadingId = cand.id
        statusMessage = nil
        defer { downloadingId = nil }
        do {
            let res = try await subtitleService.downloadAndSaveSubtitle(
                candidate: cand,
                for: item,
                targetDurationSeconds: duration,
                emby: emby
            )
            onSubtitleReady(res.localURL, res.saved.displayTitle)
        } catch {
            statusMessage = "下载失败：\(error.localizedDescription)"
        }
    }
}

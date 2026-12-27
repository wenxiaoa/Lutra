import SwiftUI
import AppKit

// MARK: - Apple TV Adaptive Proportional Floating Liquid Glass Control Pod

struct AppleTVFloatingControlPod: View {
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
    let isMovieCollectionQueue: Bool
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
    let onCaptureScreenshot: () -> Void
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
                        .help("静音切换 (M)")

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
                                NativeAppKitMenuHitTarget(tooltip: "音轨与字幕 (C 切换字幕)") { builder in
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
                            .help(isMovieCollectionQueue ? "系列合集" : "同季选集")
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
                                                    if let seriesId {
                                                        SeriesPlaybackMemoryStore.shared.update(for: seriesId) {
                                                            $0.preferredVideoSpecSignature = src.qualitySpecSignature
                                                        }
                                                    }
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
                                        let curPos = controller.accuratePlaybackTime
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

                                    builder.addSubmenu(title: "网络缓冲档位", symbolName: "memorychip") { sub in
                                        for profile in PlaybackBufferProfile.allCases {
                                            sub.addItem(
                                                title: profile.shortLabel,
                                                checked: controller.bufferProfile == profile
                                            ) {
                                                onUserInteract()
                                                controller.setBufferProfile(profile)
                                                onShowSubtitleToast("已切换缓冲档位：\(profile.shortLabel)")
                                            }
                                        }
                                    }

                                    builder.addSubmenu(title: "音频同步", symbolName: "waveform") { sub in
                                        sub.addHeader("当前偏移 \(String(format: "%+.2fs", controller.audioDelay))")
                                        sub.addItem(title: "提前 0.25 秒 (-0.25s)") {
                                            onUserInteract()
                                            controller.adjustAudioDelay(by: -0.25)
                                            onShowSubtitleToast(String(format: "音频同步：%+.2fs", controller.audioDelay))
                                        }
                                        sub.addItem(title: "提前 0.05 秒 (-0.05s)") {
                                            onUserInteract()
                                            controller.adjustAudioDelay(by: -0.05)
                                            onShowSubtitleToast(String(format: "音频同步：%+.2fs", controller.audioDelay))
                                        }
                                        sub.addItem(
                                            title: "重置为 0.00s",
                                            checked: abs(controller.audioDelay) < 0.01
                                        ) {
                                            onUserInteract()
                                            controller.adjustAudioDelay(by: 0)
                                            onShowSubtitleToast("音频同步：+0.00s")
                                        }
                                        sub.addItem(title: "延后 0.05 秒 (+0.05s)") {
                                            onUserInteract()
                                            controller.adjustAudioDelay(by: 0.05)
                                            onShowSubtitleToast(String(format: "音频同步：%+.2fs", controller.audioDelay))
                                        }
                                        sub.addItem(title: "延后 0.25 秒 (+0.25s)") {
                                            onUserInteract()
                                            controller.adjustAudioDelay(by: 0.25)
                                            onShowSubtitleToast(String(format: "音频同步：%+.2fs", controller.audioDelay))
                                        }
                                    }

                                    builder.addItem(
                                        title: "画面铺满裁切 (A)",
                                        checked: controller.isCropToFill,
                                        symbolName: "arrow.up.left.and.arrow.down.right"
                                    ) {
                                        onUserInteract()
                                        controller.toggleCropToFill()
                                        onShowSubtitleToast(controller.isCropToFill ? "画面：铺满裁切" : "画面：原始比例")
                                    }

                                    builder.addItem(
                                        title: "保存原画截屏 (⇧S)",
                                        symbolName: "camera"
                                    ) {
                                        onUserInteract()
                                        onCaptureScreenshot()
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

struct PodTimelineScrubberRow: View {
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

    static func remainingTimeLabel(currentTime: Double, duration: Double) -> String {
        guard duration.isFinite, duration > 0.5 else { return "--:--" }
        return "-\(CinemaPlayerView.formatTime(max(duration - currentTime, 0)))"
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

            Text(Self.remainingTimeLabel(currentTime: shownPos, duration: shownDur))
                .font(.system(size: round(11 * uiScale), weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Sleek Custom Monochrome Volume Slider

struct AppleTVMiniVolumeSlider: View {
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
        .accessibilityElement()
        .accessibilityLabel("音量")
        .accessibilityValue("\(Int(round(volume)))%")
        .accessibilityAdjustableAction { dir in
            let delta: Double = (dir == .increment) ? 10 : -10
            onChange(min(max(volume + delta, 0), 100))
        }
    }
}

// MARK: - Continuous Timeline Scrubber with Trickplay BIF / Chapter Thumbnail Card & Chapter Tick Anchors

struct AppleTVTimelineScrubber: View {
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

    private var hasKnownDuration: Bool {
        duration.isFinite && duration > 0.5
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let safeDur = max(duration, 1)
            let progressRatio = hasKnownDuration ? min(max(currentTime / safeDur, 0), 1) : 0
            let bufferedRatio = hasKnownDuration ? min(max(bufferedTime / safeDur, 0), 1) : 0
            let hoverRatio = min(max(hoverX / width, 0), 1)
            let hoverTime = hoverRatio * safeDur
            let barHeight: CGFloat = (hasKnownDuration && (isHovered || isDragging)) ? 6.0 : 4.0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: barHeight)

                if hasKnownDuration && bufferedRatio > progressRatio {
                    Capsule()
                        .fill(Color.white.opacity(0.38))
                        .frame(width: width * bufferedRatio, height: barHeight)
                }

                if hasKnownDuration {
                    Capsule()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: max(width * progressRatio, barHeight), height: barHeight)
                }

                // Chapter tick markers along the timeline bar
                if hasKnownDuration && safeDur > 60 && width > 180 {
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

                if hasKnownDuration && (isHovered || isDragging) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.42), radius: 4, y: 1)
                        .offset(x: min(max(width * progressRatio - 6, 0), max(width - 12, 0)))
                }
            }
            .frame(height: 16)
            .overlay(alignment: .topLeading) {
                if hasKnownDuration && (isHovered || isDragging) {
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
                        guard hasKnownDuration else { return }
                        let ratio = min(max(val.location.x / width, 0), 1)
                        if !isDragging { isDragging = true }
                        onDragChanged(ratio * safeDur)
                    }
                    .onEnded { val in
                        guard hasKnownDuration else { return }
                        let ratio = min(max(val.location.x / width, 0), 1)
                        isDragging = false
                        onSeekCommitted(ratio * safeDur)
                    }
            )
        }
        .frame(height: 16)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue(hasKnownDuration ? "\(CinemaPlayerView.formatTime(currentTime))，总时长 \(CinemaPlayerView.formatTime(duration))" : "时长未知")
        .accessibilityAdjustableAction { dir in
            guard hasKnownDuration else { return }
            let step = max(min(duration * 0.02, 30), 5)
            let next = (dir == .increment) ? min(currentTime + step, duration) : max(currentTime - step, 0)
            onSeekCommitted(next)
        }
    }
}

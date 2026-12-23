import SwiftUI
import UIKit

struct TVCinemaPlayerView: View {
    let request: PlaybackLaunchRequest
    @ObservedObject var emby: EmbyService
    var onDismiss: () -> Void

    @StateObject private var mpv = TVMPVPlayerController()
    @StateObject private var trickplay = TrickplayController()
    @StateObject private var subtitleService = OnlineSubtitleService.shared

    @State private var currentItem: EmbyItem
    @State private var activeStream: ResolvedPlaybackStream?
    @State private var useNativeAVKit: Bool
    @State private var isResolvingStream = true
    @State private var resolveError: String?

    @State private var showOSD: Bool = true
    @State private var showControlDrawer: Bool = false
    @State private var showOnlineSubSheet: Bool = false
    @State private var osdHideTask: Task<Void, Never>?
    @State private var progressSyncTask: Task<Void, Never>?
    @State private var hasReportedStart = false

    @State private var avCurrentTime: Double = 0
    @State private var avDuration: Double = 0
    @State private var avIsPlaying: Bool = false

    @State private var episodeQueue: [EmbyItem]
    @State private var nextEpisodeCountdown: Int? = nil
    @State private var countdownTask: Task<Void, Never>?

    init(request: PlaybackLaunchRequest, emby: EmbyService, onDismiss: @escaping () -> Void) {
        self.request = request
        self.emby = emby
        self.onDismiss = onDismiss
        _currentItem = State(initialValue: request.item)
        _episodeQueue = State(initialValue: request.episodeQueue)
        _useNativeAVKit = State(initialValue: emby.enginePreference == .nativeAVKit)
    }

    private var effectiveCurrentTime: Double {
        useNativeAVKit ? avCurrentTime : mpv.currentTime
    }

    private var effectiveDuration: Double {
        let d = useNativeAVKit ? avDuration : mpv.duration
        return d > 0 ? d : currentItem.durationSeconds
    }

    private var effectiveIsPlaying: Bool {
        useNativeAVKit ? avIsPlaying : mpv.isPlaying
    }

    private var nextEpisode: EmbyItem? {
        guard let idx = episodeQueue.firstIndex(where: { $0.Id == currentItem.Id }),
              idx + 1 < episodeQueue.count else { return nil }
        return episodeQueue[idx + 1]
    }

    private var activeIntroSkipTarget: Double? {
        guard let chapters = currentItem.Chapters else { return nil }
        if let introStart = chapters.first(where: { ($0.MarkerType ?? "").lowercased() == "introstart" }),
           let introEnd = chapters.first(where: { ($0.MarkerType ?? "").lowercased() == "introend" }),
           effectiveCurrentTime >= introStart.startSeconds && effectiveCurrentTime < introEnd.startSeconds - 2 {
            return introEnd.startSeconds
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let stream = activeStream {
                if useNativeAVKit {
                    TVAVPlayerViewControllerWrapper(
                        url: stream.url,
                        headers: stream.headers,
                        title: currentItem.isEpisode ? (currentItem.SeriesName ?? currentItem.Name) : currentItem.Name,
                        subtitle: currentItem.isEpisode ? "\(currentItem.episodeShortCode ?? "") \(currentItem.Name)" : (currentItem.durationText ?? ""),
                        startSeconds: currentItem.Id == request.item.Id ? request.startPositionSeconds : currentItem.resumeSeconds,
                        onTimeUpdate: { pos, dur, playing in
                            avCurrentTime = pos
                            avDuration = dur
                            avIsPlaying = playing
                            NowPlayingManager.shared.updateProgress(duration: dur, elapsed: pos, rate: 1.0, isPlaying: playing)
                        },
                        onEOF: {
                            handlePlaybackFinished()
                        }
                    )
                    .ignoresSafeArea()
                } else {
                    TVMPVMetalViewRepresentable(controller: mpv)
                        .ignoresSafeArea()
                        .overlay {
                            mpvOverlayHUD
                        }
                }
            }

            if isResolvingStream || (!useNativeAVKit && mpv.isBuffering && mpv.errorMessage == nil) {
                VStack(spacing: 18) {
                    ProgressView()
                        .scaleEffect(1.4)
                    Text(isResolvingStream ? "正在解析原画直连流..." : "正在缓冲...")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 42)
                .padding(.vertical, 28)
                .tvLiquidGlassRounded(cornerRadius: 24)
            }

            if let err = resolveError ?? mpv.errorMessage {
                VStack(spacing: 24) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.yellow)
                    Text(err)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 820)
                    HStack(spacing: 22) {
                        Button("切换至 \(useNativeAVKit ? "Metal 硬解引擎" : "Apple 原生 AVPlayer")") {
                            useNativeAVKit.toggle()
                            Task { await startSession(for: currentItem, startSeconds: effectiveCurrentTime) }
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: true))

                        Button("退出播放") {
                            closePlayer()
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                    }
                }
                .padding(48)
                .tvLiquidGlassRounded(cornerRadius: 28)
            }

            // Skip Intro Floating Pill
            if !useNativeAVKit, let skipTarget = activeIntroSkipTarget, !showControlDrawer {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            mpv.seek(to: skipTarget)
                        } label: {
                            Label("跳过片头", systemImage: "forward.end.fill")
                                .font(.system(size: 24, weight: .bold))
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: true))
                        .padding(.trailing, 80)
                        .padding(.bottom, 190)
                    }
                }
            }

            // Next Episode Auto-Play Countdown Card
            if let remaining = nextEpisodeCountdown, let nextEp = nextEpisode {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(alignment: .leading, spacing: 16) {
                            Text("即将播放下一集（\(remaining)s）")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Text("\(nextEp.episodeShortCode ?? "") \(nextEp.Name)")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                            HStack(spacing: 16) {
                                Button("立即播放") {
                                    playNextEpisodeNow()
                                }
                                .buttonStyle(TVGlassPillButtonStyle(prominent: true))
                                Button("取消") {
                                    countdownTask?.cancel()
                                    nextEpisodeCountdown = nil
                                }
                                .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                            }
                        }
                        .padding(32)
                        .frame(maxWidth: 560, alignment: .leading)
                        .tvLiquidGlassRounded(cornerRadius: 26)
                        .padding(.trailing, 80)
                        .padding(.bottom, 110)
                    }
                }
            }
        }
        .onPlayPauseCommand {
            if !useNativeAVKit {
                mpv.togglePlayPause()
                revealOSDTemporarily()
            }
        }
        .onMoveCommand { direction in
            guard !useNativeAVKit, !showControlDrawer, !showOnlineSubSheet else { return }
            switch direction {
            case .left:
                mpv.seekRelative(by: -15)
                revealOSDTemporarily()
            case .right:
                mpv.seekRelative(by: 15)
                revealOSDTemporarily()
            case .down:
                showControlDrawer = true
            case .up:
                revealOSDTemporarily()
            @unknown default:
                break
            }
        }
        .onExitCommand {
            if showOnlineSubSheet {
                showOnlineSubSheet = false
            } else if showControlDrawer {
                showControlDrawer = false
            } else {
                closePlayer()
            }
        }
        .sheet(isPresented: $showControlDrawer) {
            TVPlayerControlDrawer(
                mpv: mpv,
                emby: emby,
                currentItem: currentItem,
                episodeQueue: episodeQueue,
                useNativeAVKit: useNativeAVKit,
                onSwitchEngine: {
                    showControlDrawer = false
                    useNativeAVKit.toggle()
                    Task { await startSession(for: currentItem, startSeconds: effectiveCurrentTime) }
                },
                onOpenOnlineSubtitles: {
                    showControlDrawer = false
                    showOnlineSubSheet = true
                },
                onSelectEpisode: { ep in
                    showControlDrawer = false
                    Task { await startSession(for: ep, startSeconds: ep.resumeSeconds) }
                }
            )
        }
        .sheet(isPresented: $showOnlineSubSheet) {
            TVOnlineSubtitleSheet(
                item: currentItem,
                duration: effectiveDuration,
                emby: emby,
                subtitleService: subtitleService,
                onSubtitleReady: { localURL, title in
                    mpv.addExternalSubtitle(url: localURL, title: title, selectImmediately: true)
                    showOnlineSubSheet = false
                }
            )
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            await startSession(for: request.item, startSeconds: request.startPositionSeconds)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            teardownSession()
        }
    }

    // MARK: - MPV Liquid Glass OSD & BIF Trickplay Preview

    @ViewBuilder
    private var mpvOverlayHUD: some View {
        VStack {
            if showOSD {
                // Top Info Bar
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(currentItem.isEpisode ? (currentItem.SeriesName ?? currentItem.Name) : currentItem.Name)
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(.white)
                        HStack(spacing: 14) {
                            if currentItem.isEpisode {
                                Text("\(currentItem.episodeShortCode ?? "") \(currentItem.Name)")
                            }
                            if !mpv.videoInfoSummary.isEmpty {
                                Text(mpv.videoInfoSummary)
                            }
                            if let mode = activeStream?.modeDescription {
                                Text(mode)
                            }
                        }
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                    }

                    Spacer()

                    HStack(spacing: 16) {
                        Button {
                            showControlDrawer = true
                        } label: {
                            Label("音轨·字幕·设置", systemImage: "slider.horizontal.3")
                                .font(.system(size: 20, weight: .semibold))
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: false))

                        Button {
                            closePlayer()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 20, weight: .bold))
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                    }
                }
                .padding(.horizontal, 72)
                .padding(.top, 52)
                .padding(.bottom, 28)
                .background(
                    LinearGradient(colors: [.black.opacity(0.78), .clear], startPoint: .top, endPoint: .bottom)
                )
            }

            Spacer()

            if showOSD {
                VStack(spacing: 18) {
                    // BIF Trickplay Thumbnail Preview
                    if let bifImg = trickplay.bifThumbnail(at: effectiveCurrentTime) {
                        HStack {
                            Image(uiImage: bifImg)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 150)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(Color.white.opacity(0.4), lineWidth: 2)
                                )
                            Spacer()
                        }
                    }

                    // Progress Bar + Chapter Dots
                    GeometryReader { geo in
                        let progress = effectiveDuration > 0 ? min(max(effectiveCurrentTime / effectiveDuration, 0), 1) : 0
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.24))
                            Capsule().fill(Color.white)
                                .frame(width: geo.size.width * CGFloat(progress))

                            ForEach(trickplay.chapterMarkers) { ch in
                                if effectiveDuration > 0, ch.startSeconds > 0, ch.startSeconds < effectiveDuration {
                                    Circle()
                                        .fill(Color.black.opacity(0.65))
                                        .frame(width: 8, height: 8)
                                        .offset(x: geo.size.width * CGFloat(ch.startSeconds / effectiveDuration) - 4)
                                }
                            }
                        }
                    }
                    .frame(height: 10)

                    HStack {
                        Text(Self.formatClock(effectiveCurrentTime))
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        if let ch = trickplay.activeChapter(at: effectiveCurrentTime) {
                            Text("· \(ch.title)")
                                .font(.system(size: 20))
                                .foregroundStyle(.white.opacity(0.72))
                        }
                        Spacer()
                        Text("按 ⬇ 键打开音轨/字幕/在线搜字幕 · 缓存 \(Int(mpv.cacheSeconds))s")
                            .font(.system(size: 19))
                            .foregroundStyle(.white.opacity(0.62))
                        Spacer()
                        Text("-" + Self.formatClock(max(effectiveDuration - effectiveCurrentTime, 0)))
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(.white)
                }
                .padding(.horizontal, 72)
                .padding(.bottom, 54)
                .padding(.top, 36)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.84)], startPoint: .top, endPoint: .bottom)
                )
            }
        }
        .animation(.easeInOut(duration: 0.22), value: showOSD)
    }

    // MARK: - Session Lifecycle

    private func startSession(for targetItem: EmbyItem, startSeconds: Double) async {
        countdownTask?.cancel()
        nextEpisodeCountdown = nil
        progressSyncTask?.cancel()
        isResolvingStream = true
        resolveError = nil
        currentItem = targetItem
        hasReportedStart = false

        let resolved = await emby.resolvePlaybackStream(
            for: targetItem,
            preferredMediaSourceId: targetItem.Id == request.item.Id ? request.preferredMediaSourceId : nil,
            useUniversalEngine: !useNativeAVKit
        )

        guard let stream = resolved else {
            isResolvingStream = false
            resolveError = "无法获取该影片的播放地址，请检查服务器或线路状态"
            return
        }

        activeStream = stream
        isResolvingStream = false

        // Build external Emby + locally downloaded online subtitles
        var externalSubs: [ExternalServerSubtitle] = []
        if let ms = stream.mediaSource, let streams = ms.MediaStreams {
            for s in streams where s.Type == "Subtitle" && s.IsExternal == true {
                if let subURL = emby.externalSubtitleURL(itemId: targetItem.Id, mediaSourceId: ms.Id, stream: s) {
                    externalSubs.append(
                        ExternalServerSubtitle(
                            id: "srv-\(s.Index)",
                            title: s.DisplayTitle ?? s.Language ?? "外挂字幕",
                            lang: s.Language ?? "",
                            url: subURL,
                            isLocalFile: false
                        )
                    )
                }
            }
        }
        for saved in subtitleService.savedSubtitles(for: targetItem.Id) {
            let localURL = subtitleService.localFileURL(for: saved, itemId: targetItem.Id)
            externalSubs.append(
                ExternalServerSubtitle(
                    id: saved.id,
                    title: saved.displayTitle,
                    lang: saved.langCode,
                    url: localURL,
                    isLocalFile: true
                )
            )
        }

        trickplay.configure(
            item: targetItem,
            mediaSourceId: stream.mediaSource?.Id,
            mpvChapters: mpv.chapters,
            emby: emby
        )

        if !useNativeAVKit {
            mpv.onEOF = { handlePlaybackFinished() }
            mpv.load(
                url: stream.url,
                headers: stream.headers,
                proxyURL: stream.proxyURL,
                startSeconds: startSeconds,
                externalSubtitles: externalSubs
            )

            // Restore per-series playback speed & subtitle delay memory
            if let seriesMem = SeriesPlaybackMemoryStore.shared.profile(for: targetItem.SeriesId) {
                if let spd = seriesMem.preferredSpeed, spd > 0.4 {
                    mpv.setSpeed(spd)
                }
                if let delay = seriesMem.subtitleDelaySeconds, abs(delay) > 0.01 {
                    mpv.setSubtitleDelay(delay)
                }
            }
        }

        // Register system Now Playing & termination flush hook
        NowPlayingManager.shared.activate(
            title: targetItem.isEpisode ? (targetItem.SeriesName ?? targetItem.Name) : targetItem.Name,
            subtitle: targetItem.isEpisode ? "\(targetItem.episodeShortCode ?? "") \(targetItem.Name)" : nil,
            artworkURL: emby.posterURL(for: targetItem, maxWidth: 600),
            duration: targetItem.durationSeconds,
            elapsed: startSeconds,
            rate: 1.0,
            isPlaying: true,
            handlers: .init(
                onPlay: { mpv.setPaused(false) },
                onPause: { mpv.setPaused(true) },
                onTogglePlayPause: { mpv.togglePlayPause() },
                onSkipForward: { mpv.seekRelative(by: $0) },
                onSkipBackward: { mpv.seekRelative(by: -$0) },
                onSeekTo: { mpv.seek(to: $0) },
                onNextTrack: nextEpisode != nil ? { playNextEpisodeNow() } : nil
            )
        )

        emby.activeSessionHook = EmbyService.ActivePlaybackSessionHook(
            item: targetItem,
            mediaSourceId: stream.mediaSource?.Id,
            playSessionId: stream.playSessionId,
            hasReportedStart: { hasReportedStart },
            currentPositionProvider: { (effectiveCurrentTime, effectiveDuration) },
            engineShutdown: { mpv.shutdown() }
        )

        let startTicks = Int64(max(startSeconds, 0) * 10_000_000)
        await emby.reportPlaybackStart(
            itemId: targetItem.Id,
            mediaSourceId: stream.mediaSource?.Id,
            playSessionId: stream.playSessionId,
            positionTicks: startTicks
        )
        hasReportedStart = true
        revealOSDTemporarily()

        // Periodic Emby progress sync (every 10 seconds)
        progressSyncTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { break }
                let pos = effectiveCurrentTime
                let dur = effectiveDuration
                if pos > 2 {
                    emby.recordLocalPlaybackProgress(item: targetItem, seconds: pos, knownDuration: dur)
                    await emby.reportPlaybackProgress(
                        itemId: targetItem.Id,
                        mediaSourceId: stream.mediaSource?.Id,
                        playSessionId: stream.playSessionId,
                        positionTicks: Int64(pos * 10_000_000),
                        isPaused: !effectiveIsPlaying
                    )
                    NowPlayingManager.shared.updateProgress(duration: dur, elapsed: pos, rate: mpv.playbackSpeed, isPlaying: effectiveIsPlaying)
                }
            }
        }
    }

    private func handlePlaybackFinished() {
        if nextEpisode != nil {
            nextEpisodeCountdown = 8
            countdownTask?.cancel()
            countdownTask = Task {
                for tick in stride(from: 8, through: 1, by: -1) {
                    nextEpisodeCountdown = tick
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                }
                playNextEpisodeNow()
            }
        } else {
            closePlayer()
        }
    }

    private func playNextEpisodeNow() {
        countdownTask?.cancel()
        nextEpisodeCountdown = nil
        guard let nextEp = nextEpisode else { return }
        Task {
            await reportStopForCurrentItem()
            await startSession(for: nextEp, startSeconds: 0)
        }
    }

    private func closePlayer() {
        teardownSession()
        onDismiss()
    }

    private func teardownSession() {
        osdHideTask?.cancel()
        countdownTask?.cancel()
        progressSyncTask?.cancel()
        trickplay.reset()
        NowPlayingManager.shared.deactivate()
        emby.activeSessionHook = nil

        let finalPos = effectiveCurrentTime
        let finalDur = effectiveDuration
        let stoppedItem = currentItem
        let stoppedStream = activeStream
        let didStart = hasReportedStart
        hasReportedStart = false

        mpv.shutdown()

        if finalPos > 2 {
            emby.recordLocalPlaybackProgress(item: stoppedItem, seconds: finalPos, knownDuration: finalDur)
        }
        if didStart {
            Task {
                await emby.reportPlaybackStopped(
                    itemId: stoppedItem.Id,
                    mediaSourceId: stoppedStream?.mediaSource?.Id,
                    playSessionId: stoppedStream?.playSessionId,
                    positionTicks: Int64(max(finalPos, 0) * 10_000_000)
                )
                await emby.refreshContinueWatchingAfterPlayback()
            }
        }
    }

    private func reportStopForCurrentItem() async {
        guard hasReportedStart else { return }
        hasReportedStart = false
        let pos = effectiveCurrentTime
        emby.recordLocalPlaybackProgress(item: currentItem, seconds: pos, knownDuration: effectiveDuration)
        await emby.reportPlaybackStopped(
            itemId: currentItem.Id,
            mediaSourceId: activeStream?.mediaSource?.Id,
            playSessionId: activeStream?.playSessionId,
            positionTicks: Int64(max(pos, 0) * 10_000_000)
        )
    }

    private func revealOSDTemporarily() {
        showOSD = true
        osdHideTask?.cancel()
        osdHideTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if effectiveIsPlaying && !showControlDrawer {
                showOSD = false
            }
        }
    }

    private static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Siri Remote Player Control Drawer (Audio / Subtitle / Speed / Crop / Chapters / Episodes)

struct TVPlayerControlDrawer: View {
    @ObservedObject var mpv: TVMPVPlayerController
    @ObservedObject var emby: EmbyService
    let currentItem: EmbyItem
    let episodeQueue: [EmbyItem]
    let useNativeAVKit: Bool
    var onSwitchEngine: () -> Void
    var onOpenOnlineSubtitles: () -> Void
    var onSelectEpisode: (EmbyItem) -> Void

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("字幕与在线搜字幕") {
                    Button {
                        onOpenOnlineSubtitles()
                    } label: {
                        Label("在线搜索并下载字幕（云端匹配 / OpenSubtitles / 射手网）", systemImage: "magnifyingglass")
                    }

                    Button {
                        mpv.selectSubtitleTrack(id: nil)
                    } label: {
                        HStack {
                            Text("关闭字幕")
                            Spacer()
                            if !mpv.subtitleTracks.contains(where: \.isSelected) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    ForEach(mpv.subtitleTracks) { track in
                        Button {
                            mpv.selectSubtitleTrack(id: track.id)
                        } label: {
                            HStack {
                                Text(track.displayLabel)
                                Spacer()
                                if track.isSelected {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    HStack {
                        Text(String(format: "字幕时间偏移：%.1f 秒", mpv.subtitleDelay))
                        Spacer()
                        Button("-0.5s") { adjustSubDelay(-0.5) }
                        Button("重置") { adjustSubDelay(-mpv.subtitleDelay) }
                        Button("+0.5s") { adjustSubDelay(0.5) }
                    }

                    ForEach(ASSRenderMode.allCases) { mode in
                        Button {
                            mpv.setASSRenderMode(mode)
                        } label: {
                            HStack {
                                Text("ASS 模式：\(mode.label)")
                                Spacer()
                                if mpv.assRenderMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                if !mpv.audioTracks.isEmpty {
                    Section("音轨切换") {
                        ForEach(mpv.audioTracks) { track in
                            Button {
                                mpv.selectAudioTrack(id: track.id)
                            } label: {
                                HStack {
                                    Text(track.displayLabel)
                                    Spacer()
                                    if track.isSelected {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }

                Section("播放速度与画面") {
                    HStack {
                        Text("倍速")
                        Spacer()
                        ForEach(speeds, id: \.self) { spd in
                            Button(String(format: "%.2gx", spd)) {
                                mpv.setSpeed(spd)
                                SeriesPlaybackMemoryStore.shared.update(for: currentItem.SeriesId) {
                                    $0.preferredSpeed = spd
                                }
                            }
                        }
                    }

                    Button {
                        mpv.toggleCropToFill()
                    } label: {
                        HStack {
                            Text("画面比例")
                            Spacer()
                            Text(mpv.isCroppedToFill ? "铺满屏幕（去黑边）" : "原始比例")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button(action: onSwitchEngine) {
                        HStack {
                            Text("切换播放引擎")
                            Spacer()
                            Text(useNativeAVKit ? "当前：Apple 原生 AVPlayer" : "当前：Metal + Libmpv")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !mpv.chapters.isEmpty {
                    Section("章节跳转") {
                        ForEach(mpv.chapters) { ch in
                            Button {
                                mpv.seek(to: ch.timeSeconds)
                            } label: {
                                HStack {
                                    Text(ch.title)
                                    Spacer()
                                    Text(String(format: "%02d:%02d", Int(ch.timeSeconds) / 60, Int(ch.timeSeconds) % 60))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                if episodeQueue.count > 1 {
                    Section("选集") {
                        ForEach(episodeQueue) { ep in
                            Button {
                                onSelectEpisode(ep)
                            } label: {
                                HStack {
                                    Text("\(ep.episodeShortCode ?? "") \(ep.Name)")
                                    Spacer()
                                    if ep.Id == currentItem.Id {
                                        Text("正在播放").foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("播放控制")
        }
    }

    private func adjustSubDelay(_ delta: Double) {
        let next = mpv.subtitleDelay + delta
        mpv.setSubtitleDelay(next)
        SeriesPlaybackMemoryStore.shared.update(for: currentItem.SeriesId) {
            $0.subtitleDelaySeconds = next
        }
    }
}

// MARK: - tvOS Online Subtitle Search Sheet (Siri Dictation + One-Click Download & Hot-Load)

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
                Section("搜索关键词（支持 Siri 语音听写）") {
                    TextField("输入片名或季集号", text: $queryText)
                    Button {
                        Task { await runSearch() }
                    } label: {
                        HStack {
                            if isSearching { ProgressView() }
                            Text(isSearching ? "正在多源检索..." : "立即搜索字幕")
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
                                        .font(.system(size: 22, weight: .semibold))
                                        .lineLimit(1)
                                    HStack(spacing: 12) {
                                        Text(cand.languageBadge)
                                        Text(cand.formatExt.uppercased())
                                        Text(cand.providerBadge)
                                        if cand.isDurationMatch {
                                            Text("时长精准匹配")
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    .font(.system(size: 18))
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
            .navigationTitle("在线字幕搜索")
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
            statusMessage = "未找到匹配字幕，可尝试修改英文原名后重试"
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

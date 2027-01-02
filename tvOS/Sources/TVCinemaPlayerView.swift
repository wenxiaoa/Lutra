import SwiftUI
import UIKit

enum TVPlayerQuickMenu: String, Identifiable {
    case episodes = "选集"
    case subtitles = "字幕"
    case speed = "倍速"
    case more = "更多"

    var id: String { rawValue }
}

enum TVPlayerMenuSubpage: Equatable {
    case subtitleSettings
    case chapters
    case audioTracks
    case mediaSources
}

struct TVCinemaPlayerView: View {
    let request: PlaybackLaunchRequest
    @ObservedObject var emby: EmbyService
    var onDismiss: () -> Void

    @StateObject private var mpv = TVMPVPlayerController()
    @StateObject private var trickplay = TrickplayController()
    @StateObject private var subtitleService = OnlineSubtitleService.shared

    @State private var currentItem: EmbyItem
    @State private var selectedMediaSourceId: String?
    @State private var activeStream: ResolvedPlaybackStream?
    @State private var useNativeAVKit: Bool
    @State private var showPlaybackStats: Bool = UserDefaults.standard.object(forKey: "lutra_tv_show_playback_stats") as? Bool ?? true
    @State private var isResolvingStream = true
    @State private var resolveError: String?
    @State private var avError: String?

    @State private var showOSD: Bool = true
    @State private var isOSDInteractive: Bool = false
    @State private var activeMenu: TVPlayerQuickMenu? = nil
    @State private var activeMenuSubpage: TVPlayerMenuSubpage? = nil
    @State private var showOnlineSubSheet: Bool = false
    @State private var scrubState = ScrubPreviewState()
    @State private var scrubCancelToken: UInt64 = 0
    @State private var osdHideTask: Task<Void, Never>?
    @State private var progressSyncTask: Task<Void, Never>?
    @State private var queueHydrateTask: Task<Void, Never>?
    @State private var sessionLifecycle = PlayerSessionLifecycle()
    @State private var sessionStartSeconds: Double = 0
    @State private var avSessionKey: String = ""
    @State private var avPlayerHandle = TVAVPlayerHandle()

    @State private var avCurrentTime: Double = 0
    @State private var avDuration: Double = 0
    @State private var avIsPlaying: Bool = false

    @State private var episodeQueue: [EmbyItem]
    @State private var nextEpisodeCountdown: Int? = nil
    @State private var countdownTask: Task<Void, Never>?
    @State private var autoReconnectAttempts: Int = 0
    @State private var isAutoReconnecting: Bool = false
    @State private var reconnectTask: Task<Void, Never>?
    @State private var transitionTask: Task<Void, Never>?
    @State private var preResolvedNextCache: (key: PreResolvedStreamCacheKey, stream: ResolvedPlaybackStream, timestamp: Date)? = nil
    @State private var preResolveNextTask: Task<Void, Never>?
    @State private var preResolveGeneration: UInt64 = 0
    @State private var didAutoSkipIntroForItemId: String? = nil
    @State private var playerToastMessage: String? = nil
    @State private var playerToastTask: Task<Void, Never>? = nil
    @State private var sourceSwitchGate = SourceSwitchGate()
    @State private var sourceSwitchTask: Task<Void, Never>? = nil
    @FocusState private var playerSurfaceFocused: Bool

    private struct TVPlaybackStopRecord {
        let item: EmbyItem
        let mediaSourceId: String?
        let playSessionId: String?
        let positionSeconds: Double
        let durationSeconds: Double
        let stamp: SessionStamp?
    }

    init(request: PlaybackLaunchRequest, emby: EmbyService, onDismiss: @escaping () -> Void) {
        self.request = request
        self.emby = emby
        self.onDismiss = onDismiss
        _currentItem = State(initialValue: request.item)
        _selectedMediaSourceId = State(initialValue: request.mediaSourceId)
        _episodeQueue = State(initialValue: request.episodeQueue)
        _useNativeAVKit = State(initialValue: emby.enginePreference == .nativeAVKit)
    }

    private var scrubPreviewTime: Double? { scrubState.previewTime }
    private var scrubBaseTime: Double? { scrubState.baseTime }

    private var effectiveCurrentTime: Double {
        useNativeAVKit ? avCurrentTime : mpv.accuratePlaybackTime
    }

    private var effectiveDuration: Double {
        let d = useNativeAVKit ? avDuration : mpv.timeline.duration
        return d > 0 ? d : currentItem.durationSeconds
    }

    private var effectiveIsPlaying: Bool {
        useNativeAVKit ? avIsPlaying : mpv.isPlaying
    }

    private var activeSourceFileName: String {
        if let raw = activeStream?.mediaSource?.rawFileName, !raw.isEmpty {
            return raw
        }
        if let raw = currentItem.primaryMediaSource?.rawFileName, !raw.isEmpty {
            return raw
        }
        return currentItem.Name
    }

    private var availableSources: [EmbyMediaSource] {
        var merged: [EmbyMediaSource] = []
        var seen = Set<String>()
        for src in (activeStream?.allMediaSources ?? []) where seen.insert(src.Id).inserted {
            merged.append(src)
        }
        for src in (currentItem.MediaSources ?? []) where seen.insert(src.Id).inserted {
            merged.append(src)
        }
        return merged
    }

    private var nextEpisode: EmbyItem? {
        PlayerSessionLifecycle.nextEpisode(after: currentItem, in: episodeQueue)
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

    private var activePlaybackError: String? {
        if let resolveError { return resolveError }
        return useNativeAVKit ? avError : mpv.errorMessage
    }

    private var hasAnyOverlayOpen: Bool {
        activeMenu != nil || showOnlineSubSheet
    }

    private var isSurfaceCapturingRemote: Bool {
        (!showOSD || !isOSDInteractive) && !hasAnyOverlayOpen && activePlaybackError == nil && nextEpisodeCountdown == nil
    }

    static func formatSpeed(_ spd: Double) -> String {
        let rounded = round(spd * 100.0) / 100.0
        let centi = Int(round(rounded * 100.0))
        if centi % 10 == 0 {
            return String(format: "%.1fx", rounded)
        }
        return String(format: "%.2fx", rounded)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if useNativeAVKit {
                if let stream = activeStream {
                    TVAVPlayerViewControllerWrapper(
                        sessionKey: avSessionKey,
                        url: stream.url,
                        headers: stream.headers,
                        title: currentItem.isEpisode ? (currentItem.SeriesName ?? currentItem.Name) : currentItem.Name,
                        subtitle: currentItem.isEpisode ? "\(currentItem.episodeShortCode ?? "") \(currentItem.Name)" : currentItem.durationText,
                        startSeconds: sessionStartSeconds,
                        handle: avPlayerHandle,
                        onTimeUpdate: { pos, dur, playing in
                            avCurrentTime = pos
                            avDuration = dur
                            avIsPlaying = playing
                        },
                        onEOF: {
                            handlePlaybackFinished()
                        },
                        onError: { errMsg in
                            avIsPlaying = false
                            avError = errMsg
                        }
                    )
                    .ignoresSafeArea()
                }
            } else {
                // Equatable Metal surface: zero SwiftUI re-renders during playback
                TVMPVMetalViewRepresentable(controller: mpv)
                    .equatable()
                    .ignoresSafeArea()

                // Native 4K SwiftUI Subtitle Layer (Apple PingFang SC)
                VStack {
                    TVTopAnnotationSubtitleOverlay(
                        subtitleState: mpv.subtitleState,
                        scale: mpv.subtitleScale
                    )
                    .padding(.top, showOSD ? 170 : 60)
                    .padding(.horizontal, 120)

                    Spacer()

                    TVNativeSubtitleOverlay(
                        subtitleState: mpv.subtitleState,
                        scale: mpv.subtitleScale
                    )
                    .padding(.bottom, showOSD ? 250 : 64)
                    .padding(.horizontal, 120)
                }
                .allowsHitTesting(false)

                // Invisible remote-capture surface (tap to play/pause + Siri Remote ring/touchpad scrubbing)
                Color.clear
                    .contentShape(Rectangle())
                    .focusable(isSurfaceCapturingRemote)
                    .focused($playerSurfaceFocused)
                    .ignoresSafeArea()
                    .onTapGesture {
                        mpv.togglePlayPause()
                        revealOSDTemporarily(interactive: !mpv.isPlaying)
                    }
                    .overlay {
                        TVRemoteScrubOverlay(
                            isEnabled: isSurfaceCapturingRemote,
                            duration: effectiveDuration,
                            cancelToken: scrubCancelToken,
                            onScrubBegan: {
                                scrubState.begin(at: effectiveCurrentTime)
                                osdHideTask?.cancel()
                                showOSD = true
                                isOSDInteractive = false
                            },
                            onScrubChanged: { deltaSeconds in
                                scrubState.update(deltaSeconds: deltaSeconds, duration: effectiveDuration)
                                showOSD = true
                                isOSDInteractive = false
                            },
                            onScrubEnded: { commit in
                                if commit, let target = scrubState.commit() {
                                    mpv.seek(to: target)
                                } else {
                                    scrubState.cancel()
                                }
                                revealOSDTemporarily(interactive: false)
                            }
                        )
                        .ignoresSafeArea()
                    }

                // Apple TV+ Minimalist OSD: Bottom Title + Circular Glass Buttons + Scrubber
                if !showOnlineSubSheet {
                    TVMinimalistPlayerHUDView(
                        timeline: mpv.timeline,
                        trickplay: trickplay,
                        currentItem: currentItem,
                        sourceFileName: activeSourceFileName,
                        modeDescription: activeStream?.modeDescription ?? "Direct Play",
                        specBadges: mpv.videoSpecBadges,
                        isPlaying: mpv.isPlaying,
                        isBuffering: mpv.isBuffering,
                        playbackSpeed: mpv.playbackSpeed,
                        hasEpisodes: episodeQueue.count > 1,
                        hasActiveSubtitle: mpv.selectedSubtitleId != 0,
                        scrubPreviewTime: scrubPreviewTime,
                        scrubDeltaSeconds: (scrubPreviewTime != nil && scrubBaseTime != nil) ? (scrubPreviewTime! - scrubBaseTime!) : nil,
                        showOSD: showOSD || activeMenu != nil,
                        isInteractive: isOSDInteractive && activeMenu == nil,
                        activeMenu: activeMenu,
                        showPlaybackStats: showPlaybackStats,
                        onUserInteraction: {
                            revealOSDTemporarily(interactive: true)
                        },
                        onOpenMenu: { menu in
                            osdHideTask?.cancel()
                            showOSD = true
                            isOSDInteractive = false
                            activeMenuSubpage = nil
                            activeMenu = menu
                        }
                    )
                }

                // Native Apple TV Right-Anchored Two-Level Floating Liquid Glass Menu
                if let menu = activeMenu {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            TVPlayerFloatingMenuCard(
                                menu: menu,
                                subpage: $activeMenuSubpage,
                                showPlaybackStats: $showPlaybackStats,
                                mpv: mpv,
                                currentItem: currentItem,
                                profileID: emby.activeProfileId,
                                episodeQueue: episodeQueue,
                                chapters: mpv.chapters,
                                availableSources: availableSources,
                                selectedMediaSourceId: selectedMediaSourceId ?? activeStream?.mediaSource?.Id,
                                onDismiss: {
                                    activeMenuSubpage = nil
                                    activeMenu = nil
                                    revealOSDTemporarily(interactive: false)
                                },
                                onOpenOnlineSubtitles: {
                                    activeMenuSubpage = nil
                                    activeMenu = nil
                                    showOnlineSubSheet = true
                                },
                                onSelectEpisode: { ep in
                                    sourceSwitchTask?.cancel()
                                    sourceSwitchTask = nil
                                    sourceSwitchGate.invalidate()
                                    activeMenuSubpage = nil
                                    activeMenu = nil
                                    scheduleTransition(to: ep, startSeconds: ep.resumeSeconds)
                                },
                                onSelectChapter: { ch in
                                    activeMenuSubpage = nil
                                    activeMenu = nil
                                    mpv.seek(to: ch.timeSeconds)
                                    revealOSDTemporarily(interactive: false)
                                },
                                onSelectMediaSource: { sourceId in
                                    activeMenuSubpage = nil
                                    activeMenu = nil
                                    guard sourceId != (selectedMediaSourceId ?? activeStream?.mediaSource?.Id) else { return }
                                    sourceSwitchTask?.cancel()
                                    sourceSwitchTask = Task { await switchMediaSourceSafely(to: sourceId) }
                                }
                            )
                            .padding(.trailing, 80)
                            .padding(.bottom, 220)
                        }
                    }
                    .transition(.scale(scale: 0.96, anchor: .bottomTrailing).combined(with: .opacity))
                }
            }

            if let toast = playerToastMessage {
                VStack {
                    Text(toast)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 14)
                        .tvLiquidGlassCapsule(interactive: false)
                        .padding(.top, 56)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if isResolvingStream || isAutoReconnecting || (!useNativeAVKit && mpv.isBuffering && activePlaybackError == nil) {
                VStack(spacing: 18) {
                    ProgressView()
                        .scaleEffect(1.4)
                    Text(isAutoReconnecting ? "网络波动，正在自动重连..." : (isResolvingStream ? "正在解析播放地址..." : "正在缓冲..."))
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 42)
                .padding(.vertical, 28)
                .tvLiquidGlassRounded(cornerRadius: 24)
            }

            if !isAutoReconnecting, let err = activePlaybackError {
                VStack(spacing: 24) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.yellow)
                    Text(err)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 920)
                    TVGlassContainer(spacing: 22) {
                        HStack(spacing: 22) {
                            Button("切换至 \(useNativeAVKit ? "MPV" : "AVPlayer")") {
                                let preservedPos = PlayerSessionLifecycle.resolvedEngineSwitchPosition(
                                    capturedCurrentPosition: effectiveCurrentTime,
                                    fallbackResumeSeconds: currentItem.resumeSeconds,
                                    startFromBeginning: currentItem.Id == request.item.Id && request.startFromBeginning
                                )
                                let targetNative = !useNativeAVKit
                                scheduleTransition(
                                    to: currentItem,
                                    startSeconds: preservedPos,
                                    targetNativeAVKit: targetNative
                                )
                            }
                            .tvGlassActionButtonStyle(prominent: true)

                            Button("退出播放") {
                                closePlayer()
                            }
                            .tvGlassActionButtonStyle(prominent: false)
                        }
                    }
                }
                .padding(48)
                .tvLiquidGlassRounded(cornerRadius: 28)
            }

            // Skip Intro Floating Pill
            if !useNativeAVKit, let skipTarget = activeIntroSkipTarget, !hasAnyOverlayOpen {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            didAutoSkipIntroForItemId = currentItem.Id
                            SeriesPlaybackMemoryStore.shared.update(for: currentItem.SeriesId, profileID: emby.activeProfileId) {
                                $0.autoSkipIntro = true
                            }
                            mpv.seek(to: skipTarget)
                        } label: {
                            Label("跳过片头", systemImage: "forward.end.fill")
                                .font(.caption)
                                .fontWeight(.bold)
                        }
                        .tvGlassActionButtonStyle(prominent: true)
                        .padding(.trailing, 80)
                        .padding(.bottom, showOSD ? 270 : 110)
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
                                .font(.caption2)
                                .fontWeight(.semibold)
                                .foregroundStyle(.white.opacity(0.75))
                            Text("\(nextEp.episodeShortCode ?? "") \(nextEp.Name)")
                                .font(.body)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                            TVGlassContainer(spacing: 16) {
                                HStack(spacing: 16) {
                                    Button("立即播放") {
                                        playNextEpisodeNow()
                                    }
                                    .tvGlassActionButtonStyle(prominent: true)
                                    Button("取消") {
                                        countdownTask?.cancel()
                                        nextEpisodeCountdown = nil
                                    }
                                    .tvGlassActionButtonStyle(prominent: false)
                                }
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
        .animation(.easeInOut(duration: 0.22), value: activeMenu)
        .onChange(of: showPlaybackStats) { _, visible in
            UserDefaults.standard.set(visible, forKey: "lutra_tv_show_playback_stats")
        }
        .onChange(of: showOSD) { _, visible in
            mpv.setTelemetryVisible(visible)
            if !visible {
                isOSDInteractive = false
                if !hasAnyOverlayOpen {
                    restorePlayerSurfaceFocus()
                }
            }
        }
        .onChange(of: mpv.isReady) { _, ready in
            if ready {
                autoReconnectAttempts = 0
                isAutoReconnecting = false
            }
        }
        .onChange(of: mpv.errorMessage) { _, err in
            guard !useNativeAVKit, err != nil, autoReconnectAttempts < 2, !isAutoReconnecting else { return }
            autoReconnectAttempts += 1
            isAutoReconnecting = true
            let resumeAt = effectiveCurrentTime > 1 ? effectiveCurrentTime : sessionStartSeconds
            let target = currentItem
            reconnectTask?.cancel()
            reconnectTask = Task {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                await startSession(for: target, startSeconds: resumeAt, isReconnect: true)
            }
        }
        .onPlayPauseCommand {
            if !useNativeAVKit {
                mpv.togglePlayPause()
                if !hasAnyOverlayOpen {
                    revealOSDTemporarily(interactive: !mpv.isPlaying)
                }
            }
        }
        .onMoveCommand { direction in
            guard !useNativeAVKit, isSurfaceCapturingRemote, scrubPreviewTime == nil else { return }
            let step = PlayerSessionLifecycle.defaultSeekStepSeconds
            switch direction {
            case .left:
                mpv.seekRelative(by: -step)
                revealOSDTemporarily(interactive: false)
            case .right:
                mpv.seekRelative(by: step)
                revealOSDTemporarily(interactive: false)
            case .up, .down:
                revealOSDTemporarily(interactive: true)
            @unknown default:
                break
            }
        }
        .onExitCommand {
            if scrubState.isActive {
                scrubState.cancel()
                scrubCancelToken &+= 1
                revealOSDTemporarily(interactive: false)
            } else if showOnlineSubSheet {
                showOnlineSubSheet = false
            } else if activeMenuSubpage != nil {
                activeMenuSubpage = nil
            } else if activeMenu != nil {
                activeMenu = nil
                revealOSDTemporarily(interactive: true)
            } else if showOSD {
                osdHideTask?.cancel()
                showOSD = false
                isOSDInteractive = false
                restorePlayerSurfaceFocus()
            } else {
                closePlayer()
            }
        }
        .sheet(isPresented: $showOnlineSubSheet, onDismiss: {
            revealOSDTemporarily(interactive: false)
        }) {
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
            let liveInitial = emby.overlayLiveUserData(on: request.item)
            let initialStart = (request.startFromBeginning || emby.isEffectivelyPlayed(liveInitial)) ? 0 : liveInitial.resumeSeconds
            await startSession(for: liveInitial, startSeconds: initialStart)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            teardownSession()
        }
    }

    // MARK: - Unified Stop / Start Session Transition

    private func showPlayerToast(_ message: String) {
        playerToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            playerToastMessage = message
        }
        playerToastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.24)) {
                playerToastMessage = nil
            }
        }
    }

    private func switchMediaSourceSafely(to sourceId: String) async {
        let capturedStamp = emby.currentStamp()
        let oldDuration = effectiveDuration
        let currentPos = effectiveCurrentTime
        let targetItem = currentItem
        let ticket = sourceSwitchGate.begin(
            itemId: targetItem.Id,
            sessionGeneration: sessionLifecycle.sessionGeneration,
            stamp: capturedStamp
        )
        let candidate = await emby.resolvePlaybackStream(
            for: targetItem,
            preferredMediaSourceId: sourceId,
            useUniversalEngine: !useNativeAVKit,
            requireConfirmedSource: true
        )
        guard !Task.isCancelled,
              sourceSwitchGate.isValid(
                ticket,
                currentItemId: currentItem.Id,
                currentSessionGeneration: sessionLifecycle.sessionGeneration,
                currentStamp: emby.currentStamp()
              ) else { return }
        guard let candidate, candidate.mediaSource?.Id == sourceId else {
            showPlayerToast("所选片源不可用，已保持原版本")
            revealOSDTemporarily(interactive: false)
            return
        }
        let newDuration = candidate.mediaSource?.RunTimeTicks.map { Double($0) / 10_000_000.0 } ?? oldDuration
        let posPolicy = MediaVersionSwitchPolicy.resolvePosition(
            currentSeconds: currentPos,
            oldDuration: oldDuration,
            newDuration: newDuration
        )
        if let notice = posPolicy.noticeMessage {
            showPlayerToast(notice)
        }
        scheduleTransition(
            to: targetItem,
            startSeconds: posPolicy.targetSeconds,
            targetMediaSourceId: sourceId,
            preResolvedOverride: candidate
        )
    }

    private func scheduleTransition(
        to targetItem: EmbyItem,
        startSeconds: Double,
        targetNativeAVKit: Bool? = nil,
        targetRenderBackend: TVMPVRenderBackend? = nil,
        targetMediaSourceId: String? = nil,
        preResolvedOverride: ResolvedPlaybackStream? = nil
    ) {
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        transitionTask?.cancel()
        transitionTask = Task {
            await transitionSession(
                to: targetItem,
                startSeconds: startSeconds,
                targetNativeAVKit: targetNativeAVKit,
                targetRenderBackend: targetRenderBackend,
                targetMediaSourceId: targetMediaSourceId,
                preResolvedOverride: preResolvedOverride
            )
        }
    }

    private func transitionSession(
        to targetItem: EmbyItem,
        startSeconds: Double,
        targetNativeAVKit: Bool? = nil,
        targetRenderBackend: TVMPVRenderBackend? = nil,
        targetMediaSourceId: String? = nil,
        preResolvedOverride: ResolvedPlaybackStream? = nil
    ) async {
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        countdownTask?.cancel()
        nextEpisodeCountdown = nil
        progressSyncTask?.cancel()
        reconnectTask?.cancel()
        preResolveNextTask?.cancel()
        preResolveNextTask = nil
        preResolveGeneration &+= 1
        queueHydrateTask?.cancel()

        if scrubState.isActive {
            scrubState.cancel()
            scrubCancelToken &+= 1
        }

        let capturedStamp = sessionLifecycle.sessionStamp
        guard sessionLifecycle.beginTransition() != nil else { return }

        // Capture stop record synchronously and dispatch independently so rapid A->B->C switching never drops B's /Stopped.
        if let stopRecord = captureStopRecordIfEligible() {
            dispatchStopReport(stopRecord, refreshContinueWatching: false)
        }
        guard !Task.isCancelled,
              capturedStamp == nil || emby.isCurrent(capturedStamp!) else { return }

        mpv.shutdownAsync()
        mpv.clearError()
        NowPlayingManager.shared.deactivate()
        emby.activeSessionHook = nil
        resolveError = nil
        avError = nil

        if let targetMediaSourceId {
            selectedMediaSourceId = targetMediaSourceId
        } else if targetItem.Id != currentItem.Id {
            selectedMediaSourceId = nil
        }
        if let targetNativeAVKit {
            useNativeAVKit = targetNativeAVKit
        }
        if let targetRenderBackend {
            mpv.setRenderBackend(targetRenderBackend)
        }

        await startSession(for: targetItem, startSeconds: startSeconds, preResolvedOverride: preResolvedOverride)
    }

    // MARK: - Session Lifecycle

    private func startSession(
        for targetItem: EmbyItem,
        startSeconds: Double,
        isReconnect: Bool = false,
        preResolvedOverride: ResolvedPlaybackStream? = nil
    ) async {
        let capturedStamp = emby.currentStamp()
        let reconnectPreviousStop: TVPlaybackStopRecord? = isReconnect ? captureStopRecordIfEligible() : nil
        let sessionGen = sessionLifecycle.beginSession(stamp: capturedStamp)
        countdownTask?.cancel()
        nextEpisodeCountdown = nil
        progressSyncTask?.cancel()
        preResolveNextTask?.cancel()
        preResolveNextTask = nil
        preResolveGeneration &+= 1
        queueHydrateTask?.cancel()
        if !isReconnect {
            reconnectTask?.cancel()
            autoReconnectAttempts = 0
            isAutoReconnecting = false
            didAutoSkipIntroForItemId = nil
        }
        isResolvingStream = !isReconnect
        resolveError = nil
        avError = nil
        mpv.clearError()
        currentItem = targetItem
        let safeStart = startSeconds.isFinite && startSeconds > 0 ? startSeconds : 0
        sessionStartSeconds = safeStart
        if useNativeAVKit {
            avCurrentTime = safeStart
        }

        // Asynchronously hydrate episode queue (for Continue Watching one-click resume & cross-season handoff)
        if targetItem.isEpisode && (
            episodeQueue.isEmpty
            || !episodeQueue.contains(where: { $0.Id == targetItem.Id })
            || PlayerSessionLifecycle.nextEpisode(after: targetItem, in: episodeQueue) == nil
        ) {
            queueHydrateTask = Task {
                let hydrated = await emby.resolveEpisodeQueue(for: targetItem, stamp: capturedStamp)
                guard !Task.isCancelled, sessionLifecycle.isCurrent(sessionGen), !hydrated.isEmpty else { return }
                episodeQueue = hydrated
            }
        }

        let preferredSource = selectedMediaSourceId ?? (targetItem.Id == request.item.Id ? request.mediaSourceId : nil)
        let mustConfirmSource = (selectedMediaSourceId != nil) || (targetItem.Id == request.item.Id && request.mediaSourceId != nil)
        let useUniversal = !useNativeAVKit
        let resolved: ResolvedPlaybackStream?
        if let preResolvedOverride {
            preResolvedNextCache = nil
            resolved = preResolvedOverride
        } else if !isReconnect,
           let cached = preResolvedNextCache,
           PlayerSessionLifecycle.canUsePreResolvedCache(
               cachedKey: cached.key,
               cachedAt: cached.timestamp,
               targetItemId: targetItem.Id,
               preferredMediaSourceId: preferredSource,
               stamp: capturedStamp,
               useUniversalEngine: useUniversal
           ) {
            preResolvedNextCache = nil
            resolved = cached.stream
        } else {
            preResolvedNextCache = nil
            resolved = await emby.resolvePlaybackStream(
                for: targetItem,
                preferredMediaSourceId: preferredSource,
                useUniversalEngine: useUniversal,
                requireConfirmedSource: mustConfirmSource
            )
        }
        guard sessionLifecycle.isCurrent(sessionGen) else {
            if let prev = reconnectPreviousStop {
                dispatchStopReport(prev, refreshContinueWatching: false)
            }
            return
        }

        guard let stream = resolved else {
            if let prev = reconnectPreviousStop {
                dispatchStopReport(prev, refreshContinueWatching: false)
            }
            isResolvingStream = false
            isAutoReconnecting = false
            resolveError = "无法获取播放地址，请检查服务器或网络状态"
            return
        }
        if let prev = reconnectPreviousStop,
           PlayerSessionLifecycle.shouldDispatchReconnectStop(
                previousPlaySessionId: prev.playSessionId,
                newPlaySessionId: stream.playSessionId
           ) {
            dispatchStopReport(prev, refreshContinueWatching: false)
        }
        isAutoReconnecting = false

        avSessionKey = "\(targetItem.Id)-\(stream.playSessionId ?? stream.url.absoluteString)-\(sessionGen)"
        activeStream = stream
        isResolvingStream = false

        let seriesMem = SeriesPlaybackMemoryStore.shared.profile(for: targetItem.SeriesId, profileID: emby.activeProfileId)
        let preferSubDisabled = (seriesMem?.isSubDisabled == true)
        let savedSubs = subtitleService.savedSubtitles(for: targetItem.Id, profileID: emby.activeProfileId)
        let savedLocalEntries: [(SavedLocalSubtitle, URL)] = savedSubs.compactMap { saved in
            guard let localURL = subtitleService.localFileURL(for: saved, itemId: targetItem.Id, profileID: emby.activeProfileId) else { return nil }
            return (saved, localURL)
        }
        let hasExplicitDefaultLocalSub = savedLocalEntries.contains { $0.0.isSelectedDefault }
        let defaultSavedId = savedLocalEntries.first(where: { $0.0.isSelectedDefault })?.0.id

        var externalSubs: [ExternalServerSubtitle] = []
        if let ms = stream.mediaSource, let streams = ms.MediaStreams {
            let candidateExternalSubs: [(stream: EmbyMediaStream, url: URL)] = streams
                .filter { $0.Type == "Subtitle" && $0.IsExternal == true }
                .compactMap { s in
                    guard let subURL = emby.externalSubtitleURL(itemId: targetItem.Id, mediaSourceId: ms.Id, stream: s) else { return nil }
                    return (s, subURL)
                }
            let bestExternalIdx = SubtitleSelectionPolicy.bestExternalSubtitleIndex(
                trackLanguages: candidateExternalSubs.map { $0.stream.Language },
                preferSubDisabled: preferSubDisabled,
                hasSavedLocalSubtitle: hasExplicitDefaultLocalSub,
                preferredSubLang: seriesMem?.preferredSubLang
            )
            for (idx, entry) in candidateExternalSubs.enumerated() {
                let s = entry.stream
                externalSubs.append(
                    ExternalServerSubtitle(
                        id: "srv-\(s.Index)",
                        title: s.DisplayTitle ?? s.Language ?? "外挂字幕",
                        lang: s.Language ?? "chi",
                        url: entry.url,
                        isLocalFile: false,
                        autoSelect: idx == bestExternalIdx
                    )
                )
            }
        }
        for (saved, localURL) in savedLocalEntries {
            externalSubs.append(
                ExternalServerSubtitle(
                    id: saved.id,
                    title: saved.displayTitle,
                    lang: saved.langCode,
                    url: localURL,
                    isLocalFile: true,
                    autoSelect: !preferSubDisabled && defaultSavedId != nil && saved.id == defaultSavedId
                )
            )
        }

        trickplay.configure(
            item: targetItem,
            mediaSourceId: stream.mediaSource?.Id,
            mpvChapters: mpv.chapters,
            emby: emby
        )

        if useNativeAVKit {
            mpv.shutdownAsync()
            NowPlayingManager.shared.deactivate()
        } else {
            mpv.onEOF = { handlePlaybackFinished() }
            let targetSpeed = (seriesMem?.preferredSpeed.flatMap { $0 > 0.4 ? $0 : nil }) ?? 1.0
            let targetDelay = seriesMem?.subtitleDelaySeconds ?? 0.0
            mpv.playbackSpeed = targetSpeed
            mpv.subtitleDelay = targetDelay
            mpv.load(
                url: stream.url,
                headers: stream.headers,
                proxyURL: stream.proxyURL,
                startSeconds: safeStart,
                externalSubtitles: externalSubs,
                preferredAudioLang: seriesMem?.preferredAudioLang,
                preferredSubLang: seriesMem?.preferredSubLang,
                preferSubDisabled: preferSubDisabled
            )

            if PlayerSessionLifecycle.shouldUseCustomNowPlaying(isTVOS: true, isNativeAVKit: false) {
                NowPlayingManager.shared.activate(
                    title: targetItem.isEpisode ? (targetItem.SeriesName ?? targetItem.Name) : targetItem.Name,
                    subtitle: targetItem.isEpisode ? "\(targetItem.episodeShortCode ?? "") \(targetItem.Name)" : nil,
                    artworkURL: emby.posterURL(for: targetItem, maxWidth: 600),
                    duration: targetItem.durationSeconds,
                    elapsed: safeStart,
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
            }
        }

        let lifecycleRef = sessionLifecycle
        emby.activeSessionHook = EmbyService.ActivePlaybackSessionHook(
            item: targetItem,
            mediaSourceId: stream.mediaSource?.Id,
            playSessionId: stream.playSessionId,
            stamp: capturedStamp,
            playMethod: stream.playMethod,
            hasReportedStart: { lifecycleRef.hasReportedStart || lifecycleRef.startPendingOrSent },
            currentPositionProvider: { (effectiveCurrentTime, effectiveDuration) },
            pauseForBackground: {
                if useNativeAVKit {
                    avIsPlaying = false
                    avPlayerHandle.pauseImmediately()
                } else {
                    mpv.setPaused(true)
                }
            },
            engineShutdown: {
                avPlayerHandle.pauseImmediately()
                mpv.shutdown()
            }
        )

        let startTicks = Int64(max(safeStart, 0) * 10_000_000)
        sessionLifecycle.markStartInFlight()
        let startSucceeded = await emby.reportPlaybackStart(
            itemId: targetItem.Id,
            mediaSourceId: stream.mediaSource?.Id,
            playSessionId: stream.playSessionId,
            positionTicks: startTicks,
            playMethod: stream.playMethod,
            stamp: capturedStamp
        )
        guard sessionLifecycle.isCurrent(sessionGen) else { return }
        if startSucceeded {
            sessionLifecycle.markStartConfirmed()
        }
        revealOSDTemporarily(interactive: false)
        restorePlayerSurfaceFocus()

        progressSyncTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled, sessionLifecycle.isCurrent(sessionGen) else { break }
                let pos = effectiveCurrentTime
                let dur = effectiveDuration
                if !useNativeAVKit,
                   didAutoSkipIntroForItemId != targetItem.Id,
                   let skipTarget = activeIntroSkipTarget,
                   SeriesPlaybackMemoryStore.shared.profile(for: targetItem.SeriesId, profileID: emby.activeProfileId)?.autoSkipIntro == true {
                    didAutoSkipIntroForItemId = targetItem.Id
                    mpv.seek(to: skipTarget)
                }
                if let nextEp = nextEpisode,
                   dur > 30,
                   dur - pos <= 20,
                   preResolveNextTask == nil {
                    let engineIsUniversal = !useNativeAVKit
                    let cacheKey = PreResolvedStreamCacheKey(
                        itemId: nextEp.Id,
                        mediaSourceId: nil,
                        stamp: capturedStamp,
                        useUniversalEngine: engineIsUniversal
                    )
                    if preResolvedNextCache?.key != cacheKey {
                        preResolveGeneration &+= 1
                        let capturedPreResolveGen = preResolveGeneration
                        preResolveNextTask = Task {
                            let nextStream = await emby.resolvePlaybackStream(
                                for: nextEp,
                                preferredMediaSourceId: nil,
                                useUniversalEngine: engineIsUniversal
                            )
                            guard !Task.isCancelled,
                                  sessionLifecycle.isCurrent(sessionGen),
                                  preResolveGeneration == capturedPreResolveGen else { return }
                            if let nextStream {
                                preResolvedNextCache = (cacheKey, nextStream, Date())
                            }
                            preResolveNextTask = nil
                        }
                    }
                }
                if pos > 2 {
                    emby.recordLocalPlaybackProgress(item: targetItem, seconds: pos, knownDuration: dur, stamp: capturedStamp)
                    await emby.reportPlaybackProgress(
                        itemId: targetItem.Id,
                        mediaSourceId: stream.mediaSource?.Id,
                        playSessionId: stream.playSessionId,
                        positionTicks: Int64(pos * 10_000_000),
                        isPaused: !effectiveIsPlaying,
                        playMethod: stream.playMethod,
                        stamp: capturedStamp
                    )
                    guard !Task.isCancelled, sessionLifecycle.isCurrent(sessionGen) else { break }
                    if PlayerSessionLifecycle.shouldUseCustomNowPlaying(isTVOS: true, isNativeAVKit: useNativeAVKit) {
                        NowPlayingManager.shared.updateProgress(duration: dur, elapsed: pos, rate: mpv.playbackSpeed, isPlaying: effectiveIsPlaying)
                    }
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
        scheduleTransition(to: nextEp, startSeconds: 0)
    }

    private func closePlayer() {
        teardownSession()
        onDismiss()
    }

    private func teardownSession() {
        guard sessionLifecycle.markTeardownIfNeeded() else { return }
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
        transitionTask?.cancel()
        transitionTask = nil
        osdHideTask?.cancel()
        countdownTask?.cancel()
        progressSyncTask?.cancel()
        reconnectTask?.cancel()
        preResolveNextTask?.cancel()
        preResolveNextTask = nil
        preResolveGeneration &+= 1
        playerToastTask?.cancel()
        playerToastTask = nil
        queueHydrateTask?.cancel()
        preResolvedNextCache = nil
        trickplay.reset()
        NowPlayingManager.shared.deactivate()
        emby.activeSessionHook = nil

        let stopRecord = captureStopRecordIfEligible()
        mpv.shutdown()

        if let stopRecord {
            dispatchStopReport(stopRecord, refreshContinueWatching: true)
        }
    }

    private func captureStopRecordIfEligible() -> TVPlaybackStopRecord? {
        guard sessionLifecycle.consumeStopEligibility() else { return nil }
        let pos = effectiveCurrentTime
        let dur = effectiveDuration
        let capturedStamp = sessionLifecycle.sessionStamp
        if pos > 2 {
            emby.recordLocalPlaybackProgress(item: currentItem, seconds: pos, knownDuration: dur, stamp: capturedStamp)
        }
        return TVPlaybackStopRecord(
            item: currentItem,
            mediaSourceId: activeStream?.mediaSource?.Id,
            playSessionId: activeStream?.playSessionId,
            positionSeconds: pos,
            durationSeconds: dur,
            stamp: capturedStamp
        )
    }

    private func dispatchStopReport(_ record: TVPlaybackStopRecord, refreshContinueWatching: Bool) {
        let embyRef = emby
        Task { @MainActor in
            _ = await PlaybackSessionCoordinator.dispatchUncancellableStop(
                emby: embyRef,
                itemId: record.item.Id,
                mediaSourceId: record.mediaSourceId,
                playSessionId: record.playSessionId,
                positionTicks: Int64(max(record.positionSeconds, 0) * 10_000_000),
                stamp: record.stamp,
                refreshContinueWatching: refreshContinueWatching
            )
        }
    }

    private func revealOSDTemporarily(interactive: Bool) {
        showOSD = true
        isOSDInteractive = interactive
        if !interactive {
            restorePlayerSurfaceFocus()
        }
        osdHideTask?.cancel()
        osdHideTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if effectiveIsPlaying && !hasAnyOverlayOpen {
                showOSD = false
                isOSDInteractive = false
            }
        }
    }

    private func restorePlayerSurfaceFocus() {
        DispatchQueue.main.async {
            if isSurfaceCapturingRemote {
                playerSurfaceFocused = true
            }
        }
    }
}

import SwiftUI
import AppKit
import Observation
import QuartzCore
import os
@preconcurrency import CMPV

// Shared PlaybackBufferProfile, MPVTrackItem, MPVChapterItem, ExternalServerSubtitle,
// ASSRenderMode, MPVTimelineState & MPVSubtitleState are defined in Sources/Lutra/Models/PlayerSharedModels.swift.

// MARK: - SwiftUI Representable Wrapper

struct MPVVideoSurface: NSViewRepresentable, Equatable {
    let controller: MPVPlayerController

    nonisolated static func == (lhs: MPVVideoSurface, rhs: MPVVideoSurface) -> Bool {
        lhs.controller === rhs.controller
    }

    func makeNSView(context: Context) -> MPVHostView {
        MPVHostView(controller: controller)
    }

    func updateNSView(_ nsView: MPVHostView, context: Context) {}
}

// MARK: - Layer-Backed NSView Using AppKit's Native makeBackingLayer() (Fullscreen-Safe!)

final class MPVHostView: NSView {
    private weak var controller: MPVPlayerController?
    private let renderBridge: CMPVRenderBridge
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []

    init(controller: MPVPlayerController) {
        self.controller = controller
        self.renderBridge = controller.renderBridge
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        controller.attachBridge(renderBridge)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func makeBackingLayer() -> CALayer {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        renderBridge.setContentsScaleFactor(scale)
        return renderBridge.layer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()

        guard let win = window else { return }
        syncScaleAndRedraw()

        let names: [Notification.Name] = [
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didResizeNotification,
            NSWindow.didChangeScreenNotification
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncScaleAndRedraw()
                }
            }
            windowObservers.append(token)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncScaleAndRedraw()
    }

    override func layout() {
        super.layout()
        syncScaleAndRedraw()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        syncScaleAndRedraw()
    }

    private func syncScaleAndRedraw() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        renderBridge.syncDrawableFrame(bounds, scale: scale)
        renderBridge.markForceRedraw()
    }
}

// MARK: - Background MPV Engine Worker

/// Retained C-callback trampoline for `mpv_set_wakeup_callback` so libmpv can never dereference
/// a deallocating `MPVAsyncEngine`. Invalidated under lock before `mpv_terminate_destroy`.
private final class MPVWakeupBox: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private weak var engine: MPVAsyncEngine?
    private var invalidated = false

    init(engine: MPVAsyncEngine) {
        self.engine = engine
    }

    func trigger() {
        os_unfair_lock_lock(&lock)
        let target = invalidated ? nil : engine
        os_unfair_lock_unlock(&lock)
        target?.scheduleDrainEvents()
    }

    func invalidate() {
        os_unfair_lock_lock(&lock)
        invalidated = true
        engine = nil
        os_unfair_lock_unlock(&lock)
    }
}

private final class MPVAsyncEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.embytv.mpv.engine", qos: .userInitiated)
    private var mpv: OpaquePointer?
    private var wakeupBox: MPVWakeupBox?
    private var wakeupBoxPtr: UnsafeMutableRawPointer?
    private var retainedBridge: CMPVRenderBridge?
    private var isShuttingDown = false
    private var activeGeneration: UInt64 = 0
    private var lastTimePublish: CFAbsoluteTime = 0

    var onReadyForRenderContext: (@MainActor @Sendable (OpaquePointer) -> Void)?
    var onStateEvent: (@MainActor @Sendable (UInt64, MPVEngineSnapshotUpdate) -> Void)?

    enum MPVEngineSnapshotUpdate: Sendable {
        case pause(Bool)
        case buffering(Bool)
        case firstFrameReady
        case timePos(Double)
        case duration(Double)
        case cachedUntil(Double)
        case cacheSpeed(Double)
        case videoSummary(codec: String?, hwdec: String?, width: Int?, height: Int?, dynamicRange: String?)
        case tracks([MPVTrackItem], [MPVTrackItem], Int)
        case chapters([MPVChapterItem])
        case subtitlePayload(plain: String, ass: String)
        case fileLoaded
        case eofReached
        case error(String)
    }

    private var cachedVideoFormat: String = ""
    private var cachedHwdec: String = ""
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0
    private var cachedGamma: String = ""
    private var cachedPrimaries: String = ""
    private var cachedSubPlain: String = ""
    private var cachedSubAss: String = ""
    private var cachedPausedForCache: Bool = false
    private var cachedPaused: Bool = false
    private var hasFileLoaded: Bool = false
    private var pendingExternalSubtitles: [ExternalServerSubtitle] = []
    private var pendingAudioOrdinal: Int?
    private var pendingEmbeddedSubOrdinal: Int? // 0 = Off, >0 = 1-based embedded sub track

    func start(renderBridge: CMPVRenderBridge, bufferProfile: PlaybackBufferProfile) {
        let useMetalVulkan = renderBridge.usesNativeMetalVulkan
        let metalWid = renderBridge.metalLayerWid
        queue.async { [weak self] in
            self?.retainedBridge = renderBridge
            self?.initializeOnQueue(
                useMetalVulkan: useMetalVulkan,
                metalWid: metalWid,
                bufferProfile: bufferProfile
            )
        }
    }

    private func initializeOnQueue(
        useMetalVulkan: Bool,
        metalWid: Int64,
        bufferProfile: PlaybackBufferProfile
    ) {
        guard !isShuttingDown else { return }
        guard let handle = mpv_create() else {
            emit(.error("无法创建 libmpv 实例"))
            return
        }
        self.mpv = handle

        if useMetalVulkan && metalWid != 0 {
            // Native Apple Metal (CAMetalLayer + MoltenVK + libplacebo vo=gpu-next):
            // Unlocks zero-copy VK_EXT_metal_objects, VK_EXT_hdr_metadata, and full Dolby Vision Profile 5/8 dynamic RPU reshaping!
            var widVal = metalWid
            let widStatus = mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &widVal)
            if widStatus < 0 {
                fputs("[MPVAsyncEngine] wid option rejected (\(widStatus)); falling back to vo=libmpv\n", stderr)
                setOption(handle, "vo", "libmpv")
            } else {
                setOption(handle, "vo", "gpu-next")
                setOption(handle, "gpu-api", "vulkan")
                setOption(handle, "gpu-context", "macvk")
                setOption(handle, "tone-mapping", "spline")
                setOption(handle, "hdr-compute-peak", "yes")
            }
        } else {
            setOption(handle, "vo", "libmpv")
        }

        setOption(handle, "hwdec", "videotoolbox")
        setOption(handle, "hwdec-codecs", "all")
        setOption(handle, "vd-lavc-dr", "yes")
        setOption(handle, "video-sync", "audio")
        setOption(handle, "ytdl", "no")
        setOption(handle, "keep-open", "yes")
        setOption(handle, "sub-auto", "fuzzy")
        setOption(handle, "sub-codepage", "auto")

        setOption(handle, "sub-font", "PingFang SC")
        setOption(handle, "sub-ass-override", "scale")
        setOption(handle, "sub-visibility", "no")
        setOption(handle, "sub-pos", "100")

        // Compliant Single-Connection Sequential Readahead Cache + Automatic Transient Reconnect
        setOption(handle, "cache", "yes")
        setOption(handle, "cache-secs", bufferProfile.cacheSecs)
        setOption(handle, "demuxer-readahead-secs", bufferProfile.readaheadSecs)
        setOption(handle, "demuxer-max-bytes", bufferProfile.demuxerMaxBytes)
        setOption(handle, "demuxer-max-back-bytes", bufferProfile.demuxerBackBytes)
        setOption(handle, "network-timeout", "25")
        setOption(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5")

        // 16-bit Float Extended Dynamic Range (EDR / HDR10 / Dolby Vision) + Apple Silicon High-Precision Upscaling
        setOption(handle, "target-colorspace-hint", "yes")
        setOption(handle, "dither-depth", "auto")
        setOption(handle, "scale", "spline36")
        setOption(handle, "cscale", "spline36")
        setOption(handle, "dscale", "mitchell")

        let status = mpv_initialize(handle)
        if status < 0 {
            mpv_terminate_destroy(handle)
            self.mpv = nil
            emit(.error("初始化播放引擎失败（\(status)）"))
            return
        }

        mpv_observe_property(handle, 1, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 2, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 5, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 6, "demuxer-cache-time", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 7, "cache-speed", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 8, "track-list", MPV_FORMAT_NODE)
        mpv_observe_property(handle, 9, "chapter-list", MPV_FORMAT_NODE)
        mpv_observe_property(handle, 10, "video-format", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 11, "hwdec-current", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 12, "width", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 13, "height", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 14, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 15, "sub-text", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 16, "video-params/gamma", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 17, "video-params/primaries", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 18, "sub-text-ass", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 19, "vo-configured", MPV_FORMAT_FLAG)

        let box = MPVWakeupBox(engine: self)
        let retainedBoxPtr = Unmanaged.passRetained(box).toOpaque()
        self.wakeupBox = box
        self.wakeupBoxPtr = retainedBoxPtr
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let box = Unmanaged<MPVWakeupBox>.fromOpaque(ctx).takeUnretainedValue()
            box.trigger()
        }, retainedBoxPtr)

        let readyCB = onReadyForRenderContext
        let handleBits = Int(bitPattern: handle)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let ptr = OpaquePointer(bitPattern: handleBits) else { return }
                readyCB?(ptr)
            }
        }
    }

    func loadStream(
        generation: UInt64,
        url: URL,
        headers: [String: String],
        proxyURL: String?,
        startSeconds: Double,
        externalSubtitles: [ExternalServerSubtitle],
        preferredAudioOrdinal: Int?,
        preferredEmbeddedSubOrdinal: Int?
    ) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShuttingDown else { return }
            self.activeGeneration = generation
            self.hasFileLoaded = false
            self.pendingExternalSubtitles = externalSubtitles
            self.pendingAudioOrdinal = preferredAudioOrdinal
            self.pendingEmbeddedSubOrdinal = preferredEmbeddedSubOrdinal
            self.emit(.buffering(true))

            if let ua = headers["User-Agent"] {
                self.setPropertyStringAsync(handle, "user-agent", ua)
            }
            let headerLines = headers
                .filter { $0.key.lowercased() != "user-agent" }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ",")
            self.setPropertyStringAsync(handle, "http-header-fields", headerLines)

            self.setPropertyStringAsync(handle, "http-proxy", proxyURL ?? "")
            self.setPropertyStringAsync(handle, "start", startSeconds > 3 ? String(format: "+%.1f", startSeconds) : "none")
            if preferredEmbeddedSubOrdinal == 0 {
                self.setPropertyStringAsync(handle, "sid", "no")
            }

            self.commandAsync(handle, ["loadfile", url.absoluteString, "replace"])
            self.setPropertyStringAsync(handle, "pause", "no")
        }
    }

    func setProperty(_ name: String, _ value: String) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShuttingDown else { return }
            self.setPropertyStringAsync(handle, name, value)
        }
    }

    func command(_ args: [String]) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShuttingDown else { return }
            self.commandAsync(handle, args)
        }
    }

    func refreshSubtitleSnapshot() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShuttingDown else { return }
            self.queryAndEmitCurrentSubtitleOnQueue(handle)
        }
    }

    func screenshotToFile(path: String, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShuttingDown else {
                completion(false)
                return
            }
            let args: [String] = ["screenshot-to-file", path, "video"]
            var cStrings: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
            cStrings.append(nil)
            defer {
                for ptr in cStrings where ptr != nil {
                    free(UnsafeMutablePointer(mutating: ptr))
                }
            }
            let status: Int32 = cStrings.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return -1 }
                return mpv_command(handle, base)
            }
            let exists = FileManager.default.fileExists(atPath: path)
            if status < 0 || !exists {
                DiagnosticsLogger.shared.record(category: "playback", route: "/player/mpv/screenshot", outcome: "status:\(status)", isError: true)
            } else {
                DiagnosticsLogger.shared.record(category: "playback", route: "/player/mpv/screenshot", outcome: "ok")
            }
            completion(status >= 0 && exists)
        }
    }

    private func queryAndEmitCurrentSubtitleOnQueue(_ handle: OpaquePointer) {
        var plain = ""
        if let cStr = mpv_get_property_string(handle, "sub-text") {
            plain = String(cString: cStr)
            mpv_free(cStr)
        }
        var ass = ""
        if let cStr = mpv_get_property_string(handle, "sub-text-ass") {
            ass = String(cString: cStr)
            mpv_free(cStr)
        }
        cachedSubPlain = plain
        cachedSubAss = ass
        emit(.subtitlePayload(plain: plain, ass: ass))
    }

    deinit {
        destroyHandleLocked()
    }

    private func destroyHandleLocked() {
        wakeupBox?.invalidate()
        if let handle = mpv {
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv = nil
            mpv_terminate_destroy(handle)
        }
        if let ptr = wakeupBoxPtr {
            wakeupBoxPtr = nil
            Unmanaged<MPVWakeupBox>.fromOpaque(ptr).release()
        }
        wakeupBox = nil
    }

    func shutdown(waitTimeout: TimeInterval = 0) {
        let group = DispatchGroup()
        if waitTimeout > 0 { group.enter() }
        queue.async { [self] in
            defer { if waitTimeout > 0 { group.leave() } }
            guard !self.isShuttingDown else { return }
            self.isShuttingDown = true
            self.activeGeneration &+= 1
            self.destroyHandleLocked()
            // Release CAMetalLayer bridge AFTER mpv_terminate_destroy finishes tearing down MoltenVK swapchain!
            self.retainedBridge = nil
        }
        if waitTimeout > 0 {
            _ = group.wait(timeout: .now() + waitTimeout)
        }
    }

    fileprivate func scheduleDrainEvents() {
        queue.async { [weak self] in
            self?.drainEventsOnQueue()
        }
    }

    private func drainEventsOnQueue() {
        guard !isShuttingDown, let handle = mpv else { return }
        while !isShuttingDown {
            guard let evPtr = mpv_wait_event(handle, 0) else { break }
            let ev = evPtr.pointee
            if ev.event_id == MPV_EVENT_NONE { break }
            processEvent(ev)
        }
    }

    private func processEvent(_ ev: mpv_event) {
        switch ev.event_id {
        case MPV_EVENT_FILE_LOADED:
            hasFileLoaded = true
            emit(.buffering(false))
            if let handle = mpv {
                // 1. Apply pre-selected audio track ordinal if requested
                if let aid = pendingAudioOrdinal, aid > 0 {
                    setPropertyStringAsync(handle, "aid", "\(aid)")
                }
                // 2. Attach all server external subtitles (.ass / .srt / .vtt) NOW that file is loaded!
                var selectedAnExternalSub = false
                for ext in pendingExternalSubtitles {
                    let flag = ext.autoSelect ? "select" : "auto"
                    if ext.autoSelect { selectedAnExternalSub = true }
                    commandAsync(handle, ["sub-add", ext.url, flag, ext.title, ext.lang])
                }
                // 3. Apply embedded subtitle selection or Off if requested
                if let subOrd = pendingEmbeddedSubOrdinal {
                    if subOrd == 0 {
                        setPropertyStringAsync(handle, "sid", "no")
                    } else if !selectedAnExternalSub {
                        setPropertyStringAsync(handle, "sid", "\(subOrd)")
                    }
                }
                emit(.fileLoaded)
            }

        case MPV_EVENT_PLAYBACK_RESTART:
            emit(.firstFrameReady)

        case MPV_EVENT_END_FILE:
            if let endPtr = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self) {
                let endInfo = endPtr.pointee
                if endInfo.reason == MPV_END_FILE_REASON_ERROR {
                    let errStr = EmbyService.redactSensitiveTokens(in: String(cString: mpv_error_string(endInfo.error)))
                    emit(.error("视频流加载失败：\(errStr)（请检查网络连接或服务器状态）"))
                } else if endInfo.reason == MPV_END_FILE_REASON_EOF {
                    emit(.eofReached)
                }
            }

        case MPV_EVENT_PROPERTY_CHANGE:
            guard let propPtr = ev.data?.assumingMemoryBound(to: mpv_event_property.self) else { return }
            let prop = propPtr.pointee
            guard let cName = prop.name else { return }
            handlePropertyChange(name: String(cString: cName), prop: prop)

        default:
            break
        }
    }

    private func handlePropertyChange(name: String, prop: mpv_event_property) {
        switch name {
        case "pause":
            if prop.format == MPV_FORMAT_FLAG, let ptr = prop.data?.assumingMemoryBound(to: CInt.self) {
                cachedPaused = (ptr.pointee != 0)
                emit(.pause(cachedPaused))
                updateBufferingState()
            }

        case "paused-for-cache":
            if prop.format == MPV_FORMAT_FLAG, let ptr = prop.data?.assumingMemoryBound(to: CInt.self) {
                cachedPausedForCache = (ptr.pointee != 0)
                updateBufferingState()
            }

        case "eof-reached":
            if prop.format == MPV_FORMAT_FLAG, let ptr = prop.data?.assumingMemoryBound(to: CInt.self), ptr.pointee != 0 {
                emit(.eofReached)
            }

        case "time-pos":
            if prop.format == MPV_FORMAT_DOUBLE, let ptr = prop.data?.assumingMemoryBound(to: Double.self) {
                let val = ptr.pointee
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastTimePublish >= 0.33 || val < 0.4 {
                    lastTimePublish = now
                    emit(.timePos(val))
                }
            }

        case "duration":
            if prop.format == MPV_FORMAT_DOUBLE, let ptr = prop.data?.assumingMemoryBound(to: Double.self) {
                emit(.duration(ptr.pointee))
            }

        case "demuxer-cache-time":
            if prop.format == MPV_FORMAT_DOUBLE, let ptr = prop.data?.assumingMemoryBound(to: Double.self) {
                emit(.cachedUntil(ptr.pointee))
            }

        case "cache-speed":
            if prop.format == MPV_FORMAT_INT64, let ptr = prop.data?.assumingMemoryBound(to: Int64.self) {
                emit(.cacheSpeed(Double(ptr.pointee)))
            }

        case "video-format":
            if prop.format == MPV_FORMAT_STRING,
               let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                cachedVideoFormat = String(cString: cStrPtr)
                emitVideoSummary()
            }

        case "hwdec-current":
            if prop.format == MPV_FORMAT_STRING,
               let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                cachedHwdec = String(cString: cStrPtr)
                emitVideoSummary()
            }

        case "width":
            if prop.format == MPV_FORMAT_INT64, let ptr = prop.data?.assumingMemoryBound(to: Int64.self) {
                cachedWidth = Int(ptr.pointee)
                emitVideoSummary()
            }

        case "height":
            if prop.format == MPV_FORMAT_INT64, let ptr = prop.data?.assumingMemoryBound(to: Int64.self) {
                cachedHeight = Int(ptr.pointee)
                emitVideoSummary()
            }

        case "video-params/gamma":
            if prop.format == MPV_FORMAT_STRING,
               let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                cachedGamma = String(cString: cStrPtr).lowercased()
                emitVideoSummary()
            }

        case "video-params/primaries":
            if prop.format == MPV_FORMAT_STRING,
               let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                cachedPrimaries = String(cString: cStrPtr).lowercased()
                emitVideoSummary()
            }

        case "track-list":
            if prop.format == MPV_FORMAT_NODE, let nodePtr = prop.data?.assumingMemoryBound(to: mpv_node.self),
               let rawTracks = Self.nodeToSwift(nodePtr.pointee) as? [[String: Any]] {
                var audios: [MPVTrackItem] = []
                var subs: [MPVTrackItem] = []
                var activeSid = 0
                for tr in rawTracks {
                    guard let id = (tr["id"] as? Int64).map(Int.init) ?? (tr["id"] as? Int),
                          let type = tr["type"] as? String else { continue }
                    let item = MPVTrackItem(
                        id: id,
                        type: type,
                        title: (tr["title"] as? String) ?? "",
                        lang: (tr["lang"] as? String) ?? "",
                        codec: (tr["codec"] as? String) ?? "",
                        externalFilename: (tr["external-filename"] as? String) ?? "",
                        isSelected: (tr["selected"] as? Bool) ?? false
                    )
                    if type == "audio" {
                        audios.append(item)
                    } else if type == "sub" {
                        subs.append(item)
                        if item.isSelected { activeSid = id }
                    }
                }
                emit(.tracks(audios, subs, activeSid))
                if let handle = mpv {
                    queryAndEmitCurrentSubtitleOnQueue(handle)
                }
            }

        case "chapter-list":
            if prop.format == MPV_FORMAT_NODE, let nodePtr = prop.data?.assumingMemoryBound(to: mpv_node.self),
               let rawChapters = Self.nodeToSwift(nodePtr.pointee) as? [[String: Any]] {
                var list: [MPVChapterItem] = []
                for (idx, ch) in rawChapters.enumerated() {
                    let time = (ch["time"] as? Double) ?? 0
                    let rawTitle = (ch["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let title = rawTitle.isEmpty ? "章节 \(idx + 1)" : rawTitle
                    list.append(MPVChapterItem(id: idx, title: title, timeSeconds: time))
                }
                emit(.chapters(list))
            }

        case "sub-text":
            if prop.format == MPV_FORMAT_STRING,
               let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                cachedSubPlain = String(cString: cStrPtr)
            } else {
                cachedSubPlain = ""
            }
            emit(.subtitlePayload(plain: cachedSubPlain, ass: cachedSubAss))

        case "sub-text-ass":
            if prop.format == MPV_FORMAT_STRING,
               let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                cachedSubAss = String(cString: cStrPtr)
            } else {
                cachedSubAss = ""
            }
            emit(.subtitlePayload(plain: cachedSubPlain, ass: cachedSubAss))

        case "vo-configured":
            if prop.format == MPV_FORMAT_FLAG,
               let ptr = prop.data?.assumingMemoryBound(to: CInt.self),
               ptr.pointee != 0,
               hasFileLoaded {
                emit(.firstFrameReady)
            }

        default:
            break
        }
    }

    private func updateBufferingState() {
        let buffering = cachedPausedForCache || (!hasFileLoaded && !cachedPaused)
        emit(.buffering(buffering))
    }

    private func emitVideoSummary() {
        let rangeBadge: String? = {
            if cachedGamma.contains("dolby") || cachedGamma == "dovi" { return "杜比视界" }
            if cachedGamma == "pq" { return "HDR10" }
            if cachedGamma == "hlg" { return "HLG" }
            if cachedPrimaries.contains("bt.2020") { return "HDR" }
            return nil
        }()
        emit(.videoSummary(
            codec: cachedVideoFormat.isEmpty ? nil : cachedVideoFormat,
            hwdec: cachedHwdec.isEmpty ? nil : cachedHwdec,
            width: cachedWidth > 0 ? cachedWidth : nil,
            height: cachedHeight > 0 ? cachedHeight : nil,
            dynamicRange: rangeBadge
        ))
    }

    private func emit(_ update: MPVEngineSnapshotUpdate) {
        guard !isShuttingDown else { return }
        let gen = activeGeneration
        let cb = onStateEvent
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                cb?(gen, update)
            }
        }
    }

    private func setOption(_ handle: OpaquePointer, _ name: String, _ value: String) {
        _ = name.withCString { nPtr in
            value.withCString { vPtr in
                mpv_set_option_string(handle, nPtr, vPtr)
            }
        }
    }

    private func setPropertyStringAsync(_ handle: OpaquePointer, _ name: String, _ value: String) {
        name.withCString { nPtr in
            value.withCString { vPtr in
                var cPtr: UnsafePointer<CChar>? = vPtr
                _ = withUnsafeMutablePointer(to: &cPtr) { dataPtr in
                    mpv_set_property_async(handle, 0, nPtr, MPV_FORMAT_STRING, dataPtr)
                }
            }
        }
    }

    private func commandAsync(_ handle: OpaquePointer, _ args: [String]) {
        var cStrings: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr))
            }
        }
        cStrings.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                _ = mpv_command_async(handle, 0, base)
            }
        }
    }

    private static func nodeToSwift(_ node: mpv_node) -> Any? {
        switch node.format {
        case MPV_FORMAT_STRING:
            guard let cStr = node.u.string else { return nil }
            return String(cString: cStr)
        case MPV_FORMAT_FLAG:
            return node.u.flag != 0
        case MPV_FORMAT_INT64:
            return node.u.int64
        case MPV_FORMAT_DOUBLE:
            return node.u.double_
        case MPV_FORMAT_NODE_ARRAY:
            guard let listPtr = node.u.list else { return [] }
            let list = listPtr.pointee
            let count = Int(list.num)
            guard count > 0, let values = list.values else { return [] }
            var arr: [Any] = []
            arr.reserveCapacity(count)
            for i in 0..<count {
                if let val = nodeToSwift(values[i]) {
                    arr.append(val)
                }
            }
            return arr
        case MPV_FORMAT_NODE_MAP:
            guard let listPtr = node.u.list else { return [:] }
            let list = listPtr.pointee
            let count = Int(list.num)
            guard count > 0, let keys = list.keys, let values = list.values else { return [:] }
            var dict: [String: Any] = [:]
            dict.reserveCapacity(count)
            for i in 0..<count {
                if let keyPtr = keys[i] {
                    let k = String(cString: keyPtr)
                    if let v = nodeToSwift(values[i]) {
                        dict[k] = v
                    }
                }
            }
            return dict
        default:
            return nil
        }
    }
}

// MARK: - Low-Frequency Player Controller (With Dynamic HUD Subtitle Avoidance!)

@MainActor
final class MPVPlayerController: ObservableObject {
    let timeline = MPVTimelineState()
    let subtitleState = MPVSubtitleState()
    let renderBridge = CMPVRenderBridge()

    @Published var isPlaying: Bool = true
    @Published var isBuffering: Bool = true
    @Published var hasFirstFrame: Bool = false
    @Published var volume: Double = 100
    @Published var playbackSpeed: Double = 1.0
    @Published var subtitleScale: Double = SubtitleSizePreset.defaultPreset.scale
    @Published var subtitleDelay: Double = 0.0
    @Published var audioDelay: Double = 0.0
    @Published var assRenderMode: ASSRenderMode = .current
    @Published var bufferProfile: PlaybackBufferProfile = .current
    /// Optional extra upward offset (in points) when controls are hidden (0 = crisp Apple TV bottom 24pt default)
    @Published var subtitleExtraLiftPt: Double = 0.0
    @Published var isCropToFill: Bool = false
    @Published var audioTracks: [MPVTrackItem] = []
    @Published var subtitleTracks: [MPVTrackItem] = []
    @Published var chapters: [MPVChapterItem] = []
    @Published var selectedSubtitleId: Int = 0
    @Published var videoCodecSummary: String = ""
    @Published var videoSpecBadges: [String] = []
    @Published var didReachEOF: Bool = false
    @Published var playerError: String?

    var onPeriodicProgressTick: ((Double, Bool) -> Void)?

    private let engine = MPVAsyncEngine()
    private weak var attachedBridge: CMPVRenderBridge?
    private var readyHandle: OpaquePointer?
    private var pendingLoadAction: (() -> Void)?
    private var telemetryCurrentlyVisible: Bool = true
    private var menuTrackingActive: Bool = false
    private var latestSilentTimePos: Double = 0
    private var latestSilentCachedUntil: Double = 0
    private var latestSilentCacheSpeed: Double = 0
    private var latestRawSubPlain: String = ""
    private var latestRawSubAss: String = ""
    private var activeGeneration: UInt64 = 0
    private var isShutDown = false

    /// Always returns the real-time playback position even while HUD telemetry updates are suspended (`showHUD == false`).
    var accuratePlaybackTime: Double {
        latestSilentTimePos > 0 ? latestSilentTimePos : timeline.currentTime
    }

    init() {
        let savedVol = UserDefaults.standard.object(forKey: "emby_player_volume") as? Double ?? 100.0
        let preset = SubtitleSizePreset.current
        self.volume = min(max(savedVol, 0), 130)
        self.subtitleScale = preset.scale
        self.subtitleExtraLiftPt = 0.0
        self.assRenderMode = .current
        self.bufferProfile = .current
        self.attachedBridge = renderBridge

        engine.onReadyForRenderContext = { [weak self] handle in
            guard let self, !self.isShutDown else { return }
            self.readyHandle = handle
            if let bridge = self.attachedBridge {
                bridge.attachMPVHandle(handle)
            }
            self.pendingLoadAction?()
            self.pendingLoadAction = nil
        }

        engine.onStateEvent = { [weak self] generation, event in
            self?.applyEngineUpdate(event, generation: generation)
        }

        engine.start(renderBridge: renderBridge, bufferProfile: bufferProfile)
    }

    func setBufferProfile(_ profile: PlaybackBufferProfile) {
        bufferProfile = profile
        PlaybackBufferProfile.current = profile
        engine.setProperty("cache-secs", profile.cacheSecs)
        engine.setProperty("demuxer-readahead-secs", profile.readaheadSecs)
        engine.setProperty("demuxer-max-bytes", profile.demuxerMaxBytes)
        engine.setProperty("demuxer-max-back-bytes", profile.demuxerBackBytes)
    }

    func attachBridge(_ bridge: CMPVRenderBridge) {
        self.attachedBridge = bridge
        bridge.onFirstFrameRendered = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.hasFirstFrame { self.hasFirstFrame = true }
                if self.isBuffering { self.isBuffering = false }
            }
        }
        if let handle = readyHandle {
            bridge.attachMPVHandle(handle)
        }
    }

    func loadStream(
        url: URL,
        headers: [String: String],
        proxyURL: String?,
        startSeconds: Double,
        externalSubtitles: [ExternalServerSubtitle],
        preferredAudioOrdinal: Int?,
        preferredEmbeddedSubOrdinal: Int?
    ) {
        guard !isShutDown else { return }
        activeGeneration &+= 1
        let loadGen = activeGeneration
        isBuffering = true
        hasFirstFrame = false
        didReachEOF = false
        playerError = nil
        let initialTime = max(startSeconds, 0)
        latestSilentTimePos = initialTime
        latestSilentCachedUntil = initialTime
        latestSilentCacheSpeed = 0
        timeline.currentTime = initialTime
        timeline.cachedUntilTime = initialTime
        timeline.cacheSpeedBytesPerSec = 0
        latestRawSubPlain = ""
        latestRawSubAss = ""
        subtitleState.bottomLines = []
        subtitleState.topLines = []

        let action = { [weak self] in
            guard let self, !self.isShutDown, self.activeGeneration == loadGen else { return }
            if let bridge = self.attachedBridge, let handle = self.readyHandle, !bridge.hasRenderContext {
                bridge.attachMPVHandle(handle)
            }
            self.engine.loadStream(
                generation: loadGen,
                url: url,
                headers: headers,
                proxyURL: proxyURL,
                startSeconds: startSeconds,
                externalSubtitles: externalSubtitles,
                preferredAudioOrdinal: preferredAudioOrdinal,
                preferredEmbeddedSubOrdinal: preferredEmbeddedSubOrdinal
            )
            self.engine.setProperty("volume", String(format: "%.0f", self.volume))
            self.engine.setProperty("sub-scale", String(format: "%.2f", self.subtitleScale))
            if abs(self.playbackSpeed - 1.0) > 0.01 {
                self.engine.setProperty("speed", String(format: "%.2f", self.playbackSpeed))
            }
            if abs(self.subtitleDelay) >= 0.01 {
                self.engine.setProperty("sub-delay", String(format: "%.2f", self.subtitleDelay))
            }
            if abs(self.audioDelay) >= 0.01 {
                self.engine.setProperty("audio-delay", String(format: "%.2f", self.audioDelay))
            }
        }

        if readyHandle != nil {
            action()
        } else {
            pendingLoadAction = action
        }
    }

    /// Controls whether timeline & network telemetry publish UI updates while HUD is visible
    func setTelemetryVisible(_ visible: Bool) {
        guard telemetryCurrentlyVisible != visible else { return }
        telemetryCurrentlyVisible = visible
        if visible && !menuTrackingActive {
            if latestSilentTimePos > 0 { timeline.currentTime = latestSilentTimePos }
            if latestSilentCachedUntil > 0 { timeline.cachedUntilTime = latestSilentCachedUntil }
            timeline.cacheSpeedBytesPerSec = latestSilentCacheSpeed
        }
    }

    /// Freezes all @Published timeline updates while any NSMenu / submenu is open so menus never rebuild mid-hover
    func setMenuTrackingActive(_ active: Bool) {
        guard menuTrackingActive != active else { return }
        menuTrackingActive = active
        if !active && telemetryCurrentlyVisible {
            if latestSilentTimePos > 0 { timeline.currentTime = latestSilentTimePos }
            if latestSilentCachedUntil > 0 { timeline.cachedUntilTime = latestSilentCachedUntil }
            timeline.cacheSpeedBytesPerSec = latestSilentCacheSpeed
        }
    }

    func togglePlayPause() {
        setPaused(isPlaying)
    }

    func setPaused(_ paused: Bool) {
        isPlaying = !paused
        engine.setProperty("pause", paused ? "yes" : "no")
    }

    func seekAbsolute(to seconds: Double) {
        let clamped = max(seconds, 0)
        latestSilentTimePos = clamped
        timeline.currentTime = clamped
        engine.command(["seek", String(format: "%.2f", clamped), "absolute"])
    }

    func seekRelative(by delta: Double) {
        let target = max(accuratePlaybackTime + delta, 0)
        latestSilentTimePos = target
        timeline.currentTime = target
        engine.command(["seek", String(format: "%.2f", delta), "relative"])
    }

    func stepFrame(forward: Bool) {
        if isPlaying {
            isPlaying = false
        }
        engine.command([forward ? "frame-step" : "frame-back-step"])
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 40_000_000)
            self?.attachedBridge?.markForceRedraw()
        }
    }

    /// Cycles through `关闭 -> Track 1 -> Track 2 -> ... -> 关闭` and returns the active track label for HUD feedback.
    func cycleSubtitleTrack() -> (selectedTrack: MPVTrackItem?, toastMessage: String) {
        guard !subtitleTracks.isEmpty else {
            return (nil, "当前片源无可用字幕轨")
        }
        if selectedSubtitleId <= 0 {
            let first = subtitleTracks[0]
            selectSubtitleTrack(id: first.id)
            return (first, "字幕：\(first.displayLabel)")
        }
        if let idx = subtitleTracks.firstIndex(where: { $0.id == selectedSubtitleId }) {
            if idx + 1 < subtitleTracks.count {
                let next = subtitleTracks[idx + 1]
                selectSubtitleTrack(id: next.id)
                return (next, "字幕：\(next.displayLabel)")
            } else {
                selectSubtitleTrack(id: 0)
                return (nil, "字幕：已关闭")
            }
        }
        let first = subtitleTracks[0]
        selectSubtitleTrack(id: first.id)
        return (first, "字幕：\(first.displayLabel)")
    }

    func setVolume(_ vol: Double) {
        let clamped = min(max(vol, 0), 130)
        volume = clamped
        UserDefaults.standard.set(clamped, forKey: "emby_player_volume")
        engine.setProperty("volume", String(format: "%.0f", clamped))
    }

    func setSpeed(_ speed: Double) {
        playbackSpeed = speed
        engine.setProperty("speed", String(format: "%.2f", speed))
    }

    func setSubtitleScale(_ scale: Double) {
        let resolved = SubtitleSizePreset.resolved(fromStoredScale: scale)
        subtitleScale = resolved.scale
        SubtitleSizePreset.current = resolved
        engine.setProperty("sub-scale", String(format: "%.2f", resolved.scale))
        if !isPlaying {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000)
                self?.attachedBridge?.markForceRedraw()
            }
        }
    }

    func setSubtitleDelay(_ exactSeconds: Double) {
        let clamped = round(exactSeconds * 100.0) / 100.0
        subtitleDelay = clamped
        engine.setProperty("sub-delay", String(format: "%.2f", clamped))
    }

    func setAudioDelay(_ exactSeconds: Double) {
        let clamped = min(max(round(exactSeconds * 100.0) / 100.0, -5.0), 5.0)
        audioDelay = clamped
        engine.setProperty("audio-delay", String(format: "%.2f", clamped))
    }

    func adjustAudioDelay(by delta: Double) {
        let next = (delta == 0) ? 0.0 : min(max(round((audioDelay + delta) * 100.0) / 100.0, -5.0), 5.0)
        audioDelay = next
        engine.setProperty("audio-delay", String(format: "%.2f", next))
    }

    static func sanitizedScreenshotFilename(title: String, date: Date = Date()) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        let cleaned = title.components(separatedBy: invalid).joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "_")
        let safeTitle = cleaned.isEmpty ? "Frame" : String(cleaned.prefix(48))
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return "Lutra_\(safeTitle)_\(fmt.string(from: date)).png"
    }

    static func uniqueScreenshotURL(
        in directory: URL,
        title: String,
        date: Date = Date(),
        fileManager: FileManager = .default
    ) -> URL {
        let baseFilename = sanitizedScreenshotFilename(title: title, date: date)
        let initial = directory.appendingPathComponent(baseFilename)
        if !fileManager.fileExists(atPath: initial.path) {
            return initial
        }
        let stem = (baseFilename as NSString).deletingPathExtension
        let ext = (baseFilename as NSString).pathExtension
        var suffix = 2
        while suffix < 10_000 {
            let candidate = directory.appendingPathComponent("\(stem)_\(suffix).\(ext)")
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            suffix += 1
        }
        return directory.appendingPathComponent("\(stem)_\(UUID().uuidString.prefix(8)).\(ext)")
    }

    func captureVideoScreenshot(
        suggestedTitle: String,
        completion: @escaping @MainActor @Sendable (Result<URL, Error>) -> Void
    ) {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let targetURL = Self.uniqueScreenshotURL(in: desktop, title: suggestedTitle)
        engine.screenshotToFile(path: targetURL.path) { ok in
            Task { @MainActor in
                if ok {
                    completion(.success(targetURL))
                } else {
                    let err = NSError(
                        domain: "com.local.lutra.mac.screenshot",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "截屏失败，请确认视频画面已开始渲染"]
                    )
                    completion(.failure(err))
                }
            }
        }
    }

    func adjustSubtitleDelay(by delta: Double) {
        let next = (delta == 0) ? 0.0 : round((subtitleDelay + delta) * 100.0) / 100.0
        subtitleDelay = next
        engine.setProperty("sub-delay", String(format: "%.2f", next))
        engine.refreshSubtitleSnapshot()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 40_000_000)
            self?.engine.refreshSubtitleSnapshot()
            self?.attachedBridge?.markForceRedraw()
        }
    }

    func setASSRenderMode(_ mode: ASSRenderMode) {
        guard assRenderMode != mode else { return }
        assRenderMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: ASSRenderMode.storageKey)
        syncSubtitleRenderPipeline()
        engine.refreshSubtitleSnapshot()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000)
            self?.attachedBridge?.markForceRedraw()
        }
    }

    func toggleCropToFill() {
        isCropToFill.toggle()
        engine.setProperty("panscan", isCropToFill ? "1.0" : "0.0")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000)
            self?.attachedBridge?.markForceRedraw()
        }
    }

    func selectAudioTrack(id: Int) {
        engine.setProperty("aid", "\(id)")
    }

    func selectSubtitleTrack(id: Int) {
        latestRawSubPlain = ""
        latestRawSubAss = ""
        subtitleState.bottomLines = []
        subtitleState.topLines = []

        if id <= 0 {
            selectedSubtitleId = 0
            subtitleState.usesNativeRenderer = false
            engine.setProperty("sub-visibility", "no")
            engine.setProperty("sid", "no")
        } else {
            selectedSubtitleId = id
            engine.setProperty("sid", "\(id)")
            syncSubtitleRenderPipeline()
            engine.refreshSubtitleSnapshot()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 40_000_000)
            self?.engine.refreshSubtitleSnapshot()
            self?.attachedBridge?.markForceRedraw()
        }
    }

    func addExternalSubtitle(fileOrURL: String, title: String? = nil, lang: String? = nil) {
        latestRawSubPlain = ""
        latestRawSubAss = ""
        subtitleState.bottomLines = []
        subtitleState.topLines = []

        let ext = (fileOrURL as NSString).pathExtension.lowercased()
        let isASSFile = (ext == "ass" || ext == "ssa")
        let preUseNative = isASSFile && (assRenderMode == .nativeEffects)
        subtitleState.usesNativeRenderer = preUseNative
        engine.setProperty("sub-visibility", preUseNative ? "yes" : "no")

        if let title, !title.isEmpty {
            engine.command(["sub-add", fileOrURL, "select", title, lang ?? "chi"])
        } else {
            engine.command(["sub-add", fileOrURL, "select"])
        }

        // Force paused-frame refresh once libmpv finishes indexing the newly added subtitle file
        for delayNs in [UInt64(60_000_000), UInt64(180_000_000)] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard let self, !self.isShutDown else { return }
                self.engine.refreshSubtitleSnapshot()
                self.attachedBridge?.markForceRedraw()
            }
        }
    }

    private func syncSubtitleRenderPipeline() {
        guard selectedSubtitleId > 0 else {
            if subtitleState.usesNativeRenderer {
                subtitleState.usesNativeRenderer = false
            }
            if !subtitleState.bottomLines.isEmpty { subtitleState.bottomLines = [] }
            if !subtitleState.topLines.isEmpty { subtitleState.topLines = [] }
            engine.setProperty("sub-visibility", "no")
            return
        }

        let activeTrack = subtitleTracks.first(where: { $0.id == selectedSubtitleId })
        let shouldUseNative: Bool = {
            guard let activeTrack else { return subtitleState.usesNativeRenderer }
            if activeTrack.isGraphicalBitmap { return true }
            if activeTrack.isASSTrack && assRenderMode == .nativeEffects { return true }
            return false
        }()

        subtitleState.usesNativeRenderer = shouldUseNative
        engine.setProperty("sub-visibility", shouldUseNative ? "yes" : "no")
        recomputeSanitizedSwiftUILines()
    }

    private func recomputeSanitizedSwiftUILines() {
        if selectedSubtitleId == 0 || subtitleState.usesNativeRenderer {
            if !subtitleState.bottomLines.isEmpty { subtitleState.bottomLines = [] }
            if !subtitleState.topLines.isEmpty { subtitleState.topLines = [] }
            return
        }
        let sanitized = SubtitleSemanticSanitizer.sanitizeLivePayload(
            rawAss: latestRawSubAss,
            rawPlain: latestRawSubPlain
        )
        if subtitleState.bottomLines != sanitized.bottomLines {
            subtitleState.bottomLines = sanitized.bottomLines
        }
        if subtitleState.topLines != sanitized.topLines {
            subtitleState.topLines = sanitized.topLines
        }
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        activeGeneration &+= 1
        onPeriodicProgressTick = nil
        pendingLoadAction = nil
        attachedBridge?.onFirstFrameRendered = nil
        attachedBridge?.destroyRenderContext()
        readyHandle = nil
        engine.shutdown(waitTimeout: 1.5)
    }

    private func applyEngineUpdate(_ update: MPVAsyncEngine.MPVEngineSnapshotUpdate, generation: UInt64) {
        guard !isShutDown else { return }
        if generation != 0 && generation != activeGeneration {
            return
        }
        switch update {
        case .pause(let paused):
            if self.isPlaying == paused { self.isPlaying = !paused }
        case .buffering(let buf):
            if self.isBuffering != buf { self.isBuffering = buf }
        case .firstFrameReady:
            if !self.hasFirstFrame { self.hasFirstFrame = true }
            if self.isBuffering { self.isBuffering = false }
        case .timePos(let pos):
            if pos.isFinite && pos >= 0 {
                latestSilentTimePos = pos
                if (telemetryCurrentlyVisible || isBuffering) && !menuTrackingActive {
                    self.timeline.currentTime = pos
                }
                if pos > 0.1 && !hasFirstFrame {
                    hasFirstFrame = true
                }
                onPeriodicProgressTick?(pos, !isPlaying)
            }
        case .duration(let dur):
            if dur.isFinite && dur > 0 && abs(self.timeline.duration - dur) > 0.1 && !menuTrackingActive {
                self.timeline.duration = dur
            }
        case .cachedUntil(let end):
            if end.isFinite && end >= 0 {
                latestSilentCachedUntil = end
                if (telemetryCurrentlyVisible || isBuffering) && !menuTrackingActive && abs(self.timeline.cachedUntilTime - end) > 0.5 {
                    self.timeline.cachedUntilTime = end
                }
            }
        case .cacheSpeed(let bps):
            let clampedBps = max(bps, 0)
            latestSilentCacheSpeed = clampedBps
            if (telemetryCurrentlyVisible || isBuffering) && !menuTrackingActive {
                self.timeline.cacheSpeedBytesPerSec = clampedBps
            }
        case .videoSummary(let codec, let hwdec, let w, let h, let dynamicRange):
            var badges: [String] = []
            if let w, let h, w > 0, h > 0 { badges.append("\(w)×\(h)") }
            if let dynamicRange, !dynamicRange.isEmpty { badges.append(dynamicRange) }
            if let codec, !codec.isEmpty { badges.append(codec.uppercased()) }
            if let hwdec, !hwdec.isEmpty, hwdec != "no" { badges.append("硬解") }
            if !badges.isEmpty && self.videoSpecBadges != badges {
                self.videoSpecBadges = badges
            }
            let summary = badges.joined(separator: " · ")
            if !summary.isEmpty && self.videoCodecSummary != summary {
                self.videoCodecSummary = summary
            }
        case .tracks(let audios, let subs, let sid):
            if self.audioTracks != audios { self.audioTracks = audios }
            if self.subtitleTracks != subs { self.subtitleTracks = subs }
            if self.selectedSubtitleId != sid { self.selectedSubtitleId = sid }
            self.syncSubtitleRenderPipeline()
            self.attachedBridge?.markForceRedraw()
        case .chapters(let chs):
            if self.chapters != chs { self.chapters = chs }
        case .subtitlePayload(let plain, let ass):
            self.latestRawSubPlain = plain
            self.latestRawSubAss = ass
            self.recomputeSanitizedSwiftUILines()
        case .fileLoaded:
            self.syncSubtitleRenderPipeline()
            self.engine.setProperty("volume", String(format: "%.0f", self.volume))
            self.engine.setProperty("sub-scale", String(format: "%.2f", self.subtitleScale))
            if abs(self.playbackSpeed - 1.0) > 0.01 {
                self.engine.setProperty("speed", String(format: "%.2f", self.playbackSpeed))
            }
            if abs(self.subtitleDelay) >= 0.01 {
                self.engine.setProperty("sub-delay", String(format: "%.2f", self.subtitleDelay))
            }
            if abs(self.audioDelay) >= 0.01 {
                self.engine.setProperty("audio-delay", String(format: "%.2f", self.audioDelay))
            }
        case .eofReached:
            self.didReachEOF = true
        case .error(let msg):
            self.playerError = msg
            self.isBuffering = false
        }
    }
}

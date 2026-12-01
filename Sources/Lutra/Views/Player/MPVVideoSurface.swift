import SwiftUI
import AppKit
import QuartzCore
import OpenGL.GL
import OpenGL.GL3
import CMPV

// MARK: - Discovered Track & Chapter Models

struct MPVTrackItem: Identifiable, Hashable {
    let id: Int          // mpv track id (aid / sid)
    let type: String     // "audio" or "sub"
    let title: String
    let lang: String
    let codec: String
    let isSelected: Bool

    var displayLabel: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if !lang.isEmpty && !title.localizedCaseInsensitiveContains(lang) {
            parts.append(lang)
        }
        if !codec.isEmpty && !title.localizedCaseInsensitiveContains(codec) {
            parts.append(codec.uppercased())
        }
        return parts.isEmpty ? "#\(id)" : parts.joined(separator: " · ")
    }
}

struct MPVChapterItem: Identifiable, Hashable {
    let id: Int
    let title: String
    let timeSeconds: Double
}

struct ExternalServerSubtitle: Hashable {
    let url: String
    let title: String
    let lang: String
    let autoSelect: Bool
}

// MARK: - Isolated High-Frequency Timeline & Subtitle States (Zero Parent View Re-renders!)

@MainActor
final class MPVTimelineState: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var cachedUntilTime: Double = 0
    @Published var cacheSpeedBytesPerSec: Double = 0
}

@MainActor
final class MPVSubtitleState: ObservableObject {
    @Published var activeText: String = ""
    @Published var isGraphicalBitmapTrack: Bool = false
}

// MARK: - SwiftUI Representable Wrapper

struct MPVVideoSurface: NSViewRepresentable, Equatable {
    let controller: MPVPlayerController

    static func == (lhs: MPVVideoSurface, rhs: MPVVideoSurface) -> Bool {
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
    private let glLayer = MPVOpenGLLayer()
    private var windowObservers: [NSObjectProtocol] = []

    init(controller: MPVPlayerController) {
        self.controller = controller
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        controller.attachLayer(glLayer)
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
        glLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return glLayer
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
                self?.syncScaleAndRedraw()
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
        if glLayer.contentsScale != scale {
            glLayer.contentsScale = scale
        }
        glLayer.markForceRedraw()
    }
}

// MARK: - Hardware VSync Asynchronous CAOpenGLLayer (Exact GL_VIEWPORT Sizing for Seamless Fullscreen)

final class MPVOpenGLLayer: CAOpenGLLayer {
    var renderContext: OpaquePointer?
    var onFirstFrameRendered: (() -> Void)?

    private let stateLock = NSLock()
    private var hasPendingMPVUpdate = false
    private var forceRedraw = false
    private var hasRenderedFirstFrame = false

    override init() {
        super.init()
        isAsynchronous = true
        isOpaque = true
        backgroundColor = NSColor.black.cgColor
        needsDisplayOnBoundsChange = true
        autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? MPVOpenGLLayer {
            self.renderContext = other.renderContext
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFAAllowOfflineRenderers,
            CGLPixelFormatAttribute(0)
        ]
        var pix: CGLPixelFormatObj?
        var npix: GLint = 0
        CGLChoosePixelFormat(attrs, &pix, &npix)
        return pix ?? super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    func setupMPVRenderContext(mpv: OpaquePointer) {
        guard renderContext == nil else { return }
        let pf = copyCGLPixelFormat(forDisplayMask: CGMainDisplayID())
        let ctx = copyCGLContext(forPixelFormat: pf)
        CGLSetCurrentContext(ctx)

        let getProcAddress: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? = { _, name in
            guard let name else { return nil }
            let symbolName = String(cString: name)
            guard let handle = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY) else {
                return nil
            }
            return dlsym(handle, symbolName)
        }

        var glInitParams = mpv_opengl_init_params(
            get_proc_address: getProcAddress,
            get_proc_address_ctx: nil
        )
        var advancedControl: CInt = 0

        MPV_RENDER_API_TYPE_OPENGL.withCString { apiTypePtr in
            withUnsafeMutablePointer(to: &glInitParams) { glInitPtr in
                withUnsafeMutablePointer(to: &advancedControl) { advPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: apiTypePtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: glInitPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: advPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    var outCtx: OpaquePointer?
                    let err = mpv_render_context_create(&outCtx, mpv, &params)
                    if err >= 0, let created = outCtx {
                        self.stateLock.withLock {
                            self.renderContext = created
                            self.hasPendingMPVUpdate = true
                        }
                        let weakLayer = Unmanaged.passUnretained(self).toOpaque()
                        mpv_render_context_set_update_callback(created, { ctxPtr in
                            guard let ctxPtr else { return }
                            let layer = Unmanaged<MPVOpenGLLayer>.fromOpaque(ctxPtr).takeUnretainedValue()
                            layer.notifyMPVHasUpdate()
                        }, weakLayer)
                    }
                }
            }
        }
    }

    private func notifyMPVHasUpdate() {
        stateLock.withLock {
            hasPendingMPVUpdate = true
        }
    }

    func markForceRedraw() {
        stateLock.withLock {
            forceRedraw = true
        }
    }

    func destroyRenderContext() {
        isAsynchronous = false
        let rcToFree: OpaquePointer? = stateLock.withLock {
            let current = renderContext
            renderContext = nil
            hasPendingMPVUpdate = false
            return current
        }
        if let rc = rcToFree {
            mpv_render_context_set_update_callback(rc, nil, nil)
            mpv_render_context_free(rc)
        }
    }

    override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        let (rcOpt, pending, forced) = stateLock.withLock { () -> (OpaquePointer?, Bool, Bool) in
            let r = renderContext
            let p = hasPendingMPVUpdate
            let f = forceRedraw
            hasPendingMPVUpdate = false
            forceRedraw = false
            return (r, p, f)
        }
        guard let rc = rcOpt else { return false }
        if forced {
            _ = mpv_render_context_update(rc)
            return true
        }
        guard pending else { return false }
        let flags = mpv_render_context_update(rc)
        return (flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue)) != 0
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        let rcOpt = stateLock.withLock { renderContext }
        guard let rc = rcOpt else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            glFlush()
            return
        }

        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)

        // Query exact bound FBO viewport set by CoreAnimation so fullscreen resize animations never mismatch bounds!
        var viewport: [GLint] = [0, 0, 0, 0]
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)

        let scale = contentsScale > 0 ? contentsScale : 2.0
        let pixelW = viewport[2] > 0 ? viewport[2] : max(Int32(bounds.width * scale), 1)
        let pixelH = viewport[3] > 0 ? viewport[3] : max(Int32(bounds.height * scale), 1)

        var fboData = mpv_opengl_fbo(
            fbo: fbo,
            w: pixelW,
            h: pixelH,
            internal_format: 0
        )
        var flipY: CInt = 1
        var blockForTargetTime: CInt = 0

        withUnsafeMutablePointer(to: &fboData) { fboPtr in
            withUnsafeMutablePointer(to: &flipY) { flipPtr in
                withUnsafeMutablePointer(to: &blockForTargetTime) { blockPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: flipPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: blockPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    _ = mpv_render_context_render(rc, &params)
                }
            }
        }
        glFlush()
        mpv_render_context_report_swap(rc)

        if !hasRenderedFirstFrame {
            hasRenderedFirstFrame = true
            let cb = onFirstFrameRendered
            DispatchQueue.main.async { cb?() }
        }
    }
}

// MARK: - Background MPV Engine Worker

private final class MPVAsyncEngine {
    private let queue = DispatchQueue(label: "com.embytv.mpv.engine", qos: .userInitiated)
    private var mpv: OpaquePointer?
    private var isShuttingDown = false
    private var lastTimePublish: CFAbsoluteTime = 0

    var onReadyForRenderContext: ((OpaquePointer) -> Void)?
    var onStateEvent: ((MPVEngineSnapshotUpdate) -> Void)?

    enum MPVEngineSnapshotUpdate {
        case pause(Bool)
        case buffering(Bool)
        case timePos(Double)
        case duration(Double)
        case cachedUntil(Double)
        case cacheSpeed(Double)
        case videoSummary(codec: String?, hwdec: String?, width: Int?, height: Int?)
        case tracks([MPVTrackItem], [MPVTrackItem], Int)
        case chapters([MPVChapterItem])
        case subtitleText(String)
        case fileLoaded
        case eofReached
        case error(String)
    }

    private var cachedVideoFormat: String = ""
    private var cachedHwdec: String = ""
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0
    private var cachedPausedForCache: Bool = false
    private var cachedPaused: Bool = false
    private var hasFileLoaded: Bool = false
    private var pendingExternalSubtitles: [ExternalServerSubtitle] = []
    private var pendingAudioOrdinal: Int?
    private var pendingEmbeddedSubOrdinal: Int? // 0 = Off, >0 = 1-based embedded sub track

    func start() {
        queue.async { [weak self] in
            self?.initializeOnQueue()
        }
    }

    private func initializeOnQueue() {
        guard !isShuttingDown else { return }
        guard let handle = mpv_create() else {
            emit(.error("无法创建 libmpv 实例"))
            return
        }
        self.mpv = handle

        setOption(handle, "vo", "libmpv")
        setOption(handle, "hwdec", "videotoolbox")
        setOption(handle, "hwdec-codecs", "all")
        setOption(handle, "vd-lavc-dr", "yes")
        setOption(handle, "video-sync", "audio")
        setOption(handle, "ytdl", "no")
        setOption(handle, "keep-open", "yes")
        setOption(handle, "sub-auto", "fuzzy")
        setOption(handle, "sub-codepage", "auto")

        // Native SwiftUI Subtitle Pipeline:
        // Keep sub-visibility=no for all text subtitles (SRT/ASS/VTT) so libmpv decodes & strips ASS tags
        // into `sub-text` with 0% OpenGL rasterization overhead while SwiftUI renders & lifts subtitles in sync with the HUD!
        // Only enable sub-visibility=yes automatically if the selected subtitle track is a bitmap PGS/DVD image track.
        setOption(handle, "sub-visibility", "no")
        setOption(handle, "sub-pos", "88")

        // Proxy readahead cache
        setOption(handle, "cache", "yes")
        setOption(handle, "cache-secs", "90")
        setOption(handle, "demuxer-readahead-secs", "30")
        setOption(handle, "demuxer-max-bytes", "220MiB")
        setOption(handle, "demuxer-max-back-bytes", "64MiB")
        setOption(handle, "network-timeout", "25")

        setOption(handle, "profile", "fast")
        setOption(handle, "scale", "bilinear")
        setOption(handle, "dscale", "bilinear")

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

        let retainedSelf = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let engine = Unmanaged<MPVAsyncEngine>.fromOpaque(ctx).takeUnretainedValue()
            engine.scheduleDrainEvents()
        }, retainedSelf)

        let readyCB = onReadyForRenderContext
        DispatchQueue.main.async {
            readyCB?(handle)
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
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShuttingDown else { return }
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
            if !headerLines.isEmpty {
                self.setPropertyStringAsync(handle, "http-header-fields", headerLines)
            }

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

    func shutdown() {
        queue.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            self.isShuttingDown = true
            if let handle = self.mpv {
                mpv_set_wakeup_callback(handle, nil, nil)
                mpv_terminate_destroy(handle)
                self.mpv = nil
            }
        }
    }

    private func scheduleDrainEvents() {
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

        case MPV_EVENT_END_FILE:
            if let endPtr = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self) {
                let endInfo = endPtr.pointee
                if endInfo.reason == MPV_END_FILE_REASON_ERROR {
                    let errStr = String(cString: mpv_error_string(endInfo.error))
                    emit(.error("视频流加载失败：\(errStr)（请检查代理连接或切换备用线路）"))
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
                emit(.subtitleText(String(cString: cStrPtr)))
            } else {
                emit(.subtitleText(""))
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
        emit(.videoSummary(
            codec: cachedVideoFormat.isEmpty ? nil : cachedVideoFormat,
            hwdec: cachedHwdec.isEmpty ? nil : cachedHwdec,
            width: cachedWidth > 0 ? cachedWidth : nil,
            height: cachedHeight > 0 ? cachedHeight : nil
        ))
    }

    private func emit(_ update: MPVEngineSnapshotUpdate) {
        let cb = onStateEvent
        DispatchQueue.main.async {
            cb?(update)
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

    @Published var isPlaying: Bool = true
    @Published var isBuffering: Bool = true
    @Published var hasFirstFrame: Bool = false
    @Published var volume: Double = 100
    @Published var playbackSpeed: Double = 1.0
    @Published var subtitleScale: Double = 1.0
    @Published var subtitleDelay: Double = 0.0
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
    private weak var attachedLayer: MPVOpenGLLayer?
    private var readyHandle: OpaquePointer?
    private var pendingLoadAction: (() -> Void)?
    private var telemetryCurrentlyVisible: Bool = true
    private var latestSilentTimePos: Double = 0
    private var latestSilentCachedUntil: Double = 0
    private var latestSilentCacheSpeed: Double = 0
    private var isShutDown = false

    init() {
        let savedVol = UserDefaults.standard.object(forKey: "emby_player_volume") as? Double ?? 100.0
        let savedScale = UserDefaults.standard.object(forKey: "emby_sub_scale") as? Double ?? 1.0
        let savedIdleLift = UserDefaults.standard.object(forKey: "emby_sub_idle_lift_pt") as? Double ?? 0.0
        self.volume = min(max(savedVol, 0), 130)
        self.subtitleScale = min(max(savedScale, 0.5), 2.5)
        self.subtitleExtraLiftPt = min(max(savedIdleLift, 0), 60)

        engine.onReadyForRenderContext = { [weak self] handle in
            Task { @MainActor in
                guard let self, !self.isShutDown else { return }
                self.readyHandle = handle
                if let layer = self.attachedLayer {
                    layer.setupMPVRenderContext(mpv: handle)
                }
                self.pendingLoadAction?()
                self.pendingLoadAction = nil
            }
        }

        engine.onStateEvent = { [weak self] event in
            Task { @MainActor in
                self?.applyEngineUpdate(event)
            }
        }

        engine.start()
    }

    func attachLayer(_ layer: MPVOpenGLLayer) {
        self.attachedLayer = layer
        layer.onFirstFrameRendered = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.hasFirstFrame { self.hasFirstFrame = true }
                if self.isBuffering { self.isBuffering = false }
            }
        }
        if let handle = readyHandle {
            layer.setupMPVRenderContext(mpv: handle)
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
        isBuffering = true
        hasFirstFrame = false
        didReachEOF = false
        playerError = nil
        subtitleState.activeText = ""

        let action = { [weak self] in
            guard let self, !self.isShutDown else { return }
            if let layer = self.attachedLayer, let handle = self.readyHandle, layer.renderContext == nil {
                layer.setupMPVRenderContext(mpv: handle)
            }
            self.engine.loadStream(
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
        if visible {
            if latestSilentTimePos > 0 { timeline.currentTime = latestSilentTimePos }
            if latestSilentCachedUntil > 0 { timeline.cachedUntilTime = latestSilentCachedUntil }
            timeline.cacheSpeedBytesPerSec = latestSilentCacheSpeed
        }
    }

    func setSubtitleIdleLift(_ liftPt: Double) {
        let clamped = min(max(liftPt, 0), 60)
        subtitleExtraLiftPt = clamped
        UserDefaults.standard.set(clamped, forKey: "emby_sub_idle_lift_pt")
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
        timeline.currentTime = clamped
        engine.command(["seek", String(format: "%.2f", clamped), "absolute"])
    }

    func seekRelative(by delta: Double) {
        let target = max(timeline.currentTime + delta, 0)
        timeline.currentTime = target
        engine.command(["seek", String(format: "%.2f", delta), "relative"])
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
        subtitleScale = scale
        UserDefaults.standard.set(scale, forKey: "emby_sub_scale")
        engine.setProperty("sub-scale", String(format: "%.2f", scale))
        if !isPlaying {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.attachedLayer?.markForceRedraw()
            }
        }
    }

    func adjustSubtitleDelay(by delta: Double) {
        let next = (delta == 0) ? 0.0 : (subtitleDelay + delta)
        subtitleDelay = next
        engine.setProperty("sub-delay", String(format: "%.2f", next))
    }

    func toggleCropToFill() {
        isCropToFill.toggle()
        engine.setProperty("panscan", isCropToFill ? "1.0" : "0.0")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.attachedLayer?.markForceRedraw()
        }
    }

    func selectAudioTrack(id: Int) {
        engine.setProperty("aid", "\(id)")
    }

    func selectSubtitleTrack(id: Int) {
        if id <= 0 {
            selectedSubtitleId = 0
            subtitleState.activeText = ""
            subtitleState.isGraphicalBitmapTrack = false
            engine.setProperty("sub-visibility", "no")
            engine.setProperty("sid", "no")
        } else {
            selectedSubtitleId = id
            let activeTrack = subtitleTracks.first(where: { $0.id == id })
            let isBitmap = Self.isGraphicalSubtitleCodec(activeTrack?.codec ?? "")
            subtitleState.isGraphicalBitmapTrack = isBitmap
            if isBitmap { subtitleState.activeText = "" }
            engine.setProperty("sub-visibility", isBitmap ? "yes" : "no")
            engine.setProperty("sid", "\(id)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.attachedLayer?.markForceRedraw()
        }
    }

    private static func isGraphicalSubtitleCodec(_ codec: String) -> Bool {
        let c = codec.lowercased()
        return c.contains("pgs") || c.contains("dvd") || c.contains("dvb") || c.contains("vobsub") || c.contains("xsub")
    }

    func addExternalSubtitle(fileOrURL: String) {
        engine.command(["sub-add", fileOrURL, "select"])
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        pendingLoadAction = nil
        attachedLayer?.destroyRenderContext()
        readyHandle = nil
        engine.shutdown()
    }

    private func applyEngineUpdate(_ update: MPVAsyncEngine.MPVEngineSnapshotUpdate) {
        guard !isShutDown else { return }
        switch update {
        case .pause(let paused):
            if self.isPlaying == paused { self.isPlaying = !paused }
        case .buffering(let buf):
            if self.isBuffering != buf { self.isBuffering = buf }
        case .timePos(let pos):
            if pos.isFinite && pos >= 0 {
                latestSilentTimePos = pos
                if telemetryCurrentlyVisible || isBuffering {
                    self.timeline.currentTime = pos
                }
                if pos > 0.1 && !hasFirstFrame {
                    hasFirstFrame = true
                }
                onPeriodicProgressTick?(pos, !isPlaying)
            }
        case .duration(let dur):
            if dur.isFinite && dur > 0 && abs(self.timeline.duration - dur) > 0.1 {
                self.timeline.duration = dur
            }
        case .cachedUntil(let end):
            if end.isFinite && end >= 0 {
                latestSilentCachedUntil = end
                if (telemetryCurrentlyVisible || isBuffering) && abs(self.timeline.cachedUntilTime - end) > 0.5 {
                    self.timeline.cachedUntilTime = end
                }
            }
        case .cacheSpeed(let bps):
            let clampedBps = max(bps, 0)
            latestSilentCacheSpeed = clampedBps
            if telemetryCurrentlyVisible || isBuffering {
                self.timeline.cacheSpeedBytesPerSec = clampedBps
            }
        case .videoSummary(let codec, let hwdec, let w, let h):
            var badges: [String] = []
            if let w, let h, w > 0, h > 0 { badges.append("\(w)×\(h)") }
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
            let activeSub = subs.first(where: { $0.id == sid })
            let isBitmap = (sid > 0) && Self.isGraphicalSubtitleCodec(activeSub?.codec ?? "")
            if self.subtitleState.isGraphicalBitmapTrack != isBitmap {
                self.subtitleState.isGraphicalBitmapTrack = isBitmap
                if isBitmap { self.subtitleState.activeText = "" }
                self.engine.setProperty("sub-visibility", isBitmap ? "yes" : "no")
            }
            if sid == 0 && !self.subtitleState.activeText.isEmpty {
                self.subtitleState.activeText = ""
            }
        case .chapters(let chs):
            if self.chapters != chs { self.chapters = chs }
        case .subtitleText(let raw):
            let cleaned = (self.selectedSubtitleId == 0 || self.subtitleState.isGraphicalBitmapTrack) ? "" : raw
            if self.subtitleState.activeText != cleaned {
                self.subtitleState.activeText = cleaned
            }
        case .fileLoaded:
            self.engine.setProperty("volume", String(format: "%.0f", self.volume))
            self.engine.setProperty("sub-scale", String(format: "%.2f", self.subtitleScale))
            if abs(self.playbackSpeed - 1.0) > 0.01 {
                self.engine.setProperty("speed", String(format: "%.2f", self.playbackSpeed))
            }
        case .eofReached:
            self.didReachEOF = true
        case .error(let msg):
            self.playerError = msg
            self.isBuffering = false
        }
    }
}

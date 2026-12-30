import AVFoundation
import AVKit
import Combine
import CoreMedia
import Foundation
import Libmpv
import Metal
import Observation
import os
import QuartzCore
import SwiftUI
import UIKit

// Shared PlaybackBufferProfile, ASSRenderMode, MPVTrackItem, MPVChapterItem,
// ExternalServerSubtitle, MPVTimelineState & MPVSubtitleState are defined in Sources/Lutra/Models/PlayerSharedModels.swift.


enum TVMPVRenderBackend: String, CaseIterable, Identifiable {
    case gpu = "gpu"
    case gpuNext = "gpu-next"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gpu: return "GPU"
        case .gpuNext: return "GPU Next"
        }
    }

    static var current: TVMPVRenderBackend {
        get { .gpu }
        set {
            UserDefaults.standard.set(TVMPVRenderBackend.gpu.rawValue, forKey: "lutra_tv_mpv_vo_v2")
        }
    }
}


// MARK: - tvOS Metal Layer Host View for MPVKit

final class TVMPVMetalHostView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }

    var onReadyForAttach: ((TVMPVMetalHostView) -> Void)?
    private var didNotifyReady = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 1.0
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDrawableAndNotifyIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDrawableAndNotifyIfReady()
    }

    private func updateDrawableAndNotifyIfReady() {
        let scale = window?.screen.scale ?? (traitCollection.displayScale > 0 ? traitCollection.displayScale : 1.0)
        metalLayer.contentsScale = scale
        if bounds.width > 0 && bounds.height > 0 {
            metalLayer.drawableSize = CGSize(
                width: bounds.width * scale,
                height: bounds.height * scale
            )
            if window != nil && !didNotifyReady {
                didNotifyReady = true
                onReadyForAttach?(self)
            }
        }
    }

    func applyDisplayCriteria(fps: Double, isHDR: Bool, isDolbyVision: Bool) {
        guard let window else { return }
        let clampedFPS = Float(fps > 10 && fps < 125 ? fps : 0)
        var extensions: [CFString: Any] = [:]
        if isDolbyVision || isHDR {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        } else {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }
        var formatDesc: CMFormatDescription?
        let codec: CMVideoCodecType = isDolbyVision ? kCMVideoCodecType_DolbyVisionHEVC : (isHDR ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codec,
            width: 3840,
            height: 2160,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &formatDesc
        )
        if status == noErr, let formatDesc {
            let criteria = AVDisplayCriteria(refreshRate: clampedFPS, formatDescription: formatDesc)
            window.avDisplayManager.preferredDisplayCriteria = criteria
        }
    }

    func resetDisplayCriteria() {
        window?.avDisplayManager.preferredDisplayCriteria = nil
    }
}

// MARK: - Thread-Safe Libmpv Worker (Aligned with macOS MPVAsyncEngine)

private enum TVMPVCoreEvent: Sendable {
    case fileLoaded
    case nativeFontReady(Bool)
    case firstFrameReady
    case eofReached
    case error(String)
    case timePos(Double)
    case duration(Double)
    case paused(Bool)
    case buffering(Bool)
    case cachedUntil(Double)
    case cacheSpeed(Double)
    case droppedFrames(Int64)
    case actualFPS(Double)
    case tracks([MPVTrackItem], [MPVTrackItem], Int)
    case chapters([MPVChapterItem])
    case subtitlePayload(plain: String, ass: String)
    case videoSummary(
        summary: String,
        badges: [String],
        hwdec: String,
        fps: Double,
        isHDR: Bool,
        isDV: Bool
    )
}

/// Retained C-callback trampoline for `mpv_set_wakeup_callback` on tvOS.
/// Invalidated under lock before `mpv_terminate_destroy` to eliminate use-after-free races.
private final class TVMPVWakeupBox {
    private var lock = os_unfair_lock()
    private weak var core: TVMPVCore?
    private var invalidated = false

    init(core: TVMPVCore) {
        self.core = core
    }

    func trigger() {
        os_unfair_lock_lock(&lock)
        let target = invalidated ? nil : core
        os_unfair_lock_unlock(&lock)
        target?.scheduleDrain()
    }

    func invalidate() {
        os_unfair_lock_lock(&lock)
        invalidated = true
        core = nil
        os_unfair_lock_unlock(&lock)
    }
}

private final class TVMPVCore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.lutra.tv.mpv.core", qos: .userInitiated)
    private var mpv: OpaquePointer?
    private var wakeupBox: TVMPVWakeupBox?
    private var wakeupBoxPtr: UnsafeMutableRawPointer?
    private var isShutDown = false
    private var activeGeneration: UInt64 = 0
    private var lastTimeEmit: CFAbsoluteTime = 0
    private var lastTelemetryEmit: CFAbsoluteTime = 0
    private var lastErrorLog: String = ""

    private var cachedVideoFormat: String = ""
    private var cachedHwdec: String = ""
    private var cachedWidth: Int64 = 0
    private var cachedHeight: Int64 = 0
    private var cachedFPS: Double = 0
    private var cachedGamma: String = ""
    private var cachedPrimaries: String = ""
    private var cachedSubPlain: String = ""
    private var cachedSubAss: String = ""
    private var hasFileLoaded: Bool = false
    private var pendingExternalSubtitles: [ExternalServerSubtitle] = []

    var onEvent: (@Sendable (UInt64, TVMPVCoreEvent) -> Void)?

    struct LoadConfig: Sendable {
        let generation: UInt64
        let widValue: Int64
        let url: URL
        let headers: [String: String]
        let proxyURL: String?
        let startSeconds: Double
        let bufferProfile: PlaybackBufferProfile
        let renderBackend: TVMPVRenderBackend
        let subtitleScale: Double
        let subFontsDir: String?
        let subFontFamily: String
        let externalSubtitles: [ExternalServerSubtitle]
        let preferredAudioLang: String?
        let preferredSubLang: String?
        let preferSubDisabled: Bool
    }

    func startAndLoad(_ config: LoadConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            self.destroyHandleOnQueue()
            self.activeGeneration = config.generation
            self.isShutDown = false
            self.hasFileLoaded = false
            self.lastErrorLog = ""
            self.cachedVideoFormat = ""
            self.cachedHwdec = ""
            self.cachedWidth = 0
            self.cachedHeight = 0
            self.cachedFPS = 0
            self.cachedGamma = ""
            self.cachedPrimaries = ""
            self.cachedSubPlain = ""
            self.cachedSubAss = ""
            self.pendingExternalSubtitles = config.preferSubDisabled
                ? config.externalSubtitles.map {
                    ExternalServerSubtitle(
                        id: $0.id,
                        url: $0.url,
                        title: $0.title,
                        lang: $0.lang,
                        isLocalFile: $0.isLocalFile,
                        autoSelect: false
                    )
                }
                : config.externalSubtitles

            guard let handle = mpv_create() else {
                self.emit(.error("无法创建 Libmpv 实例"))
                return
            }

            var wid = config.widValue
            let widStatus = mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
            if widStatus < 0 {
                mpv_terminate_destroy(handle)
                self.emit(.error(EmbyService.sanitizePlayerErrorMessage("metal wid bind failed")))
                return
            }

            // Fast, zero-stutter Apple TV 4K (A12) VideoToolbox + MoltenVK profile
            mpv_set_option_string(handle, "profile", "fast")
            mpv_set_option_string(handle, "vo", config.renderBackend.rawValue)
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
            mpv_set_option_string(handle, "hwdec", "videotoolbox")
            mpv_set_option_string(handle, "hwdec-codecs", "all")
            // Disable vd-lavc-dr on tvOS MoltenVK to prevent VideoToolbox/Vulkan frame sync stalls
            mpv_set_option_string(handle, "vd-lavc-dr", "no")
            mpv_set_option_string(handle, "framedrop", "vo")
            mpv_set_option_string(handle, "video-sync", "audio")
            mpv_set_option_string(handle, "dither-depth", "no")
            mpv_set_option_string(handle, "scale", "bilinear")
            mpv_set_option_string(handle, "cscale", "bilinear")
            mpv_set_option_string(handle, "target-colorspace-hint", "yes")
            mpv_set_option_string(handle, "hdr-compute-peak", "no")
            mpv_set_option_string(handle, "keep-open", "yes")
            mpv_set_option_string(handle, "idle", "yes")
            mpv_set_option_string(handle, "ytdl", "no")

            // 3 GB Apple TV RAM-safe sequential readahead cache + auto-reconnect
            mpv_set_option_string(handle, "cache", "yes")
            mpv_set_option_string(handle, "demuxer-max-bytes", config.bufferProfile.demuxerMaxBytes)
            mpv_set_option_string(handle, "demuxer-max-back-bytes", config.bufferProfile.demuxerBackBytes)
            mpv_set_option_string(handle, "cache-secs", config.bufferProfile.cacheSecs)
            mpv_set_option_string(handle, "demuxer-readahead-secs", "30")
            mpv_set_option_string(handle, "network-timeout", "25")
            mpv_set_option_string(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5")

            // Subtitle rendering with bundled non-HVF CJK font (Noto Sans SC Medium):
            // Avoids tvOS HVF PingFang.ttc tofu boxes in libass/FreeType while preserving full ASS styling!
            mpv_set_option_string(handle, "embeddedfonts", "yes")
            var nativeFontConfigured = false
            if let fontsDir = config.subFontsDir, !fontsDir.isEmpty {
                let s1 = mpv_set_option_string(handle, "sub-font-provider", "none")
                let s2 = mpv_set_option_string(handle, "sub-fonts-dir", fontsDir)
                let s3 = mpv_set_option_string(handle, "sub-font", config.subFontFamily)
                nativeFontConfigured = (s1 >= 0 && s2 >= 0 && s3 >= 0)
            }
            self.emit(.nativeFontReady(nativeFontConfigured))
            mpv_set_option_string(handle, "sub-ass-override", "scale")
            mpv_set_option_string(handle, "sub-scale", String(format: "%.2f", config.subtitleScale))
            mpv_set_option_string(handle, "sub-pos", "100")
            mpv_set_option_string(handle, "sub-auto", config.preferSubDisabled ? "no" : "fuzzy")
            mpv_set_option_string(handle, "sub-codepage", "auto")
            mpv_set_option_string(handle, "sub-visibility", "no")
            if config.preferSubDisabled {
                mpv_set_option_string(handle, "sid", "no")
            }
            let baseSlang = ["zh", "chi", "zho", "chs", "zh-Hans", "zh-CN", "en", "eng"]
            let orderedSlang = Self.mergedLanguageOrder(preferred: config.preferredSubLang, defaults: baseSlang)
            mpv_set_option_string(handle, "slang", orderedSlang)
            let baseAlang = ["zh", "chi", "zho", "en", "eng", "jpn", "ja"]
            let orderedAlang = Self.mergedLanguageOrder(preferred: config.preferredAudioLang, defaults: baseAlang)
            mpv_set_option_string(handle, "alang", orderedAlang)

            // Audio output on tvOS: avfoundation with audiounit fallback
            mpv_set_option_string(handle, "ao", "avfoundation,audiounit")
            mpv_set_option_string(handle, "audio-channels", "auto-safe")

            if let ua = config.headers["User-Agent"] {
                mpv_set_option_string(handle, "user-agent", ua)
            }
            let extraHeaderLines = config.headers
                .filter { $0.key.lowercased() != "user-agent" }
                .map { "\($0.key): \($0.value)" }
            if !extraHeaderLines.isEmpty {
                self.setStringArrayOption(handle, name: "http-header-fields", values: extraHeaderLines)
            }
            if let proxyURL = config.proxyURL, !proxyURL.isEmpty {
                mpv_set_option_string(handle, "http-proxy", proxyURL)
            }
            if config.startSeconds > 5 {
                mpv_set_option_string(handle, "start", String(format: "+%.1f", config.startSeconds))
            }

            mpv_request_log_messages(handle, "error")

            let initStatus = mpv_initialize(handle)
            if initStatus < 0 {
                let errMsg = String(cString: mpv_error_string(initStatus))
                mpv_terminate_destroy(handle)
                self.emit(.error(EmbyService.sanitizePlayerErrorMessage(errMsg)))
                return
            }

            // Observe exact same core properties as macOS Lutra + tvOS hardware decode diagnostics
            mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 5, "demuxer-cache-time", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 6, "cache-speed", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 7, "eof-reached", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 8, "track-list", MPV_FORMAT_NODE)
            mpv_observe_property(handle, 9, "chapter-list", MPV_FORMAT_NODE)
            mpv_observe_property(handle, 10, "sub-text", MPV_FORMAT_STRING)
            mpv_observe_property(handle, 11, "sub-text-ass", MPV_FORMAT_STRING)
            mpv_observe_property(handle, 12, "video-format", MPV_FORMAT_STRING)
            mpv_observe_property(handle, 13, "hwdec-current", MPV_FORMAT_STRING)
            mpv_observe_property(handle, 14, "width", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 15, "height", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 16, "container-fps", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 17, "video-params/gamma", MPV_FORMAT_STRING)
            mpv_observe_property(handle, 18, "video-params/primaries", MPV_FORMAT_STRING)
            mpv_observe_property(handle, 19, "vo-configured", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 20, "frame-drop-count", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 21, "estimated-vf-fps", MPV_FORMAT_DOUBLE)

            self.mpv = handle

            let box = TVMPVWakeupBox(core: self)
            let retainedCtx = Unmanaged.passRetained(box).toOpaque()
            self.wakeupBox = box
            self.wakeupBoxPtr = retainedCtx
            mpv_set_wakeup_callback(handle, { rawCtx in
                guard let rawCtx else { return }
                let box = Unmanaged<TVMPVWakeupBox>.fromOpaque(rawCtx).takeUnretainedValue()
                box.trigger()
            }, retainedCtx)

            self.runCommandOnQueue(handle, ["loadfile", config.url.absoluteString, "replace"])
            self.setFlagPropertyOnQueue(handle, "pause", false)
        }
    }

    private static func mergedLanguageOrder(preferred: String?, defaults: [String]) -> String {
        var result: [String] = []
        var seen = Set<String>()
        if let pref = preferred?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            result.append(pref)
            seen.insert(pref.lowercased())
        }
        for code in defaults where seen.insert(code.lowercased()).inserted {
            result.append(code)
        }
        return result.joined(separator: ",")
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShutDown else { return }
            self.setFlagPropertyOnQueue(handle, "pause", paused)
        }
    }

    func seekAbsolute(_ seconds: Double) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShutDown else { return }
            self.runCommandOnQueue(handle, ["seek", String(format: "%.2f", seconds), "absolute"])
        }
    }

    func setDoubleProperty(_ name: String, _ value: Double) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShutDown else { return }
            var v = value
            mpv_set_property_async(handle, 0, name, MPV_FORMAT_DOUBLE, &v)
        }
    }

    func setStringProperty(_ name: String, _ value: String) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShutDown else { return }
            name.withCString { nPtr in
                value.withCString { vPtr in
                    var cPtr: UnsafePointer<CChar>? = vPtr
                    _ = withUnsafeMutablePointer(to: &cPtr) { dataPtr in
                        mpv_set_property_async(handle, 0, nPtr, MPV_FORMAT_STRING, dataPtr)
                    }
                }
            }
        }
    }

    func runCommand(_ args: [String]) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShutDown else { return }
            self.runCommandOnQueue(handle, args)
        }
    }

    func refreshSubtitleSnapshot() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.isShutDown else { return }
            self.queryAndEmitCurrentSubtitleOnQueue(handle)
        }
    }

    func shutdown(waitTimeout: TimeInterval = 1.0) {
        let group = DispatchGroup()
        if waitTimeout > 0 { group.enter() }
        queue.async { [self] in
            defer { if waitTimeout > 0 { group.leave() } }
            self.isShutDown = true
            self.activeGeneration &+= 1
            self.destroyHandleOnQueue()
        }
        if waitTimeout > 0 {
            _ = group.wait(timeout: .now() + waitTimeout)
        }
    }

    deinit {
        destroyHandleOnQueue()
    }

    private func destroyHandleOnQueue() {
        wakeupBox?.invalidate()
        if let handle = mpv {
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv = nil
            mpv_terminate_destroy(handle)
        }
        if let ptr = wakeupBoxPtr {
            wakeupBoxPtr = nil
            Unmanaged<TVMPVWakeupBox>.fromOpaque(ptr).release()
        }
        wakeupBox = nil
    }

    fileprivate func scheduleDrain() {
        queue.async { [weak self] in
            self?.drainEventsOnQueue()
        }
    }

    private func drainEventsOnQueue() {
        guard !isShutDown, let handle = mpv else { return }
        while !isShutDown {
            guard let evPtr = mpv_wait_event(handle, 0) else { break }
            let ev = evPtr.pointee
            if ev.event_id == MPV_EVENT_NONE { break }
            if ev.event_id == MPV_EVENT_SHUTDOWN { break }

            switch ev.event_id {
            case MPV_EVENT_LOG_MESSAGE:
                if let logPtr = ev.data?.assumingMemoryBound(to: mpv_event_log_message.self) {
                    let prefix = logPtr.pointee.prefix.map { String(cString: $0) } ?? "mpv"
                    let text = logPtr.pointee.text.map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !text.isEmpty {
                        lastErrorLog = "[\(prefix)] \(text)"
                    }
                }
            case MPV_EVENT_FILE_LOADED:
                hasFileLoaded = true
                // Attach external subtitles synchronously inside FILE_LOADED (same as macOS MPVAsyncEngine)
                for ext in pendingExternalSubtitles {
                    let pathArg = ext.url
                    let flag = ext.autoSelect ? "select" : "auto"
                    runCommandOnQueue(handle, ["sub-add", pathArg, flag, ext.title, ext.lang.isEmpty ? "chi" : ext.lang])
                }
                emit(.fileLoaded)
            case MPV_EVENT_PLAYBACK_RESTART:
                emit(.firstFrameReady)
            case MPV_EVENT_END_FILE:
                if let endPtr = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self) {
                    let reason = endPtr.pointee.reason
                    if reason == MPV_END_FILE_REASON_ERROR {
                        let msg = String(cString: mpv_error_string(endPtr.pointee.error))
                        let raw = lastErrorLog.isEmpty ? msg : "\(msg) \(lastErrorLog)"
                        emit(.error(EmbyService.sanitizePlayerErrorMessage(raw)))
                    } else if reason == MPV_END_FILE_REASON_EOF {
                        emit(.eofReached)
                    }
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let prop = ev.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                      let namePtr = prop.name else { continue }
                handlePropertyChange(handle: handle, name: String(cString: namePtr), prop: prop)
            default:
                break
            }
        }
    }

    private func handlePropertyChange(handle: OpaquePointer, name: String, prop: mpv_event_property) {
        switch name {
        case "time-pos":
            if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastTimeEmit >= 0.4 || v < 0.5 {
                    lastTimeEmit = now
                    emit(.timePos(v))
                }
            }
        case "duration":
            if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                emit(.duration(v))
            }
        case "pause":
            if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                emit(.paused(v != 0))
            }
        case "paused-for-cache":
            if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                emit(.buffering(v != 0))
            }
        case "demuxer-cache-time":
            if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                emit(.cachedUntil(v))
            }
        case "cache-speed":
            if prop.format == MPV_FORMAT_INT64, let v = prop.data?.assumingMemoryBound(to: Int64.self).pointee {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastTelemetryEmit >= 0.7 {
                    lastTelemetryEmit = now
                    emit(.cacheSpeed(Double(v)))
                }
            }
        case "frame-drop-count":
            if prop.format == MPV_FORMAT_INT64, let v = prop.data?.assumingMemoryBound(to: Int64.self).pointee {
                emit(.droppedFrames(v))
            }
        case "estimated-vf-fps":
            if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                emit(.actualFPS(v))
            }
        case "eof-reached":
            if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee, v != 0 {
                emit(.eofReached)
            }
        case "vo-configured":
            if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee, v != 0, hasFileLoaded {
                emit(.firstFrameReady)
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
            if prop.format == MPV_FORMAT_INT64, let v = prop.data?.assumingMemoryBound(to: Int64.self).pointee {
                cachedWidth = v
                emitVideoSummary()
            }
        case "height":
            if prop.format == MPV_FORMAT_INT64, let v = prop.data?.assumingMemoryBound(to: Int64.self).pointee {
                cachedHeight = v
                emitVideoSummary()
            }
        case "container-fps":
            if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                cachedFPS = v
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
                        isSelected: (tr["selected"] as? Bool) ?? false,
                        isExternal: (tr["external"] as? Bool) ?? false
                    )
                    if type == "audio" {
                        audios.append(item)
                    } else if type == "sub" {
                        subs.append(item)
                        if item.isSelected { activeSid = id }
                    }
                }
                emit(.tracks(audios, subs, activeSid))
                queryAndEmitCurrentSubtitleOnQueue(handle)
            }
        case "chapter-list":
            if prop.format == MPV_FORMAT_NODE, let nodePtr = prop.data?.assumingMemoryBound(to: mpv_node.self),
               let rawChapters = Self.nodeToSwift(nodePtr.pointee) as? [[String: Any]] {
                var list: [MPVChapterItem] = []
                for (idx, ch) in rawChapters.enumerated() {
                    let time = (ch["time"] as? Double) ?? 0
                    let rawTitle = (ch["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    list.append(MPVChapterItem(id: idx, title: rawTitle.isEmpty ? "章节 \(idx + 1)" : rawTitle, timeSeconds: time))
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
        default:
            break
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

    private func emitVideoSummary() {
        let isDV = cachedGamma.contains("dolby") || cachedGamma == "dovi" || cachedVideoFormat.lowercased().contains("dv")
        let isHDR = isDV || cachedGamma == "pq" || cachedGamma == "hlg" || cachedPrimaries.contains("bt.2020")
        let resTag = cachedHeight >= 2000 ? "4K" : (cachedHeight >= 1000 ? "1080p" : (cachedHeight > 0 ? "\(cachedHeight)p" : ""))
        let dynTag = isDV ? "杜比视界" : (cachedGamma == "pq" ? "HDR10" : (cachedGamma == "hlg" ? "HLG" : (isHDR ? "HDR" : "SDR")))
        let codecTag = cachedVideoFormat.isEmpty ? "" : cachedVideoFormat.uppercased()
        let hwTag: String = {
            if cachedHwdec.isEmpty || cachedHwdec == "no" { return "软解" }
            return "硬解(\(cachedHwdec))"
        }()
        let fpsTag = cachedFPS > 0 ? String(format: "%.2ffps", cachedFPS) : ""
        let summary = [resTag, dynTag, codecTag, hwTag, fpsTag]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        var badges: [String] = []
        if cachedWidth > 0 && cachedHeight > 0 {
            badges.append("\(cachedWidth)×\(cachedHeight)")
        }
        if isHDR {
            badges.append(dynTag)
        }
        if !codecTag.isEmpty {
            badges.append(codecTag)
        }
        if !cachedHwdec.isEmpty && cachedHwdec != "no" {
            badges.append("硬解")
        } else if cachedWidth > 0 {
            badges.append("软解")
        }

        emit(.videoSummary(
            summary: summary,
            badges: badges,
            hwdec: cachedHwdec,
            fps: cachedFPS,
            isHDR: isHDR,
            isDV: isDV
        ))
    }

    private func setStringArrayOption(_ handle: OpaquePointer, name: String, values: [String]) {
        let cStrings: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) }
        defer {
            for ptr in cStrings where ptr != nil { free(ptr) }
        }
        var nodes: [mpv_node] = cStrings.map { ptr in
            var node = mpv_node()
            node.format = MPV_FORMAT_STRING
            node.u.string = ptr
            return node
        }
        nodes.withUnsafeMutableBufferPointer { buf in
            var list = mpv_node_list()
            list.num = Int32(buf.count)
            list.values = buf.baseAddress
            list.keys = nil
            withUnsafeMutablePointer(to: &list) { listPtr in
                var root = mpv_node()
                root.format = MPV_FORMAT_NODE_ARRAY
                root.u.list = listPtr
                _ = mpv_set_option(handle, name, MPV_FORMAT_NODE, &root)
            }
        }
    }

    private func setFlagPropertyOnQueue(_ handle: OpaquePointer, _ name: String, _ value: Bool) {
        var flag: Int32 = value ? 1 : 0
        mpv_set_property_async(handle, 0, name, MPV_FORMAT_FLAG, &flag)
    }

    private func runCommandOnQueue(_ handle: OpaquePointer, _ args: [String]) {
        var cArgs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr))
            }
        }
        cArgs.withUnsafeMutableBufferPointer { buf in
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
                if let val = nodeToSwift(values[i]) { arr.append(val) }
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
                    if let v = nodeToSwift(values[i]) { dict[k] = v }
                }
            }
            return dict
        default:
            return nil
        }
    }

    private func emit(_ event: TVMPVCoreEvent) {
        guard !isShutDown else { return }
        onEvent?(activeGeneration, event)
    }
}

// MARK: - tvOS Libmpv Playback Controller (Aligned with macOS MPVPlayerController)

@MainActor
final class TVMPVPlayerController: ObservableObject {
    let timeline = MPVTimelineState()
    let subtitleState = MPVSubtitleState()

    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = true
    @Published var isReady: Bool = false
    @Published var playbackSpeed: Double = 1.0
    @Published var subtitleDelay: Double = 0.0
    @Published var subtitleScale: Double = SubtitleSizePreset.defaultPreset.scale
    @Published var audioTracks: [MPVTrackItem] = []
    @Published var subtitleTracks: [MPVTrackItem] = []
    @Published var selectedSubtitleId: Int = 0
    @Published var chapters: [MPVChapterItem] = []
    @Published var videoInfoSummary: String = ""
    @Published var videoSpecBadges: [String] = []
    @Published var isSoftwareDecode: Bool = false
    @Published var errorMessage: String?
    @Published var isCroppedToFill: Bool = false
    @Published var assRenderMode: ASSRenderMode = .current
    @Published var bufferProfile: PlaybackBufferProfile = .current
    @Published var renderBackend: TVMPVRenderBackend = .current

    var onEOF: (() -> Void)?

    var accuratePlaybackTime: Double {
        latestSilentTimePos > 0 ? latestSilentTimePos : timeline.currentTime
    }

    private struct PendingLoadRequest {
        let url: URL
        let headers: [String: String]
        let proxyURL: String?
        let startSeconds: Double
        let externalSubtitles: [ExternalServerSubtitle]
        let preferredAudioLang: String?
        let preferredSubLang: String?
        let preferSubDisabled: Bool
    }

    private let core = TVMPVCore()
    private weak var hostView: TVMPVMetalHostView?
    private var pendingLoad: PendingLoadRequest?
    private var activeGeneration: UInt64 = 0
    private var latestSilentTimePos: Double = 0
    private var latestSilentCachedUntil: Double = 0
    private var latestSilentCacheSpeed: Double = 0
    private var latestRawSubPlain: String = ""
    private var latestRawSubAss: String = ""
    private var latestHwdec: String = ""
    private var nativeASSFontReady: Bool = false
    private var isTelemetryVisible: Bool = true

    init() {
        self.subtitleScale = SubtitleSizePreset.current.scale

        core.onEvent = { [weak self] generation, event in
            Task { @MainActor in
                self?.handleCoreEvent(event, generation: generation)
            }
        }
    }

    func attach(hostView: TVMPVMetalHostView) {
        self.hostView = hostView
        if let queued = pendingLoad {
            pendingLoad = nil
            executeLoad(queued, on: hostView)
        }
    }

    func setTelemetryVisible(_ visible: Bool) {
        isTelemetryVisible = visible
        if visible {
            if latestSilentTimePos > 0 { timeline.currentTime = latestSilentTimePos }
            if latestSilentCachedUntil > 0 { timeline.cachedUntilTime = latestSilentCachedUntil }
            timeline.cacheSpeedBytesPerSec = latestSilentCacheSpeed
        }
    }

    func load(
        url: URL,
        headers: [String: String],
        proxyURL: String?,
        startSeconds: Double,
        externalSubtitles: [ExternalServerSubtitle],
        preferredAudioLang: String? = nil,
        preferredSubLang: String? = nil,
        preferSubDisabled: Bool = false
    ) {
        activeGeneration &+= 1
        errorMessage = nil
        isBuffering = true
        isReady = false
        isPlaying = false
        isSoftwareDecode = false
        latestHwdec = ""
        nativeASSFontReady = false
        audioTracks = []
        subtitleTracks = []
        selectedSubtitleId = 0
        chapters = []
        videoInfoSummary = ""
        let startPos = max(startSeconds, 0)
        latestSilentTimePos = startPos
        latestSilentCachedUntil = startPos
        latestSilentCacheSpeed = 0
        videoSpecBadges = []
        timeline.currentTime = startPos
        timeline.duration = 0
        timeline.cachedUntilTime = startPos
        timeline.cacheSpeedBytesPerSec = 0
        timeline.droppedFrames = 0
        timeline.actualFPS = 0
        latestRawSubPlain = ""
        latestRawSubAss = ""
        subtitleState.bottomLines = []
        subtitleState.topLines = []
        subtitleState.usesNativeRenderer = false

        let req = PendingLoadRequest(
            url: url,
            headers: headers,
            proxyURL: proxyURL,
            startSeconds: startSeconds,
            externalSubtitles: externalSubtitles,
            preferredAudioLang: preferredAudioLang,
            preferredSubLang: preferredSubLang,
            preferSubDisabled: preferSubDisabled
        )

        guard let hostView else {
            pendingLoad = req
            return
        }

        executeLoad(req, on: hostView)
    }

    static let bundledSubtitleFontFamily = "Noto Sans SC Medium"

    static func bundledSubtitleFontsDirectory() -> String? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("SubFonts", isDirectory: true) else {
            return nil
        }
        let fontFile = dir.appendingPathComponent("NotoSansSC-Medium.otf")
        guard FileManager.default.isReadableFile(atPath: fontFile.path) else {
            return nil
        }
        return dir.path
    }

    private func executeLoad(_ req: PendingLoadRequest, on hostView: TVMPVMetalHostView) {
        let layerPtr = Unmanaged.passUnretained(hostView.metalLayer).toOpaque()
        let widValue = Int64(bitPattern: UInt64(UInt(bitPattern: layerPtr)))
        let config = TVMPVCore.LoadConfig(
            generation: activeGeneration,
            widValue: widValue,
            url: req.url,
            headers: req.headers,
            proxyURL: req.proxyURL,
            startSeconds: req.startSeconds,
            bufferProfile: bufferProfile,
            renderBackend: renderBackend,
            subtitleScale: subtitleScale,
            subFontsDir: Self.bundledSubtitleFontsDirectory(),
            subFontFamily: Self.bundledSubtitleFontFamily,
            externalSubtitles: req.externalSubtitles,
            preferredAudioLang: req.preferredAudioLang,
            preferredSubLang: req.preferredSubLang,
            preferSubDisabled: req.preferSubDisabled
        )
        core.startAndLoad(config)
    }

    private func handleCoreEvent(_ event: TVMPVCoreEvent, generation: UInt64) {
        guard generation == activeGeneration else { return }
        switch event {
        case .nativeFontReady(let ready):
            nativeASSFontReady = ready
            syncSubtitleRenderPipeline()
        case .fileLoaded:
            isReady = true
            isBuffering = false
            isPlaying = true
            isSoftwareDecode = latestHwdec.isEmpty || latestHwdec == "no"
            core.setDoubleProperty("sub-scale", subtitleScale)
            syncSubtitleRenderPipeline()
            if abs(playbackSpeed - 1.0) > 0.01 {
                core.setDoubleProperty("speed", playbackSpeed)
            }
            if abs(subtitleDelay) > 0.01 {
                core.setDoubleProperty("sub-delay", subtitleDelay)
            }
        case .firstFrameReady:
            isReady = true
            isBuffering = false
            isSoftwareDecode = latestHwdec.isEmpty || latestHwdec == "no"
        case .eofReached:
            onEOF?()
        case .error(let msg):
            isBuffering = false
            isPlaying = false
            errorMessage = msg
        case .timePos(let pos):
            if pos.isFinite && pos >= 0 {
                latestSilentTimePos = pos
                if isTelemetryVisible || isBuffering {
                    timeline.currentTime = pos
                }
            }
        case .duration(let dur):
            if dur.isFinite && dur > 0 {
                timeline.duration = dur
            }
        case .paused(let paused):
            isPlaying = !paused
        case .buffering(let buf):
            isBuffering = buf
        case .cachedUntil(let secs):
            if secs.isFinite && secs >= 0 {
                latestSilentCachedUntil = secs
                if isTelemetryVisible || isBuffering {
                    timeline.cachedUntilTime = secs
                }
            }
        case .cacheSpeed(let bps):
            let clamped = max(bps, 0)
            latestSilentCacheSpeed = clamped
            if isTelemetryVisible || isBuffering {
                timeline.cacheSpeedBytesPerSec = clamped
            }
        case .droppedFrames(let drops):
            if isTelemetryVisible {
                timeline.droppedFrames = drops
            }
        case .actualFPS(let fps):
            if isTelemetryVisible && fps.isFinite && fps > 0 {
                timeline.actualFPS = fps
            }
        case .tracks(let audio, let subs, let sid):
            audioTracks = audio
            subtitleTracks = subs
            selectedSubtitleId = sid
            syncSubtitleRenderPipeline()
        case .chapters(let chs):
            chapters = chs
        case .subtitlePayload(let plain, let ass):
            latestRawSubPlain = plain
            latestRawSubAss = ass
            recomputeSanitizedSwiftUILines()
        case .videoSummary(let summary, let badges, let hwdec, let fps, let isHDR, let isDV):
            videoInfoSummary = summary
            if !badges.isEmpty && videoSpecBadges != badges {
                videoSpecBadges = badges
            }
            latestHwdec = hwdec
            isSoftwareDecode = (hwdec.isEmpty || hwdec == "no") && isReady
            hostView?.applyDisplayCriteria(fps: fps, isHDR: isHDR, isDolbyVision: isDV)
        }
    }

    // MARK: - Subtitle Pipeline (100% Aligned with macOS MPVPlayerController)

    private func syncSubtitleRenderPipeline() {
        guard selectedSubtitleId > 0 else {
            subtitleState.usesNativeRenderer = false
            subtitleState.bottomLines = []
            subtitleState.topLines = []
            core.setStringProperty("sub-visibility", "no")
            return
        }

        let activeTrack = subtitleTracks.first(where: { $0.id == selectedSubtitleId })
        let shouldUseNative: Bool = {
            guard let activeTrack else { return false }
            if activeTrack.isGraphicalBitmap { return true }
            if activeTrack.isASSTrack && assRenderMode == .nativeEffects && nativeASSFontReady {
                return true
            }
            return false
        }()

        subtitleState.usesNativeRenderer = shouldUseNative
        core.setStringProperty("sub-visibility", shouldUseNative ? "yes" : "no")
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

    // MARK: - Playback Controls

    func togglePlayPause() {
        setPaused(isPlaying)
    }

    private static func mergedLanguageOrder(preferred: String?, defaults: [String]) -> String {
        var result: [String] = []
        var seen = Set<String>()
        if let pref = preferred?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            result.append(pref)
            seen.insert(pref.lowercased())
        }
        for code in defaults where seen.insert(code.lowercased()).inserted {
            result.append(code)
        }
        return result.joined(separator: ",")
    }

    func setPaused(_ paused: Bool) {
        isPlaying = !paused
        core.setPaused(paused)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, timeline.duration > 0 ? timeline.duration : seconds))
        latestSilentTimePos = clamped
        timeline.currentTime = clamped
        core.seekAbsolute(clamped)
    }

    func seekRelative(by delta: Double) {
        seek(to: accuratePlaybackTime + delta)
    }

    func setSpeed(_ speed: Double) {
        playbackSpeed = speed
        core.setDoubleProperty("speed", speed)
    }

    func selectAudioTrack(id: Int) {
        core.setStringProperty("aid", String(id))
    }

    func selectSubtitleTrack(id: Int?) {
        latestRawSubPlain = ""
        latestRawSubAss = ""
        subtitleState.bottomLines = []
        subtitleState.topLines = []

        if let id, id > 0 {
            selectedSubtitleId = id
            core.setStringProperty("sid", String(id))
            syncSubtitleRenderPipeline()
            core.refreshSubtitleSnapshot()
        } else {
            selectedSubtitleId = 0
            subtitleState.usesNativeRenderer = false
            core.setStringProperty("sub-visibility", "no")
            core.setStringProperty("sid", "no")
        }
    }

    func addExternalSubtitle(url: URL, title: String, selectImmediately: Bool) {
        latestRawSubPlain = ""
        latestRawSubAss = ""
        subtitleState.bottomLines = []
        subtitleState.topLines = []
        let pathArg = url.isFileURL ? url.path : url.absoluteString
        let flag = selectImmediately ? "select" : "auto"
        core.runCommand(["sub-add", pathArg, flag, title, "chi"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.core.refreshSubtitleSnapshot()
        }
    }

    func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = seconds
        core.setDoubleProperty("sub-delay", seconds)
        core.refreshSubtitleSnapshot()
    }

    func setSubtitleScale(_ scale: Double) {
        let resolved = SubtitleSizePreset.resolved(fromStoredScale: scale)
        subtitleScale = resolved.scale
        SubtitleSizePreset.current = resolved
        core.setDoubleProperty("sub-scale", resolved.scale)
        core.refreshSubtitleSnapshot()
    }

    func setASSRenderMode(_ mode: ASSRenderMode) {
        assRenderMode = mode
        ASSRenderMode.current = mode
        syncSubtitleRenderPipeline()
        core.refreshSubtitleSnapshot()
    }

    func setRenderBackend(_ backend: TVMPVRenderBackend) {
        renderBackend = backend
        TVMPVRenderBackend.current = backend
    }

    func toggleCropToFill() {
        isCroppedToFill.toggle()
        core.setStringProperty("panscan", isCroppedToFill ? "1.0" : "0.0")
    }

    func setBufferProfile(_ profile: PlaybackBufferProfile) {
        bufferProfile = profile
        PlaybackBufferProfile.current = profile
        core.setStringProperty("demuxer-max-bytes", profile.demuxerMaxBytes)
        core.setStringProperty("demuxer-max-back-bytes", profile.demuxerBackBytes)
        core.setStringProperty("cache-secs", profile.cacheSecs)
    }

    func clearError() {
        errorMessage = nil
    }

    func shutdownAsync() {
        activeGeneration &+= 1
        pendingLoad = nil
        onEOF = nil
        errorMessage = nil
        hostView?.resetDisplayCriteria()
        core.shutdown(waitTimeout: 0)
        isPlaying = false
        isReady = false
    }

    func shutdown() {
        activeGeneration &+= 1
        pendingLoad = nil
        onEOF = nil
        errorMessage = nil
        hostView?.resetDisplayCriteria()
        core.shutdown(waitTimeout: 1.0)
        isPlaying = false
        isReady = false
    }
}

struct TVMPVMetalViewRepresentable: UIViewRepresentable, Equatable {
    let controller: TVMPVPlayerController

    static func == (lhs: TVMPVMetalViewRepresentable, rhs: TVMPVMetalViewRepresentable) -> Bool {
        lhs.controller === rhs.controller
    }

    func makeUIView(context: Context) -> TVMPVMetalHostView {
        let view = TVMPVMetalHostView()
        view.onReadyForAttach = { [weak controller] readyView in
            controller?.attach(hostView: readyView)
        }
        return view
    }

    func updateUIView(_ uiView: TVMPVMetalHostView, context: Context) {
        if uiView.window != nil && uiView.bounds.width > 0 && uiView.bounds.height > 0 {
            controller.attach(hostView: uiView)
        }
    }
}

// MARK: - Native Apple TV AVPlayerViewController Wrapper (Native Transport Bar, Match Content & PiP)

@MainActor
final class TVAVPlayerHandle {
    weak var playerController: AVPlayerViewController?
    weak var player: AVPlayer?

    func attach(controller: AVPlayerViewController, player: AVPlayer) {
        self.playerController = controller
        self.player = player
    }

    func detach(ifMatching controller: AVPlayerViewController? = nil) {
        if let controller, playerController !== controller {
            return
        }
        self.playerController = nil
        self.player = nil
    }

    func pauseImmediately() {
        (player ?? playerController?.player)?.pause()
    }
}

struct TVAVPlayerViewControllerWrapper: UIViewControllerRepresentable {
    let sessionKey: String
    let url: URL
    let headers: [String: String]
    let title: String
    let subtitle: String
    let startSeconds: Double
    let handle: TVAVPlayerHandle
    var onTimeUpdate: (Double, Double, Bool) -> Void
    var onEOF: () -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(handle: handle, onTimeUpdate: onTimeUpdate, onEOF: onEOF, onError: onError)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.appliesPreferredDisplayCriteriaAutomatically = true
        vc.allowsPictureInPicturePlayback = true
        loadSession(into: vc, coordinator: context.coordinator)
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        context.coordinator.handle = handle
        context.coordinator.onTimeUpdate = onTimeUpdate
        context.coordinator.onEOF = onEOF
        context.coordinator.onError = onError
        if context.coordinator.currentSessionKey != sessionKey {
            loadSession(into: uiViewController, coordinator: context.coordinator)
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.handle?.detach(ifMatching: uiViewController)
        coordinator.cleanup()
        uiViewController.player?.pause()
        uiViewController.player = nil
    }

    private func loadSession(into vc: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.cleanup()
        vc.player?.pause()

        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let playerItem = AVPlayerItem(asset: asset)

        let titleMeta = AVMutableMetadataItem()
        titleMeta.identifier = .commonIdentifierTitle
        titleMeta.value = title as NSString

        let subMeta = AVMutableMetadataItem()
        subMeta.identifier = .commonIdentifierDescription
        subMeta.value = subtitle as NSString

        playerItem.externalMetadata = [titleMeta, subMeta]

        let player = AVPlayer(playerItem: playerItem)
        if startSeconds.isFinite && startSeconds > 1.0 {
            player.seek(to: CMTime(seconds: startSeconds, preferredTimescale: 600))
        }

        vc.player = player
        handle.attach(controller: vc, player: player)
        coordinator.currentSessionKey = sessionKey
        coordinator.observe(player: player, item: playerItem)
        player.play()
    }

    final class Coordinator {
        private var timeObserver: Any?
        private var endObserver: NSObjectProtocol?
        private var failedEndObserver: NSObjectProtocol?
        private var stalledObserver: NSObjectProtocol?
        private var statusObservation: NSKeyValueObservation?
        private weak var player: AVPlayer?
        weak var handle: TVAVPlayerHandle?
        var currentSessionKey: String?
        var onTimeUpdate: (Double, Double, Bool) -> Void
        var onEOF: () -> Void
        var onError: (String) -> Void

        init(
            handle: TVAVPlayerHandle,
            onTimeUpdate: @escaping (Double, Double, Bool) -> Void,
            onEOF: @escaping () -> Void,
            onError: @escaping (String) -> Void
        ) {
            self.handle = handle
            self.onTimeUpdate = onTimeUpdate
            self.onEOF = onEOF
            self.onError = onError
        }

        func observe(player: AVPlayer, item: AVPlayerItem) {
            self.player = player
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 1.0, preferredTimescale: 600),
                queue: .main
            ) { [weak self, weak player] time in
                guard let self, let player else { return }
                let dur = player.currentItem?.duration.seconds ?? 0
                let safeDur = dur.isFinite && dur > 0 ? dur : 0
                let isPlaying = player.timeControlStatus == .playing
                self.onTimeUpdate(time.seconds, safeDur, isPlaying)
            }
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                self?.onEOF()
            }
            failedEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] note in
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                let raw = err?.localizedDescription ?? "AVPlayer failed to play to end"
                self?.onError(EmbyService.sanitizePlayerErrorMessage(raw))
            }
            stalledObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemPlaybackStalled,
                object: item,
                queue: .main
            ) { [weak self, weak player] _ in
                guard let self, let player else { return }
                let dur = player.currentItem?.duration.seconds ?? 0
                let safeDur = dur.isFinite && dur > 0 ? dur : 0
                self.onTimeUpdate(player.currentTime().seconds, safeDur, false)
            }
            statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
                guard observedItem.status == .failed else { return }
                let raw = observedItem.error?.localizedDescription ?? "AVPlayer item failed"
                DispatchQueue.main.async {
                    self?.onError(EmbyService.sanitizePlayerErrorMessage(raw))
                }
            }
        }

        func cleanup() {
            if let obs = timeObserver, let player {
                player.removeTimeObserver(obs)
            }
            if let end = endObserver {
                NotificationCenter.default.removeObserver(end)
            }
            if let failedEnd = failedEndObserver {
                NotificationCenter.default.removeObserver(failedEnd)
            }
            if let stalled = stalledObserver {
                NotificationCenter.default.removeObserver(stalled)
            }
            statusObservation?.invalidate()
            statusObservation = nil
            timeObserver = nil
            endObserver = nil
            failedEndObserver = nil
            stalledObserver = nil
            player = nil
        }
    }
}

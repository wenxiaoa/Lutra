import AVFoundation
import AVKit
import Combine
import Foundation
import Libmpv
import Metal
import QuartzCore
import SwiftUI
import UIKit

// MARK: - Shared Player Models (Aligned with TrickplayService & SeriesPlaybackMemory)

enum PlaybackBufferProfile: String, CaseIterable, Identifiable {
    case lowLatency = "low"
    case balanced = "balanced"
    case highBitrate = "high"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lowLatency: return "省内存 64 MB（推荐·极速起播）"
        case .balanced: return "均衡 128 MB（4K Remux 稳播）"
        case .highBitrate: return "高码率 256 MB（Apple TV 4K 上限）"
        }
    }

    var shortLabel: String {
        switch self {
        case .lowLatency: return "64 MB"
        case .balanced: return "128 MB"
        case .highBitrate: return "256 MB"
        }
    }

    var demuxerMaxBytes: String {
        switch self {
        case .lowLatency: return "64MiB"
        case .balanced: return "128MiB"
        case .highBitrate: return "256MiB"
        }
    }

    var demuxerBackBytes: String {
        switch self {
        case .lowLatency: return "16MiB"
        case .balanced: return "32MiB"
        case .highBitrate: return "48MiB"
        }
    }

    var cacheSecs: String {
        switch self {
        case .lowLatency: return "30"
        case .balanced: return "75"
        case .highBitrate: return "140"
        }
    }

    static var current: PlaybackBufferProfile {
        get {
            PlaybackBufferProfile(rawValue: UserDefaults.standard.string(forKey: "lutra_tv_buffer_profile") ?? "") ?? .balanced
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "lutra_tv_buffer_profile")
        }
    }
}

enum ASSRenderMode: String, CaseIterable, Identifiable {
    case originalEffects = "no"
    case forceCleanFont = "force"
    case stripOverrides = "strip"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .originalEffects: return "原汁原味特效（保留 ASS 排版）"
        case .forceCleanFont: return "统一清晰字体（覆盖杂乱字体）"
        case .stripOverrides: return "极简纯文本（剥离位置与动画）"
        }
    }

    static var current: ASSRenderMode {
        get {
            ASSRenderMode(rawValue: UserDefaults.standard.string(forKey: "lutra_tv_ass_mode") ?? "") ?? .originalEffects
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "lutra_tv_ass_mode")
        }
    }
}

struct MPVTrackItem: Identifiable, Equatable {
    let id: Int
    let type: String
    let title: String
    let lang: String
    let codec: String
    let isSelected: Bool
    let isExternal: Bool

    var displayLabel: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if !lang.isEmpty && !title.localizedCaseInsensitiveContains(lang) {
            parts.append(lang.uppercased())
        }
        if !codec.isEmpty { parts.append(codec.uppercased()) }
        if isExternal { parts.append("外挂") }
        return parts.isEmpty ? "轨道 #\(id)" : parts.joined(separator: " · ")
    }
}

struct MPVChapterItem: Identifiable, Equatable {
    let id: Int
    let title: String
    let timeSeconds: Double
}

struct ExternalServerSubtitle: Identifiable, Hashable {
    let id: String
    let title: String
    let lang: String
    let url: URL
    let isLocalFile: Bool
}

// MARK: - tvOS Metal Layer Host View for MPVKit (vo=gpu-next + gpu-context=moltenvk + AVDisplayCriteria)

final class TVMPVMetalHostView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = UIScreen.main.scale
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        metalLayer.contentsScale = window?.screen.scale ?? UIScreen.main.scale
        metalLayer.drawableSize = CGSize(
            width: bounds.width * metalLayer.contentsScale,
            height: bounds.height * metalLayer.contentsScale
        )
    }

    func applyDisplayCriteria(fps: Double, isHDR: Bool, isDolbyVision: Bool) {
        guard let window else { return }
        let clampedFPS = Float(fps > 10 && fps < 125 ? fps : 0)
        // AVDisplayCriteria: videoDynamicRange 0 = SDR, 1 = HDR10, 2 = Dolby Vision
        let dynamicRange: Int32 = isDolbyVision ? 2 : (isHDR ? 1 : 0)
        let criteria = AVDisplayCriteria(refreshRate: clampedFPS, videoDynamicRange: dynamicRange)
        window.avDisplayManager.preferredDisplayCriteria = criteria
    }

    func resetDisplayCriteria() {
        window?.avDisplayManager.preferredDisplayCriteria = nil
    }
}

// MARK: - tvOS Libmpv Playback Controller

@MainActor
final class TVMPVPlayerController: ObservableObject {
    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = true
    @Published var isReady: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var cacheSeconds: Double = 0
    @Published var playbackSpeed: Double = 1.0
    @Published var subtitleDelay: Double = 0.0
    @Published var audioTracks: [MPVTrackItem] = []
    @Published var subtitleTracks: [MPVTrackItem] = []
    @Published var chapters: [MPVChapterItem] = []
    @Published var videoInfoSummary: String = ""
    @Published var errorMessage: String?
    @Published var isCroppedToFill: Bool = false
    @Published var assRenderMode: ASSRenderMode = .current
    @Published var bufferProfile: PlaybackBufferProfile = .current

    var onEOF: (() -> Void)?

    private var mpv: OpaquePointer?
    private let mpvQueue = DispatchQueue(label: "com.local.lutra.tv.mpv", qos: .userInitiated)
    private var eventLoopActive = false
    private weak var hostView: TVMPVMetalHostView?
    private var pendingStartSeconds: Double = 0
    private var pendingExternalSubs: [ExternalServerSubtitle] = []
    private var hasAppliedInitialSeek = false
    private var hasLoadedExternalSubs = false
    private var currentVideoFPS: Double = 0
    private var currentVideoIsHDR: Bool = false
    private var currentVideoIsDV: Bool = false

    func attach(hostView: TVMPVMetalHostView) {
        self.hostView = hostView
    }

    func load(
        url: URL,
        headers: [String: String],
        proxyURL: String?,
        startSeconds: Double,
        externalSubtitles: [ExternalServerSubtitle]
    ) {
        shutdown()
        guard let hostView else { return }

        errorMessage = nil
        isBuffering = true
        isReady = false
        currentTime = max(startSeconds, 0)
        pendingStartSeconds = startSeconds
        pendingExternalSubs = externalSubtitles
        hasAppliedInitialSeek = false
        hasLoadedExternalSubs = false

        let layerPtr = Unmanaged.passUnretained(hostView.metalLayer).toOpaque()
        let widValue = Int64(bitPattern: UInt64(UInt(bitPattern: layerPtr)))
        let currentBuffer = bufferProfile
        let currentASS = assRenderMode

        mpvQueue.async { [weak self] in
            guard let self else { return }
            guard let handle = mpv_create() else {
                Task { @MainActor in self.errorMessage = "无法初始化 Libmpv 渲染核心" }
                return
            }

            // Core tvOS Metal + MoltenVK + VideoToolbox pipeline
            var wid = widValue
            mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
            mpv_set_option_string(handle, "vo", "gpu-next")
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
            mpv_set_option_string(handle, "hwdec", "videotoolbox")
            mpv_set_option_string(handle, "hwdec-codecs", "all")
            mpv_set_option_string(handle, "target-colorspace-hint", "yes")
            mpv_set_option_string(handle, "tone-mapping", "bt.2446a")
            mpv_set_option_string(handle, "keep-open", "yes")
            mpv_set_option_string(handle, "idle", "yes")

            // 3 GB Apple TV RAM-safe demuxer & cache caps
            mpv_set_option_string(handle, "cache", "yes")
            mpv_set_option_string(handle, "demuxer-max-bytes", currentBuffer.demuxerMaxBytes)
            mpv_set_option_string(handle, "demuxer-max-back-bytes", currentBuffer.demuxerBackBytes)
            mpv_set_option_string(handle, "cache-secs", currentBuffer.cacheSecs)
            mpv_set_option_string(handle, "network-timeout", "20")

            // Subtitle rendering (ASS + CJK PingFang fallback)
            mpv_set_option_string(handle, "sub-auto", "no")
            mpv_set_option_string(handle, "sub-ass-override", currentASS.rawValue)
            mpv_set_option_string(handle, "sub-font", "PingFang SC")
            mpv_set_option_string(handle, "sub-font-size", "46")
            mpv_set_option_string(handle, "sub-border-size", "2.6")
            mpv_set_option_string(handle, "sub-shadow-offset", "1.5")
            mpv_set_option_string(handle, "slang", "zh,chi,zho,chs,zh-Hans,zh-CN,en,eng")
            mpv_set_option_string(handle, "alang", "zh,chi,zho,en,eng,jpn,ja")

            // Audio output on tvOS
            mpv_set_option_string(handle, "ao", "avfoundation")
            mpv_set_option_string(handle, "audio-channels", "auto-safe")

            if let ua = headers["User-Agent"] {
                mpv_set_option_string(handle, "user-agent", ua)
            }
            let extraHeaders = headers.filter { $0.key.lowercased() != "user-agent" }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ",")
            if !extraHeaders.isEmpty {
                mpv_set_option_string(handle, "http-header-fields", extraHeaders)
            }
            if let proxyURL, !proxyURL.isEmpty {
                mpv_set_option_string(handle, "http-proxy", proxyURL)
            }

            if mpv_initialize(handle) < 0 {
                mpv_terminate_destroy(handle)
                Task { @MainActor in self.errorMessage = "Libmpv 初始化失败" }
                return
            }

            mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 5, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 6, "eof-reached", MPV_FORMAT_FLAG)

            self.mpv = handle
            self.eventLoopActive = true

            self.runCommand(handle, ["loadfile", url.absoluteString, "replace"])
            self.startEventLoop(handle)
        }
    }

    private nonisolated func runCommand(_ handle: OpaquePointer, _ args: [String]) {
        var cArgs = args.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }
        cArgs.withUnsafeMutableBufferPointer { buf in
            var ptrs = buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) { $0 }
            mpv_command_async(handle, 0, ptrs)
            _ = ptrs
        }
    }

    private nonisolated func startEventLoop(_ handle: OpaquePointer) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self {
                guard let evPtr = mpv_wait_event(handle, 0.25) else { continue }
                let ev = evPtr.pointee
                if ev.event_id == MPV_EVENT_SHUTDOWN {
                    break
                }
                switch ev.event_id {
                case MPV_EVENT_FILE_LOADED:
                    Task { @MainActor in
                        self.handleFileLoaded()
                    }
                case MPV_EVENT_END_FILE:
                    if let endPtr = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self) {
                        let reason = endPtr.pointee.reason
                        if reason == MPV_END_FILE_REASON_ERROR {
                            let errCode = endPtr.pointee.error
                            let msg = String(cString: mpv_error_string(errCode))
                            Task { @MainActor in
                                self.isBuffering = false
                                self.errorMessage = "播放失败：\(msg)"
                            }
                        } else if reason == MPV_END_FILE_REASON_EOF {
                            Task { @MainActor in
                                self.onEOF?()
                            }
                        }
                    }
                case MPV_EVENT_PROPERTY_CHANGE:
                    guard let prop = ev.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                          let namePtr = prop.name else { continue }
                    let name = String(cString: namePtr)
                    switch name {
                    case "time-pos":
                        if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                            Task { @MainActor in self.currentTime = v }
                        }
                    case "duration":
                        if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                            Task { @MainActor in self.duration = v }
                        }
                    case "pause":
                        if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                            Task { @MainActor in self.isPlaying = (v == 0) }
                        }
                    case "paused-for-cache":
                        if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                            Task { @MainActor in self.isBuffering = (v != 0) }
                        }
                    case "demuxer-cache-duration":
                        if prop.format == MPV_FORMAT_DOUBLE, let v = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                            Task { @MainActor in self.cacheSeconds = v }
                        }
                    case "eof-reached":
                        if prop.format == MPV_FORMAT_FLAG, let v = prop.data?.assumingMemoryBound(to: Int32.self).pointee, v != 0 {
                            Task { @MainActor in self.onEOF?() }
                        }
                    default:
                        break
                    }
                default:
                    break
                }
            }
        }
    }

    private func handleFileLoaded() {
        isReady = true
        isBuffering = false
        isPlaying = true

        if !hasAppliedInitialSeek && pendingStartSeconds > 5 {
            hasAppliedInitialSeek = true
            seek(to: pendingStartSeconds)
        }

        if !hasLoadedExternalSubs && !pendingExternalSubs.isEmpty {
            hasLoadedExternalSubs = true
            for sub in pendingExternalSubs {
                addExternalSubtitle(url: sub.url, title: sub.title, selectImmediately: false)
            }
        }

        refreshTracksAndMetadata()
    }

    func refreshTracksAndMetadata() {
        mpvQueue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }

            let trackJSON = self.getStringProperty(handle, "track-list")
            let chapterJSON = self.getStringProperty(handle, "chapter-list")
            let codec = self.getStringProperty(handle, "video-codec") ?? ""
            let width = self.getInt64Property(handle, "video-params/w")
            let height = self.getInt64Property(handle, "video-params/h")
            let fps = self.getDoubleProperty(handle, "container-fps")
            let primaries = self.getStringProperty(handle, "video-params/primaries") ?? ""
            let gamma = self.getStringProperty(handle, "video-params/gamma") ?? ""

            var parsedAudio: [MPVTrackItem] = []
            var parsedSub: [MPVTrackItem] = []
            if let raw = trackJSON, let data = raw.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for entry in arr {
                    guard let type = entry["type"] as? String,
                          let id = entry["id"] as? Int else { continue }
                    let item = MPVTrackItem(
                        id: id,
                        type: type,
                        title: (entry["title"] as? String) ?? "",
                        lang: (entry["lang"] as? String) ?? "",
                        codec: (entry["codec"] as? String) ?? "",
                        isSelected: (entry["selected"] as? Bool) ?? false,
                        isExternal: (entry["external"] as? Bool) ?? false
                    )
                    if type == "audio" { parsedAudio.append(item) }
                    if type == "sub" { parsedSub.append(item) }
                }
            }

            var parsedChapters: [MPVChapterItem] = []
            if let raw = chapterJSON, let data = raw.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for (idx, entry) in arr.enumerated() {
                    let title = (entry["title"] as? String) ?? "章节 \(idx + 1)"
                    let time = (entry["time"] as? Double) ?? 0
                    parsedChapters.append(MPVChapterItem(id: idx, title: title, timeSeconds: time))
                }
            }

            let isDV = codec.lowercased().contains("dvhe") || codec.lowercased().contains("dvh1")
            let isHDR = isDV || gamma.lowercased().contains("pq") || gamma.lowercased().contains("hlg") || primaries.lowercased().contains("bt.2020")
            let resTag = height >= 2000 ? "4K" : (height >= 1000 ? "1080p" : (height > 0 ? "\(height)p" : ""))
            let dynTag = isDV ? "Dolby Vision" : (isHDR ? "HDR" : "SDR")
            let fpsTag = fps > 0 ? String(format: "%.2f fps", fps) : ""
            let summary = [resTag, dynTag, fpsTag, width > 0 ? "\(width)×\(height)" : ""]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")

            Task { @MainActor in
                self.audioTracks = parsedAudio
                self.subtitleTracks = parsedSub
                self.chapters = parsedChapters
                self.videoInfoSummary = summary
                self.currentVideoFPS = fps
                self.currentVideoIsHDR = isHDR
                self.currentVideoIsDV = isDV
                self.hostView?.applyDisplayCriteria(fps: fps, isHDR: isHDR, isDolbyVision: isDV)
            }
        }
    }

    private nonisolated func getStringProperty(_ handle: OpaquePointer, _ name: String) -> String? {
        guard let cStr = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(cStr) }
        return String(cString: cStr)
    }

    private nonisolated func getInt64Property(_ handle: OpaquePointer, _ name: String) -> Int64 {
        var val: Int64 = 0
        mpv_get_property(handle, name, MPV_FORMAT_INT64, &val)
        return val
    }

    private nonisolated func getDoubleProperty(_ handle: OpaquePointer, _ name: String) -> Double {
        var val: Double = 0
        mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &val)
        return val
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        setPaused(isPlaying)
    }

    func setPaused(_ paused: Bool) {
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        currentTime = clamped
        mpvQueue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.runCommand(handle, ["seek", String(format: "%.2f", clamped), "absolute"])
        }
    }

    func seekRelative(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func setSpeed(_ speed: Double) {
        playbackSpeed = speed
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var s = speed
            mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &s)
        }
    }

    func selectAudioTrack(id: Int) {
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "aid", String(id))
            Task { @MainActor in self?.refreshTracksAndMetadata() }
        }
    }

    func selectSubtitleTrack(id: Int?) {
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            if let id {
                mpv_set_property_string(handle, "sid", String(id))
            } else {
                mpv_set_property_string(handle, "sid", "no")
            }
            Task { @MainActor in self?.refreshTracksAndMetadata() }
        }
    }

    func addExternalSubtitle(url: URL, title: String, selectImmediately: Bool) {
        let pathArg = url.isFileURL ? url.path : url.absoluteString
        let flag = selectImmediately ? "select" : "auto"
        mpvQueue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.runCommand(handle, ["sub-add", pathArg, flag, title])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.refreshTracksAndMetadata()
            }
        }
    }

    func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = seconds
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var d = seconds
            mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &d)
        }
    }

    func setASSRenderMode(_ mode: ASSRenderMode) {
        assRenderMode = mode
        ASSRenderMode.current = mode
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "sub-ass-override", mode.rawValue)
        }
    }

    func toggleCropToFill() {
        isCroppedToFill.toggle()
        let panscan = isCroppedToFill ? "1.0" : "0.0"
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "panscan", panscan)
        }
    }

    func setBufferProfile(_ profile: PlaybackBufferProfile) {
        bufferProfile = profile
        PlaybackBufferProfile.current = profile
        mpvQueue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "demuxer-max-bytes", profile.demuxerMaxBytes)
            mpv_set_property_string(handle, "demuxer-max-back-bytes", profile.demuxerBackBytes)
            mpv_set_property_string(handle, "cache-secs", profile.cacheSecs)
        }
    }

    func shutdown() {
        hostView?.resetDisplayCriteria()
        mpvQueue.sync {
            if let handle = mpv {
                mpv = nil
                eventLoopActive = false
                mpv_wakeup(handle)
                mpv_terminate_destroy(handle)
            }
        }
        isPlaying = false
        isReady = false
    }
}

struct TVMPVMetalViewRepresentable: UIViewRepresentable {
    @ObservedObject var controller: TVMPVPlayerController

    func makeUIView(context: Context) -> TVMPVMetalHostView {
        let view = TVMPVMetalHostView()
        controller.attach(hostView: view)
        return view
    }

    func updateUIView(_ uiView: TVMPVMetalHostView, context: Context) {}
}

// MARK: - Native Apple TV AVPlayerViewController Wrapper (Native Transport Bar, Match Content & PiP)

struct TVAVPlayerViewControllerWrapper: UIViewControllerRepresentable {
    let url: URL
    let headers: [String: String]
    let title: String
    let subtitle: String
    let startSeconds: Double
    var onTimeUpdate: (Double, Double, Bool) -> Void
    var onEOF: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTimeUpdate: onTimeUpdate, onEOF: onEOF)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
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
        if startSeconds > 5 {
            player.seek(to: CMTime(seconds: startSeconds, preferredTimescale: 600))
        }

        let vc = AVPlayerViewController()
        vc.player = player
        vc.appliesPreferredDisplayCriteriaAutomatically = true
        vc.allowsPictureInPicturePlayback = true

        context.coordinator.observe(player: player, item: playerItem)
        player.play()
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.cleanup()
        uiViewController.player?.pause()
        uiViewController.player = nil
    }

    final class Coordinator {
        private var timeObserver: Any?
        private var endObserver: NSObjectProtocol?
        private weak var player: AVPlayer?
        let onTimeUpdate: (Double, Double, Bool) -> Void
        let onEOF: () -> Void

        init(onTimeUpdate: @escaping (Double, Double, Bool) -> Void, onEOF: @escaping () -> Void) {
            self.onTimeUpdate = onTimeUpdate
            self.onEOF = onEOF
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
        }

        func cleanup() {
            if let obs = timeObserver, let player {
                player.removeTimeObserver(obs)
            }
            if let end = endObserver {
                NotificationCenter.default.removeObserver(end)
            }
            timeObserver = nil
            endObserver = nil
        }
    }
}

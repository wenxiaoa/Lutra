import Foundation
import Observation

// MARK: - Unified Cross-Platform MPV Models & Isolated Observable States (macOS + tvOS)

enum ASSRenderMode: String, CaseIterable, Identifiable {
    case nativeEffects = "native"   // 原版特效 (libass)
    case minimalRestyle = "restyle" // 原生字幕 (SwiftUI)

    #if os(tvOS)
    static let storageKey = "lutra_tv_ass_mode_v2"
    static let defaultMode: ASSRenderMode = .nativeEffects
    #else
    static let storageKey = "lutra_ass_render_mode"
    static let defaultMode: ASSRenderMode = .nativeEffects
    #endif

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nativeEffects: return "原版特效"
        case .minimalRestyle: return "原生字幕"
        }
    }

    var menuTitle: String { label }

    static var current: ASSRenderMode {
        get {
            ASSRenderMode(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? defaultMode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
        }
    }
}

enum SubtitleSizePreset: String, CaseIterable, Identifiable {
    case normal = "normal" // 1.22 (标准，原大号)
    case large = "large"   // 1.45 (大号，默认，原特大)

    #if os(tvOS)
    static let storageKey = "lutra_tv_sub_scale"
    #else
    static let storageKey = "emby_sub_scale"
    #endif

    static let defaultPreset: SubtitleSizePreset = .large

    var id: String { rawValue }

    var label: String {
        switch self {
        case .normal: return "标准"
        case .large: return "大号"
        }
    }

    var scale: Double {
        switch self {
        case .normal: return 1.22
        case .large: return 1.45
        }
    }

    static func resolved(fromStoredScale stored: Double?) -> SubtitleSizePreset {
        guard let stored, stored.isFinite else { return defaultPreset }
        if stored >= 1.15 && stored < 1.33 {
            return .normal
        }
        return .large
    }

    static var current: SubtitleSizePreset {
        get {
            resolved(fromStoredScale: UserDefaults.standard.object(forKey: storageKey) as? Double)
        }
        set {
            UserDefaults.standard.set(newValue.scale, forKey: storageKey)
        }
    }
}

enum PlaybackBufferProfile: String, CaseIterable, Identifiable {
    case low = "low"           // macOS: 256 MB (标准缓冲) | tvOS: 64 MB
    case balanced = "balanced" // macOS: 1 GB (晚高峰抗卡顿) | tvOS: 128 MB
    case high = "high"         // macOS: 2 GB (重度单流预读) | tvOS: 256 MB

    #if os(tvOS)
    static let storageKey = "lutra_tv_buffer_profile"
    static let defaultProfile: PlaybackBufferProfile = .balanced
    #else
    static let storageKey = "lutra_buffer_profile_v1"
    static let defaultProfile: PlaybackBufferProfile = .balanced
    #endif

    var id: String { rawValue }

    static func fromStoredRawValue(_ raw: String?) -> PlaybackBufferProfile {
        guard let raw else { return defaultProfile }
        if let exact = PlaybackBufferProfile(rawValue: raw) {
            return exact
        }
        switch raw {
        case "standard": return .low
        case "evening": return .balanced
        case "ultra": return .high
        default: return defaultProfile
        }
    }

    static var current: PlaybackBufferProfile {
        get {
            fromStoredRawValue(UserDefaults.standard.string(forKey: storageKey))
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
        }
    }

    #if os(tvOS)
    var label: String {
        switch self {
        case .low: return "64 MB"
        case .balanced: return "128 MB"
        case .high: return "256 MB"
        }
    }

    var shortLabel: String { label }

    var compactLabel: String { label }

    var demuxerMaxBytes: String {
        switch self {
        case .low: return "64MiB"
        case .balanced: return "128MiB"
        case .high: return "256MiB"
        }
    }

    var demuxerBackBytes: String {
        switch self {
        case .low: return "16MiB"
        case .balanced: return "32MiB"
        case .high: return "48MiB"
        }
    }

    var cacheSecs: String {
        switch self {
        case .low: return "30"
        case .balanced: return "75"
        case .high: return "140"
        }
    }

    var readaheadSecs: String { "30" }
    #else
    var label: String { shortLabel }

    var compactLabel: String {
        switch self {
        case .low: return "省内存 · 256MB"
        case .balanced: return "平衡 · 1GB"
        case .high: return "抗卡顿 · 2GB"
        }
    }

    var shortLabel: String {
        switch self {
        case .low: return "标准缓冲 · 256 MB"
        case .balanced: return "晚高峰抗卡顿 · 1 GB"
        case .high: return "重度单流预读 · 2 GB"
        }
    }

    var settingsSubtitle: String {
        switch self {
        case .low: return "适合网络顺畅时段，内存占用低（前向缓存 256 MB）"
        case .balanced: return "推荐周末晚间开启：通过合法单流顺序预读 1 GB（约 25 分钟 1080p）熨平代理瞬时掉速"
        case .high: return "大内存 Mac 专享：单连接顺序预读最高 2 GB，开场暂停片刻即可缓冲大半部电影，零封号风险"
        }
    }

    var demuxerMaxBytes: String {
        switch self {
        case .low: return "256MiB"
        case .balanced: return "1024MiB"
        case .high: return "2048MiB"
        }
    }

    var demuxerBackBytes: String {
        switch self {
        case .low: return "64MiB"
        case .balanced: return "160MiB"
        case .high: return "256MiB"
        }
    }

    var cacheSecs: String {
        switch self {
        case .low: return "120"
        case .balanced: return "900"
        case .high: return "1800"
        }
    }

    var readaheadSecs: String {
        switch self {
        case .low: return "40"
        case .balanced: return "180"
        case .high: return "360"
        }
    }
    #endif
}

struct MPVTrackItem: Identifiable, Hashable {
    let id: Int          // mpv track id (aid / sid)
    let type: String     // "audio" or "sub"
    let title: String
    let lang: String
    let codec: String
    let externalFilename: String
    let isSelected: Bool
    let isExternal: Bool

    init(
        id: Int,
        type: String,
        title: String,
        lang: String,
        codec: String,
        externalFilename: String,
        isSelected: Bool,
        isExternal: Bool = false
    ) {
        self.id = id
        self.type = type
        self.title = title
        self.lang = lang
        self.codec = codec
        self.externalFilename = externalFilename
        self.isSelected = isSelected
        self.isExternal = isExternal
    }

    var isGraphicalBitmap: Bool {
        let c = codec.lowercased()
        return c.contains("pgs") || c.contains("dvd") || c.contains("dvb") || c.contains("vobsub") || c.contains("xsub")
    }

    var isASSTrack: Bool {
        let c = codec.lowercased()
        if c == "ass" || c == "ssa" { return true }
        let cleanPath = externalFilename.components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? externalFilename
        let ext = (cleanPath as NSString).pathExtension.lowercased()
        if ext == "ass" || ext == "ssa" { return true }
        let upperTitle = title.uppercased()
        return upperTitle.contains("(ASS)") || upperTitle.contains("(SSA)")
    }

    var displayLabel: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !trimmedTitle.isEmpty { parts.append(trimmedTitle) }
        if !lang.isEmpty && !trimmedTitle.localizedCaseInsensitiveContains(lang) {
            parts.append(lang.uppercased())
        }
        if !codec.isEmpty && !trimmedTitle.localizedCaseInsensitiveContains(codec) {
            parts.append(codec.uppercased())
        }
        if isExternal { parts.append("外挂") }
        return parts.isEmpty ? "轨道 #\(id)" : parts.joined(separator: " · ")
    }
}

struct MPVChapterItem: Identifiable, Hashable {
    let id: Int
    let title: String
    let timeSeconds: Double
}

struct ExternalServerSubtitle: Identifiable, Hashable, Sendable {
    let id: String
    let url: String
    let title: String
    let lang: String
    let isLocalFile: Bool
    let autoSelect: Bool

    init(
        id: String? = nil,
        url: String,
        title: String,
        lang: String,
        isLocalFile: Bool = false,
        autoSelect: Bool
    ) {
        self.id = id ?? url
        self.url = url
        self.title = title
        self.lang = lang
        self.isLocalFile = isLocalFile
        self.autoSelect = autoSelect
    }

    init(
        id: String,
        title: String,
        lang: String,
        url: URL,
        isLocalFile: Bool,
        autoSelect: Bool
    ) {
        self.id = id
        self.url = url.isFileURL ? url.path : url.absoluteString
        self.title = title
        self.lang = lang
        self.isLocalFile = isLocalFile
        self.autoSelect = autoSelect
    }
}

// MARK: - Isolated High-Frequency Timeline & Subtitle States (Zero Parent View Re-renders)

@Observable
@MainActor
final class MPVTimelineState {
    var currentTime: Double = 0
    var duration: Double = 0
    var cachedUntilTime: Double = 0
    var cacheSpeedBytesPerSec: Double = 0
    var droppedFrames: Int64 = 0
    var actualFPS: Double = 0
}

@Observable
@MainActor
final class MPVSubtitleState {
    var bottomLines: [String] = []
    var topLines: [String] = []
    var usesNativeRenderer: Bool = false
}

// MARK: - Subtitle Auto-Selection Policy (Shared across macOS + tvOS)

enum SubtitleSelectionPolicy {
    private static let languageGroups: [Set<String>] = [
        ["zh", "chi", "zho", "chs", "cht", "cmn", "zh-hans", "zh-hant", "zh-cn", "zh-tw", "chinese", "中文", "简", "繁"],
        ["en", "eng", "english", "en-us", "en-gb"],
        ["ja", "jpn", "jp", "japanese", "日语", "日文"],
        ["ko", "kor", "kr", "korean", "韩语", "韩文"],
        ["fr", "fre", "fra", "french"],
        ["de", "ger", "deu", "german"],
        ["es", "spa", "spanish"],
        ["ru", "rus", "russian"]
    ]

    static func isChineseLanguage(_ lang: String?) -> Bool {
        guard let raw = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        return languageGroups[0].contains(raw) || raw.hasPrefix("zh-") || raw.contains("chi") || raw.contains("zho") || raw.contains("中文")
    }

    static func languageMatches(_ trackLang: String?, preferred: String) -> Bool {
        let pref = preferred.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !pref.isEmpty,
              let raw = trackLang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        if raw == pref || raw.hasPrefix(pref + "-") || pref.hasPrefix(raw + "-") {
            return true
        }
        for group in languageGroups {
            let prefInGroup = group.contains(pref) || group.contains { pref.hasPrefix($0 + "-") }
            let trackInGroup = group.contains(raw) || group.contains { raw.hasPrefix($0 + "-") }
            if prefInGroup && trackInGroup {
                return true
            }
        }
        return false
    }

    static func shouldAutoSelectExternalSubtitle(
        trackLang: String?,
        preferSubDisabled: Bool,
        hasSavedLocalSubtitle: Bool,
        preferredSubLang: String?,
        alreadySelectedExternal: Bool
    ) -> Bool {
        if preferSubDisabled || hasSavedLocalSubtitle || alreadySelectedExternal {
            return false
        }
        if let pref = preferredSubLang?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            return languageMatches(trackLang, preferred: pref)
        }
        return isChineseLanguage(trackLang)
    }
}

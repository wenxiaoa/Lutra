import Foundation

// MARK: - Bulletproof KeyedDecodingContainer Helpers for Custom Emby Backends (e.g. Terminus Int vs String IDs)

extension KeyedDecodingContainer {
    func decodeFlexString(_ key: Key) -> String? {
        if let str = try? decodeIfPresent(String.self, forKey: key) {
            return str
        }
        if let intVal = try? decodeIfPresent(Int64.self, forKey: key) {
            return String(intVal)
        }
        if let dblVal = try? decodeIfPresent(Double.self, forKey: key) {
            return String(dblVal)
        }
        return nil
    }

    func decodeFlexInt(_ key: Key) -> Int? {
        if let val = try? decodeIfPresent(Int.self, forKey: key) {
            return val
        }
        if let int64Val = try? decodeIfPresent(Int64.self, forKey: key) {
            return Int(int64Val)
        }
        if let str = try? decodeIfPresent(String.self, forKey: key), let parsed = Int(str) {
            return parsed
        }
        if let dbl = try? decodeIfPresent(Double.self, forKey: key) {
            return Int(dbl)
        }
        return nil
    }

    func decodeFlexInt64(_ key: Key) -> Int64? {
        if let val = try? decodeIfPresent(Int64.self, forKey: key) {
            return val
        }
        if let str = try? decodeIfPresent(String.self, forKey: key), let parsed = Int64(str) {
            return parsed
        }
        if let dbl = try? decodeIfPresent(Double.self, forKey: key), dbl.isFinite {
            return Int64(dbl)
        }
        return nil
    }

    func decodeFlexDouble(_ key: Key) -> Double? {
        if let val = try? decodeIfPresent(Double.self, forKey: key) {
            return val
        }
        if let intVal = try? decodeIfPresent(Int64.self, forKey: key) {
            return Double(intVal)
        }
        if let str = try? decodeIfPresent(String.self, forKey: key), let parsed = Double(str) {
            return parsed
        }
        return nil
    }

    func decodeFlexBool(_ key: Key) -> Bool? {
        if let val = try? decodeIfPresent(Bool.self, forKey: key) {
            return val
        }
        if let intVal = try? decodeIfPresent(Int.self, forKey: key) {
            return intVal != 0
        }
        if let str = try? decodeIfPresent(String.self, forKey: key) {
            return ["true", "1", "yes"].contains(str.lowercased())
        }
        return nil
    }

    func decodeFlexStringMap(_ key: Key) -> [String: String]? {
        if let strMap = try? decodeIfPresent([String: String].self, forKey: key) {
            return strMap
        }
        guard let nested = try? nestedContainer(keyedBy: FlexDynamicCodingKey.self, forKey: key) else {
            return nil
        }
        var out: [String: String] = [:]
        for k in nested.allKeys {
            if let s = nested.decodeFlexString(k), !s.isEmpty {
                out[k.stringValue] = s
            }
        }
        return out.isEmpty ? nil : out
    }
}

private struct FlexDynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

// MARK: - Saved Server Profile (Supports Terminus Primary + Backup Lines)

struct SavedServerProfile: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var primaryURL: String
    var backupURLs: [String]
    var activeURL: String
    var apiPrefix: String // "/emby" or ""
    var userId: String
    var username: String
    var accessToken: String
    var lastConnectedAt: Date

    var allLines: [String] {
        var result = [primaryURL]
        for line in backupURLs where !result.contains(line) && !line.isEmpty {
            result.append(line)
        }
        return result
    }
}

// MARK: - Emby Authentication & System Info

struct EmbyAuthResponse: Codable {
    let User: EmbyUser
    let AccessToken: String
    let ServerId: String?

    enum CodingKeys: String, CodingKey {
        case User, AccessToken, ServerId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.User = try c.decode(EmbyUser.self, forKey: .User)
        self.AccessToken = c.decodeFlexString(.AccessToken) ?? ""
        self.ServerId = c.decodeFlexString(.ServerId)
    }
}

struct EmbyUser: Codable, Hashable {
    let Id: String
    let Name: String
    let PrimaryImageTag: String?

    enum CodingKeys: String, CodingKey {
        case Id, Name, PrimaryImageTag
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.Id = c.decodeFlexString(.Id) ?? ""
        self.Name = c.decodeFlexString(.Name) ?? ""
        self.PrimaryImageTag = c.decodeFlexString(.PrimaryImageTag)
    }
}

struct EmbyPublicSystemInfo: Codable {
    let ServerName: String?
    let Version: String?
    let Id: String?
}

// MARK: - Emby Items & Media Libraries

struct EmbyItemsResponse: Codable {
    let Items: [EmbyItem]
    let TotalRecordCount: Int?

    enum CodingKeys: String, CodingKey {
        case Items, TotalRecordCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.Items = (try? c.decode([EmbyItem].self, forKey: .Items)) ?? []
        self.TotalRecordCount = c.decodeFlexInt(.TotalRecordCount)
    }
}

struct EmbyItem: Codable, Identifiable, Hashable {
    let Id: String
    let Name: String
    let OriginalTitle: String?
    let ServerId: String?
    let `Type`: String?
    let CollectionType: String?
    let Overview: String?
    let Taglines: [String]?
    let Genres: [String]?
    let ProductionYear: Int?
    let PremiereDate: String?
    let DateCreated: String?
    let OfficialRating: String?
    let CommunityRating: Double?
    let CriticRating: Double?
    let RunTimeTicks: Int64?

    // Series / Season / Episode Hierarchy
    let SeriesId: String?
    let SeriesName: String?
    let SeriesPrimaryImageTag: String?
    let SeasonId: String?
    let SeasonName: String?
    let IndexNumber: Int?        // Episode number
    let IndexNumberEnd: Int?
    let ParentIndexNumber: Int?  // Season number

    // Artwork Tags
    let ImageTags: [String: String]?
    let BackdropImageTags: [String]?
    let ParentBackdropItemId: String?
    let ParentBackdropImageTags: [String]?
    let ParentLogoItemId: String?
    let ParentLogoImageTag: String?
    let PrimaryImageAspectRatio: Double?

    // Playback State & Media Streams
    var UserData: EmbyUserData?
    let MediaSources: [EmbyMediaSource]?
    let MediaStreams: [EmbyMediaStream]?
    let People: [EmbyPerson]?
    let Chapters: [EmbyChapter]?
    let ProviderIds: [String: String]?
    let ChildCount: Int?
    let RecursiveItemCount: Int?

    enum CodingKeys: String, CodingKey {
        case Id, Name, OriginalTitle, ServerId, `Type`, CollectionType, Overview, Taglines, Genres
        case ProductionYear, PremiereDate, DateCreated, OfficialRating, CommunityRating, CriticRating, RunTimeTicks
        case SeriesId, SeriesName, SeriesPrimaryImageTag, SeasonId, SeasonName
        case IndexNumber, IndexNumberEnd, ParentIndexNumber
        case ImageTags, BackdropImageTags, ParentBackdropItemId, ParentBackdropImageTags
        case ParentLogoItemId, ParentLogoImageTag, PrimaryImageAspectRatio
        case UserData, MediaSources, MediaStreams, People, Chapters, ProviderIds, ChildCount, RecursiveItemCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = c.decodeFlexString(.Name) ?? "未命名"
        let decodedType = c.decodeFlexString(.Type)
        let decodedYear = c.decodeFlexInt(.ProductionYear)
        self.Id = c.decodeFlexString(.Id) ?? "missing-\(decodedType ?? "item")-\(decodedName)-\(decodedYear ?? 0)"
        self.Name = decodedName
        self.OriginalTitle = c.decodeFlexString(.OriginalTitle)
        self.ServerId = c.decodeFlexString(.ServerId)
        self.Type = decodedType
        self.CollectionType = c.decodeFlexString(.CollectionType)
        self.Overview = c.decodeFlexString(.Overview)
        self.Taglines = try? c.decodeIfPresent([String].self, forKey: .Taglines)
        self.Genres = try? c.decodeIfPresent([String].self, forKey: .Genres)
        self.ProductionYear = decodedYear
        self.PremiereDate = c.decodeFlexString(.PremiereDate)
        self.DateCreated = c.decodeFlexString(.DateCreated)
        self.OfficialRating = c.decodeFlexString(.OfficialRating)
        self.CommunityRating = c.decodeFlexDouble(.CommunityRating)
        self.CriticRating = c.decodeFlexDouble(.CriticRating)
        self.RunTimeTicks = c.decodeFlexInt64(.RunTimeTicks)

        self.SeriesId = c.decodeFlexString(.SeriesId)
        self.SeriesName = c.decodeFlexString(.SeriesName)
        self.SeriesPrimaryImageTag = c.decodeFlexString(.SeriesPrimaryImageTag)
        self.SeasonId = c.decodeFlexString(.SeasonId)
        self.SeasonName = c.decodeFlexString(.SeasonName)
        self.IndexNumber = c.decodeFlexInt(.IndexNumber)
        self.IndexNumberEnd = c.decodeFlexInt(.IndexNumberEnd)
        self.ParentIndexNumber = c.decodeFlexInt(.ParentIndexNumber)

        self.ImageTags = try? c.decodeIfPresent([String: String].self, forKey: .ImageTags)
        self.BackdropImageTags = try? c.decodeIfPresent([String].self, forKey: .BackdropImageTags)
        self.ParentBackdropItemId = c.decodeFlexString(.ParentBackdropItemId)
        self.ParentBackdropImageTags = try? c.decodeIfPresent([String].self, forKey: .ParentBackdropImageTags)
        self.ParentLogoItemId = c.decodeFlexString(.ParentLogoItemId)
        self.ParentLogoImageTag = c.decodeFlexString(.ParentLogoImageTag)
        self.PrimaryImageAspectRatio = c.decodeFlexDouble(.PrimaryImageAspectRatio)

        self.UserData = try? c.decodeIfPresent(EmbyUserData.self, forKey: .UserData)
        self.MediaSources = try? c.decodeIfPresent([EmbyMediaSource].self, forKey: .MediaSources)
        self.MediaStreams = try? c.decodeIfPresent([EmbyMediaStream].self, forKey: .MediaStreams)
        self.People = try? c.decodeIfPresent([EmbyPerson].self, forKey: .People)
        self.Chapters = try? c.decodeIfPresent([EmbyChapter].self, forKey: .Chapters)
        self.ProviderIds = c.decodeFlexStringMap(.ProviderIds)
        self.ChildCount = c.decodeFlexInt(.ChildCount)
        self.RecursiveItemCount = c.decodeFlexInt(.RecursiveItemCount)
    }

    var imdbId: String? {
        guard let map = ProviderIds else { return nil }
        for (k, v) in map where k.lowercased() == "imdb" {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("tt") { return trimmed }
        }
        return nil
    }

    var tmdbId: String? {
        guard let map = ProviderIds else { return nil }
        for (k, v) in map where k.lowercased() == "tmdb" {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.allSatisfy(\.isNumber) {
                return trimmed
            }
        }
        return nil
    }

    var id: String { Id }

    var itemType: String { `Type` ?? "" }
    var isSeries: Bool { itemType == "Series" }
    var isSeason: Bool { itemType == "Season" }
    var isEpisode: Bool { itemType == "Episode" }
    var isMovie: Bool { itemType == "Movie" }
    var isBoxSet: Bool { itemType == "BoxSet" }

    private static let nonPlayableContainerTypes: Set<String> = [
        "Series", "Season", "BoxSet", "Folder", "CollectionFolder",
        "UserView", "Playlist", "Person", "MusicArtist", "MusicAlbum", "Channel"
    ]

    /// True only for concrete playable media items (movies, episodes, videos); false for containers such as Series/Season/BoxSet.
    var isDirectlyPlayable: Bool {
        !Self.nonPlayableContainerTypes.contains(itemType)
    }

    var hasBackdrop: Bool {
        if let tags = BackdropImageTags, !tags.isEmpty { return true }
        if let pTags = ParentBackdropImageTags, !pTags.isEmpty { return true }
        return false
    }

    var displayTitle: String {
        if isEpisode, let seriesName = SeriesName, !seriesName.isEmpty {
            return seriesName
        }
        return Name
    }

    var episodeCode: String? {
        guard isEpisode else { return nil }
        if let s = ParentIndexNumber, let e = IndexNumber {
            if s == 0 { return "特别篇 · 第 \(e) 集" }
            return String(format: "第 %d 季 · 第 %d 集", s, e)
        } else if let e = IndexNumber {
            return "第 \(e) 集"
        }
        return nil
    }

    var episodeShortCode: String? {
        guard isEpisode else { return nil }
        if let s = ParentIndexNumber, let e = IndexNumber {
            return String(format: "S%02dE%02d", s, e)
        } else if let e = IndexNumber {
            return String(format: "E%02d", e)
        }
        return nil
    }

    var upNextSubtitle: String {
        if isEpisode {
            var parts: [String] = []
            if let code = episodeShortCode { parts.append(code) }
            if !Name.isEmpty { parts.append(Name) }
            if let rem = remainingTimeText { parts.append(rem) }
            return parts.joined(separator: " · ")
        } else {
            var parts: [String] = []
            if let year = ProductionYear { parts.append("\(year)") }
            if let rem = remainingTimeText {
                parts.append(rem)
            } else if !durationText.isEmpty {
                parts.append(durationText)
            }
            return parts.joined(separator: " · ")
        }
    }

    var durationSeconds: Double {
        guard let ticks = RunTimeTicks, ticks > 0 else {
            if let msTicks = MediaSources?.first?.RunTimeTicks, msTicks > 0 {
                return Double(msTicks) / 10_000_000.0
            }
            return 0
        }
        return Double(ticks) / 10_000_000.0
    }

    var durationText: String {
        let sec = durationSeconds
        guard sec > 0 else { return "" }
        let totalMin = max(Int(round(sec / 60.0)), 1)
        let h = totalMin / 60
        let m = totalMin % 60
        if h > 0 {
            return m > 0 ? "\(h)小时 \(m)分钟" : "\(h)小时"
        }
        return "\(m)分钟"
    }

    var resumeSeconds: Double {
        guard let pos = UserData?.PlaybackPositionTicks, pos > 0 else { return 0 }
        return Double(pos) / 10_000_000.0
    }

    var remainingTimeText: String? {
        let total = durationSeconds
        let pos = resumeSeconds
        guard total > 0, pos > 10, pos < total * 0.98 else { return nil }
        let remainMin = max(Int(ceil((total - pos) / 60.0)), 1)
        if remainMin >= 60 {
            return "剩余 \(remainMin / 60)小时 \(remainMin % 60)分"
        }
        return "剩余 \(remainMin) 分钟"
    }

    var progressRatio: Double {
        let total = durationSeconds
        let pos = resumeSeconds
        if total > 0, pos > 0 {
            return min(max(pos / total, 0.02), 1.0)
        }
        if let pct = UserData?.PlayedPercentage, pct > 0 {
            return min(max(pct / 100.0, 0.02), 1.0)
        }
        return 0
    }

    var formattedDateAdded: String? {
        Self.extractCleanDate(from: DateCreated)
    }

    var formattedPremiereDate: String? {
        Self.extractCleanDate(from: PremiereDate)
    }

    static func extractCleanDate(from raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.count >= 10 {
            let prefix10 = String(raw.prefix(10))
            if prefix10.filter({ $0 == "-" }).count == 2 {
                return prefix10
            }
        }
        return raw
    }

    var isPlayed: Bool { UserData?.Played == true }
    var isFavorite: Bool { UserData?.IsFavorite == true }

    /// Returns a copy with immediately updated local playback position so UI updates in 0ms upon exiting the player
    func withLocalPosition(seconds: Double, knownDurationSeconds: Double = 0) -> EmbyItem {
        var copy = self
        var ud = copy.UserData ?? EmbyUserData()
        let clampedSec = (seconds.isFinite && seconds > 0) ? seconds : 0
        let safeKnownDur = (knownDurationSeconds.isFinite && knownDurationSeconds > 0) ? knownDurationSeconds : 0
        let total = copy.durationSeconds > 0 ? copy.durationSeconds : safeKnownDur
        if total > 30 && clampedSec >= total * 0.96 {
            ud.Played = true
            ud.PlaybackPositionTicks = 0
            ud.PlayedPercentage = 100
        } else if clampedSec > 2 {
            ud.Played = false
            ud.PlaybackPositionTicks = Int64(min(clampedSec, 864_000) * 10_000_000)
            if total > 0 {
                ud.PlayedPercentage = min(max((clampedSec / total) * 100.0, 0.5), 99.5)
            }
        }
        copy.UserData = ud
        return copy
    }

    var resumeTimeFormatted: String {
        let sec = Int(resumeSeconds)
        let h = sec / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    var primaryMediaSource: EmbyMediaSource? { MediaSources?.first }
    var allStreams: [EmbyMediaStream] { primaryMediaSource?.MediaStreams ?? MediaStreams ?? [] }
    var mediaBadges: [String] { mediaBadges(for: primaryMediaSource) }

    func mediaBadges(for source: EmbyMediaSource?) -> [String] {
        let streams = source?.MediaStreams ?? MediaStreams ?? []
        var badges: [String] = []

        if let video = streams.first(where: { $0.Type == "Video" }) {
            if let w = video.Width, let h = video.Height {
                if w >= 3800 || h >= 2100 { badges.append("4K") }
                else if w >= 1900 || h >= 1000 { badges.append("1080p") }
                else if w >= 1200 || h >= 700 { badges.append("720p") }
            }
            let range = (video.VideoRangeType ?? video.VideoRange ?? "").uppercased()
            let title = (video.DisplayTitle ?? "").uppercased()
            if range.contains("DOVI") || title.contains("DOLBY VISION") || title.contains("DOVI") {
                badges.append("杜比视界")
            } else if range.contains("HDR10+") {
                badges.append("HDR10+")
            } else if range.contains("HDR") || range.contains("HLG") || title.contains("HDR") {
                badges.append("HDR")
            }

            if let codec = video.Codec?.uppercased() {
                switch codec {
                case "HEVC", "H265": badges.append("HEVC")
                case "AV1": badges.append("AV1")
                case "H264", "AVC": badges.append("H.264")
                default: badges.append(codec)
                }
            }
        }

        if let audio = streams.first(where: { $0.Type == "Audio" }) {
            let aTitle = (audio.DisplayTitle ?? audio.Profile ?? "").uppercased()
            if aTitle.contains("ATMOS") {
                badges.append("Dolby Atmos")
            } else if let codec = audio.Codec?.uppercased() {
                switch codec {
                case "EAC3": badges.append("Dolby Digital+")
                case "AC3": badges.append("Dolby Digital")
                case "TRUEHD": badges.append("TrueHD")
                case "DTS", "DCA": badges.append("DTS")
                case "FLAC": badges.append("FLAC")
                case "AAC": badges.append("AAC")
                default: badges.append(codec)
                }
            }
            if let ch = audio.Channels {
                if ch >= 8 { badges.append("7.1") }
                else if ch >= 6 { badges.append("5.1") }
                else if ch == 2 { badges.append("2.0") }
            }
        }

        if let container = source?.Container?.uppercased(), !container.isEmpty {
            badges.append(container)
        }

        return badges
    }
}

struct EmbyUserData: Codable, Hashable {
    var PlaybackPositionTicks: Int64?
    var PlayCount: Int?
    var IsFavorite: Bool?
    var Played: Bool?
    var UnplayedItemCount: Int?
    var PlayedPercentage: Double?

    enum CodingKeys: String, CodingKey {
        case PlaybackPositionTicks, PlayCount, IsFavorite, Played, UnplayedItemCount, PlayedPercentage
    }

    init(
        PlaybackPositionTicks: Int64? = nil,
        PlayCount: Int? = nil,
        IsFavorite: Bool? = nil,
        Played: Bool? = nil,
        UnplayedItemCount: Int? = nil,
        PlayedPercentage: Double? = nil
    ) {
        self.PlaybackPositionTicks = PlaybackPositionTicks
        self.PlayCount = PlayCount
        self.IsFavorite = IsFavorite
        self.Played = Played
        self.UnplayedItemCount = UnplayedItemCount
        self.PlayedPercentage = PlayedPercentage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.PlaybackPositionTicks = c.decodeFlexInt64(.PlaybackPositionTicks)
        self.PlayCount = c.decodeFlexInt(.PlayCount)
        self.IsFavorite = c.decodeFlexBool(.IsFavorite)
        self.Played = c.decodeFlexBool(.Played)
        self.UnplayedItemCount = c.decodeFlexInt(.UnplayedItemCount)
        self.PlayedPercentage = c.decodeFlexDouble(.PlayedPercentage)
    }
}

struct EmbyMediaSource: Codable, Identifiable, Hashable {
    let Id: String
    let Name: String?
    let Path: String?
    let Container: String?
    let Size: Int64?
    let Bitrate: Int?
    let RunTimeTicks: Int64?
    let DateCreated: String?
    let SupportsDirectPlay: Bool?
    let SupportsDirectStream: Bool?
    let SupportsTranscoding: Bool?
    let DirectStreamUrl: String?
    let TranscodingUrl: String?
    let MediaStreams: [EmbyMediaStream]?

    enum CodingKeys: String, CodingKey {
        case Id, Name, Path, Container, Size, Bitrate, RunTimeTicks, DateCreated
        case SupportsDirectPlay, SupportsDirectStream, SupportsTranscoding
        case DirectStreamUrl, TranscodingUrl, MediaStreams
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = c.decodeFlexString(.Name)
        let decodedPath = c.decodeFlexString(.Path)
        let decodedSize = c.decodeFlexInt64(.Size)
        self.Id = c.decodeFlexString(.Id) ?? "source-\(decodedPath ?? decodedName ?? "unknown")-\(decodedSize ?? 0)"
        self.Name = decodedName
        self.Path = decodedPath
        self.Container = c.decodeFlexString(.Container)
        self.Size = decodedSize
        self.Bitrate = c.decodeFlexInt(.Bitrate)
        self.RunTimeTicks = c.decodeFlexInt64(.RunTimeTicks)
        self.DateCreated = c.decodeFlexString(.DateCreated)
        self.SupportsDirectPlay = c.decodeFlexBool(.SupportsDirectPlay)
        self.SupportsDirectStream = c.decodeFlexBool(.SupportsDirectStream)
        self.SupportsTranscoding = c.decodeFlexBool(.SupportsTranscoding)
        self.DirectStreamUrl = c.decodeFlexString(.DirectStreamUrl)
        self.TranscodingUrl = c.decodeFlexString(.TranscodingUrl)
        self.MediaStreams = try? c.decodeIfPresent([EmbyMediaStream].self, forKey: .MediaStreams)
    }

    var id: String { Id }

    /// Extracts the original video filename from `Path` (e.g. `Billions - S01E07 - Bluray.mkv`), falling back to `Name`
    var rawFileName: String {
        if let path = Path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            if let last = parts.last, !last.isEmpty {
                return String(last)
            }
        }
        if let name = Name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let video = MediaStreams?.first(where: { $0.Type == "Video" }),
           let disp = video.DisplayTitle, !disp.isEmpty {
            return disp
        }
        return Id
    }

    /// Pure metadata values without any field names (Size, Bitrate, Resolution, FPS, DateAdded)
    func pureMetadataValues(fallbackDate: String? = nil) -> [String] {
        var values: [String] = []

        if let size = Size, size > 0 {
            let gb = Double(size) / 1_073_741_824.0
            if gb >= 1.0 {
                values.append(String(format: "%.2f GB", gb))
            } else {
                values.append(String(format: "%.0f MB", Double(size) / 1_048_576.0))
            }
        }

        if let bitrate = Bitrate, bitrate > 0 {
            let mbps = Double(bitrate) / 1_000_000.0
            if mbps >= 1.0 {
                values.append(String(format: "%.1f Mbps", mbps))
            } else {
                values.append(String(format: "%.0f kbps", Double(bitrate) / 1_000.0))
            }
        }

        if let video = MediaStreams?.first(where: { $0.Type == "Video" }) {
            if let w = video.Width, let h = video.Height, w > 0, h > 0 {
                values.append("\(w)×\(h)")
            }
            if let fps = video.RealFrameRate ?? video.AverageFrameRate, fps > 0 {
                let rounded = round(fps)
                if abs(fps - rounded) < 0.02 {
                    values.append(String(format: "%.0f fps", rounded))
                } else {
                    values.append(String(format: "%.2f fps", fps))
                }
            }
        }

        if let dateStr = EmbyItem.extractCleanDate(from: DateCreated) ?? fallbackDate {
            values.append(dateStr)
        }

        return values
    }

    /// Concise raw filename + file size for collapsed selector capsule (prevents pushing Audio/Subtitle off-screen!)
    var compactCapsuleTitle: String {
        if let size = Size, size > 0 {
            let gb = Double(size) / 1_073_741_824.0
            let sizeText = gb >= 1.0
                ? String(format: "%.2f GB", gb)
                : String(format: "%.0f MB", Double(size) / 1_048_576.0)
            return "\(rawFileName) · \(sizeText)"
        }
        return rawFileName
    }

    /// Raw filename + rich pure values (NO "版本1/版本2", NO "1字幕/3字幕", NO field labels!)
    func richValuesSummary(fallbackDate: String? = nil) -> String {
        var parts = [rawFileName]
        parts.append(contentsOf: pureMetadataValues(fallbackDate: fallbackDate))
        return parts.joined(separator: " · ")
    }

    var displayLabel: String {
        richValuesSummary()
    }

    /// Compact resolution + dynamic-range signature (e.g. "4K-DOVI", "4K-HDR", "1080P-SDR") for per-series multi-version memory
    var qualitySpecSignature: String {
        guard let video = MediaStreams?.first(where: { $0.Type == "Video" }) else {
            return rawFileName.uppercased().contains("2160") || rawFileName.uppercased().contains("4K") ? "4K-SDR" : "1080P-SDR"
        }
        let w = video.Width ?? 0
        let h = video.Height ?? 0
        let resTier: String = {
            if w >= 3800 || h >= 2100 { return "4K" }
            if w >= 1900 || h >= 1000 { return "1080P" }
            if w >= 1200 || h >= 700 { return "720P" }
            return "SD"
        }()
        let rangeRaw = (video.VideoRangeType ?? video.VideoRange ?? "").uppercased()
        let titleRaw = (video.DisplayTitle ?? "").uppercased()
        let rangeTier: String = {
            if rangeRaw.contains("DOVI") || titleRaw.contains("DOLBY VISION") || titleRaw.contains("DOVI") {
                return "DOVI"
            }
            if rangeRaw.contains("HDR10+") { return "HDR10+" }
            if rangeRaw.contains("HDR") || rangeRaw.contains("HLG") || titleRaw.contains("HDR") {
                return "HDR"
            }
            return "SDR"
        }()
        return "\(resTier)-\(rangeTier)"
    }

    static func preferredSource(in sources: [EmbyMediaSource], matchingSignature signature: String?) -> EmbyMediaSource? {
        guard let sig = signature, !sig.isEmpty, sources.count > 1 else { return nil }
        if let exact = sources.first(where: { $0.qualitySpecSignature == sig }) {
            return exact
        }
        if let resPrefix = sig.split(separator: "-").first.map(String.init), !resPrefix.isEmpty,
           let sameRes = sources.first(where: { $0.qualitySpecSignature.hasPrefix("\(resPrefix)-") }) {
            return sameRes
        }
        return nil
    }
}

struct EmbyMediaStream: Codable, Hashable, Identifiable {
    let Index: Int
    let `Type`: String // "Video", "Audio", "Subtitle"
    let Codec: String?
    let Language: String?
    let DisplayLanguage: String?
    let Title: String?
    let DisplayTitle: String?
    let IsDefault: Bool?
    let IsForced: Bool?
    let IsExternal: Bool?
    let DeliveryUrl: String?
    let DeliveryMethod: String?
    let Width: Int?
    let Height: Int?
    let Channels: Int?
    let ChannelLayout: String?
    let BitRate: Int?
    let SampleRate: Int?
    let RealFrameRate: Double?
    let AverageFrameRate: Double?
    let Profile: String?
    let VideoRange: String?
    let VideoRangeType: String?

    enum CodingKeys: String, CodingKey {
        case Index, `Type`, Codec, Language, DisplayLanguage, Title, DisplayTitle
        case IsDefault, IsForced, IsExternal, DeliveryUrl, DeliveryMethod
        case Width, Height, Channels, ChannelLayout, BitRate, SampleRate, RealFrameRate, AverageFrameRate
        case Profile, VideoRange, VideoRangeType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.Index = c.decodeFlexInt(.Index) ?? 0
        self.Type = c.decodeFlexString(.Type) ?? ""
        self.Codec = c.decodeFlexString(.Codec)
        self.Language = c.decodeFlexString(.Language)
        self.DisplayLanguage = c.decodeFlexString(.DisplayLanguage)
        self.Title = c.decodeFlexString(.Title)
        self.DisplayTitle = c.decodeFlexString(.DisplayTitle)
        self.IsDefault = c.decodeFlexBool(.IsDefault)
        self.IsForced = c.decodeFlexBool(.IsForced)
        self.IsExternal = c.decodeFlexBool(.IsExternal)
        self.DeliveryUrl = c.decodeFlexString(.DeliveryUrl)
        self.DeliveryMethod = c.decodeFlexString(.DeliveryMethod)
        self.Width = c.decodeFlexInt(.Width)
        self.Height = c.decodeFlexInt(.Height)
        self.Channels = c.decodeFlexInt(.Channels)
        self.ChannelLayout = c.decodeFlexString(.ChannelLayout)
        self.BitRate = c.decodeFlexInt(.BitRate)
        self.SampleRate = c.decodeFlexInt(.SampleRate)
        self.RealFrameRate = c.decodeFlexDouble(.RealFrameRate)
        self.AverageFrameRate = c.decodeFlexDouble(.AverageFrameRate)
        self.Profile = c.decodeFlexString(.Profile)
        self.VideoRange = c.decodeFlexString(.VideoRange)
        self.VideoRangeType = c.decodeFlexString(.VideoRangeType)
    }

    var id: Int { Index }

    /// Pure raw stream name + pure technical values (NO "外挂 ·", NO "版本", NO field labels!)
    var readableTitle: String {
        var parts: [String] = []

        let rawTitle = Title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dispTitle = DisplayTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !dispTitle.isEmpty {
            if !rawTitle.isEmpty && !dispTitle.localizedCaseInsensitiveContains(rawTitle) {
                parts.append(rawTitle)
            }
            parts.append(dispTitle)
        } else if !rawTitle.isEmpty {
            parts.append(rawTitle)
            if let lang = DisplayLanguage ?? Language, !lang.isEmpty { parts.append(lang) }
            if let c = Codec, !c.isEmpty { parts.append(c.uppercased()) }
        } else {
            if let lang = DisplayLanguage ?? Language, !lang.isEmpty { parts.append(lang) }
            if let c = Codec, !c.isEmpty { parts.append(c.uppercased()) }
        }

        if `Type` == "Audio" {
            if let br = BitRate, br > 0 {
                parts.append(String(format: "%.0f kbps", Double(br) / 1000.0))
            }
            if let sr = SampleRate, sr > 0 {
                let khz = Double(sr) / 1000.0
                if abs(khz - round(khz)) < 0.05 {
                    parts.append(String(format: "%.0f kHz", khz))
                } else {
                    parts.append(String(format: "%.1f kHz", khz))
                }
            }
        }

        return parts.isEmpty ? "#\(Index)" : parts.joined(separator: " · ")
    }

    var isTextSubtitle: Bool {
        let c = (Codec ?? "").lowercased()
        return ["srt", "subrip", "ass", "ssa", "vtt", "webvtt", "ttml", "mov_text"].contains(c)
    }
}

struct EmbyPerson: Codable, Hashable, Identifiable {
    let Id: String?
    let Name: String
    let Role: String?
    let `Type`: String?
    let PrimaryImageTag: String?

    enum CodingKeys: String, CodingKey {
        case Id, Name, Role, `Type`, PrimaryImageTag
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.Id = c.decodeFlexString(.Id) // Handles integer Person.Id (e.g. 93200) on Terminus!
        self.Name = c.decodeFlexString(.Name) ?? ""
        self.Role = c.decodeFlexString(.Role)
        self.Type = c.decodeFlexString(.Type)
        self.PrimaryImageTag = c.decodeFlexString(.PrimaryImageTag)
    }

    var id: String { "\(Id ?? Name)-\(Role ?? "")" }
}

struct EmbyChapter: Codable, Hashable, Identifiable {
    let StartPositionTicks: Int64?
    let Name: String?
    let ImageTag: String?
    let MarkerType: String?

    enum CodingKeys: String, CodingKey {
        case StartPositionTicks, Name, ImageTag, MarkerType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.StartPositionTicks = c.decodeFlexInt64(.StartPositionTicks)
        self.Name = c.decodeFlexString(.Name)
        self.ImageTag = c.decodeFlexString(.ImageTag)
        self.MarkerType = c.decodeFlexString(.MarkerType)
    }

    var id: Int64 { StartPositionTicks ?? 0 }

    var startSeconds: Double {
        Double(StartPositionTicks ?? 0) / 10_000_000.0
    }
}

struct EmbyPlaybackInfoResponse: Codable {
    let MediaSources: [EmbyMediaSource]?
    let PlaySessionId: String?

    enum CodingKeys: String, CodingKey {
        case MediaSources, PlaySessionId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.MediaSources = try? c.decodeIfPresent([EmbyMediaSource].self, forKey: .MediaSources)
        self.PlaySessionId = c.decodeFlexString(.PlaySessionId)
    }
}

// MARK: - Playback Request Context

struct PlaybackLaunchRequest: Identifiable, Equatable {
    let id = UUID()
    let item: EmbyItem
    var mediaSourceId: String?
    var preferredAudioStreamIndex: Int?
    var preferredSubtitleStreamIndex: Int? // -1 = Off, nil = Default
    var preferredLocalSubtitlePath: String? = nil
    var preferredLocalSubtitleTitle: String? = nil
    var startFromBeginning: Bool = false
    var episodeQueue: [EmbyItem] = []

    // Same-series cross-episode session inheritance & last-15s single-shot stream pre-resolution
    var inheritedSpeed: Double? = nil
    var inheritedAudioLang: String? = nil
    var inheritedSubLang: String? = nil
    var inheritedSubDisabled: Bool = false
    var preResolvedDetail: EmbyItem? = nil
    var preResolvedStream: ResolvedPlaybackStream? = nil
    var sessionStamp: SessionStamp? = nil

    static func == (lhs: PlaybackLaunchRequest, rhs: PlaybackLaunchRequest) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Local SWR Home Snapshot Cache Models (0.05s Instant Cold Launch)

struct CachedLibraryShelf: Codable {
    let library: EmbyItem
    let items: [EmbyItem]
}

struct HomeSnapshotCache: Codable {
    let libraries: [EmbyItem]
    let resumeItems: [EmbyItem]
    let nextUpItems: [EmbyItem]
    let latestMovies: [EmbyItem]
    let latestShows: [EmbyItem]
    let sections: [CachedLibraryShelf]
    let savedAt: Date
}

// MARK: - Unified Navigation Stack Routes (Item Detail + Cast/Director Filmography)

struct SelectedPersonRoute: Identifiable, Hashable {
    let id: String
    let name: String
    let role: String?
}

enum DetailNavigationRoute: Identifiable, Hashable {
    case item(EmbyItem)
    case person(SelectedPersonRoute)

    var id: String {
        switch self {
        case .item(let it): return "item-\(it.Id)"
        case .person(let p): return "person-\(p.id)"
        }
    }
}

import CryptoKit
import CoreFoundation
import Foundation
#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

// MARK: - Multi-Source Online Subtitle Search, UTF-8 Normalizer & Per-Item Persistence

enum SubtitleLanguageFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case chineseAll = "中文/双语"
    case simplified = "简体"
    case traditional = "繁体"
    case english = "英文"

    var id: String { rawValue }
}

struct OnlineSubtitleCandidate: Identifiable, Hashable {
    enum DeliveryKind: Hashable {
        case directURL(String)
        case assrtSubId(Int)
        case embyServerRemote(subtitleId: String)
    }

    let id: String
    let title: String
    let providerBadge: String      // "云端匹配", "OpenSubtitles", "射手网", "服务端"
    let languageBadge: String      // "双语", "简体", "繁体", "英文", etc.
    let langCode: String           // "chi", "zht", "eng", etc.
    let formatExt: String          // "ass", "srt", "ssa", "vtt"
    let durationSeconds: Double?   // Optional runtime from provider
    let isDurationMatch: Bool      // Within ±28s of target media runtime
    let isSuspectedFragment: Bool  // Filename suggests a split translation part (e.g. -AVS9 / part2 / 分段)
    let relevanceScore: Int
    let delivery: DeliveryKind

    func matches(filter: SubtitleLanguageFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .chineseAll:
            return ["双语", "简体", "繁体", "中文"].contains(languageBadge)
        case .simplified:
            return languageBadge == "简体" || languageBadge == "双语"
        case .traditional:
            return languageBadge == "繁体" || languageBadge == "双语"
        case .english:
            return languageBadge == "英文" || languageBadge == "双语"
        }
    }
}

struct SavedLocalSubtitle: Codable, Identifiable, Hashable {
    let id: String
    let displayTitle: String
    let languageBadge: String
    let langCode: String
    let formatExt: String
    let fileName: String
    let savedAt: Date
    var isSelectedDefault: Bool
}

@MainActor
final class OnlineSubtitleService: ObservableObject {
    static let shared = OnlineSubtitleService()

    private static let assrtKeychainAccount = "lutra_assrt_api_token"
    nonisolated private static let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    @Published private(set) var revision: Int = 0

    private let urlSession: URLSession
    private let rootDirectory: URL

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 18
        self.urlSession = URLSession(configuration: cfg)

        #if os(tvOS)
        let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        #endif
        self.rootDirectory = baseDir
            .appendingPathComponent("Lutra", isDirectory: true)
            .appendingPathComponent("DownloadedSubtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Optional Assrt Token Management (Hardware Keychain)

    var assrtToken: String {
        KeychainStore.readToken(for: Self.assrtKeychainAccount) ?? ""
    }

    func updateAssrtToken(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            KeychainStore.deleteToken(for: Self.assrtKeychainAccount)
        } else {
            KeychainStore.saveToken(trimmed, for: Self.assrtKeychainAccount)
        }
        revision &+= 1
    }

    // MARK: - Default Query Builder

    nonisolated static func defaultQuery(for item: EmbyItem, parentSeries: EmbyItem? = nil) -> String {
        if item.isEpisode {
            let base = item.SeriesName ?? parentSeries?.Name ?? item.Name
            if let s = item.ParentIndexNumber, let e = item.IndexNumber {
                return String(format: "%@ S%02dE%02d", base, s, e)
            }
            return base
        }
        if let year = item.ProductionYear {
            return "\(item.Name) \(year)"
        }
        return item.Name
    }

    // MARK: - Concurrent Multi-Source Search

    func searchSubtitles(
        for item: EmbyItem,
        rawSourceFileName: String?,
        targetDurationSeconds: Double,
        customQuery: String?,
        emby: EmbyService
    ) async -> [OnlineSubtitleCandidate] {
        let trimmedCustom = customQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultQ = Self.defaultQuery(for: item)
        let isDefaultSearch = trimmedCustom.isEmpty || trimmedCustom.caseInsensitiveCompare(defaultQ) == .orderedSame

        // Fetch parent Series metadata if this is an episode so we get Series IMDb ID + English OriginalTitle!
        var parentSeries: EmbyItem? = nil
        if item.isEpisode, let seriesId = item.SeriesId, !seriesId.isEmpty {
            parentSeries = await emby.fetchItemDetail(itemId: seriesId)
        }

        // Build deduplicated Thunder keyword queries
        var thunderQueries: [String] = []
        func appendQuery(_ q: String?) {
            guard let q = q?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else { return }
            if !thunderQueries.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) {
                thunderQueries.append(q)
            }
        }

        if !isDefaultSearch {
            appendQuery(trimmedCustom)
        } else {
            appendQuery(rawSourceFileName)
            appendQuery(Self.defaultQuery(for: item, parentSeries: parentSeries))
            if item.isEpisode {
                if let origSeries = parentSeries?.OriginalTitle, !origSeries.isEmpty {
                    if let s = item.ParentIndexNumber, let e = item.IndexNumber {
                        appendQuery(String(format: "%@ S%02dE%02d", origSeries, s, e))
                    } else {
                        appendQuery(origSeries)
                    }
                }
            } else if let orig = item.OriginalTitle, !orig.isEmpty {
                if let y = item.ProductionYear {
                    appendQuery("\(orig) \(y)")
                } else {
                    appendQuery(orig)
                }
            }
        }

        let seasonEpTag: String? = {
            if !isDefaultSearch {
                return Self.extractSeasonEpisodeCode(from: trimmedCustom)
            }
            if item.isEpisode, let s = item.ParentIndexNumber, let e = item.IndexNumber {
                return String(format: "S%02dE%02d", s, e)
            }
            return nil
        }()

        let capturedAssrtToken = assrtToken
        let finalThunderQueries = Array(thunderQueries.prefix(3))
        let resolvedParentSeries = parentSeries
        let primaryTextQuery = !isDefaultSearch ? trimmedCustom : Self.defaultQuery(for: item, parentSeries: resolvedParentSeries)
        let mediaSourceId = item.MediaSources?.first?.Id

        async let thunderTask = fetchThunderCandidates(
            queries: finalThunderQueries,
            targetDuration: targetDurationSeconds,
            expectedSeasonEp: seasonEpTag
        )
        async let openSubTask = fetchOpenSubtitlesCandidates(
            item: item,
            parentSeries: resolvedParentSeries,
            customQuery: isDefaultSearch ? nil : trimmedCustom,
            expectedSeasonEp: seasonEpTag
        )
        async let assrtTask = fetchAssrtCandidates(
            query: primaryTextQuery,
            token: capturedAssrtToken,
            expectedSeasonEp: seasonEpTag
        )
        async let embyRemoteTask: [OnlineSubtitleCandidate] = isDefaultSearch
            ? fetchEmbyServerCandidates(itemId: item.Id, mediaSourceId: mediaSourceId, emby: emby)
            : []

        let (thunderRes, openSubRes, assrtRes, embyRes) = await (thunderTask, openSubTask, assrtTask, embyRemoteTask)

        var seenKeys = Set<String>()
        var merged: [OnlineSubtitleCandidate] = []
        for c in (thunderRes + openSubRes + assrtRes + embyRes) {
            if seenKeys.insert(c.id).inserted {
                merged.append(c)
            }
        }

        return merged.sorted { lhs, rhs in
            if lhs.relevanceScore != rhs.relevanceScore {
                return lhs.relevanceScore > rhs.relevanceScore
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    // MARK: - Provider 1: Thunder Cloud Subtitle Oracle (Zero-Config, Rich Chinese SRT/ASS + Runtime Match)

    private struct ThunderResponse: Decodable {
        struct Entry: Decodable {
            let cid: String?
            let url: String?
            let ext: String?
            let name: String?
            let simple_name: String?
            let duration: Double?
            let languages: [String]?
        }
        let code: Int?
        let data: [Entry]?
    }

    private func fetchThunderCandidates(
        queries: [String],
        targetDuration: Double,
        expectedSeasonEp: String?
    ) async -> [OnlineSubtitleCandidate] {
        guard !queries.isEmpty else { return [] }
        let session = urlSession

        return await withTaskGroup(of: [OnlineSubtitleCandidate].self) { group in
            for (qIdx, q) in queries.enumerated() {
                group.addTask {
                    var comps = URLComponents(string: "https://api-shoulei-ssl.xunlei.com/oracle/subtitle")
                    comps?.queryItems = [URLQueryItem(name: "name", value: q)]
                    guard let url = comps?.url else {
                        return []
                    }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 7.5
                    req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
                    guard let (data, res) = try? await session.data(for: req),
                          let http = res as? HTTPURLResponse,
                          (200...299).contains(http.statusCode),
                          let parsed = try? JSONDecoder().decode(ThunderResponse.self, from: data),
                          let entries = parsed.data else {
                        return []
                    }

                    var out: [OnlineSubtitleCandidate] = []
                    for entry in entries.prefix(32) {
                        guard let dlURL = entry.url, dlURL.lowercased().hasPrefix("http"),
                              let rawName = entry.name, !rawName.isEmpty else { continue }

                        let cleanTitle = Self.cleanSubtitleDisplayName(rawName)
                        if let expectedSE = expectedSeasonEp,
                           let foundSE = Self.extractSeasonEpisodeCode(from: cleanTitle),
                           foundSE.caseInsensitiveCompare(expectedSE) != .orderedSame {
                            // Filter out wrong episode numbers (e.g. S01E02 when searching S01E01)
                            continue
                        }

                        let ext = Self.normalizedFormat(entry.ext ?? URL(fileURLWithPath: rawName).pathExtension)
                        let (langBadge, langCode) = Self.classifyThunderLanguage(languages: entry.languages ?? [], title: cleanTitle)
                        let durSec: Double? = {
                            guard let d = entry.duration, d > 10_000 else { return nil }
                            return d / 1000.0
                        }()
                        let isDurMatch: Bool = {
                            guard targetDuration > 60, let durSec else { return false }
                            return abs(durSec - targetDuration) <= 28.0
                        }()

                        var score = (qIdx == 0 ? 72 : 60)
                        score += Self.languagePriorityBonus(langBadge)
                        if isDurMatch { score += 32 }
                        if ext == "ass" || ext == "ssa" { score += 6 }
                        if let expectedSE = expectedSeasonEp,
                           cleanTitle.localizedCaseInsensitiveContains(expectedSE) {
                            score += 18
                        }
                        let suspectedFrag = Self.looksLikeSplitFragmentFilename(cleanTitle)
                        if suspectedFrag {
                            score -= 40
                        }

                        let uniqueKey = "xl-\(entry.cid ?? dlURL)"
                        out.append(OnlineSubtitleCandidate(
                            id: uniqueKey,
                            title: cleanTitle,
                            providerBadge: "云端匹配",
                            languageBadge: langBadge,
                            langCode: langCode,
                            formatExt: ext,
                            durationSeconds: durSec,
                            isDurationMatch: isDurMatch && !suspectedFrag,
                            isSuspectedFragment: suspectedFrag,
                            relevanceScore: score,
                            delivery: .directURL(dlURL)
                        ))
                    }
                    return out
                }
            }

            var combined: [OnlineSubtitleCandidate] = []
            for await batch in group {
                combined.append(contentsOf: batch)
            }
            return combined
        }
    }

    // MARK: - Provider 2: OpenSubtitles v3 (Zero-Config via IMDb ID + Cinemeta Fallback)

    private struct OpenSubV3Response: Decodable {
        struct Entry: Decodable {
            let id: String?
            let url: String?
            let lang: String?
            let subtitleFileName: String?
            let movieReleaseName: String?
        }
        let subtitles: [Entry]?
    }

    private struct CinemetaCatalogResponse: Decodable {
        struct Meta: Decodable {
            let id: String?
            let name: String?
        }
        let metas: [Meta]?
    }

    private func fetchOpenSubtitlesCandidates(
        item: EmbyItem,
        parentSeries: EmbyItem?,
        customQuery: String?,
        expectedSeasonEp: String?
    ) async -> [OnlineSubtitleCandidate] {
        let session = urlSession
        var routeType = item.isEpisode ? "series" : "movie"
        var seasonNum = item.ParentIndexNumber ?? 1
        var episodeNum = item.IndexNumber ?? 1
        var imdbId: String? = item.isEpisode ? (parentSeries?.imdbId ?? item.imdbId) : item.imdbId

        if let customQuery, !customQuery.isEmpty {
            imdbId = nil
            if let (s, e) = Self.extractSeasonEpisodeNumbers(from: customQuery) {
                routeType = "series"
                seasonNum = s
                episodeNum = e
            }
            let stripped = customQuery
                .replacingOccurrences(of: "(?i)S\\d{1,2}E\\d{1,3}", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                imdbId = await resolveImdbViaCinemeta(query: stripped, mediaType: routeType)
            }
        } else if imdbId == nil {
            let lookupTitle: String = {
                if item.isEpisode {
                    return parentSeries?.OriginalTitle ?? item.SeriesName ?? item.Name
                }
                return item.OriginalTitle ?? item.Name
            }()
            imdbId = await resolveImdbViaCinemeta(query: lookupTitle, mediaType: routeType)
        }

        guard let imdbId, imdbId.hasPrefix("tt") else { return [] }

        let resourceSpec = (routeType == "series") ? "\(imdbId):\(seasonNum):\(episodeNum)" : imdbId
        guard let encodedSpec = resourceSpec.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://opensubtitles-v3.strem.io/subtitles/\(routeType)/\(encodedSpec).json") else {
            return []
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 7.5
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        guard let (data, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let parsed = try? JSONDecoder().decode(OpenSubV3Response.self, from: data),
              let subs = parsed.subtitles else {
            return []
        }

        // Keep relevant languages (Chinese simplified/traditional/bilingual + English + Japanese/Korean) so list stays focused
        let allowedLangs: Set<String> = ["zhe", "zho", "chi", "zh", "zht", "eng", "jpn", "kor"]
        var out: [OnlineSubtitleCandidate] = []
        for sub in subs {
            let rawLang = (sub.lang ?? "").lowercased()
            guard allowedLangs.contains(rawLang),
                  let dlURL = sub.url, dlURL.lowercased().hasPrefix("http") else { continue }

            let rawName = sub.subtitleFileName ?? sub.movieReleaseName ?? "OpenSubtitles_\(sub.id ?? "")"
            let cleanTitle = Self.cleanSubtitleDisplayName(rawName)
            let ext = Self.normalizedFormat(URL(fileURLWithPath: rawName).pathExtension)
            let (langBadge, langCode) = Self.classifyISOLanguage(rawLang, title: cleanTitle)

            var score = 66 + Self.languagePriorityBonus(langBadge)
            if let expectedSE = expectedSeasonEp,
               cleanTitle.localizedCaseInsensitiveContains(expectedSE) {
                score += 14
            }

            out.append(OnlineSubtitleCandidate(
                id: "os-\(sub.id ?? dlURL)",
                title: cleanTitle,
                providerBadge: "OpenSubtitles",
                languageBadge: langBadge,
                langCode: langCode,
                formatExt: ext,
                durationSeconds: nil,
                isDurationMatch: false,
                isSuspectedFragment: false,
                relevanceScore: score,
                delivery: .directURL(dlURL)
            ))
        }
        return out
    }

    private func resolveImdbViaCinemeta(query: String, mediaType: String) async -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://v3-cinemeta.strem.io/catalog/\(mediaType)/top/search=\(encoded).json") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        guard let (data, res) = try? await urlSession.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let parsed = try? JSONDecoder().decode(CinemetaCatalogResponse.self, from: data),
              let firstId = parsed.metas?.first?.id,
              firstId.hasPrefix("tt") else {
            return nil
        }
        return firstId
    }

    // MARK: - Provider 3: Optional Assrt (伪射手网) API

    private struct AssrtSearchResponse: Decodable {
        struct SubWrapper: Decodable {
            struct SubItem: Decodable {
                struct LangInfo: Decodable {
                    let desc: String?
                }
                let id: Int?
                let native_name: String?
                let videoname: String?
                let subtype: String?
                let lang: LangInfo?
            }
            let subs: [SubItem]?
        }
        let status: Int?
        let sub: SubWrapper?
    }

    private struct AssrtDetailResponse: Decodable {
        struct SubWrapper: Decodable {
            struct SubDetail: Decodable {
                struct FileEntry: Decodable {
                    let f: String?
                    let url: String?
                }
                let url: String?
                let filelist: [FileEntry]?
            }
            let subs: [SubDetail]?
        }
        let status: Int?
        let sub: SubWrapper?
    }

    private func fetchAssrtCandidates(
        query: String,
        token: String,
        expectedSeasonEp: String?
    ) async -> [OnlineSubtitleCandidate] {
        guard !token.isEmpty, !query.isEmpty else { return [] }
        var comps = URLComponents(string: "https://api.assrt.net/v1/sub/search")
        comps?.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "cnt", value: "15"),
            URLQueryItem(name: "no_muxer", value: "1")
        ]
        guard let url = comps?.url else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 7.5
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        guard let (data, res) = try? await urlSession.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let parsed = try? JSONDecoder().decode(AssrtSearchResponse.self, from: data),
              parsed.status == 0,
              let subs = parsed.sub?.subs else {
            return []
        }

        var out: [OnlineSubtitleCandidate] = []
        for s in subs {
            guard let subId = s.id else { continue }
            let rawName = (s.videoname?.isEmpty == false ? s.videoname! : s.native_name) ?? "Assrt_\(subId)"
            let cleanTitle = Self.cleanSubtitleDisplayName(rawName)
            let langDesc = s.lang?.desc ?? ""
            let (langBadge, langCode) = Self.classifyThunderLanguage(languages: [langDesc], title: cleanTitle)
            let ext = Self.normalizedFormat(s.subtype ?? "ass")

            var score = 74 + Self.languagePriorityBonus(langBadge)
            if let expectedSE = expectedSeasonEp,
               cleanTitle.localizedCaseInsensitiveContains(expectedSE) {
                score += 15
            }

            out.append(OnlineSubtitleCandidate(
                id: "assrt-\(subId)",
                title: cleanTitle,
                providerBadge: "射手网",
                languageBadge: langBadge,
                langCode: langCode,
                formatExt: ext,
                durationSeconds: nil,
                isDurationMatch: false,
                isSuspectedFragment: false,
                relevanceScore: score,
                delivery: .assrtSubId(subId)
            ))
        }
        return out
    }

    // MARK: - Provider 4: Emby Server Remote Subtitle Search

    private func fetchEmbyServerCandidates(
        itemId: String,
        mediaSourceId: String?,
        emby: EmbyService
    ) async -> [OnlineSubtitleCandidate] {
        async let chiTask = emby.searchServerRemoteSubtitles(itemId: itemId, language: "chi", mediaSourceId: mediaSourceId)
        async let engTask = emby.searchServerRemoteSubtitles(itemId: itemId, language: "eng", mediaSourceId: mediaSourceId)
        let (chiList, engList) = await (chiTask, engTask)

        var out: [OnlineSubtitleCandidate] = []
        for r in (chiList + engList).prefix(20) {
            let cleanTitle = Self.cleanSubtitleDisplayName(r.Name)
            let ext = Self.normalizedFormat(r.Format ?? "srt")
            let (langBadge, langCode) = Self.classifyISOLanguage(r.ThreeLetterISOLanguageName ?? "chi", title: cleanTitle)
            var score = 70 + Self.languagePriorityBonus(langBadge)
            if r.IsHashMatch == true { score += 28 }

            out.append(OnlineSubtitleCandidate(
                id: "emby-\(r.Id)",
                title: cleanTitle,
                providerBadge: r.ProviderName.map { "服务端·\($0)" } ?? "服务端",
                languageBadge: langBadge,
                langCode: langCode,
                formatExt: ext,
                durationSeconds: nil,
                isDurationMatch: r.IsHashMatch == true,
                isSuspectedFragment: false,
                relevanceScore: score,
                delivery: .embyServerRemote(subtitleId: r.Id)
            ))
        }
        return out
    }

    // MARK: - Download, Archive Unpack, UTF-8 Transcoding & Per-Item Persistence

    func downloadAndSaveSubtitle(
        candidate: OnlineSubtitleCandidate,
        for item: EmbyItem,
        targetDurationSeconds: Double = 0,
        emby: EmbyService
    ) async throws -> (saved: SavedLocalSubtitle, localURL: URL, utf8Content: String, qualityWarning: String?) {
        switch candidate.delivery {
        case .directURL(let urlString):
            guard let url = URL(string: urlString) else {
                throw NSError(domain: "LutraSubtitle", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的字幕下载地址"])
            }
            let (rawBytes, suggestedExt) = try await fetchSubtitleBytes(from: url, fallbackExt: candidate.formatExt)
            return try persistSubtitleBytes(
                rawBytes,
                ext: suggestedExt,
                candidate: candidate,
                itemId: item.Id,
                targetDurationSeconds: targetDurationSeconds
            )

        case .assrtSubId(let subId):
            let token = assrtToken
            guard !token.isEmpty else {
                throw NSError(domain: "LutraSubtitle", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先配置伪射手网 API Token"])
            }
            var comps = URLComponents(string: "https://api.assrt.net/v1/sub/detail")
            comps?.queryItems = [
                URLQueryItem(name: "token", value: token),
                URLQueryItem(name: "id", value: String(subId))
            ]
            guard let detailURL = comps?.url else {
                throw NSError(domain: "LutraSubtitle", code: -3, userInfo: [NSLocalizedDescriptionKey: "无法请求射手网字幕详情"])
            }
            var req = URLRequest(url: detailURL)
            req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
            let (detailData, _) = try await urlSession.data(for: req)
            let detail = try JSONDecoder().decode(AssrtDetailResponse.self, from: detailData)
            let subDetail = detail.sub?.subs?.first

            // Prefer direct .ass/.srt entry inside filelist if available
            if let fileEntries = subDetail?.filelist,
               let bestEntry = fileEntries.first(where: {
                   let lower = ($0.f ?? "").lowercased()
                   return lower.hasSuffix(".ass") || lower.hasSuffix(".srt") || lower.hasSuffix(".ssa") || lower.hasSuffix(".vtt")
               }),
               let directStr = bestEntry.url,
               let directURL = URL(string: directStr) {
                let ext = Self.normalizedFormat(URL(fileURLWithPath: bestEntry.f ?? "").pathExtension)
                let (rawBytes, finalExt) = try await fetchSubtitleBytes(from: directURL, fallbackExt: ext)
                return try persistSubtitleBytes(rawBytes, ext: finalExt, candidate: candidate, itemId: item.Id, targetDurationSeconds: targetDurationSeconds)
            }

            if let archiveStr = subDetail?.url, let archiveURL = URL(string: archiveStr) {
                let (rawBytes, finalExt) = try await fetchSubtitleBytes(from: archiveURL, fallbackExt: candidate.formatExt)
                return try persistSubtitleBytes(rawBytes, ext: finalExt, candidate: candidate, itemId: item.Id, targetDurationSeconds: targetDurationSeconds)
            }
            throw NSError(domain: "LutraSubtitle", code: -4, userInfo: [NSLocalizedDescriptionKey: "未找到可下载的字幕文件链接"])

        case .embyServerRemote(let subtitleId):
            let beforeDetail = await emby.fetchItemDetail(itemId: item.Id)
            let existingIndices = Set((beforeDetail?.MediaSources?.first?.MediaStreams ?? []).map(\.Index))
            let ok = await emby.downloadServerRemoteSubtitle(itemId: item.Id, subtitleId: subtitleId)
            guard ok else {
                throw NSError(domain: "LutraSubtitle", code: -5, userInfo: [NSLocalizedDescriptionKey: "服务端下载远程字幕失败"])
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if let refreshed = await emby.fetchItemDetail(itemId: item.Id),
               let ms = refreshed.MediaSources?.first,
               let streams = ms.MediaStreams {
                let targetSub = streams.first(where: { $0.Type == "Subtitle" && !existingIndices.contains($0.Index) })
                    ?? streams.last(where: { $0.Type == "Subtitle" && $0.IsExternal == true })
                if let sub = targetSub,
                   let streamURL = emby.externalSubtitleURL(itemId: item.Id, mediaSourceId: ms.Id, stream: sub) {
                    let (rawBytes, finalExt) = try await fetchSubtitleBytes(from: streamURL, fallbackExt: candidate.formatExt)
                    return try persistSubtitleBytes(rawBytes, ext: finalExt, candidate: candidate, itemId: item.Id, targetDurationSeconds: targetDurationSeconds)
                }
            }
            throw NSError(domain: "LutraSubtitle", code: -6, userInfo: [NSLocalizedDescriptionKey: "服务端已保存字幕，但未能读取字幕流"])
        }
    }

    private func fetchSubtitleBytes(from url: URL, fallbackExt: String) async throws -> (Data, String) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 14
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let (data, res) = try await urlSession.data(for: req)
        if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "LutraSubtitle", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "下载字幕失败（HTTP \(http.statusCode)）"])
        }
        guard data.count > 16 else {
            throw NSError(domain: "LutraSubtitle", code: -7, userInfo: [NSLocalizedDescriptionKey: "下载到的字幕内容为空"])
        }
        guard data.count <= 15 * 1024 * 1024 else {
            throw NSError(domain: "LutraSubtitle", code: -8, userInfo: [NSLocalizedDescriptionKey: "字幕文件体积超出安全上限"])
        }

        // Automatically unpack ZIP archives (PK\x03\x04) using macOS built-in /usr/bin/ditto
        if data.count > 4, data[0] == 0x50, data[1] == 0x4B, data[2] == 0x03, data[3] == 0x04 {
            if let unpacked = Self.extractSubtitleFromZipData(data) {
                return unpacked
            }
        }

        return (data, fallbackExt)
    }

    private func persistSubtitleBytes(
        _ rawData: Data,
        ext: String,
        candidate: OnlineSubtitleCandidate,
        itemId: String,
        targetDurationSeconds: Double
    ) throws -> (saved: SavedLocalSubtitle, localURL: URL, utf8Content: String, qualityWarning: String?) {
        guard let utf8String = Self.decodeSubtitleBytesToUTF8(rawData),
              !utf8String.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "LutraSubtitle", code: -8, userInfo: [NSLocalizedDescriptionKey: "无法解析字幕文本编码"])
        }

        // Non-blocking quality inspection to flag incomplete crowd fragments (e.g. starting at 50:56)
        let coverage = SubtitleParser.inspectTimelineCoverage(utf8String)
        let warning: String? = {
            if coverage.cueCount == 0 {
                return "该字幕未检出有效时间轴对白，建议换选其他条目"
            }
            if targetDurationSeconds > 300,
               let firstSec = coverage.firstStartSeconds,
               firstSec > targetDurationSeconds * 0.35,
               coverage.cueCount < 160 {
                let m = Int(firstSec) / 60
                let s = Int(firstSec) % 60
                return String(format: "提示：该字幕首句始于 %02d:%02d（共 %d 句），疑似残缺分段稿", m, s, coverage.cueCount)
            }
            return nil
        }()

        // Detect actual format from content so .ass disguised as .srt gets proper ASS handling in libmpv!
        let actualExt: String = {
            if utf8String.contains("[Script Info]") || utf8String.contains("\nDialogue:") {
                return "ass"
            }
            if utf8String.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("WEBVTT") {
                return "vtt"
            }
            return Self.normalizedFormat(ext)
        }()

        let itemDir = directoryForItem(itemId)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        let digest = SHA256.hash(data: Data(candidate.id.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let fileName = "sub_\(digest).\(actualExt)"
        let fileURL = itemDir.appendingPathComponent(fileName)
        try Data(utf8String.utf8).write(to: fileURL, options: .atomic)

        let shortTitle = Self.compactMenuTitle(from: candidate.title, badge: candidate.languageBadge, ext: actualExt)
        let entry = SavedLocalSubtitle(
            id: candidate.id,
            displayTitle: shortTitle,
            languageBadge: candidate.languageBadge,
            langCode: candidate.langCode,
            formatExt: actualExt,
            fileName: fileName,
            savedAt: Date(),
            isSelectedDefault: true
        )

        var list = savedSubtitles(for: itemId).map { existing -> SavedLocalSubtitle in
            var copy = existing
            copy.isSelectedDefault = false
            return copy
        }
        let removed = list.filter { ($0.id == entry.id || $0.fileName == entry.fileName) && $0.fileName != entry.fileName }
        for old in removed {
            try? FileManager.default.removeItem(at: itemDir.appendingPathComponent(old.fileName))
        }
        list.removeAll { $0.id == entry.id || $0.fileName == entry.fileName }
        list.insert(entry, at: 0)
        saveManifest(list, for: itemId)
        revision &+= 1

        return (entry, fileURL, utf8String, warning)
    }

    // MARK: - Saved Subtitles Lookup & Selection Persistence

    func savedSubtitles(for itemId: String) -> [SavedLocalSubtitle] {
        let itemDir = directoryForItem(itemId)
        let manifestURL = itemDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([SavedLocalSubtitle].self, from: data) else {
            return []
        }
        return decoded.filter {
            let safeName = ($0.fileName as NSString).lastPathComponent
            return safeName == $0.fileName && !$0.fileName.isEmpty &&
                FileManager.default.fileExists(atPath: itemDir.appendingPathComponent(safeName).path)
        }
    }

    func localFileURL(for saved: SavedLocalSubtitle, itemId: String) -> URL {
        directoryForItem(itemId).appendingPathComponent(saved.fileName)
    }

    func markSelectedSavedSubtitle(id: String?, for itemId: String) {
        var list = savedSubtitles(for: itemId)
        guard !list.isEmpty else { return }
        for i in list.indices {
            list[i].isSelectedDefault = (list[i].id == id)
        }
        saveManifest(list, for: itemId)
        revision &+= 1
    }

    func diskUsageBytes() -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total = 0
        for case let fileURL as URL in enumerator {
            if let sz = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += sz
            }
        }
        return total
    }

    func clearAllDownloadedSubtitles() {
        try? FileManager.default.removeItem(at: rootDirectory)
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        revision &+= 1
    }

    private func directoryForItem(_ itemId: String) -> URL {
        let safe = itemId.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        return rootDirectory.appendingPathComponent(safe.isEmpty ? "default" : safe, isDirectory: true)
    }

    private func saveManifest(_ list: [SavedLocalSubtitle], for itemId: String) {
        let manifestURL = directoryForItem(itemId).appendingPathComponent("manifest.json")
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    // MARK: - Local Subtitle File UTF-8 Transcoding Helper (Prevents GBK Garbled Text on Local Mounts Too!)

    nonisolated static func normalizeLocalSubtitleFileToUTF8(sourceURL: URL) -> URL {
        guard let raw = try? Data(contentsOf: sourceURL),
              let utf8 = decodeSubtitleBytesToUTF8(raw) else {
            return sourceURL
        }
        if String(data: raw, encoding: .utf8) != nil {
            return sourceURL
        }
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("LutraUTF8Subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let pathHash = SHA256.hash(data: Data(sourceURL.path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let outURL = tmpDir.appendingPathComponent("\(pathHash)_\(sourceURL.lastPathComponent)")
        if (try? Data(utf8.utf8).write(to: outURL, options: .atomic)) != nil {
            return outURL
        }
        return sourceURL
    }

    // MARK: - Bulletproof Character Encoding Detection (UTF-8 / UTF-16 / GB18030 / Big5 / Latin1)

    nonisolated static func decodeSubtitleBytesToUTF8(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]),
           let str = String(data: data.dropFirst(3), encoding: .utf8) {
            return str
        }
        if data.starts(with: [0xFF, 0xFE]),
           let str = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) {
            return str
        }
        if data.starts(with: [0xFE, 0xFF]),
           let str = String(data: data.dropFirst(2), encoding: .utf16BigEndian) {
            return str
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5_HKSCS_1999.rawValue)
            )
        )

        // Let Foundation's statistical encoding detector distinguish GB18030 vs Big5 first.
        var converted: NSString?
        let detected = NSString.stringEncoding(
            for: data,
            encodingOptions: [
                .suggestedEncodingsKey: [gb18030.rawValue, big5.rawValue, String.Encoding.windowsCP1252.rawValue],
                .useOnlySuggestedEncodingsKey: true
            ],
            convertedString: &converted,
            usedLossyConversion: nil
        )
        if detected != 0, let detectedStr = converted as String? {
            return detectedStr
        }

        let gbStr = String(data: data, encoding: gb18030)
        let big5Str = String(data: data, encoding: big5)
        if let g = gbStr, let b = big5Str {
            let commonTraditional: Set<Character> = ["這", "個", "們", "說", "為", "來", "對", "會", "裡", "麼", "沒", "過", "點", "嗎", "還", "時", "當", "經", "從", "給"]
            let commonSimplified: Set<Character> = ["这", "个", "们", "说", "为", "来", "对", "会", "里", "么", "没", "过", "点", "吗", "还", "时", "当", "经", "从", "给"]
            let bScore = b.prefix(4000).reduce(0) { $0 + (commonTraditional.contains($1) ? 1 : 0) }
            let gScore = g.prefix(4000).reduce(0) { $0 + (commonSimplified.contains($1) ? 1 : 0) }
            return bScore > gScore ? b : g
        }
        if let gbStr { return gbStr }
        if let big5Str { return big5Str }

        if let win = String(data: data, encoding: .windowsCP1252) {
            return win
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private nonisolated static func extractSubtitleFromZipData(_ zipData: Data) -> (Data, String)? {
        #if canImport(ZIPFoundation)
        guard let archive = try? Archive(data: zipData, accessMode: .read) else { return nil }
        var candidates: [Entry] = []
        var totalUncompressed: UInt64 = 0
        let maxTotalBytes: UInt64 = 20 * 1024 * 1024
        for entry in archive {
            guard entry.type == .file else { continue }
            let path = entry.path
            if path.contains("..") || path.hasPrefix("/") { continue }
            totalUncompressed &+= entry.uncompressedSize
            if totalUncompressed > maxTotalBytes { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            if ["ass", "ssa", "srt", "vtt"].contains(ext) {
                candidates.append(entry)
            }
        }
        candidates.sort { a, b in
            let aExt = (a.path as NSString).pathExtension.lowercased()
            let bExt = (b.path as NSString).pathExtension.lowercased()
            let aAss = ["ass", "ssa"].contains(aExt)
            let bAss = ["ass", "ssa"].contains(bExt)
            if aAss != bAss { return aAss }
            return a.path.count < b.path.count
        }
        guard let chosen = candidates.first, chosen.uncompressedSize <= 10 * 1024 * 1024 else { return nil }
        var outData = Data()
        guard (try? archive.extract(chosen, consumer: { chunk in
            if outData.count + chunk.count <= 10 * 1024 * 1024 {
                outData.append(chunk)
            }
        })) != nil, !outData.isEmpty else { return nil }
        return (outData, normalizedFormat((chosen.path as NSString).pathExtension))
        #elseif os(macOS)
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("lutra_zip_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: workDir) }
        guard (try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)) != nil else { return nil }

        let zipPath = workDir.appendingPathComponent("archive.zip")
        guard (try? zipData.write(to: zipPath)) != nil else { return nil }

        let unpackDir = workDir.appendingPathComponent("out", isDirectory: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipPath.path, unpackDir.path]
        guard (try? proc.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(8.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }

        let rootPrefix = unpackDir.resolvingSymlinksInPath().path + "/"
        guard let enumerator = fm.enumerator(at: unpackDir, includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey]) else { return nil }
        var candidates: [URL] = []
        var totalExtractedBytes = 0
        let maxTotalBytes = 20 * 1024 * 1024
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey])
            if vals?.isSymbolicLink == true { continue }
            guard vals?.isRegularFile == true else { continue }
            let resolvedPath = fileURL.resolvingSymlinksInPath().path
            guard resolvedPath.hasPrefix(rootPrefix) else { continue }
            totalExtractedBytes += vals?.fileSize ?? 0
            if totalExtractedBytes > maxTotalBytes { return nil }
            let ext = fileURL.pathExtension.lowercased()
            if ["ass", "ssa", "srt", "vtt"].contains(ext) {
                candidates.append(fileURL)
            }
        }
        candidates.sort { a, b in
            let aAss = ["ass", "ssa"].contains(a.pathExtension.lowercased())
            let bAss = ["ass", "ssa"].contains(b.pathExtension.lowercased())
            if aAss != bAss { return aAss }
            return a.lastPathComponent.count < b.lastPathComponent.count
        }
        guard let chosen = candidates.first,
              chosen.resolvingSymlinksInPath().path.hasPrefix(rootPrefix),
              let bytes = try? Data(contentsOf: chosen),
              bytes.count <= 10 * 1024 * 1024 else { return nil }
        return (bytes, normalizedFormat(chosen.pathExtension))
        #else
        return nil
        #endif
    }

    // MARK: - Formatting & Classification Helpers

    private nonisolated static func normalizedFormat(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        if ["ass", "ssa", "srt", "vtt"].contains(lower) { return lower }
        if lower == "subrip" { return "srt" }
        if lower == "webvtt" { return "vtt" }
        return "srt"
    }

    private nonisolated static func cleanSubtitleDisplayName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for ext in [".srt.ass", ".ass.srt", ".srt", ".ass", ".ssa", ".vtt"] {
            if s.lowercased().hasSuffix(ext) {
                s = String(s.dropLast(ext.count))
                break
            }
        }
        return s.isEmpty ? raw : s
    }

    private nonisolated static func compactMenuTitle(from cleanName: String, badge: String, ext: String) -> String {
        let trimmed = cleanName.count > 42 ? String(cleanName.prefix(40)) + "…" : cleanName
        return "外搜 · \(badge) · \(trimmed) (\(ext.uppercased()))"
    }

    private nonisolated static func classifyThunderLanguage(languages: [String], title: String) -> (String, String) {
        let langPart = languages.joined(separator: " ").lowercased()
        let joined = (langPart + " " + title).lowercased()
        if joined.contains("双语") || joined.contains("中英") || joined.contains("chs&eng") || joined.contains("cht&eng") ||
            joined.contains("yyets") || joined.contains("人人") ||
            (joined.contains("简") && joined.contains("英")) || (joined.contains("繁") && joined.contains("英")) {
            return ("双语", "chi")
        }
        if joined.contains("繁") || joined.contains("cht") || joined.contains("big5") || joined.contains("正體") {
            return ("繁体", "zht")
        }
        if joined.contains("简") || joined.contains("chs") || joined.contains("chinese") || joined.contains("chi") ||
            joined.contains("中文") || joined.contains("中字") {
            return ("简体", "chi")
        }
        if joined.contains("英") || joined.contains("eng") {
            return ("英文", "eng")
        }
        // If provider language tags are empty and filename is purely ASCII release tags without CJK characters, avoid false "中文" label
        let hasCJK = title.unicodeScalars.contains { ($0.value >= 0x4E00 && $0.value <= 0x9FFF) }
        if langPart.isEmpty && !hasCJK {
            return ("英文", "eng")
        }
        return ("中文", "chi")
    }

    private nonisolated static func looksLikeSplitFragmentFilename(_ title: String) -> Bool {
        // Crowd split tasks often end with group+segment digit like `-AVS9`, `-LOL3`, `part2`, `分段`
        if title.contains("分段") { return true }
        return title.range(
            of: "(?i)(?:-(?:AVS|SVA|DIMENSION|LOL|KILLERS|FLEET)\\d{1,2}|[._\\- ]part\\s*\\d{1,2})$",
            options: .regularExpression
        ) != nil
    }

    private nonisolated static func classifyISOLanguage(_ iso: String, title: String) -> (String, String) {
        let code = iso.lowercased()
        let lowerTitle = title.lowercased()
        if code == "zhe" || lowerTitle.contains("双语") || lowerTitle.contains("中英") || lowerTitle.contains("bilingual") {
            return ("双语", "chi")
        }
        if code == "zht" || lowerTitle.contains("繁体") || lowerTitle.contains("cht") {
            return ("繁体", "zht")
        }
        if ["zho", "chi", "zh", "chs"].contains(code) {
            return ("简体", "chi")
        }
        if ["eng", "en"].contains(code) {
            return ("英文", "eng")
        }
        if ["jpn", "ja"].contains(code) {
            return ("日文", "jpn")
        }
        if ["kor", "ko"].contains(code) {
            return ("韩文", "kor")
        }
        return (iso.uppercased(), code)
    }

    private nonisolated static func languagePriorityBonus(_ badge: String) -> Int {
        switch badge {
        case "双语": return 26
        case "简体": return 24
        case "中文": return 20
        case "繁体": return 16
        case "英文": return 6
        default: return 0
        }
    }

    private nonisolated static func extractSeasonEpisodeCode(from text: String) -> String? {
        guard let (s, e) = extractSeasonEpisodeNumbers(from: text) else { return nil }
        return String(format: "S%02dE%02d", s, e)
    }

    private nonisolated static func extractSeasonEpisodeNumbers(from text: String) -> (Int, Int)? {
        guard let regex = try? NSRegularExpression(pattern: "(?i)S(\\d{1,2})\\s*E(\\d{1,3})") else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3,
              let s = Int(ns.substring(with: match.range(at: 1))),
              let e = Int(ns.substring(with: match.range(at: 2))) else {
            return nil
        }
        return (s, e)
    }
}

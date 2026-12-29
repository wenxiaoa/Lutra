import CryptoKit
import CoreFoundation
import Foundation
#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

// MARK: - Temp UTF-8 Cache Pruning, Encoding Detection, ZIP Unpacking & Classification Helpers

extension OnlineSubtitleService {
    nonisolated private static let seasonEpisodeRegex = try? NSRegularExpression(pattern: "(?i)S(\\d{1,2})\\s*E(\\d{1,3})")
    nonisolated private static let splitFragmentRegex = try? NSRegularExpression(pattern: "(?i)(?:-(?:AVS|SVA|DIMENSION|LOL|KILLERS|FLEET)\\d{1,2}|[._\\- ]part\\s*\\d{1,2})$")

    nonisolated static func pruneTempUTF8Cache(
        at rootDir: URL,
        maxAgeSeconds: TimeInterval = 7 * 86_400,
        maxTotalBytes: Int = 20 * 1024 * 1024
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDir.path),
              let enumerator = fm.enumerator(
                  at: rootDir,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else { return }

        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        var survivors: [(url: URL, size: Int, mtime: Date)] = []
        var totalBytes = 0

        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let mtime = vals.contentModificationDate ?? .distantPast
            let size = vals.fileSize ?? 0
            if mtime < cutoff {
                try? fm.removeItem(at: fileURL)
            } else {
                survivors.append((url: fileURL, size: size, mtime: mtime))
                totalBytes += size
            }
        }

        if totalBytes > maxTotalBytes {
            survivors.sort { $0.mtime < $1.mtime }
            for entry in survivors where totalBytes > maxTotalBytes {
                try? fm.removeItem(at: entry.url)
                totalBytes -= entry.size
            }
        }
    }

    // MARK: - Local Subtitle File UTF-8 Transcoding Helper (Profile-Isolated)

    func normalizeLocalSubtitleFileToUTF8(sourceURL: URL, profileID: String?) -> URL {
        guard let profileID, !profileID.isEmpty else {
            return sourceURL
        }
        return Self.normalizeLocalSubtitleFileToUTF8(
            sourceURL: sourceURL,
            profileID: profileID,
            tempRoot: tempUTF8RootDirectory
        )
    }

    func normalizeLocalSubtitleFileToUTF8Async(sourceURL: URL, profileID: String?) async -> URL {
        guard let profileID, !profileID.isEmpty else {
            return sourceURL
        }
        let tempRoot = tempUTF8RootDirectory
        return await Task.detached(priority: .userInitiated) {
            Self.normalizeLocalSubtitleFileToUTF8(
                sourceURL: sourceURL,
                profileID: profileID,
                tempRoot: tempRoot
            )
        }.value
    }

    nonisolated static func normalizeLocalSubtitleFileToUTF8(
        sourceURL: URL,
        profileID: String,
        tempRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("LutraUTF8Subs", isDirectory: true)
    ) -> URL {
        guard !profileID.isEmpty,
              let raw = try? Data(contentsOf: sourceURL),
              let utf8 = decodeSubtitleBytesToUTF8(raw) else {
            return sourceURL
        }
        if String(data: raw, encoding: .utf8) != nil {
            return sourceURL
        }
        let tmpDir = tempRoot
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(profileScopeDigest(for: profileID), isDirectory: true)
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

    nonisolated static func extractSubtitleFromZipDataAsync(_ zipData: Data) async -> (Data, String)? {
        await Task.detached(priority: .userInitiated) {
            extractSubtitleFromZipData(zipData)
        }.value
    }

    nonisolated static func extractSubtitleFromZipData(_ zipData: Data) -> (Data, String)? {
        #if canImport(ZIPFoundation)
        guard let archive = try? Archive(data: zipData, accessMode: .read, pathEncoding: nil) else { return nil }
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
        guard let extracted = try? ZipArchiveExtractor.extractBestSubtitle(from: zipData) else {
            return nil
        }
        return (extracted.data, normalizedFormat(extracted.ext))
        #else
        return nil
        #endif
    }

    // MARK: - Formatting & Classification Helpers

    nonisolated static func normalizedFormat(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        if ["ass", "ssa", "srt", "vtt"].contains(lower) { return lower }
        if lower == "subrip" { return "srt" }
        if lower == "webvtt" { return "vtt" }
        return "srt"
    }

    nonisolated static func cleanSubtitleDisplayName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for ext in [".srt.ass", ".ass.srt", ".srt", ".ass", ".ssa", ".vtt"] {
            if s.lowercased().hasSuffix(ext) {
                s = String(s.dropLast(ext.count))
                break
            }
        }
        return s.isEmpty ? raw : s
    }

    nonisolated static func compactMenuTitle(from cleanName: String, badge: String, ext: String) -> String {
        let trimmed = cleanName.count > 42 ? String(cleanName.prefix(40)) + "…" : cleanName
        return "外搜 · \(badge) · \(trimmed) (\(ext.uppercased()))"
    }

    nonisolated static func classifyThunderLanguage(languages: [String], title: String) -> (String, String) {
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

    nonisolated static func looksLikeSplitFragmentFilename(_ title: String) -> Bool {
        // Crowd split tasks often end with group+segment digit like `-AVS9`, `-LOL3`, `part2`, `分段`
        if title.contains("分段") { return true }
        guard let regex = splitFragmentRegex else { return false }
        return regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
    }

    nonisolated static func classifyISOLanguage(_ iso: String, title: String) -> (String, String) {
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

    nonisolated static func languagePriorityBonus(_ badge: String) -> Int {
        switch badge {
        case "双语": return 26
        case "简体": return 24
        case "中文": return 20
        case "繁体": return 16
        case "英文": return 6
        default: return 0
        }
    }

    nonisolated static func stripSeasonEpisodeTag(from text: String) -> String {
        guard let regex = seasonEpisodeRegex else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func extractSeasonEpisodeCode(from text: String) -> String? {
        guard let (s, e) = extractSeasonEpisodeNumbers(from: text) else { return nil }
        return String(format: "S%02dE%02d", s, e)
    }

    nonisolated static func extractSeasonEpisodeNumbers(from text: String) -> (Int, Int)? {
        guard let regex = seasonEpisodeRegex else { return nil }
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

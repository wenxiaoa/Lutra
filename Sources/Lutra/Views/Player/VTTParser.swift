import Foundation

// MARK: - AST-Grade ASS / SSA / SRT / WebVTT Semantic Sanitizer & Parser

struct SubtitleCue: Identifiable {
    let id = UUID()
    let startTime: Double
    let endTime: Double
    let text: String
    var isTopAnnotation: Bool = false
}

enum SubtitleSemanticSanitizer {
    /// Processes live `libmpv` `sub-text-ass` (raw ASS events with tags intact) and/or `sub-text`
    /// for `极简重排` mode and `.srt / .vtt` tracks:
    /// 1. Eliminates 100% of `\p1...\p0` vector drawing blocks and raw vector coordinate paths (`m 195 227 l 228...`).
    /// 2. Separates `\an7 / \an8 / \an9` (top-positioned notes/lyrics) from bottom dialogue.
    /// 3. Strips malformed unclosed half-tags (e.g. `shad1}台词`) often found in hybrid crowd `.srt` files.
    static func sanitizeLivePayload(rawAss: String, rawPlain: String) -> (bottomLines: [String], topLines: [String]) {
        let source = !rawAss.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? rawAss : rawPlain
        guard !source.isEmpty else { return ([], []) }

        let normalized = source
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var bottom: [String] = []
        var top: [String] = []

        for eventLine in normalized.components(separatedBy: "\n") {
            let trimmedEvent = eventLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedEvent.isEmpty else { continue }

            // Drop entire event if it turns on ASS vector drawing mode (\p1 .. \p9) without text after \p0
            let withoutDrawingBlocks = stripVectorDrawingSegments(from: trimmedEvent)
            guard !withoutDrawingBlocks.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let isTop = isTopPositionedTag(in: withoutDrawingBlocks)

            // Expand explicit ASS line breaks (\N, \n) into individual visual lines
            let expanded = withoutDrawingBlocks
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")

            for subLine in expanded.components(separatedBy: "\n") {
                let cleaned = cleanInlineTags(subLine)
                guard !cleaned.isEmpty, !looksLikeRawVectorCoordinates(cleaned) else { continue }

                if isTop {
                    if !top.contains(cleaned) {
                        top.append(cleaned)
                    }
                } else {
                    if !bottom.contains(cleaned) {
                        bottom.append(cleaned)
                    }
                }
            }
        }

        return (Array(bottom.prefix(3)), Array(top.prefix(2)))
    }

    /// Removes `{\p1}...{\p0}` (or `{\p1}...` to end of line) ASS vector drawing path commands
    static func stripVectorDrawingSegments(from line: String) -> String {
        // Match any override block containing \p1..\p9 up to {\p0} or end of string
        var working = line.replacingOccurrences(
            of: "\\{[^}]*\\\\p[1-9][^}]*\\}[\\s\\S]*?(\\{[^}]*\\\\p0[^}]*\\}|$)",
            with: "",
            options: .regularExpression
        )
        // Also strip full-alpha invisible background mask boxes (e.g. \alpha&H9F& or \1a&HFF& with spaces/blocks)
        if working.contains("\\p1") || working.contains("\\p2") || working.contains("\\p4") {
            return ""
        }
        working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        return working
    }

    static func isTopPositionedTag(in line: String) -> Bool {
        // ASS numpad top alignments: \an7 (top-left), \an8 (top-center), \an9 (top-right)
        // Legacy SSA top alignments: \a5, \a6, \a7
        return line.range(of: "\\\\an[789](?![0-9])|\\\\a[567](?![0-9])", options: .regularExpression) != nil
    }

    static func cleanInlineTags(_ line: String) -> String {
        var s = line
            // Standard complete `{...}` ASS override blocks
            .replacingOccurrences(of: "\\{[^{}]*\\}", with: "", options: .regularExpression)
            // Nested `{...}` fallback pass
            .replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
            // Malformed unclosed leading half-tag from truncated crowd SRTs (e.g. `shad1}你打不倒我的`)
            .replacingOccurrences(of: "^[A-Za-z0-9\\\\&,\\.\\(\\)\\-_!]+\\}", with: "", options: .regularExpression)
            // Unclosed trailing `{...` at end of truncated line
            .replacingOccurrences(of: "\\{[A-Za-z0-9\\\\&,\\.\\(\\)\\-_!]+$", with: "", options: .regularExpression)
            // HTML / WebVTT tags (`<i>`, `<b>`, `<font color=...>`)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Ignore pure full-block mask glyphs sometimes used as ASS backing bars (`█`, `■`)
        if !s.isEmpty && s.allSatisfy({ $0 == "█" || $0 == "■" || $0 == "▀" || $0 == "▄" || $0.isWhitespace }) {
            s = ""
        }
        return s
    }

    /// Guards against raw ASS vector paths (`m 195 227 l 228 227 b 316 121...`) when `sub-text` already stripped `{\p1}`
    static func looksLikeRawVectorCoordinates(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else { return false }
        guard trimmed.hasPrefix("m ") || trimmed.hasPrefix("m-") else { return false }
        let allowed = CharacterSet(charactersIn: "mlbsnpcMLBSNPC0123456789.- ")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        let tokens = trimmed.split(separator: " ")
        return tokens.count >= 5
    }
}

enum SubtitleParser {
    static func parse(_ content: String) -> [SubtitleCue] {
        let normalized = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if normalized.contains("[Events]") || normalized.contains("\nDialogue:") {
            let assCues = parseASS(normalized)
            if !assCues.isEmpty { return assCues }
        }

        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            if lines.first?.uppercased().hasPrefix("WEBVTT") == true { continue }

            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingLine = lines[arrowIdx]
            let parts = timingLine.components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1]) else { continue }

            let rawPayload = lines.suffix(from: arrowIdx + 1).joined(separator: "\n")
            let sanitized = SubtitleSemanticSanitizer.sanitizeLivePayload(rawAss: rawPayload, rawPlain: rawPayload)
            let bottomJoined = sanitized.bottomLines.joined(separator: "\n")
            if !bottomJoined.isEmpty {
                cues.append(SubtitleCue(startTime: start, endTime: end, text: bottomJoined, isTopAnnotation: false))
            } else if !sanitized.topLines.isEmpty {
                cues.append(SubtitleCue(startTime: start, endTime: end, text: sanitized.topLines.joined(separator: "\n"), isTopAnnotation: true))
            }
        }
        return cues
    }

    /// Lightweight coverage check to detect incomplete/fragmented crowd subtitles (e.g. starting at 50:56 of a 58m episode)
    static func inspectTimelineCoverage(_ content: String) -> (cueCount: Int, firstStartSeconds: Double?, lastEndSeconds: Double?) {
        let cues = parse(content)
        guard !cues.isEmpty else { return (0, nil, nil) }
        let sorted = cues.sorted { $0.startTime < $1.startTime }
        let minStart = sorted.first?.startTime
        let maxEnd = sorted.map(\.endTime).max()
        return (cues.count, minStart, maxEnd)
    }

    private static func parseASS(_ content: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var fieldCount = 10
        var startIdx = 1
        var endIdx = 2
        var textIdx = 9
        var inEvents = false

        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inEvents = (line.caseInsensitiveCompare("[Events]") == .orderedSame)
                continue
            }
            if inEvents && line.lowercased().hasPrefix("format:") {
                let cols = line.dropFirst(7)
                    .components(separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if cols.count >= 4 {
                    fieldCount = cols.count
                    if let s = cols.firstIndex(of: "start") { startIdx = s }
                    if let e = cols.firstIndex(of: "end") { endIdx = e }
                    if let t = cols.firstIndex(of: "text") { textIdx = t }
                }
                continue
            }
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let payload = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            let parts = payload.split(separator: ",", maxSplits: max(fieldCount - 1, 1), omittingEmptySubsequences: false).map(String.init)
            guard parts.count > max(startIdx, endIdx, textIdx),
                  let start = parseTimestamp(parts[startIdx]),
                  let end = parseTimestamp(parts[endIdx]) else { continue }

            let rawText = parts[textIdx]
            let sanitized = SubtitleSemanticSanitizer.sanitizeLivePayload(rawAss: rawText, rawPlain: rawText)
            if !sanitized.bottomLines.isEmpty {
                cues.append(SubtitleCue(
                    startTime: start,
                    endTime: end,
                    text: sanitized.bottomLines.joined(separator: "\n"),
                    isTopAnnotation: false
                ))
            } else if !sanitized.topLines.isEmpty {
                cues.append(SubtitleCue(
                    startTime: start,
                    endTime: end,
                    text: sanitized.topLines.joined(separator: "\n"),
                    isTopAnnotation: true
                ))
            }
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let token = raw
            .trimmingCharacters(in: .whitespaces)
            .components(separatedBy: " ")
            .first?
            .replacingOccurrences(of: ",", with: ".") ?? ""
        let segs = token.components(separatedBy: ":")
        if segs.count == 3,
           let h = Double(segs[0]),
           let m = Double(segs[1]),
           let s = Double(segs[2]) {
            return h * 3600 + m * 60 + s
        } else if segs.count == 2,
                  let m = Double(segs[0]),
                  let s = Double(segs[1]) {
            return m * 60 + s
        }
        return nil
    }
}

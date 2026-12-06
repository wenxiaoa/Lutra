import Foundation

// MARK: - Lightweight Native WebVTT / SRT / ASS / SSA Subtitle Parser (For AVPlayer Fallback Overlay)

struct SubtitleCue: Identifiable {
    let id = UUID()
    let startTime: Double
    let endTime: Double
    let text: String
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

            let textLines = lines.suffix(from: arrowIdx + 1)
            let cleanedText = cleanMarkup(textLines.joined(separator: "\n"))
            if !cleanedText.isEmpty {
                cues.append(SubtitleCue(startTime: start, endTime: end, text: cleanedText))
            }
        }
        return cues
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
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            let cleaned = cleanMarkup(rawText)
            if !cleaned.isEmpty {
                cues.append(SubtitleCue(startTime: start, endTime: end, text: cleaned))
            }
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func cleanMarkup(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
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

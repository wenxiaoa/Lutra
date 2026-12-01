import Foundation

// MARK: - Lightweight Native WebVTT / SRT Subtitle Parser (For AVPlayer Fallback Overlay)

struct SubtitleCue: Identifiable {
    let id = UUID()
    let startTime: Double
    let endTime: Double
    let text: String
}

enum SubtitleParser {
    static func parse(_ content: String) -> [SubtitleCue] {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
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
            let cleanedText = textLines
                .joined(separator: "\n")
                .replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression) // Strip ASS override tags
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)      // Strip HTML/VTT tags
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if !cleanedText.isEmpty {
                cues.append(SubtitleCue(startTime: start, endTime: end, text: cleanedText))
            }
        }
        return cues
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

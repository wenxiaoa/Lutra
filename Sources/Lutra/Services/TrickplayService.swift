import AppKit
import Foundation
import ImageIO

// MARK: - Native Roku/Emby BIF (Bitmap Index Format) Binary Parser & Timeline Trickplay Controller

struct BIFArchive: Sendable {
    struct FrameSlice: Sendable {
        let timeSeconds: Double
        let offset: Int
        let length: Int
    }

    let rawData: Data
    let frames: [FrameSlice]

    static let maxArchiveBytes = 48 * 1024 * 1024

    /// Parses a standard BIF binary stream (`\x89BIF\r\n\x1a\n`). Returns `nil` if invalid, truncated, or oversized.
    static func parse(_ data: Data) -> BIFArchive? {
        let magic: [UInt8] = [0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= 72, data.count <= maxArchiveBytes else { return nil }
        let startIdx = data.startIndex
        for i in 0..<8 where data[startIdx + i] != magic[i] {
            return nil
        }

        func readUInt32LE(at byteOffset: Int) -> UInt32 {
            let p = startIdx + byteOffset
            let b0 = UInt32(data[p])
            let b1 = UInt32(data[p + 1]) << 8
            let b2 = UInt32(data[p + 2]) << 16
            let b3 = UInt32(data[p + 3]) << 24
            return b0 | b1 | b2 | b3
        }

        let countU32 = readUInt32LE(at: 12)
        guard countU32 > 0, countU32 < 50_000 else { return nil }
        let count = Int(countU32)

        let rawMultiplier = readUInt32LE(at: 16)
        let multiplierMs = Double(rawMultiplier == 0 ? 1000 : rawMultiplier)

        let indexTableBytes = (Int64(count) + 1) * 8
        let headerAndTableEnd = Int64(64) + indexTableBytes
        guard Int64(data.count) >= headerAndTableEnd else { return nil }

        var timestamps: [UInt32] = []
        var offsets: [Int64] = []
        timestamps.reserveCapacity(count + 1)
        offsets.reserveCapacity(count + 1)

        for i in 0...count {
            let entryPos = 64 + i * 8
            timestamps.append(readUInt32LE(at: entryPos))
            offsets.append(Int64(readUInt32LE(at: entryPos + 4)))
        }

        var slices: [FrameSlice] = []
        slices.reserveCapacity(count)

        let dataLen = Int64(data.count)
        for i in 0..<count {
            let start = offsets[i]
            let end = offsets[i + 1]
            guard start >= headerAndTableEnd, end > start, end <= dataLen else { continue }
            let tsSec = (Double(timestamps[i]) * multiplierMs) / 1000.0
            guard tsSec.isFinite && tsSec >= 0 else { continue }
            slices.append(FrameSlice(timeSeconds: tsSec, offset: Int(start), length: Int(end - start)))
        }

        guard !slices.isEmpty else { return nil }
        return BIFArchive(rawData: data, frames: slices)
    }

    func frameIndex(for seconds: Double) -> Int? {
        guard !frames.isEmpty, seconds.isFinite else { return nil }
        if seconds <= frames[0].timeSeconds { return 0 }
        if seconds >= frames[frames.count - 1].timeSeconds { return frames.count - 1 }

        var lo = 0
        var hi = frames.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let t = frames[mid].timeSeconds
            if abs(t - seconds) < 0.05 {
                return mid
            } else if t < seconds {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(min(hi, frames.count - 1), 0)
    }

    func decodeImage(at index: Int) -> NSImage? {
        guard index >= 0, index < frames.count else { return nil }
        let slice = frames[index]
        let lower = rawData.startIndex + slice.offset
        let upper = lower + slice.length
        guard upper <= rawData.endIndex else { return nil }
        let subData = rawData.subdata(in: lower ..< upper)
        guard let source = CGImageSourceCreateWithData(subData as CFData, nil),
              let cgImg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return NSImage(data: subData)
        }
        return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
    }
}

struct ScrubberChapterMarker: Identifiable, Equatable {
    let id: Int
    let title: String
    let startSeconds: Double
    let imageURL: URL?
}

@MainActor
final class TrickplayController: ObservableObject {
    @Published private(set) var hasBIF: Bool = false
    @Published private(set) var chapterMarkers: [ScrubberChapterMarker] = []

    private var archive: BIFArchive?
    private let decodedFrameCache = NSCache<NSNumber, NSImage>()
    private var loadTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    init() {
        decodedFrameCache.countLimit = 36
    }

    func reset() {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        archive = nil
        hasBIF = false
        chapterMarkers = []
        decodedFrameCache.removeAllObjects()
    }

    func configure(
        item: EmbyItem,
        mediaSourceId: String?,
        mpvChapters: [MPVChapterItem],
        emby: EmbyService
    ) {
        updateChapters(item: item, mpvChapters: mpvChapters, emby: emby)

        generation &+= 1
        let activeGen = generation
        loadTask?.cancel()
        archive = nil
        hasBIF = false
        decodedFrameCache.removeAllObjects()

        let candidateURLs = emby.bifTrickplayURLs(itemId: item.Id, mediaSourceId: mediaSourceId)
        let headers = emby.redirectSafeStreamHeaders
        let stamp = emby.currentSessionStamp
        guard !candidateURLs.isEmpty else { return }

        loadTask = Task { [weak self, weak emby] in
            let parsed = await Self.downloadAndParseBIF(urls: candidateURLs, headers: headers)
            guard let self, !Task.isCancelled, self.generation == activeGen else { return }
            if let stamp, let emby, !emby.isCurrentSession(stamp) { return }
            guard let parsed else { return }
            self.archive = parsed
            self.hasBIF = true
        }
    }

    private nonisolated static let sharedBIFSession: URLSession = NetworkSessionFactory.makeEphemeralSession(
        timeout: 8,
        resourceTimeout: 18,
        maxConnectionsPerHost: 2,
        userAgent: ClientIdentity.userAgent
    )

    private nonisolated static func downloadAndParseBIF(urls: [URL], headers: [String: String]) async -> BIFArchive? {
        for url in urls {
            if Task.isCancelled { return nil }
            var req = URLRequest(url: url)
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            guard let (data, res) = try? await sharedBIFSession.data(for: req),
                  let http = res as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let parsed = BIFArchive.parse(data) else {
                continue
            }
            return parsed
        }
        return nil
    }

    func updateChapters(item: EmbyItem, mpvChapters: [MPVChapterItem], emby: EmbyService) {
        var markers: [ScrubberChapterMarker] = []
        if let embyChs = item.Chapters, !embyChs.isEmpty {
            for (idx, ch) in embyChs.enumerated() {
                let markerType = (ch.MarkerType ?? "").lowercased()
                let defaultTitle: String = {
                    if markerType == "introstart" { return "片头" }
                    if markerType == "introend" { return "正片" }
                    if markerType == "creditsstart" { return "片尾" }
                    return "章节 \(idx + 1)"
                }()
                let rawName = (ch.Name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTitle = rawName.isEmpty ? defaultTitle : rawName
                let imgURL = emby.chapterImageURL(itemId: item.Id, chapterIndex: idx, imageTag: ch.ImageTag)
                markers.append(ScrubberChapterMarker(
                    id: idx,
                    title: cleanTitle,
                    startSeconds: ch.startSeconds,
                    imageURL: imgURL
                ))
            }
        } else if !mpvChapters.isEmpty {
            for ch in mpvChapters {
                markers.append(ScrubberChapterMarker(
                    id: ch.id,
                    title: ch.title,
                    startSeconds: ch.timeSeconds,
                    imageURL: nil
                ))
            }
        }
        markers.sort { $0.startSeconds < $1.startSeconds }
        if self.chapterMarkers != markers {
            self.chapterMarkers = markers
        }
    }

    func bifThumbnail(at seconds: Double) -> NSImage? {
        guard let archive, let idx = archive.frameIndex(for: seconds) else { return nil }
        let key = NSNumber(value: idx)
        if let cached = decodedFrameCache.object(forKey: key) {
            return cached
        }
        if let decoded = archive.decodeImage(at: idx) {
            decodedFrameCache.setObject(decoded, forKey: key)
            return decoded
        }
        return nil
    }

    func activeChapter(at seconds: Double) -> ScrubberChapterMarker? {
        guard !chapterMarkers.isEmpty else { return nil }
        var matched: ScrubberChapterMarker? = nil
        for m in chapterMarkers {
            if seconds + 0.3 >= m.startSeconds {
                matched = m
            } else {
                break
            }
        }
        return matched
    }
}

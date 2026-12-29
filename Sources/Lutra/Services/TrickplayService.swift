#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Foundation
import ImageIO

// MARK: - Native Roku/Emby BIF (Bitmap Index Format) Binary Parser & Timeline Trickplay Controller
// Provides O(log N) zero-stutter hover frame thumbnails on the timeline scrubber with Chapter Image fallback.

struct BIFArchive: Sendable {
    struct FrameSlice: Sendable {
        let timeSeconds: Double
        let offset: Int
        let length: Int
    }

    let rawData: Data
    let frames: [FrameSlice]

    /// Parses a standard BIF binary stream (`\x89BIF\r\n\x1a\n`). Returns `nil` if invalid or empty.
    static func parse(_ inputData: Data) -> BIFArchive? {
        let data = Data(inputData)
        let magic: [UInt8] = [0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= 72 else { return nil }
        for i in 0..<8 where data[i] != magic[i] {
            return nil
        }

        func readUInt32LE(at byteOffset: Int) -> UInt32 {
            let b0 = UInt32(data[byteOffset])
            let b1 = UInt32(data[byteOffset + 1]) << 8
            let b2 = UInt32(data[byteOffset + 2]) << 16
            let b3 = UInt32(data[byteOffset + 3]) << 24
            return b0 | b1 | b2 | b3
        }

        let count = Int(readUInt32LE(at: 12))
        guard count > 0, count < 50_000 else { return nil }

        let rawMultiplier = readUInt32LE(at: 16)
        let multiplierMs = Double(rawMultiplier == 0 ? 1000 : rawMultiplier)

        let indexTableBytes = (count + 1) * 8
        guard data.count >= 64 + indexTableBytes else { return nil }

        var timestamps: [UInt32] = []
        var offsets: [Int] = []
        timestamps.reserveCapacity(count + 1)
        offsets.reserveCapacity(count + 1)

        for i in 0...count {
            let entryPos = 64 + i * 8
            timestamps.append(readUInt32LE(at: entryPos))
            offsets.append(Int(readUInt32LE(at: entryPos + 4)))
        }

        var slices: [FrameSlice] = []
        slices.reserveCapacity(count)

        for i in 0..<count {
            let start = offsets[i]
            let end = offsets[i + 1]
            guard start >= 64 + indexTableBytes, end > start, end <= data.count else { continue }
            let tsSec = (Double(timestamps[i]) * multiplierMs) / 1000.0
            slices.append(FrameSlice(timeSeconds: tsSec, offset: start, length: end - start))
        }

        guard !slices.isEmpty else { return nil }
        return BIFArchive(rawData: data, frames: slices)
    }

    /// Binary-searches the nearest frame at or before `seconds`.
    func frameIndex(for seconds: Double) -> Int? {
        guard !frames.isEmpty else { return nil }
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

    func decodeImage(at index: Int) -> (image: PlatformImage, byteCost: Int)? {
        guard index >= 0, index < frames.count else { return nil }
        let slice = frames[index]
        let subData = rawData.subdata(in: slice.offset ..< (slice.offset + slice.length))
        guard let source = CGImageSourceCreateWithData(subData as CFData, nil),
              let cgImg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            guard let fallback = PlatformImage(data: subData) else { return nil }
            return (fallback, max(subData.count * 4, 65_536))
        }
        let cost = max(cgImg.bytesPerRow * cgImg.height, subData.count)
        #if canImport(AppKit)
        return (NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height)), cost)
        #else
        return (UIImage(cgImage: cgImg), cost)
        #endif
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
    @Published private(set) var decodedRevision: Int = 0

    private var archive: BIFArchive?
    private let decodedFrameCache = NSCache<NSNumber, PlatformImage>()
    private var loadTask: Task<Void, Never>?
    private var decodeTask: Task<Void, Never>?
    private var requestedFrameIndex: Int?
    private var lastDecodedImage: PlatformImage?

    init() {
        #if os(tvOS)
        decodedFrameCache.countLimit = 20
        decodedFrameCache.totalCostLimit = 16 * 1024 * 1024
        #else
        decodedFrameCache.countLimit = 36
        decodedFrameCache.totalCostLimit = 32 * 1024 * 1024
        #endif
    }

    func loadArchiveForTesting(_ archive: BIFArchive) {
        self.archive = archive
        self.hasBIF = true
    }

    func reset() {
        loadTask?.cancel()
        loadTask = nil
        decodeTask?.cancel()
        decodeTask = nil
        requestedFrameIndex = nil
        archive = nil
        hasBIF = false
        chapterMarkers = []
        lastDecodedImage = nil
        decodedFrameCache.removeAllObjects()
    }

    func configure(
        item: EmbyItem,
        mediaSourceId: String?,
        mpvChapters: [MPVChapterItem],
        emby: EmbyService
    ) {
        updateChapters(item: item, mpvChapters: mpvChapters, emby: emby)

        loadTask?.cancel()
        decodeTask?.cancel()
        decodeTask = nil
        requestedFrameIndex = nil
        archive = nil
        hasBIF = false
        lastDecodedImage = nil
        decodedFrameCache.removeAllObjects()

        let candidateURLs = emby.bifTrickplayURLs(itemId: item.Id, mediaSourceId: mediaSourceId)
        let headers = emby.redirectSafeStreamHeaders
        guard !candidateURLs.isEmpty else { return }

        loadTask = Task { [weak self] in
            let parsed = await Self.downloadAndParseBIF(urls: candidateURLs, headers: headers)
            guard let self, !Task.isCancelled, let parsed else { return }
            self.archive = parsed
            self.hasBIF = true
        }
    }

    private final class BIFSessionBox: @unchecked Sendable {
        let lock = NSLock()
        var session: URLSession

        init() {
            let proxy = NetworkSessionFactory.loadSavedProxy()
            if let built = try? NetworkSessionFactory.make(.bif, proxy: proxy) {
                self.session = built
            } else {
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = 8
                cfg.timeoutIntervalForResource = 18
                cfg.httpMaximumConnectionsPerHost = 2
                self.session = URLSession(configuration: cfg)
            }
        }
    }

    private nonisolated static let bifSessionBox = BIFSessionBox()

    private nonisolated static var sharedBIFSession: URLSession {
        bifSessionBox.lock.withLock { bifSessionBox.session }
    }

    nonisolated static func replaceSharedBIFSession(_ newSession: URLSession, invalidateImmediately: Bool) {
        let old = bifSessionBox.lock.withLock { () -> URLSession in
            let prev = bifSessionBox.session
            bifSessionBox.session = newSession
            return prev
        }
        if invalidateImmediately {
            old.invalidateAndCancel()
        } else {
            old.finishTasksAndInvalidate()
        }
    }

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
                  data.count <= 50 * 1024 * 1024,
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

    /// Pure, side-effect-free lookup safe to call inside SwiftUI `body`.
    func bifThumbnail(at seconds: Double) -> PlatformImage? {
        _ = decodedRevision
        guard let archive, let idx = archive.frameIndex(for: seconds) else { return nil }
        let key = NSNumber(value: idx)
        if let cached = decodedFrameCache.object(forKey: key) {
            return cached
        }
        return lastDecodedImage
    }

    /// Schedules off-main-thread JPEG decoding for `seconds` outside SwiftUI view-body evaluation.
    func requestThumbnail(at seconds: Double) {
        guard let archive, let idx = archive.frameIndex(for: seconds) else { return }
        let key = NSNumber(value: idx)
        if let cached = decodedFrameCache.object(forKey: key) {
            requestedFrameIndex = idx
            if lastDecodedImage !== cached {
                lastDecodedImage = cached
                decodedRevision &+= 1
            }
            return
        }
        if requestedFrameIndex == idx, decodeTask != nil {
            return
        }
        requestedFrameIndex = idx
        decodeTask?.cancel()
        decodeTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                archive.decodeImage(at: idx)
            }.value
            guard let self, !Task.isCancelled, self.requestedFrameIndex == idx else { return }
            self.decodeTask = nil
            guard let (decoded, byteCost) = result else { return }
            self.decodedFrameCache.setObject(decoded, forKey: key, cost: byteCost)
            self.lastDecodedImage = decoded
            self.decodedRevision &+= 1
        }
    }

    /// Returns the active chapter at `seconds` (if chapters exist).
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

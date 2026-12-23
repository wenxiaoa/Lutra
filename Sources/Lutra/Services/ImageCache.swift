import SwiftUI
import AppKit
import ImageIO
import CryptoKit

// MARK: - High-Performance Native Image Pipeline (Eager Off-Main-Thread ImageIO Decode + Memory/Disk Cache)

final class ImagePipeline {
    static let shared = ImagePipeline()

    private let memoryCache = NSCache<NSString, NSImage>()
    private let diskCache: URLCache
    private let session: URLSession
    private var inFlightTasks: [String: (id: UUID, task: Task<NSImage?, Never>)] = [:]
    private let lock = NSLock()

    private init() {
        memoryCache.countLimit = 600
        memoryCache.totalCostLimit = 320 * 1024 * 1024 // 320 MB pre-decoded bitmap cache

        let cache = URLCache(
            memoryCapacity: 48 * 1024 * 1024,
            diskCapacity: 640 * 1024 * 1024,
            diskPath: "LutraArtworkCache"
        )
        self.diskCache = cache
        let config = URLSessionConfiguration.default
        config.urlCache = cache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 6
        config.httpAdditionalHeaders = [
            "User-Agent": "Lutra/1.3.0 (Macintosh; arm64)"
        ]
        self.session = URLSession(configuration: config)
    }

    private func cacheKey(url: URL, maxPixelSize: Int, headers: [String: String]) -> String {
        if headers.isEmpty {
            return "\(url.absoluteString)#\(maxPixelSize)"
        }
        let sorted = headers.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(sorted.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(url.absoluteString)#\(maxPixelSize)#\(digest)"
    }

    func cachedImage(for url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) -> NSImage? {
        memoryCache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers) as NSString)
    }

    /// Releases up to 320 MB of decoded poster/backdrop bitmaps from RAM during 4K video playback
    /// while preserving 100% of the 640 MB on-disk cache for instant reload upon exiting the player.
    func trimMemoryCache() {
        memoryCache.removeAllObjects()
    }

    func diskCacheUsageBytes() -> Int {
        diskCache.currentDiskUsage
    }

    func clearAllCaches() {
        memoryCache.removeAllObjects()
        diskCache.removeAllCachedResponses()
    }

    func loadImage(from url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) async -> NSImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers)
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit
        }

        // Atomically check and register the in-flight task under a single lock acquisition.
        let (taskId, task): (UUID, Task<NSImage?, Never>) = lock.withLock {
            if let existing = inFlightTasks[key] {
                return existing
            }
            let newId = UUID()
            let newTask = Task.detached(priority: .utility) { [weak self] () -> NSImage? in
                guard let self else { return nil }
                var request = URLRequest(url: url)
                request.cachePolicy = .returnCacheDataElseLoad
                for (k, v) in headers {
                    request.setValue(v, forHTTPHeaderField: k)
                }
                do {
                    let (data, response) = try await self.session.data(for: request)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        return nil
                    }
                    // Decode & downsample bitmap OFF the main thread so scrolling never stutters on lazy JPEG decode!
                    guard let (decoded, byteCost) = Self.decodeBitmapOffMainThread(data: data, maxPixelSize: maxPixelSize) else {
                        return nil
                    }
                    self.memoryCache.setObject(decoded, forKey: key as NSString, cost: max(byteCost, data.count))
                    return decoded
                } catch {
                    return nil
                }
            }
            let entry = (id: newId, task: newTask)
            inFlightTasks[key] = entry
            return entry
        }

        let result = await task.value

        lock.withLock {
            if inFlightTasks[key]?.id == taskId {
                inFlightTasks.removeValue(forKey: key)
            }
        }

        return result
    }

    private static func decodeBitmapOffMainThread(data: Data, maxPixelSize: Int) -> (NSImage, Int)? {
        let srcOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, srcOptions as CFDictionary) else {
            guard let fallback = NSImage(data: data) else { return nil }
            let cost = fallback.representations.reduce(0) { acc, rep in
                acc + max(rep.pixelsWide, 1) * max(rep.pixelsHigh, 1) * 4
            }
            return (fallback, cost)
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 200)
        ]

        if let cgImg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            let cost = cgImg.bytesPerRow * cgImg.height
            return (NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height)), cost)
        }
        guard let fallback = NSImage(data: data) else { return nil }
        let cost = fallback.representations.reduce(0) { acc, rep in
            acc + max(rep.pixelsWide, 1) * max(rep.pixelsHigh, 1) * 4
        }
        return (fallback, cost)
    }
}

// MARK: - Native Cached Remote Image View

struct CachedRemoteImage<Placeholder: View>: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    var maxPixelSize: Int = 900
    @ViewBuilder var placeholder: () -> Placeholder

    @ViewState private var loadedImage: NSImage?
    @ViewState private var loadedURL: URL?

    var body: some View {
        ZStack {
            if let img = displayImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let target = url else {
                loadedImage = nil
                loadedURL = nil
                return
            }
            if let syncHit = ImagePipeline.shared.cachedImage(for: target, maxPixelSize: maxPixelSize) {
                loadedImage = syncHit
                loadedURL = target
                return
            }
            if loadedURL != target {
                loadedImage = nil
            }
            if let fetched = await ImagePipeline.shared.loadImage(from: target, maxPixelSize: maxPixelSize) {
                if !Task.isCancelled {
                    withAnimation(.easeOut(duration: 0.18)) {
                        loadedImage = fetched
                        loadedURL = target
                    }
                }
            }
        }
    }

    private var displayImage: NSImage? {
        guard let url else { return nil }
        if let syncHit = ImagePipeline.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
            return syncHit
        }
        return loadedURL == url ? loadedImage : nil
    }
}

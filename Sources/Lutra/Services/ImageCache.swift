import SwiftUI
import AppKit
import ImageIO

// MARK: - High-Performance Native Image Pipeline (Eager Off-Main-Thread ImageIO Decode + Memory/Disk Cache)

final class ImagePipeline {
    static let shared = ImagePipeline()

    private let memoryCache = NSCache<NSString, NSImage>()
    private let diskCache: URLCache
    private let session: URLSession
    private var inFlightTasks: [String: Task<NSImage?, Never>] = [:]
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
            "User-Agent": "CineTV/1.0 (Macintosh; arm64)"
        ]
        self.session = URLSession(configuration: config)
    }

    private func cacheKey(url: URL, maxPixelSize: Int) -> String {
        "\(url.absoluteString)#\(maxPixelSize)"
    }

    func cachedImage(for url: URL, maxPixelSize: Int = 900) -> NSImage? {
        memoryCache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize) as NSString)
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
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize)
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit
        }

        if let existing = lock.withLock({ inFlightTasks[key] }) {
            return await existing.value
        }

        let task = Task.detached(priority: .utility) { [weak self] () -> NSImage? in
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
                guard let decoded = Self.decodeBitmapOffMainThread(data: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                let cost = Int(decoded.size.width * decoded.size.height * 4)
                self.memoryCache.setObject(decoded, forKey: key as NSString, cost: max(cost, data.count))
                return decoded
            } catch {
                return nil
            }
        }

        lock.withLock {
            inFlightTasks[key] = task
        }

        let result = await task.value

        _ = lock.withLock {
            inFlightTasks.removeValue(forKey: key)
        }

        return result
    }

    private static func decodeBitmapOffMainThread(data: Data, maxPixelSize: Int) -> NSImage? {
        let srcOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, srcOptions as CFDictionary) else {
            return NSImage(data: data)
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 200)
        ]

        if let cgImg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
        }
        return NSImage(data: data)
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

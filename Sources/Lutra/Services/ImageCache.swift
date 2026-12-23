import SwiftUI
#if canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#elseif canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#endif
import ImageIO
import CryptoKit

// MARK: - High-Performance Native Image Pipeline (Eager Off-Main-Thread ImageIO Decode + Memory/Disk Cache)

final class ImagePipeline {
    static let shared = ImagePipeline()

    private let memoryCache = NSCache<NSString, PlatformImage>()
    private let diskCache: URLCache
    private let session: URLSession
    private var inFlightTasks: [String: (id: UUID, task: Task<PlatformImage?, Never>)] = [:]
    private let lock = NSLock()

    private init() {
        #if os(tvOS)
        memoryCache.countLimit = 180
        memoryCache.totalCostLimit = 96 * 1024 * 1024 // 96 MB safe budget for 3 GB Apple TV 4K
        let memCap = 16 * 1024 * 1024
        let diskCap = 256 * 1024 * 1024
        let ua = "LutraTV/1.3.1 (AppleTV; arm64)"
        #else
        memoryCache.countLimit = 600
        memoryCache.totalCostLimit = 320 * 1024 * 1024 // 320 MB pre-decoded bitmap cache
        let memCap = 48 * 1024 * 1024
        let diskCap = 640 * 1024 * 1024
        let ua = "Lutra/1.3.1 (Macintosh; arm64)"
        #endif

        let cache = URLCache(
            memoryCapacity: memCap,
            diskCapacity: diskCap,
            diskPath: "LutraArtworkCache"
        )
        self.diskCache = cache
        let config = URLSessionConfiguration.default
        config.urlCache = cache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 6
        config.httpAdditionalHeaders = [
            "User-Agent": ua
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

    func cachedImage(for url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) -> PlatformImage? {
        memoryCache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers) as NSString)
    }

    /// Releases decoded poster/backdrop bitmaps from RAM during 4K video playback
    /// while preserving the on-disk cache for instant reload upon exiting the player.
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

    func loadImage(from url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) async -> PlatformImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers)
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit
        }

        // Atomically check and register the in-flight task under a single lock acquisition.
        let (taskId, task): (UUID, Task<PlatformImage?, Never>) = lock.withLock {
            if let existing = inFlightTasks[key] {
                return existing
            }
            let newId = UUID()
            let newTask = Task.detached(priority: .utility) { [weak self] () -> PlatformImage? in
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

    private static func decodeBitmapOffMainThread(data: Data, maxPixelSize: Int) -> (PlatformImage, Int)? {
        let srcOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, srcOptions as CFDictionary) else {
            guard let fallback = PlatformImage(data: data) else { return nil }
            #if canImport(AppKit)
            let cost = fallback.representations.reduce(0) { acc, rep in
                acc + max(rep.pixelsWide, 1) * max(rep.pixelsHigh, 1) * 4
            }
            #else
            let cost = Int(fallback.size.width * fallback.scale * fallback.size.height * fallback.scale) * 4
            #endif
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
            #if canImport(AppKit)
            return (NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height)), cost)
            #else
            return (UIImage(cgImage: cgImg), cost)
            #endif
        }
        guard let fallback = PlatformImage(data: data) else { return nil }
        #if canImport(AppKit)
        let cost = fallback.representations.reduce(0) { acc, rep in
            acc + max(rep.pixelsWide, 1) * max(rep.pixelsHigh, 1) * 4
        }
        #else
        let cost = Int(fallback.size.width * fallback.scale * fallback.size.height * fallback.scale) * 4
        #endif
        return (fallback, cost)
    }
}

// MARK: - Native Cached Remote Image View

struct CachedRemoteImage<Placeholder: View>: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    var maxPixelSize: Int = 900
    @ViewBuilder var placeholder: () -> Placeholder

    @ViewState private var loadedImage: PlatformImage?
    @ViewState private var loadedURL: URL?

    var body: some View {
        ZStack {
            if let img = displayImage {
                #if canImport(AppKit)
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                #else
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                #endif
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

    private var displayImage: PlatformImage? {
        guard let url else { return nil }
        if let syncHit = ImagePipeline.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
            return syncHit
        }
        return loadedURL == url ? loadedImage : nil
    }
}

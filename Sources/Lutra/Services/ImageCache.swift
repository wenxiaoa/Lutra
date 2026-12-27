import AppKit
import CryptoKit
import ImageIO
import SwiftUI

// MARK: - High-Performance Native Image Pipeline (Off-Main-Thread ImageIO Decode + Redirect-Safe Session)

final class ImagePipeline {
    static let shared = ImagePipeline()

    private let memoryCache = NSCache<NSString, NSImage>()
    private let diskCache: URLCache
    private let session: URLSession
    private var inFlightTasks: [String: Task<NSImage?, Never>] = [:]
    private var cacheGeneration: UInt64 = 0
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
        self.session = NetworkSessionFactory.makeDefaultSession(
            timeout: 20,
            maxConnectionsPerHost: 6,
            userAgent: ClientIdentity.userAgent,
            urlCache: cache,
            cachePolicy: .returnCacheDataElseLoad
        )
    }

    private func cacheKey(url: URL, maxPixelSize: Int, headers: [String: String]) -> String {
        if headers.isEmpty {
            return "\(url.absoluteString)#\(maxPixelSize)"
        }
        let canonical = headers.sorted { $0.key.lowercased() < $1.key.lowercased() }
            .map { "\($0.key.lowercased())=\($0.value)" }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(url.absoluteString)#\(maxPixelSize)#h:\(digest)"
    }

    func cachedImage(for url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) -> NSImage? {
        memoryCache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers) as NSString)
    }

    /// Releases decoded poster/backdrop bitmaps from RAM during 4K playback and advances generation
    /// so in-flight requests don't repopulate RAM right after trimming.
    func trimMemoryCache() {
        lock.withLock {
            cacheGeneration &+= 1
            memoryCache.removeAllObjects()
        }
    }

    /// Clears RAM cache & cancels pending tasks when switching/logging out accounts.
    func resetMemoryForAccountSwitch() {
        let tasksToCancel: [Task<NSImage?, Never>] = lock.withLock {
            cacheGeneration &+= 1
            memoryCache.removeAllObjects()
            let pending = Array(inFlightTasks.values)
            inFlightTasks.removeAll()
            return pending
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    func diskCacheUsageBytes() -> Int {
        diskCache.currentDiskUsage
    }

    func clearDiskAndMemoryCaches() {
        let tasksToCancel: [Task<NSImage?, Never>] = lock.withLock {
            cacheGeneration &+= 1
            memoryCache.removeAllObjects()
            let pending = Array(inFlightTasks.values)
            inFlightTasks.removeAll()
            return pending
        }
        for t in tasksToCancel {
            t.cancel()
        }
        diskCache.removeAllCachedResponses()
    }

    func loadImage(from url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) async -> NSImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers)
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit
        }

        let (existingTask, capturedGen): (Task<NSImage?, Never>?, UInt64) = lock.withLock {
            (inFlightTasks[key], cacheGeneration)
        }
        if let existingTask {
            return await existingTask.value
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
                if Task.isCancelled { return nil }
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                guard let decoded = Self.decodeBitmapOffMainThread(data: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                let cost = Int(decoded.size.width * decoded.size.height * 4)
                self.lock.withLock {
                    if self.cacheGeneration == capturedGen {
                        self.memoryCache.setObject(decoded, forKey: key as NSString, cost: max(cost, data.count))
                    }
                }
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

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

final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()

    private final class InFlightEntry: @unchecked Sendable {
        let id = UUID()
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<PlatformImage?, Never>] = [:]
        var isCompleted = false
    }

    private let memoryCache = NSCache<NSString, PlatformImage>()
    private let diskCache: URLCache
    private var _session: URLSession
    private var inFlightTasks: [String: InFlightEntry] = [:]
    private let lock = NSLock()

    var inFlightCountForTesting: Int {
        lock.withLock { inFlightTasks.count }
    }

    init(
        diskPath: String = "LutraArtworkCache",
        proxy: ProxyEndpoint? = NetworkSessionFactory.loadSavedProxy(),
        sessionOverride: URLSession? = nil
    ) {
        #if os(tvOS)
        memoryCache.countLimit = 180
        memoryCache.totalCostLimit = 96 * 1024 * 1024 // 96 MB safe budget for 3 GB Apple TV 4K
        let memCap = 16 * 1024 * 1024
        let diskCap = 256 * 1024 * 1024
        #else
        memoryCache.countLimit = 600
        memoryCache.totalCostLimit = 320 * 1024 * 1024 // 320 MB pre-decoded bitmap cache
        let memCap = 48 * 1024 * 1024
        let diskCap = 640 * 1024 * 1024
        #endif

        let cache = URLCache(
            memoryCapacity: memCap,
            diskCapacity: diskCap,
            diskPath: diskPath
        )
        self.diskCache = cache
        if let sessionOverride {
            self._session = sessionOverride
        } else if let built = try? NetworkSessionFactory.make(.image, proxy: proxy, urlCache: cache) {
            self._session = built
        } else {
            let fallback = URLSessionConfiguration.default
            fallback.urlCache = cache
            fallback.requestCachePolicy = .returnCacheDataElseLoad
            fallback.timeoutIntervalForRequest = 20
            fallback.httpMaximumConnectionsPerHost = 6
            fallback.httpAdditionalHeaders = ["User-Agent": ClientIdentity.userAgent]
            self._session = URLSession(configuration: fallback)
        }
    }

    func makeSession(for proxy: ProxyEndpoint?) throws -> URLSession {
        try NetworkSessionFactory.make(.image, proxy: proxy, urlCache: diskCache)
    }

    func replaceSession(_ newSession: URLSession, invalidateImmediately: Bool) {
        let (old, cancelledWaiters): (URLSession, [CheckedContinuation<PlatformImage?, Never>]) = lock.withLock {
            let prev = _session
            _session = newSession
            var drained: [CheckedContinuation<PlatformImage?, Never>] = []
            if invalidateImmediately {
                for entry in inFlightTasks.values {
                    entry.isCompleted = true
                    entry.task?.cancel()
                    drained.append(contentsOf: entry.waiters.values)
                    entry.waiters.removeAll()
                }
                inFlightTasks.removeAll()
            }
            return (prev, drained)
        }
        for cont in cancelledWaiters {
            cont.resume(returning: nil)
        }
        if invalidateImmediately {
            old.invalidateAndCancel()
        } else {
            old.finishTasksAndInvalidate()
        }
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
        if Task.isCancelled { return nil }
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers)
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit
        }

        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PlatformImage?, Never>) in
                var shouldResumeNilImmediately = false
                var immediateHit: PlatformImage? = nil

                lock.withLock {
                    if Task.isCancelled {
                        shouldResumeNilImmediately = true
                        return
                    }
                    if let hit = memoryCache.object(forKey: key as NSString) {
                        immediateHit = hit
                        return
                    }
                    if let existing = inFlightTasks[key], !existing.isCompleted {
                        existing.waiters[waiterId] = continuation
                        return
                    }

                    let entry = InFlightEntry()
                    entry.waiters[waiterId] = continuation
                    let capturedSession = _session
                    inFlightTasks[key] = entry

                    entry.task = Task.detached(priority: .utility) { [weak self, weak entry] in
                        guard let self, let entry else { return }
                        var decodedImage: PlatformImage? = nil
                        var request = URLRequest(url: url)
                        request.cachePolicy = .returnCacheDataElseLoad
                        for (k, v) in headers {
                            request.setValue(v, forHTTPHeaderField: k)
                        }
                        do {
                            let (data, response) = try await capturedSession.data(for: request)
                            if !Task.isCancelled,
                               let http = response as? HTTPURLResponse,
                               (200...299).contains(http.statusCode),
                               let (decoded, byteCost) = Self.decodeBitmapOffMainThread(data: data, maxPixelSize: maxPixelSize) {
                                self.memoryCache.setObject(decoded, forKey: key as NSString, cost: max(byteCost, data.count))
                                decodedImage = decoded
                            }
                        } catch {
                            decodedImage = nil
                        }
                        self.finishInFlight(key: key, entry: entry, result: decodedImage)
                    }
                }

                if let immediateHit {
                    continuation.resume(returning: immediateHit)
                } else if shouldResumeNilImmediately {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            self.cancelWaiter(key: key, waiterId: waiterId)
        }
    }

    private func finishInFlight(key: String, entry: InFlightEntry, result: PlatformImage?) {
        let waiters: [CheckedContinuation<PlatformImage?, Never>] = lock.withLock {
            guard !entry.isCompleted else { return [] }
            entry.isCompleted = true
            if inFlightTasks[key]?.id == entry.id {
                inFlightTasks.removeValue(forKey: key)
            }
            let drained = Array(entry.waiters.values)
            entry.waiters.removeAll()
            return drained
        }
        for cont in waiters {
            cont.resume(returning: result)
        }
    }

    private func cancelWaiter(key: String, waiterId: UUID) {
        let (cancelledCont, taskToCancel): (CheckedContinuation<PlatformImage?, Never>?, Task<Void, Never>?) = lock.withLock {
            guard let entry = inFlightTasks[key], !entry.isCompleted else {
                return (nil, nil)
            }
            guard let cont = entry.waiters.removeValue(forKey: waiterId) else {
                return (nil, nil)
            }
            var cancelTask: Task<Void, Never>? = nil
            if entry.waiters.isEmpty {
                entry.isCompleted = true
                if inFlightTasks[key]?.id == entry.id {
                    inFlightTasks.removeValue(forKey: key)
                }
                cancelTask = entry.task
            }
            return (cont, cancelTask)
        }
        taskToCancel?.cancel()
        cancelledCont?.resume(returning: nil)
    }

    static func decodeBitmapOffMainThread(data: Data, maxPixelSize: Int) -> (PlatformImage, Int)? {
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

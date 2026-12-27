import AppKit
import CryptoKit
import ImageIO
import SwiftUI

// MARK: - High-Performance Native Image Pipeline (Off-Main-Thread ImageIO Decode + Redirect-Safe Session)

final class ImagePipeline {
    static let shared = ImagePipeline()

    private final class WaiterSlot {
        var continuation: CheckedContinuation<NSImage?, Never>?
        var cancelled = false
        var entry: InFlightEntry?
    }

    private final class InFlightEntry {
        let id = UUID()
        let generation: UInt64
        var waiters: [UUID: WaiterSlot] = [:]
        var isCompleted = false
        var task: Task<Void, Never>?

        init(generation: UInt64) {
            self.generation = generation
        }
    }

    private let memoryCache = NSCache<NSString, NSImage>()
    private let diskCache: URLCache
    private let session: URLSession
    private var inFlightEntries: [String: InFlightEntry] = [:]
    private var cacheGeneration: UInt64 = 0
    private let lock = NSLock()

    private convenience init() {
        let cache = URLCache(
            memoryCapacity: 48 * 1024 * 1024,
            diskCapacity: 640 * 1024 * 1024,
            diskPath: "LutraArtworkCache"
        )
        let defaultSession = NetworkSessionFactory.makeDefaultSession(
            timeout: 20,
            maxConnectionsPerHost: 6,
            userAgent: ClientIdentity.userAgent,
            urlCache: cache,
            cachePolicy: .returnCacheDataElseLoad
        )
        self.init(session: defaultSession, diskCache: cache)
    }

    internal init(
        session: URLSession,
        diskCache: URLCache = URLCache(memoryCapacity: 0, diskCapacity: 0, diskPath: nil)
    ) {
        self.memoryCache.countLimit = 600
        self.memoryCache.totalCostLimit = 320 * 1024 * 1024 // 320 MB pre-decoded bitmap cache
        self.diskCache = diskCache
        self.session = session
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

    private func cancelAllInFlight() {
        let (tasksToCancel, continuationsToResume): ([Task<Void, Never>], [CheckedContinuation<NSImage?, Never>]) = lock.withLock {
            cacheGeneration &+= 1
            memoryCache.removeAllObjects()
            var tasks: [Task<Void, Never>] = []
            var conts: [CheckedContinuation<NSImage?, Never>] = []
            for entry in inFlightEntries.values {
                guard !entry.isCompleted else { continue }
                entry.isCompleted = true
                if let task = entry.task {
                    tasks.append(task)
                }
                for slot in entry.waiters.values {
                    if let cont = slot.continuation {
                        conts.append(cont)
                        slot.continuation = nil
                    }
                    slot.entry = nil
                }
                entry.waiters.removeAll()
            }
            inFlightEntries.removeAll()
            return (tasks, conts)
        }
        for cont in continuationsToResume {
            cont.resume(returning: nil)
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    /// Clears RAM cache & cancels pending tasks when switching/logging out accounts.
    func resetMemoryForAccountSwitch() {
        cancelAllInFlight()
    }

    func diskCacheUsageBytes() -> Int {
        diskCache.currentDiskUsage
    }

    func clearDiskAndMemoryCaches() {
        cancelAllInFlight()
        diskCache.removeAllCachedResponses()
    }

    func loadImage(from url: URL, maxPixelSize: Int = 900, headers: [String: String] = [:]) async -> NSImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize, headers: headers)
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit
        }
        if Task.isCancelled {
            return nil
        }

        let waiterId = UUID()
        let slot = WaiterSlot()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<NSImage?, Never>) in
                let immediateResult: NSImage?? = lock.withLock {
                    if slot.cancelled || Task.isCancelled {
                        slot.cancelled = true
                        return Optional<NSImage?>.some(nil)
                    }
                    if let hit = memoryCache.object(forKey: key as NSString) {
                        return Optional<NSImage?>.some(hit)
                    }

                    let entry: InFlightEntry
                    if let existing = inFlightEntries[key], !existing.isCompleted {
                        entry = existing
                    } else {
                        let created = InFlightEntry(generation: cacheGeneration)
                        inFlightEntries[key] = created
                        entry = created
                    }

                    slot.continuation = continuation
                    slot.entry = entry
                    entry.waiters[waiterId] = slot

                    if entry.task == nil {
                        entry.task = Task.detached(priority: .utility) { [weak self, weak entry] in
                            guard let self, let entry else { return }
                            let decoded = await self.fetchAndDecodeImage(
                                url: url,
                                maxPixelSize: maxPixelSize,
                                headers: headers
                            )
                            let continuations: [CheckedContinuation<NSImage?, Never>] = self.lock.withLock {
                                guard !entry.isCompleted else { return [] }
                                entry.isCompleted = true
                                if let decoded, self.cacheGeneration == entry.generation {
                                    let cost = Int(decoded.size.width * decoded.size.height * 4)
                                    self.memoryCache.setObject(decoded, forKey: key as NSString, cost: max(cost, 1))
                                }
                                if self.inFlightEntries[key]?.id == entry.id {
                                    self.inFlightEntries.removeValue(forKey: key)
                                }
                                var pending: [CheckedContinuation<NSImage?, Never>] = []
                                pending.reserveCapacity(entry.waiters.count)
                                for waiter in entry.waiters.values {
                                    if let cont = waiter.continuation {
                                        pending.append(cont)
                                        waiter.continuation = nil
                                    }
                                    waiter.entry = nil
                                }
                                entry.waiters.removeAll()
                                return pending
                            }
                            for cont in continuations {
                                cont.resume(returning: decoded)
                            }
                        }
                    }

                    return nil
                }

                if let immediate = immediateResult {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let (contToResume, taskToCancel): (CheckedContinuation<NSImage?, Never>?, Task<Void, Never>?) = lock.withLock {
                slot.cancelled = true
                let cont = slot.continuation
                slot.continuation = nil
                var cancelTask: Task<Void, Never>? = nil
                if let entry = slot.entry {
                    entry.waiters.removeValue(forKey: waiterId)
                    slot.entry = nil
                    if entry.waiters.isEmpty && !entry.isCompleted {
                        entry.isCompleted = true
                        if inFlightEntries[key]?.id == entry.id {
                            inFlightEntries.removeValue(forKey: key)
                        }
                        cancelTask = entry.task
                    }
                }
                return (cont, cancelTask)
            }
            contToResume?.resume(returning: nil)
            taskToCancel?.cancel()
        }
    }

    private func fetchAndDecodeImage(url: URL, maxPixelSize: Int, headers: [String: String]) async -> NSImage? {
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        do {
            let (data, response) = try await session.data(for: request)
            if Task.isCancelled { return nil }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            return Self.decodeBitmapOffMainThread(data: data, maxPixelSize: maxPixelSize)
        } catch {
            return nil
        }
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

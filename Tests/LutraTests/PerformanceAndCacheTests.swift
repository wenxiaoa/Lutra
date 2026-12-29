import Foundation
import XCTest
@testable import Lutra

@MainActor
final class PerformanceAndCacheTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    // Valid 1x1 transparent PNG bytes
    private static let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "PerfCache")
        OrderedMockURLProtocol.reset()
    }

    override func tearDown() {
        OrderedMockURLProtocol.reset()
        sandbox?.cleanup()
        sandbox = nil
    }

    private func makeTestImageURL(name: String) throws -> URL {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "img.local"
        comps.port = 8096
        comps.path = "/emby/Items/\(name)/Images/Primary"
        return try XCTUnwrap(comps.url)
    }

    private func makeIsolatedImagePipeline() -> ImagePipeline {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [OrderedMockURLProtocol.self]
        let session = URLSession(configuration: cfg)
        return ImagePipeline(
            diskPath: "LutraTestImg_\(UUID().uuidString)",
            proxy: nil,
            sessionOverride: session
        )
    }

    // MARK: - 1. ImagePipeline Coalesced Waiter Cancellation Lifecycle

    func testImagePipelinePartialCancelKeepsDownloadAliveForOtherWaiter() async throws {
        let entered = AsyncSignal()
        let gate = DispatchSemaphore(value: 0)
        let png = Self.tinyPNG

        OrderedMockURLProtocol.reset { req in
            Task { await entered.signal() }
            _ = gate.wait(timeout: .now() + 5)
            return (
                HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!,
                png
            )
        }

        let pipeline = makeIsolatedImagePipeline()
        let url = try makeTestImageURL(name: "poster-shared")

        let waiter1 = Task { await pipeline.loadImage(from: url, maxPixelSize: 300) }
        let waiter2 = Task { await pipeline.loadImage(from: url, maxPixelSize: 300) }

        await entered.wait()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Cancel only waiter 1; waiter 2 must still receive the decoded image
        waiter1.cancel()
        let res1 = await waiter1.value
        XCTAssertNil(res1, "Cancelled waiter should receive nil promptly")
        XCTAssertEqual(pipeline.inFlightCountForTesting, 1, "Shared download must stay in-flight while waiter 2 is active")

        gate.signal()
        let res2 = await waiter2.value
        XCTAssertNotNil(res2, "Surviving waiter must still receive the decoded image")
        XCTAssertEqual(pipeline.inFlightCountForTesting, 0)
        XCTAssertEqual(OrderedMockURLProtocol.snapshotRecordedRequests().count, 1, "Coalesced requests must hit network only once")
    }

    func testImagePipelineAllWaitersCancelledRemovesInFlightEntry() async throws {
        let entered = AsyncSignal()
        let gate = DispatchSemaphore(value: 0)
        let png = Self.tinyPNG

        OrderedMockURLProtocol.reset { req in
            Task { await entered.signal() }
            _ = gate.wait(timeout: .now() + 5)
            return (
                HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!,
                png
            )
        }

        let pipeline = makeIsolatedImagePipeline()
        let url = try makeTestImageURL(name: "poster-abort")

        let waiter = Task { await pipeline.loadImage(from: url, maxPixelSize: 300) }
        await entered.wait()

        waiter.cancel()
        let res = await waiter.value
        XCTAssertNil(res)
        XCTAssertEqual(pipeline.inFlightCountForTesting, 0, "Cancelling the last waiter must clean up and cancel the in-flight entry")
        gate.signal()
    }

    // MARK: - 2. EmbyService Bounded In-Memory Caches

    func testEmbyServiceMemoryCachesEnforceUpperBounds() throws {
        let svc = sandbox.makeEmbyService(autoRestore: false)

        let totalMovies = EmbyService.maxMovieDetailCacheCount + 25
        for i in 0..<totalMovies {
            let item = try JSONDecoder().decode(
                EmbyItem.self,
                from: Data(#"{"Id":"m-\#(i)","Name":"Movie \#(i)","Type":"Movie"}"#.utf8)
            )
            svc.storeMovieDetailInCache(item)
        }

        XCTAssertEqual(svc.movieDetailMemoryCache.count, EmbyService.maxMovieDetailCacheCount)
        XCTAssertNil(svc.movieDetailMemoryCache["m-0"], "Oldest movie detail entry should be evicted")
        XCTAssertNotNil(svc.movieDetailMemoryCache["m-\(totalMovies - 1)"], "Newest movie detail entry should be retained")

        let sampleItem = try JSONDecoder().decode(
            EmbyItem.self,
            from: Data(#"{"Id":"f-sample","Name":"Franchise","Type":"Movie"}"#.utf8)
        )
        let totalFranchises = EmbyService.maxFranchiseCacheCount + 15
        for i in 0..<totalFranchises {
            svc.storeFranchiseInCache((title: "Series \(i)", items: [sampleItem]), for: ["f-\(i)"])
        }

        XCTAssertEqual(svc.franchiseCollectionCache.count, EmbyService.maxFranchiseCacheCount)
        XCTAssertNil(svc.franchiseCollectionCache["f-0"], "Oldest franchise entry should be evicted")
        XCTAssertNotNil(svc.franchiseCollectionCache["f-\(totalFranchises - 1)"], "Newest franchise entry should be retained")
    }

    // MARK: - 3. TrickplayController Side-Effect-Free Read & Async Scheduling

    private func makeSingleFrameBIF(frameBytes: Data) -> Data {
        var data = Data([0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A]) // magic (8)
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendLE32(0)       // version (offset 8)
        appendLE32(1)       // image count = 1 (offset 12)
        appendLE32(1000)    // timestamp multiplier ms = 1000 (offset 16)
        data.append(Data(repeating: 0, count: 44)) // reserved bytes to reach offset 64

        let payloadOffset = UInt32(64 + (1 + 1) * 8) // 80
        appendLE32(0)                                // frame 0 timestamp
        appendLE32(payloadOffset)                    // frame 0 offset
        appendLE32(0xFFFF_FFFF)                      // end sentinel timestamp
        appendLE32(payloadOffset + UInt32(frameBytes.count)) // end offset
        data.append(frameBytes)
        return data
    }

    func testTrickplayBifThumbnailIsSideEffectFreeAndRequestThumbnailDecodesAsync() async throws {
        let bifData = makeSingleFrameBIF(frameBytes: Self.tinyPNG)
        let archive = try XCTUnwrap(BIFArchive.parse(bifData))
        let controller = TrickplayController()
        controller.loadArchiveForTesting(archive)

        // Calling bifThumbnail(at:) directly must NOT mutate state or bump decodedRevision
        let before = controller.bifThumbnail(at: 0)
        XCTAssertNil(before)
        XCTAssertEqual(controller.decodedRevision, 0)

        // Explicit requestThumbnail(at:) decodes off-main-thread and bumps decodedRevision
        controller.requestThumbnail(at: 0)
        for _ in 0..<40 {
            if controller.decodedRevision > 0 { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertGreaterThan(controller.decodedRevision, 0)
        XCTAssertNotNil(controller.bifThumbnail(at: 0))
    }

    // MARK: - 4. OnlineSubtitleService Precompiled Regex & Temp Cache Pruning

    func testOnlineSubtitlePrecompiledRegexAndTempCachePruning() throws {
        XCTAssertEqual(OnlineSubtitleService.extractSeasonEpisodeCode(from: "Severance.s02e04.2160p"), "S02E04")
        XCTAssertEqual(OnlineSubtitleService.stripSeasonEpisodeTag(from: "Severance S02E04"), "Severance")
        XCTAssertTrue(OnlineSubtitleService.looksLikeSplitFragmentFilename("Show.S01E01-AVS9"))
        XCTAssertTrue(OnlineSubtitleService.looksLikeSplitFragmentFilename("Movie.part2"))
        XCTAssertFalse(OnlineSubtitleService.looksLikeSplitFragmentFilename("Movie.2025.WEB-DL.CHS-ENG"))

        let tempRoot = sandbox.rootDir.appendingPathComponent("PruneTemp", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let oldFile = tempRoot.appendingPathComponent("old.srt")
        let newFileA = tempRoot.appendingPathComponent("newA.srt")
        let newFileB = tempRoot.appendingPathComponent("newB.srt")

        try Data(repeating: 0x41, count: 100).write(to: oldFile)
        try Data(repeating: 0x42, count: 600).write(to: newFileA)
        try Data(repeating: 0x43, count: 600).write(to: newFileB)

        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600 * 48)], ofItemAtPath: oldFile.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: newFileA.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newFileB.path)

        // Age limit = 24h removes oldFile; size limit = 800 bytes evicts older newFileA while keeping newest newFileB
        OnlineSubtitleService.pruneTempUTF8Cache(at: tempRoot, maxAgeSeconds: 3600 * 24, maxTotalBytes: 800)

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path), "Expired temp subtitle must be pruned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: newFileA.path), "Older file exceeding byte cap must be evicted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newFileB.path), "Newest file within byte cap must be retained")
    }
}

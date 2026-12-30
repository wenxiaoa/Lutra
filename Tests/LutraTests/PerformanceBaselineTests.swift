import XCTest
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import Lutra

@MainActor
final class PerformanceBaselineTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUp() async throws {
        try await super.setUp()
        sandbox = try IsolatedTestSandbox(name: "perf-baseline")
        OrderedMockURLProtocol.reset()
    }

    override func tearDown() async throws {
        OrderedMockURLProtocol.reset()
        sandbox?.cleanup()
        sandbox = nil
        try await super.tearDown()
    }

    func testFavoriteFilterAndOverlayPerformance1000Items() async throws {
        let p = SavedServerProfile(
            id: "perf-prof",
            name: "Perf Server",
            primaryURL: "https://mock.example.invalid",
            backupURLs: [],
            activeURL: "https://mock.example.invalid",
            apiPrefix: "/emby",
            userId: "u-perf",
            username: "tester",
            accessToken: "",
            lastConnectedAt: Date()
        )
        sandbox.credentialStore.seedToken("tok-perf", for: p.id)
        sandbox.defaults.set(try JSONEncoder().encode([p]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(p.id, forKey: "emby_active_profile_id")
        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)

        let totalCount = 1_000
        let allItems: [[String: Any]] = (1...totalCount).map { idx in
            [
                "Id": "fav-\(idx)",
                "Name": "Benchmark Movie \(idx)",
                "Type": "Movie",
                "RunTimeTicks": 72000000000,
                "UserData": [
                    "IsFavorite": true,
                    "Played": idx % 5 != 0
                ]
            ]
        }
        OrderedMockURLProtocol.reset { req in
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let start = Int(q.first { $0.name == "StartIndex" }?.value ?? "0") ?? 0
            let limit = Int(q.first { $0.name == "Limit" }?.value ?? "300") ?? 300
            let filters = q.first { $0.name == "Filters" }?.value ?? ""
            let pool: [[String: Any]]
            if filters.contains("IsUnplayed") {
                pool = allItems.filter { ($0["UserData"] as? [String: Any])?["Played"] as? Bool == false }
            } else {
                pool = allItems
            }
            let slice = Array(pool.dropFirst(start).prefix(limit))
            let payload = (try? JSONSerialization.data(withJSONObject: ["Items": slice, "TotalRecordCount": pool.count])) ?? Data()
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let full = await svc.fetchAllFavoritesResult()
        let fullMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let t1 = CFAbsoluteTimeGetCurrent()
        let unplayed = await svc.fetchAllFavoritesResult(watchedFilter: false)
        let filterMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0

        XCTAssertTrue(full.didSucceed)
        XCTAssertEqual(full.items.count, totalCount)
        XCTAssertTrue(unplayed.didSucceed)
        XCTAssertEqual(unplayed.items.count, 200)
        XCTAssertLessThan(fullMs, 5_000, "1,000-item paginated favorites took \(fullMs) ms")
        XCTAssertLessThan(filterMs, 5_000, "Filtered 1,000-item favorites took \(filterMs) ms")
        print(String(format: "[PerfBaseline] Favorites 1000 items: full=%.1f ms, filtered=%.1f ms", fullMs, filterMs))
    }

    func testImagePipelineDecodeAndTrim200Cards() throws {
        let width = 320
        let height = 480
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.25, green: 0.45, blue: 0.80, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let pngData = out as Data

        let t0 = CFAbsoluteTimeGetCurrent()
        var decodedTotalBytes = 0
        for _ in 0..<200 {
            let result = try XCTUnwrap(ImagePipeline.decodeBitmapOffMainThread(data: pngData, maxPixelSize: 480))
            decodedTotalBytes += result.1
        }
        let decodeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertGreaterThan(decodedTotalBytes, 0)
        XCTAssertLessThan(decodeMs, 10_000, "Decoding 200 cards took \(decodeMs) ms")

        let tempCacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("LutraPerfTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempCacheDir) }
        let pipeline = ImagePipeline(diskPath: tempCacheDir.path)
        pipeline.trimMemoryCache()
        pipeline.clearAllCaches()
        print(String(format: "[PerfBaseline] ImageIO decode 200 cards: total=%.1f ms (avg=%.2f ms/card, decoded=%.1f MB)", decodeMs, decodeMs / 200.0, Double(decodedTotalBytes) / (1024.0 * 1024.0)))
    }
}

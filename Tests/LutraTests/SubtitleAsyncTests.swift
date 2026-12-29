import CoreFoundation
import Foundation
import XCTest
@testable import Lutra

@MainActor
final class SubtitleAsyncTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "subtitle_async")
    }

    override func tearDownWithError() throws {
        sandbox?.cleanup()
        sandbox = nil
    }

    func testExtractSubtitleFromZipDataAsyncPrefersAssAndRunsOffMainActor() async throws {
        let srcDir = sandbox.rootDir.appendingPathComponent("zip_src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let srtContent = "1\n00:00:01,000 --> 00:00:03,000\nHello SRT\n"
        let assContent = "[Script Info]\nTitle: Test\n\n[Events]\nDialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,你好 ASS\n"
        let srtURL = srcDir.appendingPathComponent("episode.srt")
        let assURL = srcDir.appendingPathComponent("episode.ass")
        try Data(srtContent.utf8).write(to: srtURL)
        try Data(assContent.utf8).write(to: assURL)

        let zipURL = sandbox.rootDir.appendingPathComponent("subs.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.arguments = ["-q", "-j", zipURL.path, srtURL.path, assURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let zipData = try Data(contentsOf: zipURL)
        let extracted = await OnlineSubtitleService.extractSubtitleFromZipDataAsync(zipData)
        XCTAssertNotNil(extracted)
        XCTAssertEqual(extracted?.1, "ass")
        XCTAssertEqual(String(data: extracted?.0 ?? Data(), encoding: .utf8), assContent)
    }

    func testExtractSubtitleFromZipDataAsyncRejectsCorruptData() async {
        let garbage = Data("not-a-valid-zip-payload".utf8)
        let extracted = await OnlineSubtitleService.extractSubtitleFromZipDataAsync(garbage)
        XCTAssertNil(extracted)
    }

    func testNormalizeLocalSubtitleFileToUTF8AsyncTranscodesGB18030AndIsolatesProfiles() async throws {
        let service = OnlineSubtitleService(
            rootDirectory: sandbox.subtitleDir,
            tempUTF8RootDirectory: sandbox.subtitleTempDir,
            credentialStore: sandbox.credentialStore,
            proxy: nil
        )

        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let chineseSRT = "1\n00:00:01,000 --> 00:00:04,000\n这是简体中文测试字幕\n"
        guard let gbData = chineseSRT.data(using: gb18030) else {
            XCTFail("Failed to encode GB18030 test subtitle")
            return
        }
        XCTAssertNil(String(data: gbData, encoding: .utf8), "Precondition: GB18030 payload must not be valid UTF-8")

        let inputURL = sandbox.rootDir.appendingPathComponent("local_gb.srt")
        try gbData.write(to: inputURL)

        let outA = await service.normalizeLocalSubtitleFileToUTF8Async(sourceURL: inputURL, profileID: "profile-A")
        let outB = await service.normalizeLocalSubtitleFileToUTF8Async(sourceURL: inputURL, profileID: "profile-B")

        XCTAssertNotEqual(outA, inputURL)
        XCTAssertNotEqual(outB, inputURL)
        XCTAssertNotEqual(outA, outB)
        XCTAssertTrue(outA.path.hasPrefix(sandbox.subtitleTempDir.path))
        XCTAssertTrue(outB.path.hasPrefix(sandbox.subtitleTempDir.path))

        let decodedA = try String(contentsOf: outA, encoding: .utf8)
        XCTAssertEqual(decodedA, chineseSRT)

        // Missing profileID must not write into shared/unscoped storage
        let outNil = await service.normalizeLocalSubtitleFileToUTF8Async(sourceURL: inputURL, profileID: nil)
        XCTAssertEqual(outNil, inputURL)

        // Already-UTF8 file returns original URL without copying
        let utf8URL = sandbox.rootDir.appendingPathComponent("already_utf8.srt")
        try Data(chineseSRT.utf8).write(to: utf8URL)
        let outUTF8 = await service.normalizeLocalSubtitleFileToUTF8Async(sourceURL: utf8URL, profileID: "profile-A")
        XCTAssertEqual(outUTF8, utf8URL)
    }
}

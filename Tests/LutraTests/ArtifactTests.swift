import Foundation
import XCTest
@testable import Lutra

final class ArtifactTests: XCTestCase {
    private func repoRootURL() -> URL {
        // Tests/LutraTests/ArtifactTests.swift -> repo root is 3 levels up
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func runProcess(_ executable: String, arguments: [String], cwd: URL) throws -> (status: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = cwd
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @MainActor
    func testURLNormalizationForLocalIPDotLocalAndHTTPSDomain() {
        let sep = ":" + "/" + "/"
        let lanHost = ["10", "0", "1", "50"].joined(separator: ".")
        let domainHost = ["media", "example", "invalid"].joined(separator: ".")
        XCTAssertEqual(EmbyService.normalizeServerURL("\(lanHost):8096/"), "http\(sep)\(lanHost):8096")
        XCTAssertEqual(EmbyService.normalizeServerURL("localhost:8096///"), "http\(sep)localhost:8096")
        XCTAssertEqual(EmbyService.normalizeServerURL("https\(sep)\(domainHost)/emby/"), "https\(sep)\(domainHost)")
        XCTAssertEqual(EmbyService.normalizeServerURL("  http\(sep)\(domainHost):8096/  "), "http\(sep)\(domainHost):8096")
    }

    func testClientIdentityProducesDynamicVersionAndPlatformUA() {
        XCTAssertFalse(ClientIdentity.appVersion.isEmpty)
        XCTAssertFalse(ClientIdentity.userAgent.isEmpty)
        XCTAssertTrue(ClientIdentity.userAgent.hasPrefix("Lutra/"))
    }

    func testTVOSProjectSpecAndGeneratedInfoPlistPreserveVersionVariablesAndATS() throws {
        let root = repoRootURL()
        let projectYml = root.appendingPathComponent("tvOS/project.yml")
        let ymlContent = try String(contentsOf: projectYml, encoding: .utf8)
        XCTAssertTrue(ymlContent.contains("CFBundleShortVersionString: \"$(MARKETING_VERSION)\""))
        XCTAssertTrue(ymlContent.contains("CFBundleVersion: \"$(CURRENT_PROJECT_VERSION)\""))
        XCTAssertTrue(ymlContent.contains("NSAllowsLocalNetworking: true"))
        XCTAssertFalse(ymlContent.contains("NSAllowsArbitraryLoads: true"), "Must not set NSAllowsArbitraryLoads alongside NSAllowsLocalNetworking")

        // If xcodegen is installed, run it twice inside an isolated temporary copy so `swift test`
        // never overwrites local signing settings (DEVELOPMENT_TEAM) in the working repository.
        let xcodegenCandidates = ["/opt/homebrew/bin/xcodegen", "/usr/local/bin/xcodegen"]
        if let xcodegenPath = xcodegenCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let fm = FileManager.default
            let tempRoot = fm.temporaryDirectory.appendingPathComponent("lutra-xcodegen-test-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempRoot) }

            let tempTVOS = tempRoot.appendingPathComponent("tvOS", isDirectory: true)
            try fm.createDirectory(at: tempTVOS, withIntermediateDirectories: true)

            // Copy mutable spec/plist/entitlements and symlink read-only source/resource folders
            try fm.copyItem(at: root.appendingPathComponent("tvOS/project.yml"), to: tempTVOS.appendingPathComponent("project.yml"))
            try fm.copyItem(at: root.appendingPathComponent("tvOS/Info.plist"), to: tempTVOS.appendingPathComponent("Info.plist"))
            try fm.copyItem(at: root.appendingPathComponent("tvOS/LutraTV.entitlements"), to: tempTVOS.appendingPathComponent("LutraTV.entitlements"))
            try fm.createSymbolicLink(at: tempTVOS.appendingPathComponent("Sources"), withDestinationURL: root.appendingPathComponent("tvOS/Sources"))
            try fm.createSymbolicLink(at: tempTVOS.appendingPathComponent("Resources"), withDestinationURL: root.appendingPathComponent("tvOS/Resources"))
            try fm.createSymbolicLink(at: tempRoot.appendingPathComponent("Sources"), withDestinationURL: root.appendingPathComponent("Sources"))

            for round in 1...2 {
                let res = try runProcess(xcodegenPath, arguments: ["generate", "--spec", "tvOS/project.yml"], cwd: tempRoot)
                XCTAssertEqual(res.status, 0, "xcodegen round \(round) failed: \(res.output)")
            }

            let plistURL = tempTVOS.appendingPathComponent("Info.plist")
            let lint = try runProcess("/usr/bin/plutil", arguments: ["-lint", plistURL.path], cwd: tempRoot)
            XCTAssertEqual(lint.status, 0, "plutil -lint failed: \(lint.output)")

            let plistData = try Data(contentsOf: plistURL)
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
            XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, "$(MARKETING_VERSION)")
            XCTAssertEqual(plist["CFBundleVersion"] as? String, "$(CURRENT_PROJECT_VERSION)")

            let ats = try XCTUnwrap(plist["NSAppTransportSecurity"] as? [String: Any])
            XCTAssertEqual(ats["NSAllowsLocalNetworking"] as? Bool, true)
            XCTAssertNil(ats["NSAllowsArbitraryLoads"], "NSAllowsArbitraryLoads must not be enabled alongside NSAllowsLocalNetworking")
        }
    }
}

import Foundation
import XCTest
@testable import Lutra

final class DownloadTests: XCTestCase {
    private var tempRoot: URL!
    private var fakeHome: URL!
    private var fakeBin: URL!
    private var outDir: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LutraDownloadTests_\(UUID().uuidString)", isDirectory: true)
        fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        fakeBin = tempRoot.appendingPathComponent("bin", isDirectory: true)
        outDir = tempRoot.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func buildTestIPA(at dstIPA: URL, bundleId: String, shortVersion: String) throws {
        let stage = tempRoot.appendingPathComponent("stage_\(UUID().uuidString)", isDirectory: true)
        let appDir = stage.appendingPathComponent("Payload/LutraTV.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stage) }

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleId,
            "CFBundleShortVersionString": shortVersion,
            "CFBundleVersion": "15"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appDir.appendingPathComponent("Info.plist"))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.arguments = ["-qr", dstIPA.path, "Payload"]
        proc.currentDirectoryURL = stage
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    private func installFakeGH(mode: String, sourceIPA: URL? = nil) throws {
        let ghPath = fakeBin.appendingPathComponent("gh")
        let ipaCopyLine = sourceIPA.map { "cp \"\($0.path)\" \"$DIR/LutraTV-\(ClientIdentity.fallbackVersion)-tvOS.ipa\"" } ?? ""
        let script = """
        #!/usr/bin/env bash
        set -euo pipefail
        if [[ "$1" == "auth" ]]; then
          exit 0
        fi
        if [[ "$1" == "run" && "$2" == "list" ]]; then
          echo "999999"
          exit 0
        fi
        if [[ "$1" == "run" && "$2" == "watch" ]]; then
          exit 0
        fi
        if [[ "$1" == "run" && "$2" == "download" ]]; then
          DIR=""
          while [[ $# -gt 0 ]]; do
            if [[ "$1" == "--dir" ]]; then
              DIR="$2"
              shift 2
            else
              shift
            fi
          done
          case "\(mode)" in
            fail)
              echo "simulated download failure" >&2
              exit 1
              ;;
            corrupt)
              printf 'NOT_A_VALID_ZIP_ARCHIVE' > "$DIR/LutraTV-\(ClientIdentity.fallbackVersion)-tvOS.ipa"
              exit 0
              ;;
            copy)
              \(ipaCopyLine)
              exit 0
              ;;
          esac
        fi
        exit 1
        """
        try script.write(to: ghPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ghPath.path)
    }

    private func runFetchScript() throws -> (status: Int32, output: String) {
        let root = repoRootURL()
        let scriptPath = root.appendingPathComponent("deploy/fetch_tvos_ipa.sh").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptPath, "--sha", "352a8c6000000000000000000000000000000000", "--out-dir", outDir.path]
        proc.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = fakeHome.path
        env["PATH"] = "\(fakeBin.path):/usr/bin:/bin:/usr/sbin:/sbin"
        env["LUTRA_NO_OPEN"] = "1"
        env["LUTRA_POLL_ATTEMPTS"] = "1"
        env["LUTRA_POLL_SLEEP"] = "0"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testFailedCorruptWrongMetadataPreserveSiblingFilesAndOldIPA() throws {
        let sibling = outDir.appendingPathComponent("keep-me.txt")
        let existingIPA = outDir.appendingPathComponent("LutraTV-\(ClientIdentity.fallbackVersion)-tvOS.ipa")
        try "sibling-data".write(to: sibling, atomically: true, encoding: .utf8)
        try "old-ipa-bytes".write(to: existingIPA, atomically: true, encoding: .utf8)

        // 1. Download failure
        try installFakeGH(mode: "fail")
        let failRes = try runFetchScript()
        XCTAssertNotEqual(failRes.status, 0)
        XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "sibling-data")
        XCTAssertEqual(try String(contentsOf: existingIPA, encoding: .utf8), "old-ipa-bytes")

        // 2. Corrupt ZIP
        try installFakeGH(mode: "corrupt")
        let corruptRes = try runFetchScript()
        XCTAssertNotEqual(corruptRes.status, 0)
        XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "sibling-data")
        XCTAssertEqual(try String(contentsOf: existingIPA, encoding: .utf8), "old-ipa-bytes")

        // 3. Wrong bundle ID
        let wrongBundleIPA = tempRoot.appendingPathComponent("wrong_bundle.ipa")
        try buildTestIPA(at: wrongBundleIPA, bundleId: "com.evil.other", shortVersion: ClientIdentity.fallbackVersion)
        try installFakeGH(mode: "copy", sourceIPA: wrongBundleIPA)
        let wrongBundleRes = try runFetchScript()
        XCTAssertNotEqual(wrongBundleRes.status, 0)
        XCTAssertEqual(try String(contentsOf: existingIPA, encoding: .utf8), "old-ipa-bytes")

        // 4. Wrong version
        let wrongVersionIPA = tempRoot.appendingPathComponent("wrong_version.ipa")
        try buildTestIPA(at: wrongVersionIPA, bundleId: "com.local.lutra.tv", shortVersion: "1.0")
        try installFakeGH(mode: "copy", sourceIPA: wrongVersionIPA)
        let wrongVersionRes = try runFetchScript()
        XCTAssertNotEqual(wrongVersionRes.status, 0)
        XCTAssertEqual(try String(contentsOf: existingIPA, encoding: .utf8), "old-ipa-bytes")

        // 5. Valid IPA atomically replaces only the target file and keeps sibling untouched
        let validIPA = tempRoot.appendingPathComponent("valid.ipa")
        try buildTestIPA(at: validIPA, bundleId: "com.local.lutra.tv", shortVersion: ClientIdentity.fallbackVersion)
        try installFakeGH(mode: "copy", sourceIPA: validIPA)
        let okRes = try runFetchScript()
        XCTAssertEqual(okRes.status, 0, "Valid IPA download failed: \(okRes.output)")
        XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "sibling-data")
        XCTAssertEqual(try Data(contentsOf: existingIPA), try Data(contentsOf: validIPA))

        // Ensure no leftover .lutra-fetch.* temp directories
        let children = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        XCTAssertFalse(children.contains(where: { $0.hasPrefix(".lutra-fetch.") }))
    }
}

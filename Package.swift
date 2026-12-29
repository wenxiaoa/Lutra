// swift-tools-version: 5.10
import Foundation
import PackageDescription

let homebrewPrefix = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew"
let homebrewLibDir = "\(homebrewPrefix)/lib"
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let embeddedMPVLibDir = "\(packageDir)/.build/embedded-mpv/lib"
let hasEmbeddedMPV = FileManager.default.fileExists(atPath: "\(embeddedMPVLibDir)/libmpv.2.dylib")

var mpvLinkerFlags: [String] = []
if hasEmbeddedMPV {
    mpvLinkerFlags.append(contentsOf: [
        "-L\(embeddedMPVLibDir)",
        "-Xlinker", "-rpath", "-Xlinker", embeddedMPVLibDir
    ])
}
mpvLinkerFlags.append(contentsOf: [
    "-L\(homebrewLibDir)",
    "-lmpv",
    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
    "-Xlinker", "-rpath", "-Xlinker", homebrewLibDir
])

let package = Package(
    name: "Lutra",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "Lutra", targets: ["Lutra"])
    ],
    targets: [
        .target(
            name: "CMPV",
            path: "Sources/CMPV",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("OpenGL"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .executableTarget(
            name: "Lutra",
            dependencies: ["CMPV"],
            path: "Sources/Lutra",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("MediaPlayer"),
                .unsafeFlags(mpvLinkerFlags)
            ]
        ),
        .testTarget(
            name: "LutraTests",
            dependencies: ["Lutra"],
            path: "Tests/LutraTests"
        )
    ]
)

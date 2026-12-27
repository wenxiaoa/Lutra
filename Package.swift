// swift-tools-version: 5.10
import Foundation
import PackageDescription

let homebrewPrefix = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew"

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
                .linkedFramework("Security"),
                .linkedFramework("MediaPlayer"),
                .unsafeFlags([
                    "-L\(homebrewPrefix)/lib",
                    "-lmpv",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "\(homebrewPrefix)/lib"
                ])
            ]
        ),
        .testTarget(
            name: "LutraTests",
            dependencies: ["Lutra"],
            path: "Tests/LutraTests"
        )
    ]
)

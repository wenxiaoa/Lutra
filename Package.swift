// swift-tools-version: 5.10
import PackageDescription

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
                    "-L/opt/homebrew/lib",
                    "-lmpv",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/lib"
                ])
            ]
        )
    ]
)

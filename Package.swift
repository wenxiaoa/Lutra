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
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "Lutra",
            dependencies: ["CMPV"],
            path: "Sources/Lutra",
            linkerSettings: [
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

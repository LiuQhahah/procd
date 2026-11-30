// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "procd",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "procd",
            path: "Sources/procd"
        )
    ]
)

// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Afterward",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "Afterward", targets: ["Afterward"])],
    targets: [
        .executableTarget(
            name: "Afterward",
            path: "Sources/Clipping",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        )
    ]
)

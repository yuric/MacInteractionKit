// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacInteractionKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MacInteractionKit", targets: ["MacInteractionKit"])],
    targets: [
        .target(name: "MacInteractionKit"),
        .executableTarget(name: "CaptureCheck", dependencies: ["MacInteractionKit"]),
        .testTarget(name: "MacInteractionKitTests", dependencies: ["MacInteractionKit"])
    ]
)

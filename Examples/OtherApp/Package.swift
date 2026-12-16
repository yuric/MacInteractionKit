// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "OtherApp", platforms: [.macOS(.v14)], dependencies: [
    .package(name: "MacInteractionKit", path: "../..")
], targets: [
    .executableTarget(name: "OtherApp", dependencies: [.product(name: "MacInteractionKit", package: "MacInteractionKit")])
])

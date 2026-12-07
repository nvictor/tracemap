// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TracemapCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "TracemapCore", targets: ["TracemapCore"])],
    targets: [
        .target(name: "TracemapCore"),
        .testTarget(name: "TracemapCoreTests", dependencies: ["TracemapCore"]),
    ],
    swiftLanguageModes: [.v5]
)

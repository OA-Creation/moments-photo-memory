// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MomentsCore",
    // iOS: the planned iPhone app shares this package. macOS 15 and iOS 18
    // are the same generation, so availability checks line up one to one.
    platforms: [.macOS("15.0"), .iOS("18.0")],
    products: [
        .library(name: "MomentsCore", targets: ["MomentsCore"]),
    ],
    targets: [
        .target(name: "MomentsCore"),
        .testTarget(name: "MomentsCoreTests", dependencies: ["MomentsCore"]),
        // The trial of the new sharing structure. No product offers it, so
        // neither app can use it. The publisher knows Mine and nothing else:
        // it has no way to name what other people gave.
        .target(name: "MineStore"),
        .target(name: "MinePublisher", dependencies: ["MineStore"]),
        .testTarget(name: "MineTests", dependencies: ["MineStore", "MinePublisher"]),
    ]
)

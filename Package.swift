// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GhostDeepDarkDive",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DiveCore", resources: [.embedInCode("FastScreen.js")]),
        .target(name: "DiveMac", dependencies: ["DiveCore"]),
        .executableTarget(name: "DeepDarkDive", dependencies: ["DiveCore", "DiveMac"]),
        .executableTarget(name: "DiveProbe", dependencies: ["DiveCore", "DiveMac"]),
        .testTarget(name: "DiveCoreTests", dependencies: ["DiveCore", "DiveMac", "DiveProbe", "DeepDarkDive"]),
    ]
)

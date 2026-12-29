// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GhostDeepDarkDive",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/teunlao/swift-ai-sdk.git", exact: "0.20.0")
    ],
    targets: [
        .target(name: "FreefallInput", path: "Vendor/FreefallInput", swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "DiveCore", resources: [.embedInCode("FastScreen.js")]),
        .target(
            name: "DiveMac",
            dependencies: [
                "DiveCore", "FreefallInput",
                .product(name: "SwiftAISDK", package: "swift-ai-sdk"),
                .product(name: "OpenAICompatibleProvider", package: "swift-ai-sdk"),
            ]),
        .executableTarget(name: "DeepDarkDive", dependencies: ["DiveCore", "DiveMac"]),
        .executableTarget(name: "DiveProbe", dependencies: ["DiveCore", "DiveMac"]),
        .testTarget(
            name: "DiveCoreTests",
            dependencies: ["DiveCore", "DiveMac", "DiveProbe", "DeepDarkDive", "FreefallInput"]),
    ]
)

// swift-tools-version: 5.9

import PackageDescription

// Decoding and sorting a million splats is per-row Swift; unoptimized it takes many
// times longer, which made a debug build of the app unusable on large scenes.
let optimizedInDebug: [SwiftSetting] = [.unsafeFlags(["-O"], .when(configuration: .debug))]

let package = Package(
    name: "MetalSplatter",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "PLYIO",
            targets: [ "PLYIO" ]
        ),
        .library(
            name: "SplatIO",
            targets: [ "SplatIO" ]
        ),
        .library(
            name: "MetalSplatter",
            targets: [ "MetalSplatter" ]
        ),
        .library(
            name: "SampleBoxRenderer",
            targets: [ "SampleBoxRenderer" ]
        ),
    ],
    targets: [
        .target(
            name: "Zstd",
            path: "Zstd",
            exclude: ["LICENSE"],
            sources: ["lib/common", "lib/compress", "lib/decompress"],
            publicHeadersPath: "include",
            cSettings: [
                .define("ZSTD_LEGACY_SUPPORT", to: "0"),
                .define("ZSTD_DISABLE_ASM"),
            ]
        ),
        .target(
            name: "SPZCodec",
            dependencies: ["Zstd"],
            path: "SPZCodec",
            exclude: ["LICENSE", "provenance.json"],
            sources: ["spz"],
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "PLYIO",
            path: "PLYIO",
            exclude: [ "Tests", "TestData" ],
            sources: [ "Sources" ],
            swiftSettings: optimizedInDebug
        ),
        .testTarget(
            name: "PLYIOTests",
            dependencies: [ "PLYIO" ],
            path: "PLYIO",
            exclude: [ "Sources" ],
            sources: [ "Tests" ],
            resources: [ .copy("TestData") ]
        ),
        .target(
            name: "SplatIO",
            dependencies: [ "PLYIO", "SPZCodec" ],
            path: "SplatIO",
            exclude: [ "Tests", "TestData" ],
            sources: [ "Sources" ],
            swiftSettings: optimizedInDebug
        ),
        .testTarget(
            name: "SplatIOTests",
            dependencies: [ "SplatIO", "SPZCodec", "Zstd" ],
            path: "SplatIO",
            exclude: [ "Sources" ],
            sources: [ "Tests" ],
            resources: [ .copy("TestData") ]
        ),
        .target(
            name: "MetalSplatter",
            dependencies: [ "PLYIO", "SplatIO" ],
            path: "MetalSplatter",
            exclude: [ "Tests" ],
            sources: [ "Sources" ],
            resources: [ .process("Resources") ],
            swiftSettings: optimizedInDebug
        ),
        .testTarget(
            name: "MetalSplatterTests",
            dependencies: [ "MetalSplatter", "SplatIO" ],
            path: "MetalSplatter/Tests"
        ),
        .target(
            name: "SampleBoxRenderer",
            path: "SampleBoxRenderer",
            sources: [ "Sources" ],
            resources: [ .process("Resources") ]
        ),
    ],
    cxxLanguageStandard: .cxx17
)

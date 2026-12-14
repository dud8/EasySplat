// swift-tools-version: 6.0
import Foundation
import PackageDescription

// swiftc passes --sysroot to clang, which ignores it for SDK version checks (needs -isysroot
// or SDKROOT, and swift build drops SDKROOT). Without this the binary gets tagged with the
// deployment target and falls back to the pre-macOS 26 toolbar look
let linkedSDKSettings: [LinkerSetting] = {
    guard let sdk = Context.environment["SDKROOT"], sdk.hasPrefix("/"),
          FileManager.default.fileExists(atPath: sdk + "/SDKSettings.json")
    else { return [] }
    return [.unsafeFlags(["-Xclang-linker", "-isysroot", "-Xclang-linker", sdk])]
}()

let package = Package(
    name: "EasySplat",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "EasySplatCore", targets: ["EasySplatCore"]),
        .executable(name: "EasySplatApp", targets: ["EasySplatApp"])
    ],
    dependencies: [
        .package(path: "ThirdParty/MetalSplatter")
    ],
    targets: [
        .target(
            name: "EasySplatCore",
            dependencies: [
                .product(name: "SplatIO", package: "MetalSplatter")
            ],
            path: "EasySplatCore/Sources/EasySplatCore"
        ),
        .executableTarget(
            name: "EasySplatApp",
            dependencies: [
                "EasySplatCore",
                .product(name: "MetalSplatter", package: "MetalSplatter"),
                .product(name: "SplatIO", package: "MetalSplatter")
            ],
            path: "EasySplatApp",
            exclude: [
                "Resources/EasySplatAppIcon.icns",
                "Resources/EasySplat.icon",
                "Resources/Assets.car"
            ],
            resources: [
                .copy("Resources/project_home_url.txt")
            ],
            linkerSettings: linkedSDKSettings
        ),
        .testTarget(
            name: "EasySplatCoreTests",
            dependencies: ["EasySplatCore"],
            path: "EasySplatCore/Tests/EasySplatCoreTests"
        ),
        .testTarget(
            name: "EasySplatAppTests",
            dependencies: [
                "EasySplatApp",
                "EasySplatCore",
            ],
            path: "EasySplatAppTests"
        )
    ]
)

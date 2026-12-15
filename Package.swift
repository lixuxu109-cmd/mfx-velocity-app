// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MFXApp",
    platforms: [
        .macOS(.v12), // host build for CI; iOS via project.yml below
        .iOS(.v16)
    ],
    products: [
        .library(name: "MFXCore", targets: ["MFXCore"]),
        .executable(name: "MFXScanTool", targets: ["MFXScanTool"]),
        .executable(name: "VerifyCore", targets: ["VerifyCore"]),
        .executable(name: "MFXReplay", targets: ["MFXReplay"])
    ],
    targets: [
        // Core layer: BLE client, data parser, session recorder, models.
        // Depends only on Foundation + CoreBluetooth, so it builds and tests
        // on a plain Swift toolchain without Xcode (SwiftUI needs the
        // @State macro plugin that ships only with full Xcode).
        .target(
            name: "MFXCore",
            path: "Sources/MFXCore"
        ),
        // The SwiftUI app itself is built by the Xcode project generated from
        // project.yml (`xcodegen generate` → MFXApp.xcodeproj), because it
        // needs the iOS SDK and the SwiftUI preview/macro support in Xcode.
        // Hardware probe tool: scan / connect / dump GATT tree / capture
        // raw notification frames for protocol reverse engineering.
        // macOS-only (needs CoreBluetooth host access for testing).
        .executableTarget(
            name: "MFXScanTool",
            path: "Sources/MFXScanTool"
        ),
        // Standalone test runner for the core layer, works without Xcode.
        // Mirrors the XCTest test logic in Tests/MFXAppTests/MFXSessionRecorderTests.swift.
        .executableTarget(
            name: "VerifyCore",
            dependencies: ["MFXCore"],
            path: "Sources/VerifyCore"
        ),
        .executableTarget(
            name: "MFXReplay",
            dependencies: ["MFXCore"],
            path: "Sources/MFXReplay"
        ),
        .testTarget(
            name: "MFXAppTests",
            dependencies: ["MFXCore"],
            path: "Tests/MFXAppTests"
        )
    ]
)

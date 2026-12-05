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
        .executable(name: "MFXApp", targets: ["MFXApp"]),
        .executable(name: "MFXScanTool", targets: ["MFXScanTool"])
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
        .executableTarget(
            name: "MFXApp",
            dependencies: ["MFXCore"],
            path: "Sources/MFXApp"
        ),
        // Hardware probe tool: scan / connect / dump GATT tree / capture
        // raw notification frames for protocol reverse engineering.
        // macOS-only (needs CoreBluetooth host access for testing).
        .executableTarget(
            name: "MFXScanTool",
            path: "Sources/MFXScanTool"
        ),
        .testTarget(
            name: "MFXAppTests",
            dependencies: ["MFXCore"],
            path: "Tests/MFXAppTests"
        )
    ]
)

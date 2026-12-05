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
        .executable(name: "MFXApp", targets: ["MFXApp"])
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
        .testTarget(
            name: "MFXAppTests",
            dependencies: ["MFXCore"],
            path: "Tests/MFXAppTests"
        )
    ]
)

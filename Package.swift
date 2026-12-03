// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MFXApp",
    platforms: [
        .macOS(.v12), // host build for CI; iOS via project.yml below
        .iOS(.v16)
    ],
    products: [
        .executable(name: "MFXApp", targets: ["MFXApp"])
    ],
    targets: [
        .executableTarget(
            name: "MFXApp",
            path: "Sources/MFXApp"
        ),
        .testTarget(
            name: "MFXAppTests",
            dependencies: ["MFXApp"],
            path: "Tests/MFXAppTests"
        )
    ]
)

// swift-tools-version: 5.10
// AU NAM Capture: host an Audio Unit, render NAM's capture signal through it, and train an
// A2 Neural Amp Modeler (.nam) file natively on Apple Silicon with MLX.
//
// Build with xcodebuild (not `swift build`): MLX's Metal shaders are only compiled by
// Xcode's build system. See scripts/build_app.sh.

import PackageDescription

let package = Package(
    name: "NAMCapture",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NAMKit", targets: ["NAMKit"]),
        .executable(name: "NAMCapture", targets: ["NAMCaptureApp"]),
        .executable(name: "nam-train", targets: ["nam-train"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.30.0"),
    ],
    targets: [
        .target(
            name: "NAMKit",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
            ],
            resources: [.copy("Resources/loudness_input.wav")]
        ),
        .executableTarget(
            name: "NAMCaptureApp",
            dependencies: ["NAMKit"]
        ),
        .executableTarget(
            name: "nam-train",
            dependencies: ["NAMKit"]
        ),
        .testTarget(
            name: "NAMKitTests",
            dependencies: ["NAMKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)

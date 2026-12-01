// swift-tools-version: 6.0
import Foundation
import PackageDescription

/// Static sherpa-onnx libraries fetched by `scripts/fetch-sherpa` (the keyword spotter's runtime).
let sherpaLibraries = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".sherpa/lib").path

let package = Package(
    name: "wstt",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "WSTTCore", targets: ["WSTTCore"]),
        .executable(name: "wstt", targets: ["wstt"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.15.6"),
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", revision: "e0de9e79d69c24a1277982bb3d8fafc4da5ce035"),
        .package(url: "https://github.com/ml-explore/mlx-swift.git", from: "0.33.0"),
    ],
    targets: [
        .target(
            name: "CSherpaOnnx",
            linkerSettings: [
                .unsafeFlags(["-L\(sherpaLibraries)"]),
                .linkedLibrary("sherpa-onnx-c-api"),
                .linkedLibrary("sherpa-onnx-core"),
                .linkedLibrary("sherpa-onnx-kaldifst-core"),
                .linkedLibrary("sherpa-onnx-fstfar"),
                .linkedLibrary("sherpa-onnx-fst"),
                .linkedLibrary("kaldi-decoder-core"),
                .linkedLibrary("kaldi-native-fbank-core"),
                .linkedLibrary("kissfft-float"),
                .linkedLibrary("ssentencepiece_core"),
                .linkedLibrary("onnxruntime"),
                .linkedLibrary("c++"),
                .linkedFramework("Foundation"),
                .linkedFramework("Accelerate"),
            ]
        ),
        .target(
            name: "WSTTCore",
            dependencies: [
                "CSherpaOnnx",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        .executableTarget(
            name: "wstt",
            dependencies: ["WSTTCore"],
            linkerSettings: [
                // Gives the binary its own microphone-permission identity.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Resources/Info.plist"])
            ]
        ),
        .testTarget(
            name: "WSTTCoreTests",
            dependencies: [
                "WSTTCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
    ]
)

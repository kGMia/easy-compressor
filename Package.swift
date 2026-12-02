// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Compressor",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS("26.0")],
    products: [.library(name: "CompressorCore", targets: ["CompressorCore"]),
               .executable(name: "Compressor", targets: ["CompressorApp"])],
    targets: [
        .target(name: "CompressorCore"),
        .executableTarget(
            name: "CompressorApp",
            dependencies: ["CompressorCore"],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "CompressorCoreTests", dependencies: ["CompressorCore"])
    ]
)

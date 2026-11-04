// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "mac-culler",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CullerCore", targets: ["CullerCore"]),
        .executable(name: "ImageCuller", targets: ["ImageCuller"]),
        .executable(name: "culler-bench", targets: ["CullerBench"]),
    ],
    targets: [
        .target(
            name: "CullerCore",
            path: "Sources/CullerCore"
        ),
        .executableTarget(
            name: "ImageCuller",
            dependencies: ["CullerCore"],
            path: "Sources/ImageCuller"
        ),
        .executableTarget(
            name: "CullerBench",
            dependencies: ["CullerCore"],
            path: "Sources/CullerBench"
        ),
    ]
)

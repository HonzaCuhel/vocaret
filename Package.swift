// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Vocaret",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Pinned: "from:" would let a future major/minor break `git clone && build`
        // for other people without warning.
        // NVIDIA Parakeet and Nemotron Unified on Core ML.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5"),
    ],
    targets: [
        .target(
            name: "VocaretCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "Vocaret",
            dependencies: ["VocaretCore"]
        ),
        .testTarget(
            name: "VocaretTests",
            dependencies: ["VocaretCore"]
        ),
    ]
)

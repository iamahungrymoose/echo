// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Echo",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(
            name: "Echo",
            targets: ["Echo"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", exact: "1.15.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7")
    ],
    targets: [
        .target(
            name: "CWhisper",
            path: "Sources/CWhisper",
            exclude: ["ggml-metal.metal"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("include/coreml"),
                .headerSearchPath("include/ggml-cpu"),
                .define("GGML_USE_METAL"),
                .define("GGML_USE_CPU"),
                .define("GGML_METAL_EMBED_LIBRARY"),
                .define("GGML_USE_ACCELERATE"),
                .define("WHISPER_USE_COREML"),
                .define("WHISPER_COREML_ALLOW_FALLBACK"),
                .define("GGML_VERSION", to: "\"0.20.2\""),
                .define("GGML_COMMIT", to: "\"371b5a7561823ab2bb32142d2751e35e7534727b\""),
                .define("WHISPER_VERSION", to: "\"1.9.3\""),
                .define("__ARM_NEON"),
                .define("__ARM_FEATURE_DOTPROD"),
                .define("__ARM_FEATURE_FP16_VECTOR_ARITHMETIC"),
                .unsafeFlags(["-fno-objc-arc"])
            ],
            cxxSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("include/coreml"),
                .headerSearchPath("include/ggml-cpu"),
                .define("GGML_USE_METAL"),
                .define("GGML_USE_CPU"),
                .define("GGML_METAL_EMBED_LIBRARY"),
                .define("GGML_USE_ACCELERATE"),
                .define("WHISPER_USE_COREML"),
                .define("WHISPER_COREML_ALLOW_FALLBACK"),
                .define("GGML_VERSION", to: "\"0.20.2\""),
                .define("GGML_COMMIT", to: "\"371b5a7561823ab2bb32142d2751e35e7534727b\""),
                .define("WHISPER_VERSION", to: "\"1.9.3\""),
                .define("__ARM_NEON"),
                .define("__ARM_FEATURE_DOTPROD"),
                .define("__ARM_FEATURE_FP16_VECTOR_ARITHMETIC"),
                .unsafeFlags(["-fobjc-arc"])
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("Metal"),
                .linkedFramework("Foundation"),
                .linkedFramework("MetalKit"),
                .linkedFramework("CoreML")
            ]
        ),
        .executableTarget(
            name: "Echo",
            dependencies: [
                "CWhisper",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                .product(name: "FluidAudio", package: "FluidAudio")
            ],
            path: "Sources/Echo",
            resources: [
                .copy("Resources/tacocrunch.mp3"),
                .copy("Resources/AppIcon.icns")
            ],
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics")
            ]
        )
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)

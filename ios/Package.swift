// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sketchbook",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [.library(name: "Sketchbook", targets: ["Sketchbook"])],
    targets: [
        .systemLibrary(name: "CZlib"),
        // Portable LOOM-8 DSP (ios/generate-audition-dsp.py). Host storage,
        // emulator's built-in breaks, and the firmware's non-fused arithmetic.
        .target(name: "CLoomDSP", exclude: ["Generated/NOTICE"], cSettings: [
            .define("PLAT_HOST"), .define("PLAT_WEB"), .define("LOOM_DIAG", to: "0"),
            .unsafeFlags(["-ffp-contract=off", "-fno-strict-aliasing"])
        ]),
        .target(name: "SketchCore", dependencies: ["CZlib", "CLoomDSP"]),
        .target(name: "Sketchbook", dependencies: ["SketchCore", "CLoomDSP"], linkerSettings: [
            // Match the installed Darwin SDK when cross-linking with lld on Linux.
            .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "ios", "-Xlinker", "18.0",
                          "-Xlinker", "27.0", "-Xlinker", "-headerpad", "-Xlinker", "0x4000",
                          "-Xlinker", "-adhoc_codesign"], .when(platforms: [.iOS]))
        ]),
        .testTarget(name: "SketchCoreTests", dependencies: ["SketchCore", "CLoomDSP"])
    ],
    swiftLanguageModes: [.v5]
)

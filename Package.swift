// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "PrimeCueRecorder",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0"),
    ],
    targets: [
        .target(name: "CueCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        // whisper.cpp, for timing slides from a recording. Embedded like Sparkle by build-app.sh.
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/v1.8.4/whisper-v1.8.4-xcframework.zip",
            checksum: "1c7a93bd20fe4e57e0af12051ddb34b7a434dfc9acc02c8313393150b6d1821f"
        ),
        // Optimized even in debug builds: the audio math is far too slow without it.
        .target(name: "CueListen", dependencies: ["CueCore", "whisper"], swiftSettings: [.unsafeFlags(["-O"])]),
        .executableTarget(
            name: "PrimeCueRecorder",
            dependencies: ["CueCore", "CueListen", .product(name: "Sparkle", package: "Sparkle")],
            // Sparkle.framework is embedded in Contents/Frameworks by scripts/build-app.sh
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "CueCoreTests", dependencies: ["CueCore"]),
        .testTarget(name: "CueListenTests", dependencies: ["CueCore", "CueListen"]),
    ]
)

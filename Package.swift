// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LiveTranslate",
    platforms: [.macOS("14.2")],
    targets: [
        .systemLibrary(name: "CWhisper", pkgConfig: "whisper", providers: [.brew(["whisper-cpp"])]),
        .executableTarget(
            name: "LiveTranslate",
            dependencies: ["CWhisper"],
            swiftSettings: [.unsafeFlags(["-swift-version", "5"])]
        ),
    ]
)

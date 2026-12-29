// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "YT2Premiere",
    platforms: [.macOS(.v14)],
    targets: [
        // Queue + link parser: no UI, unit tested.
        .target(name: "FrostCore"),
        // The "Frost" panel shown in the window and the menu bar popover.
        .target(name: "FrostUI", dependencies: ["FrostCore"]),
        // The app: wires the panel to yt-dlp and ffmpeg.
        .executableTarget(name: "YT2Premiere", dependencies: ["FrostUI", "FrostCore"]),
        .testTarget(name: "FrostTests", dependencies: ["FrostCore"]),
    ]
)

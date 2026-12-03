// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PlayerKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlayerKit", targets: ["PlayerKit"]),
    ],
    dependencies: [
        .package(path: "../YTMusicKit"), // TEMP until YTMusicKit 0.6.0 is tagged
    ],
    targets: [
        // Stream resolving (yt-dlp) + AVQueuePlayer playback engine.
        .target(name: "PlayerKit", dependencies: ["YTMusicKit"]),
        .testTarget(name: "PlayerKitTests", dependencies: ["PlayerKit", "YTMusicKit"]),
    ]
)

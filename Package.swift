// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PlayerKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlayerKit", targets: ["PlayerKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/dhimantsoni/YTMusicKit.git", from: "0.6.0"),
    ],
    targets: [
        // Stream resolving (yt-dlp) + AVQueuePlayer playback engine.
        .target(name: "PlayerKit", dependencies: ["YTMusicKit"]),
        .testTarget(name: "PlayerKitTests", dependencies: ["PlayerKit", "YTMusicKit"]),
    ]
)

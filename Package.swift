// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PlayerKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PlayerKit", targets: ["PlayerKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/dhimantsoni/YTMusicKit.git", from: "0.14.0"),
    ],
    targets: [
        // Stream resolving (native with JavaScriptCore, or yt-dlp) + AVQueuePlayer playback engine.
        // Solver/ holds yt-dlp's challenge solver scripts (github.com/yt-dlp/ejs), unmodified.
        .target(name: "PlayerKit", dependencies: ["YTMusicKit"], resources: [.copy("Solver")]),
        .testTarget(name: "PlayerKitTests", dependencies: ["PlayerKit", "YTMusicKit"]),
    ]
)

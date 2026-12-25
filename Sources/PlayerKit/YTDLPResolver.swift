//
//  YTDLPResolver.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

#if os(macOS) // iOS apps can't run other programs
import Foundation
import YTMusicKit

/// Resolves streams by running `yt-dlp -J`. Needs a JS runtime (deno) on PATH for
/// YouTube's challenge, and Premium cookies for itag 141.
///
/// Tuned (the default), it keeps yt-dlp processes started and waiting (see `WarmProcesses`)
/// and asks YouTube only what audio needs: one client, no HLS manifest, no watch page or
/// client config. That took a clicked song from ~10 s to ~2.5 s signed in (web_music,
/// Premium 141) and ~1.3 s signed out (visionos, 140). If the tuned run fails, it tries
/// again with yt-dlp's defaults. The player still goes through `StreamCache`, which prefetches.
public struct YTDLPResolver: StreamResolver {
    public var executable: URL
    public var cookiesFile: URL?
    /// Prefer 256k AAC (Premium), then 128k AAC, then any m4a, then any audio.
    public var format = "141/140/bestaudio[ext=m4a]/bestaudio"
    public var extraArguments: [String] = []
    /// Pre-started processes and the trimmed YouTube requests; off runs yt-dlp's defaults,
    /// one new process per song.
    public var isTuned = true
    private let warm = WarmProcesses()

    /// Directories searched for yt-dlp and deno (GUI apps don't inherit the shell PATH).
    public static let searchPaths: [String] = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
    ]

    public init(executable: URL? = nil, cookiesFile: URL? = nil) throws {
        if let executable {
            self.executable = executable
        } else if let found = Self.searchPaths.map({ URL(fileURLWithPath: $0).appendingPathComponent("yt-dlp") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            self.executable = found
        } else {
            throw StreamError.toolMissing("yt-dlp not found in \(Self.searchPaths.joined(separator: ", "))")
        }
        self.cookiesFile = cookiesFile
    }

    /// Writes `auth`'s cookies as a Netscape cookies.txt (mode 600) and uses it.
    public init(auth: BrowserAuth, cookiesFile: URL, executable: URL? = nil) throws {
        try self.init(executable: executable, cookiesFile: cookiesFile)
        try FileManager.default.createDirectory(at: cookiesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try auth.netscapeCookies().write(to: cookiesFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cookiesFile.path)
    }

    public func resolve(videoId: String) async throws -> ResolvedStream {
        try await resolve(videoId: videoId, prefetching: false)
    }

    /// Prefetches leave one waiting process for the next song you pick.
    public func resolve(videoId: String, prefetching: Bool) async throws -> ResolvedStream {
        let url = "https://music.youtube.com/watch?v=\(videoId)"
        if isTuned {
            do {
                let process = try await warm.take(warmRecipe, leaving: prefetching ? 1 : 0)
                return try Self.stream(from: try await process.finish(input: url + "\n"), videoId: videoId)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall through: YouTube may have changed what the trimmed requests need.
            }
        }
        let result = try await ProcessRunner.run(executable, baseArguments + [url], pathPrefix: Self.searchPaths)
        return try Self.stream(from: result, videoId: videoId)
    }

    /// Starts the waiting processes, so the first song doesn't wait for yt-dlp to start.
    public func prepare() {
        guard isTuned else { return }
        let recipe = warmRecipe
        Task { [warm] in await warm.prepare(recipe) }
    }

    private var signedIn: Bool { cookiesFile != nil || extraArguments.contains("--cookies-from-browser") }

    private var baseArguments: [String] {
        var args = ["-J", "--no-playlist", "--no-warnings", "-f", format]
        if let cookiesFile { args += ["--cookies", cookiesFile.path] }
        return args + extraArguments
    }

    /// One client (web_music is the one that gets Premium audio when signed in; visionos
    /// is the quickest signed out), no HLS manifest, and no watch page or client config.
    var tunedArguments: [String] {
        let client = signedIn ? "web_music" : "visionos"
        return ["--extractor-args", "youtube:player_client=\(client);skip=hls;player_skip=webpage,configs"]
    }

    private var warmRecipe: WarmProcesses.Recipe {
        .init(executable: executable, arguments: baseArguments + tunedArguments + ["--batch-file", "-"],
              pathPrefix: Self.searchPaths)
    }

    private static func stream(from result: ProcessRunner.Result, videoId: String) throws -> ResolvedStream {
        guard result.status == 0 else {
            let msg = result.stderr.split(separator: "\n").last { $0.contains("ERROR") }.map(String.init) ?? result.stderr
            throw StreamError.resolveFailed(videoId: videoId, message: msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let root = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw StreamError.resolveFailed(videoId: videoId, message: "unexpected yt-dlp output")
        }
        let chosen = (root["requested_downloads"] as? [[String: Any]])?.first ?? root
        guard let s = chosen["url"] as? String, let url = URL(string: s) else {
            throw StreamError.resolveFailed(videoId: videoId, message: "no stream URL (only storyboards? check deno)")
        }
        return ResolvedStream(
            videoId: videoId, url: url,
            httpHeaders: chosen["http_headers"] as? [String: String] ?? [:],
            formatId: chosen["format_id"] as? String ?? "?",
            bitrateKbps: chosen["abr"] as? Double,
            codec: chosen["acodec"] as? String,
            duration: root["duration"] as? Double
        )
    }
}

extension BrowserAuth {
    /// The cookie header as a Netscape cookies.txt for yt-dlp.
    func netscapeCookies() -> String {
        var lines = ["# Netscape HTTP Cookie File"]
        for part in cookie.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, !kv[0].isEmpty else { continue }
            lines.append([".youtube.com", "TRUE", "/", "TRUE", "2147483647", kv[0], kv[1]].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Runs a process to the end (see `RunningProcess`); cancelling the task stops it.
enum ProcessRunner {
    struct Result: Sendable {
        var stdout: Data
        var stderr: String
        var status: Int32
    }

    static func run(_ executable: URL, _ arguments: [String], pathPrefix: [String]) async throws -> Result {
        try await RunningProcess(executable, arguments, pathPrefix: pathPrefix).finish()
    }
}
#endif

//
//  YTDLPResolver.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

import Foundation
import YTMusicKit

/// Resolves streams by running `yt-dlp -J`. Needs a JS runtime (deno) on PATH for
/// YouTube's challenge, and Premium cookies for itag 141. Takes ~8s per track, so the
/// player always goes through `StreamCache`, which prefetches.
public struct YTDLPResolver: StreamResolver {
    public var executable: URL
    public var cookiesFile: URL?
    /// Prefer 256k AAC (Premium), then 128k AAC, then any m4a, then any audio.
    public var format = "141/140/bestaudio[ext=m4a]/bestaudio"
    public var extraArguments: [String] = []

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
        var args = ["-J", "--no-playlist", "--no-warnings", "-f", format]
        if let cookiesFile { args += ["--cookies", cookiesFile.path] }
        args += extraArguments
        args.append("https://music.youtube.com/watch?v=\(videoId)")

        let result = try await ProcessRunner.run(executable, args, pathPrefix: Self.searchPaths)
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

/// Async `Process` wrapper that drains both pipes and kills the process on task cancellation.
enum ProcessRunner {
    struct Result: Sendable {
        var stdout: Data
        var stderr: String
        var status: Int32
    }

    private final class Box: @unchecked Sendable {
        let process = Process()
        var out = Data()
        var err = Data()
    }

    static func run(_ executable: URL, _ arguments: [String], pathPrefix: [String]) async throws -> Result {
        let box = Box()
        let p = box.process
        p.executableURL = executable
        p.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (pathPrefix + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        p.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { box.out = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                group.enter()
                DispatchQueue.global().async { box.err = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                p.terminationHandler = { proc in
                    group.notify(queue: .global()) {
                        if Task.isCancelled || proc.terminationReason == .uncaughtSignal {
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(returning: Result(stdout: box.out, stderr: String(decoding: box.err, as: UTF8.self),
                                                          status: proc.terminationStatus))
                        }
                    }
                }
                do { try p.run() } catch {
                    // Close our write ends so the readers finish, then report the launch error.
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    p.terminationHandler = nil
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            if box.process.isRunning { box.process.terminate() }
        }
    }
}

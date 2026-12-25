//
//  NativeResolver.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/4/26.
//

import Foundation
import YTMusicKit

/// Resolves streams without yt-dlp: one request to YouTube Music's player endpoint, made the
/// way the website makes it, then the challenges solved in JavaScriptCore (`ChallengeSolver`).
/// A clicked song takes about one round trip instead of yt-dlp's ~2.5 s.
///
/// Only for signed-in Premium listeners: the website's streams need a PO token otherwise
/// (Premium is recognised by its 256k AAC format, itag 141). Everything else, and anything
/// that goes wrong, is handed to `fallback`. If a song it resolved is asked for again within
/// two minutes, its URL probably didn't play, so `fallback` takes over for a while.
public struct NativeResolver: StreamResolver {
    public let ytmusic: YTMusic
    public var fallback: any StreamResolver
    /// Formats in order of preference (141 = 256k AAC, 140 = 128k AAC).
    public var itags: [Int]
    private let solver: ChallengeSolver
    private let health = NativeHealth()
    /// Told why the native path failed, before the fallback is tried.
    public var onFailure: (@Sendable (any Error) -> Void)?

    /// `cacheFolder` keeps the player JavaScript and its preprocessed form between launches.
    public init(ytmusic: YTMusic, fallback: any StreamResolver, itags: [Int] = [141, 140], cacheFolder: URL) {
        self.ytmusic = ytmusic
        self.fallback = fallback
        self.itags = itags
        solver = ChallengeSolver(cacheFolder: cacheFolder)
    }

    public func resolve(videoId: String) async throws -> ResolvedStream {
        try await resolve(videoId: videoId, prefetching: false)
    }

    public func resolve(videoId: String, prefetching: Bool) async throws -> ResolvedStream {
        if ytmusic.isAuthenticated, await health.allows(videoId) {
            do {
                let stream = try await nativeStream(videoId)
                await health.served(videoId)
                return stream
            } catch is CancellationError {
                throw CancellationError()
            } catch NativeError.unplayable {
                onFailure?(failure(videoId, "YouTube says this song can't be played"))
                // That song, not the native path: yt-dlp may still find a way (other clients).
            } catch {
                onFailure?(error)
                await health.failed()
                await solver.recheck()
                fallback.prepare()
            }
        }
        return try await fallback.resolve(videoId: videoId, prefetching: prefetching)
    }

    /// Loads the player into the solver ahead of the first song. The fallback is readied
    /// (for yt-dlp: its waiting processes started) only when it's likely to be needed:
    /// signed out, or once the native path has failed.
    public func prepare() {
        guard ytmusic.isAuthenticated else { return fallback.prepare() }
        Task { [solver] in _ = try? await solver.currentPlayer() }
    }

    /// Loads YouTube's player into the solver and waits for it. The first time on a device it
    /// is downloaded and preprocessed; after that it comes from `cacheFolder`.
    public func loadPlayer() async throws { _ = try await solver.currentPlayer() }

    private func nativeStream(_ videoId: String) async throws -> ResolvedStream {
        let player = try await solver.currentPlayer()
        let streams = try await ytmusic.playerStreams(videoId: videoId, signatureTimestamp: player.signatureTimestamp)
        guard streams.isPlayable else { throw NativeError.unplayable }
        guard streams.formats.contains(where: { $0.itag == 141 }) else { throw failure(videoId, "no Premium stream") }
        guard let format = itags.lazy.compactMap({ itag in streams.formats.first { $0.itag == itag } }).first,
              let cipher = format.cipher else { throw failure(videoId, "no stream in \(itags)") }

        let n = URLComponents(string: cipher.url)?.queryItems?.first { $0.name == "n" }?.value
        let answers = try await solver.solve(n: n.map { [$0] } ?? [], signatures: cipher.signature.map { [$0] } ?? [],
                                             player: player)
        var replacements: [String: String] = [:]
        if let n {
            guard let solved = answers.n[n] else { throw failure(videoId, "n challenge unsolved") }
            replacements["n"] = solved
        }
        if let signature = cipher.signature {
            guard let solved = answers.signatures[signature] else { throw failure(videoId, "signature unsolved") }
            replacements[cipher.parameter] = solved
        }
        guard let url = Self.url(cipher.url, setting: replacements) else { throw failure(videoId, "bad stream URL") }
        return ResolvedStream(
            videoId: videoId, url: url,
            httpHeaders: ["User-Agent": ytmusic.streamUserAgent],
            formatId: String(format.itag),
            bitrateKbps: format.bitrate.map { Double($0) / 1000 },
            codec: Self.codec(format.mimeType),
            duration: streams.duration
        )
    }

    private func failure(_ videoId: String, _ message: String) -> StreamError {
        .resolveFailed(videoId: videoId, message: message)
    }

    /// `url` with these query parameters set (replaced or added), leaving the rest as YouTube
    /// encoded them.
    static func url(_ url: String, setting parameters: [String: String]) -> URL? {
        guard var components = URLComponents(string: url) else { return nil }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+/?")
        var items = components.percentEncodedQueryItems ?? []
        for (name, value) in parameters.sorted(by: { $0.key < $1.key }) {
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            if let i = items.firstIndex(where: { $0.name == name }) {
                items[i].value = encoded
            } else {
                items.append(URLQueryItem(name: name, value: encoded))
            }
        }
        components.percentEncodedQueryItems = items
        return components.url
    }

    /// "audio/mp4; codecs=\"mp4a.40.2\"" → "mp4a.40.2".
    static func codec(_ mimeType: String) -> String? {
        guard let match = mimeType.firstMatch(of: #/codecs="([^"]+)"/#) else { return nil }
        return String(match.1)
    }
}

enum NativeError: Error { case unplayable }

/// Which songs the native path served lately, and whether it's paused after a failure.
actor NativeHealth {
    /// A song asked for again this soon probably didn't play.
    static let replayWindow: TimeInterval = 120
    /// How long the fallback takes over after something went wrong.
    static let pause: TimeInterval = 600

    private var served: [String: Date] = [:]
    private var pausedUntil: Date?

    func allows(_ videoId: String, now: Date = Date()) -> Bool {
        if let pausedUntil, pausedUntil > now { return false }
        if let last = served.removeValue(forKey: videoId), now.timeIntervalSince(last) < Self.replayWindow {
            pausedUntil = now.addingTimeInterval(Self.pause)
            return false
        }
        return true
    }

    func served(_ videoId: String, now: Date = Date()) {
        served = served.filter { now.timeIntervalSince($0.value) < Self.replayWindow }
        served[videoId] = now
    }

    func failed(now: Date = Date()) { pausedUntil = now.addingTimeInterval(Self.pause) }
}

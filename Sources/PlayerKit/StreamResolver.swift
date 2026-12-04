//
//  StreamResolver.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

import Foundation

/// A playable audio URL for one video, plus what's needed to fetch it.
public struct ResolvedStream: Sendable, Hashable {
    public var videoId: String
    public var url: URL
    /// Headers the URL must be requested with (User-Agent etc.), or googlevideo returns 403.
    public var httpHeaders: [String: String]
    /// YouTube itag: 141 = 256k AAC (Premium), 140 = 128k AAC, 251 = Opus.
    public var formatId: String
    public var bitrateKbps: Double?
    public var codec: String?
    public var duration: TimeInterval?
    public var resolvedAt: Date
    /// googlevideo URLs stop working after this (the `expire` query parameter).
    public var expiresAt: Date

    public init(videoId: String, url: URL, httpHeaders: [String: String], formatId: String,
                bitrateKbps: Double?, codec: String?, duration: TimeInterval?, resolvedAt: Date = Date()) {
        self.videoId = videoId
        self.url = url
        self.httpHeaders = httpHeaders
        self.formatId = formatId
        self.bitrateKbps = bitrateKbps
        self.codec = codec
        self.duration = duration
        self.resolvedAt = resolvedAt
        let expire = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "expire" }?.value.flatMap(TimeInterval.init)
        // URLs normally last ~6h; assume 5h if the parameter is missing.
        expiresAt = expire.map(Date.init(timeIntervalSince1970:)) ?? resolvedAt.addingTimeInterval(5 * 3600)
    }
}

/// Turns a video id into a playable stream. yt-dlp is the first implementation; a
/// native one can replace it without touching the player.
public protocol StreamResolver: Sendable {
    func resolve(videoId: String) async throws -> ResolvedStream
    /// `prefetching`: nobody is waiting for this one yet, so it shouldn't use what a song
    /// wanted now would need.
    func resolve(videoId: String, prefetching: Bool) async throws -> ResolvedStream
    /// Gets ready ahead of the first song (yt-dlp: starts its waiting processes).
    func prepare()
}

public extension StreamResolver {
    func resolve(videoId: String, prefetching: Bool) async throws -> ResolvedStream {
        try await resolve(videoId: videoId)
    }
    func prepare() {}
}

public enum StreamError: Error, CustomStringConvertible, Sendable {
    case toolMissing(String)
    case resolveFailed(videoId: String, message: String)

    public var description: String {
        switch self {
        case .toolMissing(let m): m
        case .resolveFailed(let id, let m): "Could not resolve \(id): \(m)"
        }
    }
}

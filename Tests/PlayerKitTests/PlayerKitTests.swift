//
//  PlayerKitTests.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

import Foundation
import Testing
@testable import PlayerKit
import YTMusicKit

@Suite struct PlayerKitTests {
    @Test func streamExpiryComesFromURL() {
        let url = URL(string: "https://rr1---sn-x.googlevideo.com/videoplayback?expire=1800000000&itag=141")!
        let s = ResolvedStream(videoId: "v", url: url, httpHeaders: [:], formatId: "141",
                               bitrateKbps: 256, codec: "mp4a.40.2", duration: 338)
        #expect(s.expiresAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func streamExpiryDefaultsToFiveHours() {
        let now = Date()
        let s = ResolvedStream(videoId: "v", url: URL(string: "https://example.com/a.m4a")!, httpHeaders: [:],
                               formatId: "140", bitrateKbps: nil, codec: nil, duration: nil, resolvedAt: now)
        #expect(s.expiresAt == now.addingTimeInterval(5 * 3600))
    }

    @Test func netscapeCookieFile() throws {
        let auth = try BrowserAuth(cookie: "SID=abc; SAPISID=x/y=z; __Secure-3PAPISID=q")
        let lines = auth.netscapeCookies().split(separator: "\n")
        #expect(lines.first == "# Netscape HTTP Cookie File")
        #expect(lines.count == 4)
        #expect(lines[2] == ".youtube.com\tTRUE\t/\tTRUE\t2147483647\tSAPISID\tx/y=z")
    }

    @Test func thumbnailResize() {
        let t = Thumbnail(url: URL(string: "https://lh3.googleusercontent.com/abc=w60-h60-l90-rj")!, width: 60, height: 60)
        #expect(t.resized(to: 544).absoluteString == "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj")
    }
}

/// Never resolves, so the engine stays in `.loading` and tests only touch the queue.
struct PendingResolver: StreamResolver {
    func resolve(videoId: String) async throws -> ResolvedStream {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

@MainActor @Suite struct ShuffleTests {
    func tracks(_ n: Int) -> [Track] {
        (0..<n).map { track("v\($0)") }
    }

    func track(_ id: String) -> Track {
        let json = #"{"videoId":"\#(id)","title":"\#(id)","artists":[],"thumbnails":[],"isExplicit":false}"#
        return try! JSONDecoder().decode(Track.self, from: Data(json.utf8))
    }

    @Test func shuffleKeepsCurrentFirstAndUnshuffleRestores() {
        let engine = PlayerEngine(streams: StreamCache(resolver: PendingResolver()), integrateWithSystem: false)
        let ts = tracks(20)
        engine.play(ts, startAt: 5)
        engine.setShuffle(true)
        #expect(engine.isShuffled)
        #expect(engine.currentIndex == 0)
        #expect(engine.currentTrack?.videoId == "v5")
        #expect(Set(engine.queue.map(\.track.videoId)) == Set(ts.map(\.videoId)))

        engine.addToQueue([track("extra")])
        engine.setShuffle(false)
        #expect(!engine.isShuffled)
        #expect(engine.queue.map(\.track.videoId) == ts.map(\.videoId) + ["extra"])
        #expect(engine.currentIndex == 5)
    }

    @Test func playingNewTracksResetsShuffle() {
        let engine = PlayerEngine(streams: StreamCache(resolver: PendingResolver()), integrateWithSystem: false)
        engine.play(tracks(5))
        engine.setShuffle(true)
        engine.play(tracks(3))
        #expect(!engine.isShuffled)
        #expect(engine.queue.map(\.track.videoId) == ["v0", "v1", "v2"])
    }
}

@MainActor @Suite struct AutoplayTests {
    let make = ShuffleTests()

    func engine() -> PlayerEngine {
        PlayerEngine(streams: StreamCache(resolver: PendingResolver()), integrateWithSystem: false)
    }

    @Test func listenersSongsComeBeforeAutoplay() {
        let e = engine()
        e.play(make.tracks(2), source: "Mix")
        e.appendAutoplay([make.track("a1"), make.track("a2"), make.track("v1")])  // v1 already queued
        e.addToQueue([make.track("mine")])
        #expect(e.source == "Mix")
        #expect(e.upNext.map(\.track.videoId) == ["v1", "mine"])
        #expect(e.autoplayUpNext.map(\.track.videoId) == ["a1", "a2"])
    }

    @Test func autoplayOffStopsAtTheListenersLastSong() {
        let e = engine()
        e.play(make.tracks(1))
        e.appendAutoplay([make.track("a1")])
        #expect(e.hasNext)
        e.autoplay = false
        #expect(!e.hasNext)
        e.addToQueue([make.track("mine")])
        #expect(e.hasNext)
    }

    @Test func clearKeepsAutoplay() {
        let e = engine()
        e.play(make.tracks(3))
        e.appendAutoplay([make.track("a1")])
        e.clearUpNext()
        #expect(e.upNext.isEmpty)
        #expect(e.autoplayUpNext.map(\.track.videoId) == ["a1"])
        #expect(e.currentTrack?.videoId == "v0")
    }

    @Test func shuffleLeavesAutoplayAfterTheListenersSongs() {
        let e = engine()
        e.play(make.tracks(6))
        e.appendAutoplay([make.track("a1"), make.track("a2")])
        e.setShuffle(true)
        #expect(e.queue.suffix(2).map(\.track.videoId) == ["a1", "a2"])
        #expect(e.upNext.count == 5)
    }
}

/// Resolves at once with a URL tagged by `format`, so tests can see which resolver answered.
struct InstantResolver: StreamResolver {
    var format: String
    func resolve(videoId: String) async throws -> ResolvedStream {
        ResolvedStream(videoId: videoId, url: URL(string: "https://example.com/\(videoId).m4a")!, httpHeaders: [:],
                       formatId: format, bitrateKbps: nil, codec: nil, duration: nil)
    }
}

@Suite struct StreamCacheTests {
    @Test func countsClearsAndSwapsResolver() async throws {
        let cache = StreamCache(resolver: InstantResolver(format: "141"))
        _ = try await cache.stream(for: "a")
        _ = try await cache.stream(for: "b")
        #expect(await cache.count == 2)

        await cache.removeAll()
        #expect(await cache.count == 0)

        _ = try await cache.stream(for: "a")
        await cache.setResolver(InstantResolver(format: "140")) // e.g. Normal quality
        #expect(await cache.count == 0)
        #expect(try await cache.stream(for: "a").formatId == "140")
    }
}

@Suite struct CrossfadeTests {
    func track(_ id: String, album: String?) -> Track {
        let albumJSON = album.map { #","album":{"name":"A","id":"\#($0)"}"# } ?? ""
        let json = #"{"videoId":"\#(id)","title":"\#(id)","artists":[],"thumbnails":[],"isExplicit":false\#(albumJSON)}"#
        return try! JSONDecoder().decode(Track.self, from: Data(json.utf8))
    }

    @Test func keepsAlbumsGaplessOnlyWithinOneAlbum() {
        var fade = Crossfade(isOn: true)
        let a1 = track("1", album: "MPREb_a"), a2 = track("2", album: "MPREb_a")
        let b1 = track("3", album: "MPREb_b"), loose = track("4", album: nil)
        #expect(!fade.applies(from: a1, to: a2))   // same album: gapless
        #expect(fade.applies(from: a2, to: b1))    // another album: fades
        #expect(fade.applies(from: loose, to: loose))
        fade.keepsAlbumsGapless = false
        #expect(fade.applies(from: a1, to: a2))
        fade.isOn = false
        #expect(!fade.applies(from: a2, to: b1))
    }
}

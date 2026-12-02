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

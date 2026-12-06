//
//  NativeResolverTests.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/4/26.
//

import Foundation
import Testing
@testable import PlayerKit

@Suite struct NativeResolverTests {
    @Test func findsPlayerVersionAndTimestamp() {
        #expect(ChallengeSolver.playerId(in: #"...{"player\/0a1b2c3d\/www-widgetapi.vflset"}..."#) == "0a1b2c3d")
        #expect(ChallengeSolver.playerId(in: "src=/s/player/deadbeef/base.js") == "deadbeef")
        #expect(ChallengeSolver.playerId(in: "nothing here") == nil)
        #expect(ChallengeSolver.signatureTimestamp(in: "a={signatureTimestamp:20788,b:1}") == 20788)
        #expect(ChallengeSolver.signatureTimestamp(in: "x.sts : 19999;") == 19999)
    }

    @Test func readsSolverResponses() throws {
        let ok = #"{"type":"result","responses":[{"type":"result","data":{"abc":"xyz"}},{"type":"result","data":{"s1":"t1"}}]}"#
        let responses = try ChallengeSolver.responses(ok, count: 2)
        #expect(responses == [["abc": "xyz"], ["s1": "t1"]])
        #expect(throws: (any Error).self) { try ChallengeSolver.responses(#"{"type":"error","error":"boom"}"#, count: 1) }
        let partial = #"{"type":"result","responses":[{"type":"error","error":"no n function"}]}"#
        #expect(throws: (any Error).self) { try ChallengeSolver.responses(partial, count: 1) }
    }

    @Test func setsQueryParametersKeepingTheRest() throws {
        let url = try #require(NativeResolver.url("https://rr1.googlevideo.com/videoplayback?expire=1&n=old&mime=audio%2Fmp4",
                                                 setting: ["n": "new", "sig": "A=B/C+D&E"]))
        let s = url.absoluteString
        #expect(s.contains("mime=audio%2Fmp4"))
        #expect(s.contains("n=new"))
        #expect(!s.contains("n=old"))
        #expect(s.contains("sig=A%3DB%2FC%2BD%26E"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "sig" }?.value == "A=B/C+D&E")
    }

    @Test func codecFromMimeType() {
        #expect(NativeResolver.codec(#"audio/mp4; codecs="mp4a.40.2""#) == "mp4a.40.2")
        #expect(NativeResolver.codec("audio/webm") == nil)
    }

    @Test func healthPausesAfterAFailureOrAQuickRepeat() async {
        let health = NativeHealth()
        let t0 = Date()
        #expect(await health.allows("a", now: t0))
        await health.served("a", now: t0)
        #expect(await health.allows("b", now: t0))
        // The same song again within two minutes: its URL probably didn't play.
        #expect(await !health.allows("a", now: t0.addingTimeInterval(30)))
        #expect(await !health.allows("b", now: t0.addingTimeInterval(60)))
        #expect(await health.allows("b", now: t0.addingTimeInterval(30 + NativeHealth.pause + 1)))

        let other = NativeHealth()
        await other.failed(now: t0)
        #expect(await !other.allows("c", now: t0.addingTimeInterval(10)))
        // A song asked for again after the window is fine (its URL expired, say).
        let later = NativeHealth()
        await later.served("d", now: t0)
        #expect(await later.allows("d", now: t0.addingTimeInterval(NativeHealth.replayWindow + 1)))
    }

    /// Loads YouTube's current player into JavaScriptCore and solves a made-up `n`
    /// challenge. Needs the network: PLAYERKIT_LIVE=1 swift test.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAYERKIT_LIVE"] != nil))
    func solvesWithTheLivePlayer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("solver-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let solver = ChallengeSolver(cacheFolder: folder)
        var start = Date()
        let player = try await solver.currentPlayer()
        print("player \(player.id) sts \(player.signatureTimestamp) loaded in \(Date().timeIntervalSince(start))s")
        start = Date()
        let answers = try await solver.solve(n: ["ZdZIqFPQK-Ty8wId"], signatures: [], player: player)
        print("solved in \(Date().timeIntervalSince(start))s")
        let solved = try #require(answers.n["ZdZIqFPQK-Ty8wId"])
        #expect(!solved.isEmpty && solved != "ZdZIqFPQK-Ty8wId")
        // A recheck runs in the background: the loaded player comes back without waiting.
        await solver.recheck()
        start = Date()
        #expect(try await solver.currentPlayer() == player)
        let wait = Date().timeIntervalSince(start)
        print("player during a recheck in \(wait)s")
        #expect(wait < 0.05)
        // A second solver reuses the preprocessed player from disk.
        start = Date()
        _ = try await ChallengeSolver(cacheFolder: folder).currentPlayer()
        print("from disk in \(Date().timeIntervalSince(start))s")
    }

    /// The player is freed after the idle time and comes back (from disk) for the next song.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAYERKIT_LIVE"] != nil))
    func freesThePlayerWhenIdle() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("solver-idle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let solver = ChallengeSolver(cacheFolder: folder, idleTimeout: .seconds(1))
        let player = try await solver.currentPlayer()
        #expect(await solver.isLoaded)
        try await Task.sleep(for: .milliseconds(600))
        _ = try await solver.solve(n: ["ZdZIqFPQK-Ty8wId"], signatures: [], player: player) // still in use
        try await Task.sleep(for: .milliseconds(600))
        #expect(await solver.isLoaded)
        try await Task.sleep(for: .seconds(1))
        #expect(await !solver.isLoaded)
        let start = Date()
        #expect(try await solver.currentPlayer() == player)
        print("reloaded after idle in \(Date().timeIntervalSince(start))s")
        #expect(await solver.isLoaded)
        let answers = try await solver.solve(n: ["ZdZIqFPQK-Ty8wId"], signatures: [], player: player)
        #expect(answers.n["ZdZIqFPQK-Ty8wId"] != nil)
    }
}

//
//  ChallengeSolver.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/4/26.
//

import Foundation
import JavaScriptCore

/// Solves YouTube's player challenges (the scrambled signature and the `n` parameter of
/// stream URLs) with yt-dlp's solver scripts (Solver/, from github.com/yt-dlp/ejs) in
/// JavaScriptCore. The player JavaScript is downloaded once per version and preprocessed
/// (~2 s), both kept on disk; after that a song's challenges take ~40 ms. After
/// `idleTimeout` without solving, the loaded player (~80 MB) is freed; the next song
/// loads it back from disk (~0.3 s).
actor ChallengeSolver {
    /// The player version the stream request must name (`signatureTimestamp`).
    struct Player: Sendable, Equatable {
        let id: String
        let signatureTimestamp: Int
    }

    enum SolverError: Error, CustomStringConvertible {
        case noPlayer(String)
        case script(String)
        case unsolved(String)

        var description: String {
            switch self {
            case .noPlayer(let m): "Couldn't load YouTube's player: \(m)"
            case .script(let m): "Challenge solver failed: \(m)"
            case .unsolved(let m): "Challenge not solved: \(m)"
            }
        }
    }

    /// The ejs release in Solver/ (part of the preprocessed player's cache name).
    static let solverVersion = "0.8.0"
    /// How long to trust the player version before asking YouTube again (in the background).
    static let recheckInterval: TimeInterval = 3600
    /// How long the previous player stays loaded after a new one arrives, for songs whose
    /// stream request already named it.
    static let previousPlayerGrace: Duration = .seconds(60)
    /// How long the player stays loaded without being used.
    static let defaultIdleTimeout: Duration = .seconds(300)

    private let folder: URL
    private let session: URLSession
    /// Loaded players by id: the current one, plus the previous one for a minute after a switch.
    private var contexts: [String: JSContext] = [:]
    private var player: Player?
    private var checkedAt: Date?
    private var loading: Task<Player, Error>?
    private let idleTimeout: Duration
    /// Bumped on every use; an idle check only frees the player if nothing used it since.
    private var uses = 0

    init(cacheFolder: URL, session: URLSession = .shared, idleTimeout: Duration = ChallengeSolver.defaultIdleTimeout) {
        folder = cacheFolder
        self.session = session
        self.idleTimeout = idleTimeout
    }

    /// Whether a player is loaded in JavaScriptCore (for tests).
    var isLoaded: Bool { !contexts.isEmpty }

    /// The current player, loaded into the solver. Only the first call waits for YouTube;
    /// after that the version check runs in the background once an hour, and songs keep
    /// using the loaded player until a new one is ready.
    func currentPlayer() async throws -> Player {
        used()
        if let player, contexts[player.id] != nil {
            if checkedAt.map({ Date().timeIntervalSince($0) >= Self.recheckInterval }) ?? true { _ = startLoading() }
            return player
        }
        return try await startLoading().value
    }

    /// Checks the player version now, in the background (after a stream didn't work).
    func recheck() {
        checkedAt = nil
        _ = startLoading()
    }

    /// Answers for `n` and signature challenges, keyed by challenge, from `player`: the one the
    /// stream request named, even if a newer one has loaded since.
    func solve(n: [String], signatures: [String], player: Player) throws -> (n: [String: String], signatures: [String: String]) {
        used()
        guard let context = contexts[player.id] else { throw SolverError.noPlayer("player \(player.id) not loaded") }
        var requests: [[String: Any]] = []
        if !n.isEmpty { requests.append(["type": "n", "challenges": n]) }
        if !signatures.isEmpty { requests.append(["type": "sig", "challenges": signatures]) }
        guard !requests.isEmpty else { return ([:], [:]) }
        let input = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "preprocessed", "requests": requests]),
                           as: UTF8.self)
        // The preprocessed player (~4 MB) stays in the context rather than being passed in each time.
        let output = try run(context, "(() => { const i = \(input); i.preprocessed_player = globalThis.encorePlayer; return JSON.stringify(jsc(i)); })()")
        let responses = try Self.responses(output, count: requests.count)
        var answers: (n: [String: String], signatures: [String: String]) = ([:], [:])
        for (request, data) in zip(requests, responses) {
            if request["type"] as? String == "n" { answers.n = data } else { answers.signatures = data }
        }
        return answers
    }

    // MARK: Freeing it when idle

    private func used() {
        uses += 1
        let use = uses
        Task {
            try? await Task.sleep(for: idleTimeout)
            self.freeIfIdle(since: use)
        }
    }

    private func freeIfIdle(since use: Int) {
        guard use == uses, loading == nil else { return }
        contexts.removeAll()
    }

    // MARK: Loading the player

    /// The check that's running, or a new one.
    private func startLoading() -> Task<Player, Error> {
        if let loading { return loading }
        let task = Task { try await self.refresh() }
        loading = task
        Task {
            _ = try? await task.value
            self.loading = nil
        }
        return task
    }

    private func refresh() async throws -> Player {
        // Reloading after an idle unload: the version was checked recently, so skip asking.
        let recent = checkedAt.map { Date().timeIntervalSince($0) < Self.recheckInterval } ?? false
        let id = if recent, let player { player.id } else { try await latestPlayerId() }
        if let player, player.id == id, contexts[id] != nil {
            checkedAt = Date()
            return player
        }
        let source = try await playerSource(id)
        guard let sts = Self.signatureTimestamp(in: source) else { throw SolverError.noPlayer("no signatureTimestamp in player \(id)") }
        let context = try Self.makeContext()
        let preprocessedFile = folder.appendingPathComponent("\(id)-tv.ejs-\(Self.solverVersion).js")
        var preprocessed = try? String(contentsOf: preprocessedFile, encoding: .utf8)
        if preprocessed == nil {
            let input = String(decoding: try JSONSerialization.data(withJSONObject: [
                "type": "player", "player": source, "requests": [], "output_preprocessed": true,
            ]), as: UTF8.self)
            let output = try run(context, "JSON.stringify(jsc(\(input)))")
            guard let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                  object["type"] as? String == "result", let text = object["preprocessed_player"] as? String else {
                throw SolverError.script("preprocessing player \(id): \(output.prefix(200))")
            }
            preprocessed = text
            try? text.write(to: preprocessedFile, atomically: true, encoding: .utf8)
        }
        context.setObject(preprocessed, forKeyedSubscript: "encorePlayer" as NSString)
        let previous = self.player?.id
        contexts[id] = context
        let player = Player(id: id, signatureTimestamp: sts)
        self.player = player
        checkedAt = Date()
        removeOtherPlayers(keeping: id)
        if let previous, previous != id {
            Task {
                try? await Task.sleep(for: Self.previousPlayerGrace)
                self.unload(previous)
            }
        }
        return player
    }

    /// Frees a player that's no longer current (~80 MB each).
    private func unload(_ id: String) {
        guard id != player?.id else { return }
        contexts[id] = nil
    }

    /// The player version YouTube's embed API names right now.
    private func latestPlayerId() async throws -> String {
        let (data, _) = try await session.data(from: URL(string: "https://www.youtube.com/iframe_api")!)
        guard let id = Self.playerId(in: String(decoding: data, as: UTF8.self)) else {
            throw SolverError.noPlayer("no player version in iframe_api")
        }
        return id
    }

    /// The "tv" variant of the player JavaScript (the one yt-dlp uses), from disk or YouTube.
    private func playerSource(_ id: String) async throws -> String {
        let file = folder.appendingPathComponent("\(id)-tv.js")
        if let source = try? String(contentsOf: file, encoding: .utf8) { return source }
        let url = URL(string: "https://www.youtube.com/s/player/\(id)/tv-player-ias.vflset/tv-player-ias.js")!
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SolverError.noPlayer("player \(id) download failed") }
        let source = String(decoding: data, as: UTF8.self)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? source.write(to: file, atomically: true, encoding: .utf8)
        return source
    }

    private func removeOtherPlayers(keeping id: String) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where !file.lastPathComponent.hasPrefix(id + "-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: JavaScript

    private static func makeContext() throws -> JSContext {
        guard let context = JSContext(),
              let lib = Bundle.module.url(forResource: "yt.solver.lib.min", withExtension: "js", subdirectory: "Solver"),
              let core = Bundle.module.url(forResource: "yt.solver.core.min", withExtension: "js", subdirectory: "Solver") else {
            throw SolverError.script("solver scripts missing")
        }
        let solver = ChallengeSolver.self
        _ = try solver.evaluate(context, String(contentsOf: lib, encoding: .utf8))
        _ = try solver.evaluate(context, "Object.assign(globalThis, lib);")
        _ = try solver.evaluate(context, String(contentsOf: core, encoding: .utf8))
        return context
    }

    private func run(_ context: JSContext, _ script: String) throws -> String {
        try Self.evaluate(context, script)
    }

    /// Runs `script`, turning a JavaScript exception into an error.
    private static func evaluate(_ context: JSContext, _ script: String) throws -> String {
        context.exception = nil
        let value = context.evaluateScript(script)
        if let exception = context.exception {
            context.exception = nil
            throw SolverError.script(exception.toString() ?? "exception")
        }
        return value?.toString() ?? ""
    }

    // MARK: Parsing

    static func playerId(in iframeAPI: String) -> String? {
        guard let match = iframeAPI.firstMatch(of: #/player\\?/([0-9a-fA-F]{8})\\?//#) else { return nil }
        return String(match.1)
    }

    static func signatureTimestamp(in source: String) -> Int? {
        guard let match = source.firstMatch(of: #/(?:signatureTimestamp|sts)\s*:\s*([0-9]{5})/#) else { return nil }
        return Int(match.1)
    }

    /// The `data` of each response in a `jsc` result.
    static func responses(_ output: String, count: Int) throws -> [[String: String]] {
        guard let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            throw SolverError.script("unexpected output")
        }
        guard object["type"] as? String == "result", let responses = object["responses"] as? [[String: Any]],
              responses.count == count else {
            throw SolverError.script(object["error"] as? String ?? String(output.prefix(200)))
        }
        return try responses.map { response in
            guard response["type"] as? String == "result", let data = response["data"] as? [String: String] else {
                throw SolverError.unsolved(response["error"] as? String ?? "no answer")
            }
            return data
        }
    }
}

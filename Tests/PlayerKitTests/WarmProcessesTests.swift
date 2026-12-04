//
//  WarmProcessesTests.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/4/26.
//

import Foundation
import Testing
@testable import PlayerKit

/// `/bin/cat` stands in for yt-dlp: it waits on standard input and echoes it.
@Suite struct WarmProcessesTests {
    let cat = WarmProcesses.Recipe(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], pathPrefix: [])

    @Test func processWaitsForItsInput() async throws {
        let process = try RunningProcess(cat.executable, [], pathPrefix: [])
        try await Task.sleep(for: .milliseconds(200))
        #expect(process.isRunning)
        let result = try await process.finish(input: "hello\n")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "hello\n")
        #expect(result.status == 0)
    }

    @Test func runReportsStatusAndStderr() async throws {
        let result = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo oops >&2; exit 3"], pathPrefix: [])
        #expect(result.status == 3)
        #expect(result.stderr == "oops\n")
    }

    @Test func poolHandsOutStartedProcessesAndRefills() async throws {
        let pool = WarmProcesses(capacity: 2)
        await pool.prepare(cat)
        let first = try await pool.take(cat)
        let second = try await pool.take(cat)
        #expect(first !== second)
        #expect(first.isRunning && second.isRunning)
        let a = try await first.finish(input: "a\n"), b = try await second.finish(input: "b\n")
        #expect(String(decoding: a.stdout, as: UTF8.self) == "a\n")
        #expect(String(decoding: b.stdout, as: UTF8.self) == "b\n")
    }

    @Test func anotherRecipeStopsTheWaitingProcesses() async throws {
        let pool = WarmProcesses(capacity: 1)
        await pool.prepare(cat)
        let old = try await pool.take(cat) // the pool starts a replacement for `cat`
        _ = try await old.finish(input: "")
        var other = cat
        other.arguments = ["-u"]
        let process = try await pool.take(other)
        #expect(process.isRunning)
        _ = try await process.finish(input: "")
    }

    @Test func cancellingStopsTheProcess() async throws {
        let process = try RunningProcess(URL(fileURLWithPath: "/bin/sleep"), ["30"], pathPrefix: [])
        let task = Task { try await process.finish() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!process.isRunning)
    }
}

extension WarmProcessesTests {
    @Test func prefetchLeavesOneWaiting() async throws {
        let pool = WarmProcesses(capacity: 1)
        await pool.prepare(cat)
        try await Task.sleep(for: .milliseconds(100))
        let waiting = try await pool.take(cat)            // the waiting one
        await pool.prepare(cat)
        let prefetch = try await pool.take(cat, leaving: 1) // a new one; the waiting one stays
        #expect(waiting !== prefetch)
        let next = try await pool.take(cat)
        #expect(next !== prefetch)
        for p in [waiting, prefetch, next] { _ = try await p.finish(input: "") }
    }
}

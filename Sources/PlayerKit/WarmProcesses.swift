//
//  WarmProcesses.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/4/26.
//

#if os(macOS) // iOS apps can't run other programs
import Foundation

/// yt-dlp processes started ahead of time and left waiting for a URL on standard input
/// (`--batch-file -`). Starting yt-dlp takes ~6 s on macOS, almost all of it the system
/// checking the signature of each library it loads, so a song that finds one waiting
/// skips all of that. Each process is used once; another starts in its place straight away.
actor WarmProcesses {
    /// How to start the processes: they're only interchangeable if this matches.
    struct Recipe: Hashable, Sendable {
        var executable: URL
        var arguments: [String]
        var pathPrefix: [String]
    }

    /// How many to keep waiting (an idle yt-dlp holds ~64 MB and no CPU).
    let capacity: Int
    private var recipe: Recipe?
    private var ready: [RunningProcess] = []

    init(capacity: Int = 2) { self.capacity = capacity }

    /// A process for `recipe`: one that's waiting if more than `leaving` are, otherwise a
    /// new one. Either way the pool is topped up again.
    func take(_ recipe: Recipe, leaving: Int = 0) throws -> RunningProcess {
        use(recipe)
        let process = ready.count > leaving
            ? ready.removeFirst()
            : try RunningProcess(recipe.executable, recipe.arguments, pathPrefix: recipe.pathPrefix)
        fill()
        return process
    }

    /// Starts processes for `recipe` so the first song doesn't wait.
    func prepare(_ recipe: Recipe) {
        use(recipe)
        fill()
    }

    /// Switches to `recipe`, stopping processes started another way, and drops any that exited.
    private func use(_ recipe: Recipe) {
        if recipe != self.recipe {
            ready.forEach { $0.terminate() }
            ready = []
            self.recipe = recipe
        }
        ready.removeAll { !$0.isRunning }
    }

    private func fill() {
        guard let recipe else { return }
        while ready.count < capacity,
              let process = try? RunningProcess(recipe.executable, recipe.arguments, pathPrefix: recipe.pathPrefix) {
            ready.append(process)
        }
    }

    deinit { ready.forEach { $0.terminate() } }
}

/// A child process whose output is collected until it exits. Its standard input stays
/// open until `finish(input:)`, so it can be started early and given its work later.
final class RunningProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    /// Left when stdout and stderr reach their end and the process has exited.
    private let done = DispatchGroup()
    // Written by the reader threads before `done` is left, read only after it.
    private var out = Data()
    private var err = Data()
    private let lock = NSLock()
    private var inputClosed = false

    init(_ executable: URL, _ arguments: [String], pathPrefix: [String]) throws {
        process.executableURL = executable
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (pathPrefix + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        process.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = input
        // Writing to a process that has died must fail quietly, not end Encore with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        done.enter()
        process.terminationHandler = { [done] _ in done.leave() }
        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            closeInput()
            throw error
        }
        done.enter()
        DispatchQueue.global().async { [self] in out = outPipe.fileHandleForReading.readDataToEndOfFile(); done.leave() }
        done.enter()
        DispatchQueue.global().async { [self] in err = errPipe.fileHandleForReading.readDataToEndOfFile(); done.leave() }
    }

    var isRunning: Bool { process.isRunning }

    /// Sends `text` on standard input, closes it, and waits for the process to exit.
    /// Cancelling the task stops the process.
    func finish(input text: String? = nil) async throws -> ProcessRunner.Result {
        lock.withLock {
            guard !inputClosed else { return }
            if let text { try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
        }
        closeInput()
        return try await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                done.notify(queue: .global()) { cont.resume() }
            }
            if Task.isCancelled || process.terminationReason == .uncaughtSignal { throw CancellationError() }
            return ProcessRunner.Result(stdout: out, stderr: String(decoding: err, as: UTF8.self),
                                        status: process.terminationStatus)
        } onCancel: {
            terminate()
        }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
        closeInput()
    }

    private func closeInput() {
        lock.withLock {
            guard !inputClosed else { return }
            inputClosed = true
            try? input.fileHandleForWriting.close()
        }
    }
}
#endif

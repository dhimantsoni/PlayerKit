//
//  StreamCache.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

import Foundation

/// Sits in front of a slow `StreamResolver`: caches URLs until shortly before they
/// expire, merges duplicate requests, and caps how many resolves run at once.
public actor StreamCache {
    private(set) var resolver: any StreamResolver
    /// Treat URLs as expired this long before googlevideo would, so a track that
    /// starts near the deadline can still finish.
    let expiryMargin: TimeInterval
    private let slots: AsyncSemaphore

    private var cache: [String: ResolvedStream] = [:]
    private var inFlight: [String: Task<ResolvedStream, Error>] = [:]
    /// Songs being resolved because they're wanted now (not prefetched).
    private var wanted: Set<String> = []
    /// Prefetches waiting for the wanted songs to finish first.
    private var queued: Set<String> = []

    public init(resolver: any StreamResolver, maxConcurrent: Int = 3, expiryMargin: TimeInterval = 30 * 60) {
        self.resolver = resolver
        self.expiryMargin = expiryMargin
        slots = AsyncSemaphore(maxConcurrent)
        resolver.prepare()
    }

    /// A fresh stream for `videoId`, resolving it if needed. `forceRefresh` drops the
    /// cached URL first (use it after a 403/expired playback error).
    public func stream(for videoId: String, forceRefresh: Bool = false) async throws -> ResolvedStream {
        try await stream(for: videoId, forceRefresh: forceRefresh, prefetching: false)
    }

    private func stream(for videoId: String, forceRefresh: Bool, prefetching: Bool) async throws -> ResolvedStream {
        if forceRefresh { cache[videoId] = nil }
        if let s = cached(videoId) { return s }
        if let task = inFlight[videoId] { return try await task.value }

        let task = Task { [resolver, slots] in
            await slots.wait()
            defer { Task { await slots.signal() } }
            return try await resolver.resolve(videoId: videoId, prefetching: prefetching)
        }
        inFlight[videoId] = task
        if !prefetching { wanted.insert(videoId) }
        defer { wanted.remove(videoId) }
        do {
            let s = try await task.value
            inFlight[videoId] = nil
            store(s)
            return s
        } catch {
            inFlight[videoId] = nil
            throw error
        }
    }

    /// Starts resolving in the background once the songs wanted now are resolved, so they
    /// don't compete; errors are ignored (they'll surface on play).
    public func prefetch(_ videoIds: [String]) {
        for id in videoIds where cached(id) == nil && inFlight[id] == nil && !queued.contains(id) {
            queued.insert(id)
            Task {
                await self.waitForWanted()
                await self.dequeue(id)
                _ = try? await self.stream(for: id, forceRefresh: false, prefetching: true)
            }
        }
    }

    private func waitForWanted() async {
        for task in wanted.compactMap({ inFlight[$0] }) {
            _ = try? await task.value
        }
    }

    private func dequeue(_ id: String) { queued.remove(id) }

    public func cached(_ videoId: String) -> ResolvedStream? {
        guard let s = cache[videoId], s.expiresAt.timeIntervalSinceNow > expiryMargin else { return nil }
        return s
    }

    public func isResolving(_ videoId: String) -> Bool { inFlight[videoId] != nil }

    /// How many songs have a usable stream URL right now.
    public var count: Int { cache.values.filter { $0.expiresAt.timeIntervalSinceNow > expiryMargin }.count }

    /// Forgets every resolved URL (they're looked up again when played).
    public func removeAll() { cache = [:] }

    /// Uses `resolver` from now on (e.g. another audio quality) and forgets URLs from the old one.
    /// Lookups already running finish with the old resolver.
    public func setResolver(_ resolver: any StreamResolver) {
        self.resolver = resolver
        resolver.prepare()
        cache = [:]
    }

    private func store(_ s: ResolvedStream) {
        cache[s.videoId] = s
        let cutoff = Date().addingTimeInterval(expiryMargin)
        cache = cache.filter { $0.value.expiresAt > cutoff }
    }
}

/// Minimal FIFO async semaphore.
actor AsyncSemaphore {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int) { available = count }

    func wait() async {
        if available > 0 { available -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func signal() {
        if waiters.isEmpty { available += 1 } else { waiters.removeFirst().resume() }
    }
}

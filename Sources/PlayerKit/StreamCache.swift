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

    public init(resolver: any StreamResolver, maxConcurrent: Int = 3, expiryMargin: TimeInterval = 30 * 60) {
        self.resolver = resolver
        self.expiryMargin = expiryMargin
        slots = AsyncSemaphore(maxConcurrent)
    }

    /// A fresh stream for `videoId`, resolving it if needed. `forceRefresh` drops the
    /// cached URL first (use it after a 403/expired playback error).
    public func stream(for videoId: String, forceRefresh: Bool = false) async throws -> ResolvedStream {
        if forceRefresh { cache[videoId] = nil }
        if let s = cached(videoId) { return s }
        if let task = inFlight[videoId] { return try await task.value }

        let task = Task { [resolver, slots] in
            await slots.wait()
            defer { Task { await slots.signal() } }
            return try await resolver.resolve(videoId: videoId)
        }
        inFlight[videoId] = task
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

    /// Starts resolving in the background; errors are ignored (they'll surface on play).
    public func prefetch(_ videoIds: [String]) {
        for id in videoIds where cached(id) == nil && inFlight[id] == nil {
            Task { _ = try? await self.stream(for: id) }
        }
    }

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

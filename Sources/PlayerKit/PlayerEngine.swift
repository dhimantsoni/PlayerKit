//
//  PlayerEngine.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

import AVFoundation
import Foundation
import Observation
import YTMusicKit

/// One slot in the play queue. The `id` keeps duplicates of a track distinct.
public struct QueueEntry: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let track: Track
    /// Picked by autoplay (radio suggestions) rather than by the listener. Autoplay
    /// entries always come after the listener's own upcoming songs.
    public let isAutoplay: Bool

    public init(_ track: Track, autoplay: Bool = false) {
        id = UUID()
        self.track = track
        isAutoplay = autoplay
    }
}

public enum RepeatMode: String, CaseIterable, Sendable { case off, all, one }

/// How songs blend into each other. Off by default.
public struct Crossfade: Equatable, Sendable {
    public var isOn: Bool
    /// How long the outgoing song fades out while the next fades in.
    public var seconds: Double
    /// No fade between songs that follow on in the same album, so live albums and mixes stay seamless.
    public var keepsAlbumsGapless: Bool
    /// Next and Previous fade over 1 second instead of cutting.
    public var onSkip: Bool

    public init(isOn: Bool = false, seconds: Double = 6, keepsAlbumsGapless: Bool = true, onSkip: Bool = false) {
        self.isOn = isOn
        self.seconds = seconds
        self.keepsAlbumsGapless = keepsAlbumsGapless
        self.onSkip = onSkip
    }

    /// Whether going from one song to the next should fade (album rule included).
    func applies(from: Track, to: Track) -> Bool {
        guard isOn else { return false }
        if keepsAlbumsGapless, let album = from.album?.id, album == to.album?.id { return false }
        return true
    }
}

public enum PlaybackState: Equatable, Sendable {
    case idle
    /// Waiting for a stream URL or for the first audio to buffer.
    case loading
    case playing
    case paused
    case failed(String)
}

/// Plays a queue of `Track`s through `AVQueuePlayer`.
///
/// The current track and the next one are always loaded in the player, so track
/// changes are gapless; the few after that are resolved ahead of time through the
/// `StreamCache`. Radio queues keep growing from `YTMusic.watchQueueMore`.
///
/// With `crossfade` on, the next song starts on a fresh player while the old one fades
/// out; the fresh player then becomes the engine's player (two players taking turns).
@MainActor @Observable
public final class PlayerEngine {
    public private(set) var queue: [QueueEntry] = []
    public private(set) var currentIndex: Int?
    public private(set) var state: PlaybackState = .idle
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval?
    /// The stream now playing (format, bitrate).
    public private(set) var currentStream: ResolvedStream?
    /// Upcoming tracks are in random order; turning it off restores the original order.
    public private(set) var isShuffled = false
    public var repeatMode: RepeatMode = .off {
        didSet {
            // Repeat-one keeps the ended item in place so trackEnded can rewind it.
            player.actionAtItemEnd = repeatMode == .one ? .pause : .advance
            refreshPreloadedNext()
        }
    }
    public var volume: Float = 1 { didSet { if fadingOut == nil { player.volume = volume } } }
    /// The equalizer; changes apply at once.
    public var equalizer = Equalizer() { didSet { eqSettings.set(equalizer) } }
    @ObservationIgnored let eqSettings = EqualizerSettings()
    /// Playback speed (0.5…2). Applies at once and to the songs after.
    public var playbackRate: Float = 1 {
        didSet {
            player.defaultRate = playbackRate
            if state == .playing, fadingOut == nil { player.rate = playbackRate }
        }
    }
    /// At speeds other than 1, keep voices at their pitch (on) or let them rise and fall (off).
    public var keepsPitch = true {
        didSet { for item in player.items() { item.audioTimePitchAlgorithm = pitchAlgorithm } }
    }
    var pitchAlgorithm: AVAudioTimePitchAlgorithm { keepsPitch ? .spectral : .varispeed }
    /// Blending between songs; takes effect at the next song change.
    @ObservationIgnored public var crossfade = Crossfade()
    /// When on, similar songs keep playing after the listener's queue runs out. When off,
    /// playback stops at the end of their queue (the suggestions stay, unplayed).
    public var autoplay = true {
        didSet {
            refreshPreloadedNext()
            prefetchAhead()
        }
    }
    /// Where the queue came from, for display ("Blinding Lights radio", a playlist name…).
    public private(set) var source: String?

    public var currentEntry: QueueEntry? { currentIndex.flatMap { queue.indices.contains($0) ? queue[$0] : nil } }
    public var currentTrack: Track? { currentEntry?.track }
    public var isPlaying: Bool { state == .playing }
    public var hasNext: Bool { nextIndex != nil }
    /// The listener's own songs after the current one, in play order.
    public var upNext: [QueueEntry] { upcoming.filter { !$0.isAutoplay } }
    /// Autoplay's suggestions after the listener's songs.
    public var autoplayUpNext: [QueueEntry] { upcoming.filter(\.isAutoplay) }
    private var upcoming: ArraySlice<QueueEntry> {
        guard let c = currentIndex, c + 1 < queue.count else { return [] }
        return queue[(c + 1)...]
    }

    /// Called on every track change; the app uses it for scrobbling/history later.
    @ObservationIgnored public var onTrackChange: ((Track?) -> Void)?

    /// Resolved stream URLs; the app shows its size, clears it and swaps the resolver (quality).
    @ObservationIgnored public let streams: StreamCache
    @ObservationIgnored let ytmusic: YTMusic?
    @ObservationIgnored private(set) var player = AVQueuePlayer()
    /// Bumped when a crossfade hands over to a new player, so views holding `avPlayer` update.
    private var playerGeneration = 0
    /// The underlying player, for AirPlay route pickers. Changes after each crossfade.
    public var avPlayer: AVPlayer { _ = playerGeneration; return player }
    /// The player fading out during a crossfade.
    @ObservationIgnored private var fadingOut: AVQueuePlayer?
    @ObservationIgnored private var fadeTask: Task<Void, Never>?
    @ObservationIgnored private var unshuffledQueue: [QueueEntry]?
    /// Radios and autoplay use the audio-only song instead of the music video when YouTube has both.
    @ObservationIgnored public var prefersSongs = false
    /// How many tracks past the preloaded next one to resolve ahead.
    @ObservationIgnored public var prefetchDepth = 2

    @ObservationIgnored private var radioContinuation: String?
    /// The song autoplay last started a radio from, so a failed fetch isn't retried in a loop.
    @ObservationIgnored private var autoplaySeed: String?
    @ObservationIgnored private var loadingMore = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var nextTask: Task<Void, Never>?
    @ObservationIgnored private var retried: Set<UUID> = []
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored var nowPlaying: NowPlayingBridge?

    public init(streams: StreamCache, ytmusic: YTMusic? = nil, integrateWithSystem: Bool = true) {
        self.streams = streams
        self.ytmusic = ytmusic
        player.actionAtItemEnd = .advance
        observePlayer()
        if integrateWithSystem { nowPlaying = NowPlayingBridge(engine: self) }
    }

    // MARK: - Starting playback

    /// Replaces the queue and starts at `index`. Pass a radio `continuation` to let
    /// the queue grow automatically, and a `source` to say where the songs came from.
    public func play(_ tracks: [Track], startAt index: Int = 0, continuation: String? = nil, source: String? = nil) {
        guard tracks.indices.contains(index) else { return }
        queue = tracks.map { QueueEntry($0) }
        radioContinuation = continuation
        autoplaySeed = nil
        self.source = source
        isShuffled = false
        unshuffledQueue = nil
        retried = []
        start(at: index)
    }

    /// Like `play`, but loads the song at `index` paused at `position` (seconds), as when
    /// an app brings back where the listener left off.
    public func load(_ tracks: [Track], startAt index: Int = 0, position: TimeInterval = 0, source: String? = nil) {
        guard tracks.indices.contains(index) else { return }
        queue = tracks.map { QueueEntry($0) }
        radioContinuation = nil
        autoplaySeed = nil
        self.source = source
        isShuffled = false
        unshuffledQueue = nil
        retried = []
        start(at: index, paused: true, position: position)
    }

    public func play(_ watchQueue: WatchQueue) {
        play(watchQueue.tracks, continuation: watchQueue.continuation)
    }

    /// What YouTube Music does when you tap a song: play it, followed by its radio.
    public func playRadio(for track: Track) async throws {
        guard let ytmusic else { play([track]); return }
        // Start the tapped track immediately; fill in the radio behind it.
        play([track], source: "\(track.title) radio")
        autoplaySeed = track.videoId
        let wq = try await ytmusic.watchQueue(videoId: track.videoId, radio: true, preferSongs: prefersSongs)
        guard currentEntry?.track.videoId == track.videoId, queue.count == 1 else { return }
        let rest = wq.tracks.drop { $0.videoId == track.videoId }
        appendAutoplay(Array(rest))
        radioContinuation = wq.continuation
        refreshPreloadedNext()
        prefetchAhead()
    }

    // MARK: - Transport

    public func togglePlayPause() { isPlaying ? pause() : resume() }

    public func pause() {
        finishFade()
        player.pause()
        if state == .playing { state = .paused }
        nowPlaying?.update()
    }

    public func resume() {
        switch state {
        case .paused:
            player.play(); state = .playing
        case .failed, .idle:
            if let i = currentIndex { start(at: i) }
        default: break
        }
        nowPlaying?.update()
    }

    public func next() {
        guard let n = nextIndex else { return }
        if crossfade.isOn, crossfade.onSkip, state == .playing { crossfade(to: n, over: 1); return }
        // Already loaded in the player? Then this is instant.
        if let second = player.items().dropFirst().first as? TrackItem, second.entryId == queue[n].id {
            player.advanceToNextItem()
            player.play()
        } else {
            start(at: n)
        }
    }

    /// Restarts the track if more than 3s in, otherwise goes back one.
    public func previous() {
        if currentTime > 3 || (currentIndex ?? 0) == 0 {
            seek(to: 0)
        } else if let i = currentIndex {
            if crossfade.isOn, crossfade.onSkip, state == .playing { crossfade(to: i - 1, over: 1) } else { start(at: i - 1) }
        }
    }

    public func skip(to entryId: QueueEntry.ID) {
        guard let i = queue.firstIndex(where: { $0.id == entryId }) else { return }
        start(at: i)
    }

    public func seek(to seconds: TimeInterval) {
        finishFade()
        currentTime = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in self?.nowPlaying?.update() }
        }
        nowPlaying?.update()
    }

    public func stop() {
        finishFade()
        loadTask?.cancel(); nextTask?.cancel()
        player.removeAllItems()
        state = .idle
        currentTime = 0
        nowPlaying?.update()
    }

    // MARK: - Shuffle

    public func toggleShuffle() { setShuffle(!isShuffled) }

    /// Shuffling keeps the current track playing and randomizes everything else after
    /// it. Unshuffling restores the original order, keeping tracks added meanwhile at the end.
    public func setShuffle(_ on: Bool) {
        guard on != isShuffled else { return }
        let current = currentEntry
        if on {
            unshuffledQueue = queue
            // The listener's songs are shuffled; autoplay's stay after them, in order.
            let others = queue.filter { $0.id != current?.id }
            queue = (current.map { [$0] } ?? []) + others.filter { !$0.isAutoplay }.shuffled() + others.filter(\.isAutoplay)
            currentIndex = current == nil ? nil : 0
        } else if let original = unshuffledQueue {
            let originalIds = Set(original.map(\.id))
            let present = Set(queue.map(\.id))
            queue = original.filter { present.contains($0.id) } + queue.filter { !originalIds.contains($0.id) }
            currentIndex = current.flatMap { c in queue.firstIndex { $0.id == c.id } }
            unshuffledQueue = nil
        }
        isShuffled = on
        refreshPreloadedNext()
        prefetchAhead()
    }

    // MARK: - Queue editing

    public func playNext(_ tracks: [Track]) {
        let at = (currentIndex ?? -1) + 1
        queue.insert(contentsOf: tracks.map { QueueEntry($0) }, at: min(at, queue.count))
        refreshPreloadedNext()
        prefetchAhead()
    }

    /// Adds after the listener's other songs, ahead of autoplay's suggestions.
    public func addToQueue(_ tracks: [Track]) {
        let after = (currentIndex ?? -1) + 1
        let at = queue.indices.first { $0 >= after && queue[$0].isAutoplay } ?? queue.count
        queue.insert(contentsOf: tracks.map { QueueEntry($0) }, at: at)
        refreshPreloadedNext()
        prefetchAhead()
    }

    public func remove(_ entryId: QueueEntry.ID) {
        guard let i = queue.firstIndex(where: { $0.id == entryId }), i != currentIndex else { return }
        queue.remove(at: i)
        if let c = currentIndex, i < c { currentIndex = c - 1 }
        refreshPreloadedNext()
    }

    /// Removes the listener's upcoming songs (autoplay's suggestions stay).
    public func clearUpNext() {
        guard let c = currentIndex else { return }
        queue = Array(queue[...c]) + queue[(c + 1)...].filter(\.isAutoplay)
        refreshPreloadedNext()
        prefetchAhead()
    }

    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let currentId = currentEntry?.id
        let moving = source.map { queue[$0] }
        for i in source.sorted(by: >) { queue.remove(at: i) }
        let dest = destination - source.filter { $0 < destination }.count
        queue.insert(contentsOf: moving, at: max(0, min(dest, queue.count)))
        currentIndex = currentId.flatMap { id in queue.firstIndex { $0.id == id } }
        refreshPreloadedNext()
    }

    // MARK: - Internals

    private var nextIndex: Int? {
        guard let c = currentIndex else { return nil }
        if c + 1 < queue.count, autoplay || !queue[c + 1].isAutoplay { return c + 1 }
        return repeatMode == .all && !queue.isEmpty ? 0 : nil
    }

    /// Loads `index` as the current track from scratch. Any fade in progress ends at once,
    /// unless this is the incoming song of a crossfade.
    private func start(at index: Int, fading: Bool = false, paused: Bool = false, position: TimeInterval = 0) {
        if !fading { finishFade() }
        loadTask?.cancel()
        nextTask?.cancel()
        player.removeAllItems()
        currentIndex = index
        currentTime = 0
        let entry = queue[index]
        duration = entry.track.duration
        currentStream = nil
        state = .loading
        onTrackChange?(entry.track)
        nowPlaying?.update()
        prefetchAhead()

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await streams.stream(for: entry.track.videoId, forceRefresh: retried.contains(entry.id))
                guard !Task.isCancelled, currentEntry?.id == entry.id else { return }
                player.insert(prepared(TrackItem(entry: entry, stream: stream)), after: nil)
                currentStream = stream
                if duration == nil { duration = stream.duration }
                if paused {
                    if position > 0 {
                        await player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
                        currentTime = position
                    }
                    state = .paused
                } else {
                    player.play()
                    state = .playing
                }
                nowPlaying?.update()
                refreshPreloadedNext()
            } catch is CancellationError {
            } catch {
                guard currentEntry?.id == entry.id else { return }
                fail(entry, error)
            }
        }
    }

    /// Makes sure the item after the current one is the right next track.
    private func refreshPreloadedNext() {
        nextTask?.cancel()
        let items = player.items()
        guard let current = items.first as? TrackItem, current.entryId == currentEntry?.id else { return }
        // Drop a stale preloaded item (queue was edited, repeat changed…).
        let wanted: QueueEntry? = repeatMode == .one ? nil : nextIndex.map { queue[$0] }
        for item in items.dropFirst() where (item as? TrackItem)?.entryId != wanted?.id {
            player.remove(item)
        }
        guard let wanted, player.items().count == 1 else { return }
        nextTask = Task { [weak self] in
            guard let self, let stream = try? await streams.stream(for: wanted.track.videoId) else { return }
            guard !Task.isCancelled, player.items().count == 1,
                  (player.items().first as? TrackItem)?.entryId == currentEntry?.id,
                  nextIndex.map({ self.queue[$0].id }) == wanted.id else { return }
            player.insert(self.prepared(TrackItem(entry: wanted, stream: stream)), after: player.items().last)
        }
    }

    private func prefetchAhead() {
        guard let c = currentIndex, !queue.isEmpty else { return }
        let ids = (1...(1 + prefetchDepth)).map { (c + $0) }.filter { $0 < queue.count }.map { queue[$0].track.videoId }
        let streams = streams
        Task { await streams.prefetch(ids) }
        loadMoreRadioIfNeeded()
    }

    private func loadMoreRadioIfNeeded() {
        guard autoplay, let ytmusic, !loadingMore, let c = currentIndex, queue.count - c <= 5 else { return }
        guard let token = radioContinuation else {
            startAutoplayRadio(ytmusic)
            return
        }
        loadingMore = true
        let preferSongs = prefersSongs
        Task { [weak self] in
            let page = try? await ytmusic.watchQueueMore(continuation: token, preferSongs: preferSongs)
            guard let self else { return }
            loadingMore = false
            guard let page, radioContinuation == token else { return }
            appendAutoplay(page.items)
            radioContinuation = page.continuation
            refreshPreloadedNext()
        }
    }

    /// Adds autoplay suggestions at the end, skipping songs already in the queue.
    func appendAutoplay(_ tracks: [Track]) {
        let known = Set(queue.map(\.track.videoId))
        queue += tracks.filter { !known.contains($0.videoId) }.map { QueueEntry($0, autoplay: true) }
    }

    /// The listener's queue has no radio behind it (a playlist, an album): start one from
    /// its last song, as YouTube Music's autoplay does.
    private func startAutoplayRadio(_ ytmusic: YTMusic) {
        guard let last = queue.last?.track, autoplaySeed != last.videoId else { return }
        autoplaySeed = last.videoId
        loadingMore = true
        let preferSongs = prefersSongs
        Task { [weak self] in
            let wq = try? await ytmusic.watchQueue(videoId: last.videoId, radio: true, preferSongs: preferSongs)
            guard let self else { return }
            loadingMore = false
            guard let wq, autoplay, queue.last?.track.videoId == last.videoId else { return }
            appendAutoplay(wq.tracks)
            radioContinuation = wq.continuation
            refreshPreloadedNext()
            prefetchAhead()
        }
    }

    private func fail(_ entry: QueueEntry, _ error: Error) {
        // First failure: the URL may have expired or been rejected; re-resolve once.
        if !retried.contains(entry.id), let i = queue.firstIndex(of: entry) {
            retried.insert(entry.id)
            let resumeAt = currentTime
            start(at: i)
            if resumeAt > 1 {
                Task { [weak self] in
                    while let self, self.state == .loading { try? await Task.sleep(for: .milliseconds(200)) }
                    self?.seek(to: resumeAt)
                }
            }
            return
        }
        state = .failed(String(describing: error))
        nowPlaying?.update()
        // Don't stall the whole queue on one bad track.
        if hasNext {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, case .failed = state, currentEntry?.id == entry.id else { return }
                next()
            }
        }
    }

    /// AVQueuePlayer moved on by itself (end of track) — sync our index to it.
    private func currentItemChanged() {
        itemStatusObservation = nil
        guard let item = player.currentItem as? TrackItem else {
            // Ran out of loaded items: either the next stream wasn't ready yet, or the queue ended.
            if state == .playing || state == .loading, player.items().isEmpty, currentStream != nil {
                if let n = nextIndex { start(at: n) } else { state = .idle; nowPlaying?.update() }
            }
            return
        }
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                if item.status == .readyToPlay { self?.startReadyItem(item) }
                guard let self, item.status == .failed,
                      let entry = queue.first(where: { $0.id == item.entryId }) else { return }
                fail(entry, item.error ?? StreamError.resolveFailed(videoId: item.videoId, message: "playback failed"))
            }
        }
        guard item.entryId != currentEntry?.id, let i = queue.firstIndex(where: { $0.id == item.entryId }) else { return }
        currentIndex = i
        currentTime = 0
        duration = queue[i].track.duration ?? item.stream.duration
        currentStream = item.stream
        if state != .paused { state = .playing }
        onTrackChange?(queue[i].track)
        nowPlaying?.update()
        refreshPreloadedNext()
        prefetchAhead()
    }

    /// Starts a song as soon as it can play. Left alone, AVPlayer first waits to buffer enough
    /// to rule out a stall (~0.5 s more); if one does happen, it still waits and carries on.
    private func startReadyItem(_ item: AVPlayerItem) {
        guard player.currentItem === item, player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        player.playImmediately(atRate: playbackRate)
    }

    private func trackEnded(_ item: AVPlayerItem) {
        guard (item as? TrackItem)?.entryId == currentEntry?.id else { return }
        if repeatMode == .one {
            seek(to: 0)
            player.play()
        }
        // Otherwise AVQueuePlayer advances (or empties); currentItemChanged handles both.
    }

    // MARK: - Crossfade

    /// Starts the fade into the next song when the current one is `crossfade.seconds` from its end.
    private func crossfadeIfDue() {
        guard crossfade.isOn, fadingOut == nil, state == .playing, repeatMode != .one,
              let entry = currentEntry, let d = duration, d > crossfade.seconds * 2,
              currentTime >= d - crossfade.seconds,
              let n = nextIndex, crossfade.applies(from: entry.track, to: queue[n].track) else { return }
        crossfade(to: n, over: crossfade.seconds)
    }

    /// Hands the current song to a fading-out player and starts `index` on a new one.
    private func crossfade(to index: Int, over seconds: Double) {
        finishFade()
        let outgoing = player
        // The outgoing player keeps only its song, and stops at its end instead of advancing.
        for item in outgoing.items().dropFirst() { outgoing.remove(item) }
        outgoing.actionAtItemEnd = .pause
        stopObserving(outgoing)
        fadingOut = outgoing

        let incoming = AVQueuePlayer()
        incoming.defaultRate = playbackRate
        incoming.volume = 0
        #if os(macOS) // iOS has one output for the whole app
        incoming.audioOutputDeviceUniqueID = outgoing.audioOutputDeviceUniqueID // same speakers / AirPlay
        #endif
        incoming.actionAtItemEnd = repeatMode == .one ? .pause : .advance
        player = incoming
        playerGeneration += 1
        observePlayer()
        start(at: index, fading: true)

        fadeTask = Task { [weak self] in
            // The next song's stream may still be resolving; the old one plays on meanwhile.
            while let engine = self, !Task.isCancelled, engine.state == .loading {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let begin = ContinuousClock.now
            while let engine = self, !Task.isCancelled {
                let t = min(1, (ContinuousClock.now - begin) / .seconds(seconds))
                // Equal-power curves keep the loudness even through the middle.
                outgoing.volume = engine.volume * Float(cos(t * .pi / 2))
                engine.player.volume = engine.volume * Float(sin(t * .pi / 2))
                if t >= 1 { break }
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard !Task.isCancelled, let engine = self, engine.fadingOut === outgoing else { return }
            engine.fadeTask = nil
            engine.finishFade()
        }
    }

    /// Ends a crossfade now: the old song stops and the new one plays at full volume.
    private func finishFade() {
        fadeTask?.cancel()
        fadeTask = nil
        guard let outgoing = fadingOut else { return }
        outgoing.pause()
        outgoing.removeAllItems()
        fadingOut = nil
        player.volume = volume
    }

    /// Sets the item's pitch handling and attaches the equalizer once its audio track loads.
    private func prepared(_ item: TrackItem) -> TrackItem {
        item.audioTimePitchAlgorithm = pitchAlgorithm
        let settings = eqSettings
        Task { @MainActor in
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first else { return }
            item.audioMix = settings.audioMix(for: track)
        }
        return item
    }

    private func stopObserving(_ old: AVQueuePlayer) {
        observations.forEach { $0.invalidate() }
        observations = []
        itemStatusObservation = nil
        if let timeObserver { old.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }

    private func observePlayer() {
        observations.append(player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.currentItemChanged() }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch player.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate: if state == .playing { state = .loading }
                case .playing: if state == .loading { state = .playing }
                default: break
                }
                // Buffering, playing and pausing change whether the widget's clock moves.
                nowPlaying?.update()
            }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                // AVFoundation misreports fragmented (DASH) m4a durations, often doubling
                // them, so the item's own duration is only a last resort.
                if self.duration == nil, let d = self.player.currentItem?.duration.seconds, d.isFinite, d > 0 { self.duration = d }
                self.crossfadeIfDue()
            }
        }
        guard endObserver == nil else { return } // one for all players
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            MainActor.assumeIsolated { self?.trackEnded(item) }
        }
    }
}

/// An `AVPlayerItem` that knows which queue entry it plays.
final class TrackItem: AVPlayerItem {
    let entryId: UUID
    let videoId: String
    let stream: ResolvedStream

    init(entry: QueueEntry, stream: ResolvedStream) {
        entryId = entry.id
        videoId = entry.track.videoId
        self.stream = stream
        let asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.httpHeaders])
        super.init(asset: asset, automaticallyLoadedAssetKeys: ["duration", "playable"])
        preferredForwardBufferDuration = 30
        // AVFoundation over-reports fragmented m4a durations (often 2x) and would play
        // silence until then; stop at YouTube's duration so the next track starts on time.
        if let d = stream.duration ?? entry.track.duration, d > 0 {
            forwardPlaybackEndTime = CMTime(seconds: d, preferredTimescale: 1000)
        }
    }
}

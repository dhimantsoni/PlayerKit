//
//  NowPlayingBridge.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/3/26.
//

import AppKit
import Foundation
import MediaPlayer
import YTMusicKit

/// Connects the engine to macOS: the Now Playing widget in Control Center / menu bar,
/// and the media keys / AirPods controls via `MPRemoteCommandCenter`.
@MainActor
final class NowPlayingBridge {
    private weak var engine: PlayerEngine?
    private var artworkFor: String?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?

    init(engine: PlayerEngine) {
        self.engine = engine
        registerCommands()
    }

    func update() {
        guard let engine, let track = engine.currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artistLine,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: engine.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: engine.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let album = track.album?.name { info[MPMediaItemPropertyAlbumTitle] = album }
        if let d = engine.duration { info[MPMediaItemPropertyPlaybackDuration] = d }
        if let q = engine.currentIndex { info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = q; info[MPNowPlayingInfoPropertyPlaybackQueueCount] = engine.queue.count }
        if artworkFor == track.videoId, let artwork { info[MPMediaItemPropertyArtwork] = artwork } else { loadArtwork(for: track) }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = switch engine.state {
        case .playing, .loading: .playing
        case .paused: .paused
        case .idle, .failed: .stopped
        }
    }

    private func loadArtwork(for track: Track) {
        guard artworkFor != track.videoId else { return }
        artworkFor = track.videoId
        artwork = nil
        artworkTask?.cancel()
        guard let thumb = track.thumbnails.best(atLeast: 120) else { return }
        let url = thumb.resized(to: 544)
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = NSImage(data: data), !Task.isCancelled else { return }
            guard let self, artworkFor == track.videoId else { return }
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            update()
        }
    }

    private func registerCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.run { $0.resume() } ?? .commandFailed }
        c.pauseCommand.addTarget { [weak self] _ in self?.run { $0.pause() } ?? .commandFailed }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.run { $0.togglePlayPause() } ?? .commandFailed }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.run { $0.next() } ?? .commandFailed }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.run { $0.previous() } ?? .commandFailed }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return self?.run { $0.seek(to: e.positionTime) } ?? .commandFailed
        }
    }

    /// Remote command handlers arrive on the main thread.
    nonisolated private func run(_ action: @escaping @MainActor (PlayerEngine) -> Void) -> MPRemoteCommandHandlerStatus {
        MainActor.assumeIsolated {
            guard let engine else { return .noActionableNowPlayingItem }
            action(engine)
            return .success
        }
    }
}

public extension Thumbnail {
    /// googleusercontent thumbnails encode their size (`=w120-h120-…`); ask for a bigger one.
    func resized(to size: Int) -> URL {
        let s = url.absoluteString
        guard s.contains("googleusercontent.com") || s.contains("ggpht.com"),
              let r = s.range(of: #"=w\d+-h\d+"#, options: .regularExpression) else { return url }
        return URL(string: s.replacingCharacters(in: r, with: "=w\(size)-h\(size)")) ?? url
    }
}

# PlayerKit

Playback for a native macOS YouTube Music client. Depends on [YTMusicKit](https://github.com/dhimantsoni/YTMusicKit);
needs `yt-dlp` and `deno` (in `~/.local/bin` or Homebrew).


- `StreamResolver` protocol, `ResolvedStream` (URL, headers, itag, expiry from the URL's `expire`).
- `NativeResolver`: for signed-in Premium listeners, one request to YouTube Music's player
  endpoint (YTMusicKit's `playerStreams`) plus the challenges solved in JavaScriptCore by
  `ChallengeSolver`, which runs yt-dlp's solver scripts (`Sources/PlayerKit/Solver`, from
  [yt-dlp/ejs](https://github.com/yt-dlp/ejs)). The player JavaScript is downloaded and
  preprocessed once per version (~2.5 s, kept on disk); after that a song takes ~0.2–0.3 s.
  After 5 minutes without a song the loaded player (~80 MB) is freed; the next song loads it
  back from disk (~0.2 s).
  Signed out, without Premium, or when something fails, it hands over to its `fallback`
  (a `YTDLPResolver`); after a failure the fallback keeps going for 10 minutes.
- `YTDLPResolver`: runs `yt-dlp -J` with a cookies.txt generated from your saved headers
  (`~/Library/Application Support/YTMusicClient/cookies.txt`, mode 600). It keeps two yt-dlp
  processes started and waiting for a URL (starting one takes ~6s on macOS, mostly the system
  checking each library it loads) and asks YouTube only what audio needs: one client
  (web_music signed in, visionos signed out), no HLS, no watch page or client config. A clicked
  song takes ~2.5–3s signed in (Premium itag 141), ~1.3s signed out; if the tuned run fails it
  retries with yt-dlp's defaults (~8–10s). `isTuned = false` turns it off.
- `StreamCache`: caches URLs until 30 min before expiry, merges duplicate requests,
  runs at most 3 resolves at once, prefetches (after the songs wanted now, and leaving
  one waiting yt-dlp for the next click).
- `PlayerEngine` (`@Observable`, main actor): `AVQueuePlayer` with the current and next
  track loaded (gapless), 2 more resolved ahead, radio queues extended automatically,
  repeat off/all/one, play next / add to queue / reorder, retry-once on expired URLs.
- `NowPlayingBridge`: Control Center Now Playing (with artwork) and media keys.

Only the first track waits for yt-dlp; after that skips start in ~0.3s.

Gotcha: AVFoundation misreports the duration of YouTube's fragmented m4a streams (often
2x) and would play silence to that length. Items get `forwardPlaybackEndTime` set to
YouTube's duration, and the UI shows YouTube's duration.

Try it from the [EncoreForYTMusic](https://github.com/dhimantsoni/EncoreForYTMusic) repo:

```bash
swift run ytm-cli play <videoId> [--for 60]       # the track + its radio
swift run ytm-cli play --playlist <id>
# then type: n next · p previous · t play/pause · s <sec> seek · r repeat · l queue · q quit
```

## License

MIT. See [LICENSE](LICENSE).

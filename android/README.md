# ytm-rs Lossless Android

**100% standalone** Kotlin + Jetpack Compose + Media3 ExoPlayer Android music client — install the APK and play immediately, **no PC connection or server setup required**.

## Features
- **Standalone On-Device Engines**:
  - **YouTube Music (`WEB_REMIX` + `VISIONOS` / `IOS_PRODUCER` / HLS)**: browse Home feeds, mood filters, Artists, Albums, Playlists, live search suggestions, and stream Opus/AAC directly on device.
  - **Spotify (`open.spotify.com` Pathfinder v2 + TOTP)**: browse Discover Home, live search suggestions + instant top hits, Artists, Albums, Playlists anonymously out-of-the-box.
  - **Auto Lossless FLAC Pipeline**: resolves 24-bit/16-bit FLAC (Monochrome) -> FLAC / 320k HQ (NetEase) -> guaranteed YouTube Music fallback with zero auth popup interruptions.
  - **Synced Lyrics (`LRCLIB`)**: time-synced lyrics with tap-to-seek and plain lyrics fallback.
  - **Offline Downloads**: save Lossless FLAC / HQ tracks locally on-device under Library -> Offline Downloads.
- **Optional Account Sign-In**: sign in with Google (YouTube Music) or Spotify inside the built-in WebView (cookies stay locally on device) to sync your personal Liked Songs and Playlists.
- **Mobile UI**: dual-platform YT Music & Spotify aesthetic with ambient gradients, crisp progress bar, floating mini-player, lockscreen MediaSession controls, and `PLAYER | UP NEXT | LYRICS` Now Playing sheet.

## Quick Start
1. Download `ytm-rs-lossless-0.4.4-android.apk` from [GitHub Releases](https://github.com/Lunatik137/ytm-rs-lossless/releases/tag/v0.4.4) (built via `.github/workflows/android.yml`).
2. Install the APK on Android 8.0+ and start playing right away.

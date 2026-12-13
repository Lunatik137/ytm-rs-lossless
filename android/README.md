# ytm-rs Lossless Android

**100% standalone** Kotlin + Jetpack Compose + Media3 ExoPlayer Android music client — install the APK and play immediately with zero PC connection required.

## Highlights
- **Warp App Icon**: Adaptive + round launcher icons matching the PC `kawarp` icon.
- **Standalone Music Engines**:
  - **YouTube Music (`WEB_REMIX` + `VISIONOS` / `IOS_PRODUCER` / HLS)**: 4-row swipeable Quick Picks (`Tuyển tập bài hát`), mood filter chips, live single-line search suggestions, Album/Artist/Playlist pages, Library sync.
  - **Spotify (`open.spotify.com` Pathfinder v2 + TOTP)**: Discover Home (`Tất cả / Nhạc / Playlist`, 2×4 shortcut tiles), live search suggestions & top hits, Album/Artist/Playlist pages.
- **Parallel Lossless Audio Pipeline**:
  - Simultaneously probes **Monochrome FLAC (24-bit/16-bit)**, **NetEase FLAC / 320k**, **JioSaavn 320k**, and **YouTube Music Direct** so playback starts fast without stalls.
- **Dynamic Artwork Theme & Animated Kawarp Mesh**:
  - Extracts album-art palettes (`Palette`) in real time to tint the Mini-Player, accents, and animated `Kawarp` backdrop (with 100% opaque layers and AMOLED mode).
- **PC-Grade Karaoke Synced Lyrics & Translation**:
  - Smooth auto-scroll, horizontal karaoke progress sweep, glow shadow, distant-line fade, animated instrumental gap dots, tap-to-seek, timing offset, and Google Translate subtitles.
- **Full Mobile Settings**:
  - Playback speed (`0.75x–2.0x`), Sleep Timer, A-B Loop, 5-band `Equalizer` + `BassBoost`, volume normalization, Lyrics styling, Themes, Offline Downloads, and optional Google/Spotify WebView login (with manual cookie fallback).

## Download

- Install `Spotube-<version>-android.apk` from the [latest GitHub Release](https://github.com/Lunatik137/ytm-rs-lossless/releases/latest). The APK requires Android 8.0 or later.
- The published v0.4.5 and v0.4.6 APKs use the same release signing key and support in-place updates. The v0.4.4 release and debug builds use different signing keys. Android may report that the package is invalid when updating across those keys. Back up any app data you need before uninstalling the existing copy and installing the release APK.

# ytm-rs Lossless Android

Native Kotlin + Jetpack Compose + Media3 ExoPlayer Android companion client for `ytm-rs-lossless`, combining YouTube Music and Spotify mobile UI patterns.

## Features
- **Dual-Platform Switcher (`YT Music` | `Spotify`)**: isolated Home, Search, Library, and accent themes (`#FF2A4B` / `#1DB954`).
- **Live Search Suggestions**: debounced autocomplete terms + instant top hits (Artists, Songs, Albums, Playlists) for both YouTube Music and Spotify.
- **Media3 ExoPlayer (`MediaSessionService`)**: background playback, lockscreen/notification controls, HTTP 206 FLAC/AAC/Opus streaming, and container-duration progress fallback.
- **Now Playing Sheet**: ambient album-art gradient, quality/source badge, interactive seek bar, `PLAYER | UP NEXT | LYRICS` tabs with synced lyrics.

## Quick Start
1. Start the local server on your PC:
   ```bash
   ytm-rs --web 26541
   ```
2. Install the APK (built automatically by `.github/workflows/android.yml` or locally via `gradle assembleDebug`).
3. Open **Settings** in the Android app and enter your PC's LAN URL (e.g. `http://192.168.1.10:26541`), or forward over USB:
   ```bash
   adb reverse tcp:26541 tcp:26541
   ```

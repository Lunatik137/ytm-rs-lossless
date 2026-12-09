<div align="center">
  <img src="assets/icon/icon.png" alt="ytm-rs Lossless logo" width="108">
  <h1>ytm-rs Lossless · Dual-Platform Edition</h1>
  <hr>
  <p><strong>Native YouTube Music &amp; Spotify desktop client with Bit-Perfect audio, AutoMix &amp; Lossless FLAC extensions.</strong></p>
  <p>Built in Rust with <code>egui</code> and <code>rodio</code>. No Electron, hardware-matched audio output, smart queue mixes, and native Git-repo extension support.</p>

  <p>
    <a href="https://github.com/vtungo7/ytm-rs-lossless/releases"><img src="https://img.shields.io/github/v/release/vtungo7/ytm-rs-lossless?include_prereleases&style=flat-square&color=2563eb&label=Release" alt="Latest Release"></a>
    <a href="https://github.com/grapedjuice/ytm-rs"><img src="https://img.shields.io/badge/Fork%20of-grapedjuice%2Fytm--rs%20v0.4.1-ff4e45?style=flat-square" alt="Fork of grapedjuice/ytm-rs"></a>
    <img src="https://img.shields.io/badge/Spotify-Native%20Integration-1db954?style=flat-square&logo=spotify&logoColor=white" alt="Spotify Native Integration">
    <img src="https://img.shields.io/badge/Audio-Bit--Perfect%20%C2%B7%20AutoMix%20%C2%B7%20FLAC-7c3aed?style=flat-square" alt="Bit-Perfect Audio, AutoMix, FLAC">
    <img src="https://img.shields.io/badge/Platform-Windows%20x64-0078d4?style=flat-square" alt="Windows x64">
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-f59e0b?style=flat-square" alt="License: GPL-3.0"></a>
    <img src="https://img.shields.io/badge/Rust-2024%20Edition-dea584?style=flat-square&logo=rust&logoColor=white" alt="Built with Rust">
  </p>

  <p>
    <strong>English</strong> ·
    <a href="docs/readme/README_vi.md">Tiếng Việt</a>
  </p>

  <p>
    <a href="https://github.com/vtungo7/ytm-rs-lossless/releases"><img src="https://img.shields.io/badge/GET_STARTED-Download-2563eb?style=for-the-badge" alt="Get Started"></a>
    <a href="#features"><img src="https://img.shields.io/badge/FEATURES-Explore-16a34a?style=for-the-badge" alt="Features"></a>
    <a href="#screenshots"><img src="https://img.shields.io/badge/SCREENSHOTS-Gallery-7c3aed?style=for-the-badge" alt="Screenshots"></a>
    <a href="#building-from-source"><img src="https://img.shields.io/badge/BUILD-From_Source-ea580c?style=for-the-badge" alt="Build from Source"></a>
    <a href="https://github.com/grapedjuice/ytm-rs"><img src="https://img.shields.io/badge/UPSTREAM-ytm--rs-1f2937?style=for-the-badge&logo=github" alt="Upstream ytm-rs"></a>
  </p>
</div>

<p align="center">
  <img src="docs/screenshots/hero-demo.png" alt="ytm-rs Lossless hero showcase showing Now Playing, synced lyrics, and dual-service workspace" width="100%">
</p>

> [!IMPORTANT]
> **Fork Attribution:** This project is an experimental fork of **[grapedjuice/ytm-rs](https://github.com/grapedjuice/ytm-rs)** (`v0.4.1`, licensed under [`GPL-3.0-only`](LICENSE)).
> It retains upstream's native Rust desktop architecture, themes, synced karaoke lyrics, downloads, Listen Together, and desktop integrations while expanding it into a dual-platform lossless + audiophile client.

---

## Table of Contents

- [What This Fork Adds](#what-this-fork-adds)
- [Features](#features)
- [Screenshots](#screenshots)
- [Installation](#installation)
- [Building from Source](#building-from-source)
- [Privacy &amp; Security](#privacy--security)
- [Contributing &amp; Translating](#contributing--translating)
- [License &amp; Acknowledgements](#license--acknowledgements)

---

## What This Fork Adds

| Capability | Upstream `ytm-rs` 0.4.1 | This Fork (`ytm-rs Lossless`) |
| --- | --- | --- |
| Native Rust UI & Audio (`egui` + `rodio`) | Yes | Yes |
| YouTube Music Feed, Library, Uploads & Radio | Yes | Yes |
| **Dual-Platform Workspace (`YouTube \| Spotify`)** | Transfer only | Native **Spotify Home, Library, Search, Likes, Playlists & Radio** |
| **Spotify Next-Track Recommendations** | N/A | Automatic **Spotify Radio / Mix continuation** from Search & Home |
| **In-Queue Mix Modes** | Smart Shuffle | **Similar · AI Mix · Artist · Album · Mood · Genre · Remix** |
| **Bit-Perfect Audio Mode** | No (always runs mixer/DSP) | Full **DSP bypass + hardware sample-rate matching** telemetry |
| **Spotify-Style AutoMix & Crossfade** | Linear Crossfade | **AutoMix** (BPM onset estimate, `-46 dB` intro skip, cosine equal-power & **140 Hz DJ bass-swap**) + linear Crossfade |
| **Lossless FLAC Stream & Download Bridge** | `.m4a` / `.opus` | Multi-source lossless resolution, container-verified **`.flac` downloads** & live stream switching |
| **Song Info Stream Inspector** | Basic track metadata | Live **codec, bit depth, sample rate, routing mode, buffer progress & Bit-Perfect/AutoMix specs** |
| **Extension Repo Store** | Manual extension folders | Import community extensions via **GitHub / GitLab / Codeberg** URLs + source priority routing |

---

## Features

### 1. Dual-Platform Music Workspace (YouTube Music + Spotify)
- **Instant Workspace Switcher (`YouTube | Spotify`):** Dedicated home feed, library, search results, heart/like state, and playlists for each platform—search and interactions stay strictly scoped to the active service.
- **Native Spotify Integration:** Browse Spotify Home recommendations, manage your Library and Liked Songs, view Artist Top Tracks & Related Artists, create Spotify playlists directly in-app, and display your signed-in Spotify avatar badge.
- **Spotify-Style Autoplay & Radio:** Playing a single track from Spotify Search or Spotify Home automatically populates **Up Next** with similar recommended tracks via Spotify Radio / Pathfinder instead of trapping the queue inside search results.

### 2. Interactive Queue Mix Modes (`Up Next`)
Switch how **Up Next** mixes tracks on the fly for both **YouTube Music** and **Spotify**:
- **Similar** · **AI Mix** · **Artist** · **Album**
- **Mood Presets:** `Chill`, `Energy`, `Focus`, `Late Night`, `Melancholic`, `Workout`, `Romance`, `Party`
- **Genre Presets:** `Pop`, `V-Pop`, `Ballad`, `Indie`, `R&B`, `Hip-Hop`, `EDM`, `Lo-Fi`, `Rock`, `Jazz`
- **One-Click Remix:** Refresh upcoming recommendations at any time using your active mix mode.

### 3. Audiophile Playback: Bit-Perfect, AutoMix & Crossfade
- **Bit-Perfect Mode (`Settings › Sound`):**
  - Bypasses EQ, reverb, stereo crossfeed/balance, limiter, volume normalization, software volume scaling, and pause fades bit-for-bit.
  - Dynamically matches the output device's supported `(channels, sample_rate)` (e.g. `44.1 kHz`, `48 kHz`, Hi-Res DAC rates via WASAPI/CPAL) and recreates the mixer on sample-rate changes without resampling.
  - Displays live status (`Hardware rate matched` or `Shared rate + DSP bypass`) inside Sound settings and **Song Info**.
- **Spotify-Style AutoMix (`Settings › Playback`):**
  - Estimates tempo via tail onset flux analysis, trims quiet intros (`-46 dB` threshold), blends tracks with an equal-power sine/cosine curve, and performs a **140 Hz dual-band DJ bass-swap** crossover so overlapping low frequencies never clash.
- **Linear Crossfade (`1–12 s`):** Preserved for classic smooth linear fades on end-of-track or skip (`Handoff`).

### 4. Lossless FLAC Routing, Downloads & Stream Inspector
- **Live Song Info Dialog:** Inspect active **Codec / Format** (`FLAC`, `Opus`, `AAC`, bit depth, kHz, channels), **Routing Mode & Buffer Mode**, real-time **download buffer bar**, **CDN host**, **resolve latency**, and active **Bit-Perfect / AutoMix** telemetry.
- **Mid-Playback Stream Switching:** Switch active lossless sources without restarting your session.
- **True `.flac` Downloads:** Saves resolved lossless audio as verified `.flac` containers with cover art, metadata tags, and synced `.lrc` lyrics embedded (no accidental `.m4a` wrapping when lossless audio is active).
- **Pre-Buffering & Multi-Source Lyrics Priority:** Optimized background buffering and multi-provider lyric fallback (synced karaoke, romanization, translation).

### 5. Extension Repo Store & Security Hygiene
- **Direct Git Import:** Add third-party adapters using **GitHub / GitLab / Codeberg** repository URLs, adjust source priority order, and complete optional WebView2 verifications cleanly.
- **Local Vault Storage:** Account sessions (`SAPISID` / Spotify `sp_dc`) stay encrypted in Windows Credential Manager / OS Keyring; extension settings remain in local `storage.json` and are never included in repository commits or releases.

<details>
<summary><b>Everything carried over from upstream ytm-rs v0.4.1</b></summary>

- **30 Built-in Themes:** Adapted from Better Lyrics community presets (Apple Music, Material 3, Spicy, Spinning Record, reCover, Fluent, Classic, custom `theme.conf` / Windows 11 Mica & Acrylic).
- **Karaoke Lyrics:** Word-by-word timing, multi-provider fallback, romanization, and translations.
- **Listen Together:** Real-time synced listening rooms up to 16 listeners.
- **Desktop Integration:** Discord Rich Presence, Last.fm & ListenBrainz scrobbling, System Media Controls, global hotkeys, system tray, mini player, Music Video toggle, SponsorBlock skip, and 21 UI languages.

</details>

---

## Screenshots

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/spotify-home.png" alt="Spotify Home, Search and Radio Recommendations" width="100%"><br>
      <sub><b>Spotify Home, Search &amp; Radio Autoplay</b></sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/queue-mix-modes.png" alt="Queue Mix Modes in Up Next" width="100%"><br>
      <sub><b>In-Queue Mix Modes (AI Mix, Artist, Album, Mood, Genre)</b></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/audio-bitperfect-automix.png" alt="Bit-Perfect Audio and Spotify-Style AutoMix Settings" width="100%"><br>
      <sub><b>Bit-Perfect Mode &amp; AutoMix / Crossfade Controls</b></sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/song-info-stream.png" alt="Song Info Stream Inspector and Live Source Switching" width="100%"><br>
      <sub><b>Song Info Specs &amp; Mid-Playback Stream Switcher</b></sub>
    </td>
  </tr>
  <tr>
    <td align="center" colspan="2">
      <img src="docs/screenshots/extension-store.png" alt="Extension Repo Store and Source Priority Routing" width="60%"><br>
      <sub><b>Extension Repo Store &amp; Multi-Source Priority Routing</b></sub>
    </td>
  </tr>
</table>

---

## Installation

Precompiled packages are available on **[Releases](https://github.com/vtungo7/ytm-rs-lossless/releases)**:

- **Windows Installer (`ytm-rs-exp-setup-0.4.3-win64.exe`):** Per-user install without admin rights, adds Start Menu & optional Desktop shortcuts, registers cleanly in Windows Apps & Features (`--silent`, `--uninstall` supported), and stores runtime data under `%APPDATA%\ytm-rs\data`.
- **Windows Portable (`ytm-rs-exp-portable-0.4.3-win64.zip`):** Extract anywhere and run `ytm-rs.exe`; uses `portable.txt` to store settings and caches inside its own local `data/` folder.
- **Built-in Web Local Player (`ytm-rs --web [port]`):** Launch a local browser player at `http://127.0.0.1:26541/` (add `--no-open` to skip opening a tab) sharing your local tokens, lossless extensions, queue mix, synced lyrics, EQ, and downloads.
- **Linux Preview (`.deb` & Portable `.tar.gz`):** Built on Ubuntu 22.04 CI (`x86_64`) with pre-seeded lossless extensions. Requires system runtime libraries `libwebkit2gtk-4.1-0`, `libgtk-3-0`, `libasound2`, `libdbus-1-3` (and `libayatana-appindicator3-1` for tray).
- **macOS Preview (`.dmg` & `.app.zip` for Apple Silicon `arm64` / Intel `x86_64`):** Built on macOS CI with pre-seeded extensions and ad-hoc signing (`codesign -`). On first launch, right-click → **Open** or run `xattr -cr "/Applications/ytm-rs Lossless.app"` if macOS Gatekeeper prompts.

> [!NOTE]
> Always check the `SHA-256` checksum on Releases if verifying downloaded binaries, and see [`SECURITY.md`](SECURITY.md) & [`PRIVACY.md`](PRIVACY.md) for credential handling details.

---

## Building from Source

Requires **[Rust](https://rustup.rs)** (`x86_64-pc-windows-gnu`) and **[MSYS2](https://www.msys2.org/)** (UCRT64 at `C:\msys64\ucrt64\bin`).

```powershell
$env:PATH = "C:\msys64\ucrt64\bin;$env:PATH"

cargo test --locked
cargo build --release
.\scripts\package-win.ps1
```

Optional Last.fm build support reads `YTM_LASTFM_API_KEY` and `YTM_LASTFM_API_SECRET` from your environment at compile time.

---

## Privacy & Security

- **No telemetry, analytics, or bundled personal accounts.**
- Sign-in cookies (Google / Spotify `sp_dc`) live strictly inside your OS credential store (Windows Credential Manager / Keychain / Keyring).
- Personal runtime folders (`data/`, `webview*`, `storage.json`, `*.log`) and release binaries are excluded by [`.gitignore`](.gitignore).
- Read more in [`PRIVACY.md`](PRIVACY.md) and [`SECURITY.md`](SECURITY.md).

---

## Contributing & Translating

- See [`CONTRIBUTING.md`](CONTRIBUTING.md) for PR rules, local checks (`cargo test --locked`, `cargo clippy --locked --all-targets -- -D warnings`), and coding style.
- See [`TRANSLATING.md`](TRANSLATING.md) for adding or updating Fluent translations in [`locales/`](locales/).

---

## License & Acknowledgements

Licensed under **[GNU General Public License v3.0 (`GPL-3.0-only`)](LICENSE)**, inherited from upstream.

- **Upstream Project:** [grapedjuice/ytm-rs](https://github.com/grapedjuice/ytm-rs) & all upstream contributors.
- **Core Stack:** [egui / eframe](https://github.com/emilk/egui), [rodio](https://github.com/RustAudio/rodio), [Symphonia](https://github.com/pdeljanov/Symphonia), [rquickjs](https://github.com/DelSkayn/rquickjs), [wry](https://github.com/tauri-apps/wry), [yt-dlp/ejs](https://github.com/yt-dlp/ejs), [SongRec](https://github.com/marin-m/SongRec), and Better Lyrics themes & providers.
- **License Disclaimer:** This software is an unofficial third-party client and is not affiliated with YouTube, Google, or Spotify.

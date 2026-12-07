# Demo Screenshots Guide

To replace the placeholder cards with real screenshots in [`README.md`](../../README.md) and [`README_vi.md`](../readme/README_vi.md), save your captures with these exact filenames (`.png`, recommended **16:9**, e.g., `1280x720` or `1920x1080`):

| Filename | What to capture | Privacy reminder |
| --- | --- | --- |
| `hero-demo.png` | Full main window showing **Now Playing** with synced lyrics, playback bar, and the `YouTube \| Spotify` switcher | Avoid exposing personal email/playlists if public |
| `spotify-home.png` | **Spotify Home** or **Spotify Search** results with avatar badge & track list | Crop/mask private playlist names if desired |
| `queue-mix-modes.png` | **Up Next** queue drawer open showing the Mix mode chips (`Similar`, `AI Mix`, `Artist`, `Album`, `Mood`, `Genre`, Remix) | — |
| `audio-bitperfect-automix.png` | **Settings › Sound** (`Bit-Perfect` active telemetry) or **Playback** (`AutoMix` + `Crossfade`) | — |
| `song-info-stream.png` | **Song Info** modal open showing FLAC codec specs, buffer bar, routing mode, and active Bit-Perfect/AutoMix row | — |
| `extension-store.png` | **Settings › Extensions** showing Git repo import & source priority ordering | Make sure secret token inputs remain masked/hidden |

Once replaced, commit only `docs/screenshots/*.png` — no README path updates are needed.

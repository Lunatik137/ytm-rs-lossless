# Android playback capture handoff v1

For Agent 1, the current physical automation capture is the Galaxy S22 PCM16 tap from an executed three-stage Phrase Blend. The handoff manifest identifies the exact APK and WAV by SHA-256 and records the fixture identities and scheduled output frame span. The evidence is under `target/android-playback-validation/arm64-short-curve-phrase-verified`. Capture WAV SHA-256 is `108823070201e485c8d2b96d1dedef1a07e4ae412f55d5286f3da62e4056eab8`. The earlier same-fixture capture remains under `arm64-timeline-phrase-matched`. Use `capture-handoff-v1.json`, `output-final.wav`, `run.json`, `summary.json` and `logcat.txt` together.

The manifest uses `android_live_audiotrack_pcm_tap`. It records samples submitted to Android AudioTrack. Speaker, Bluetooth and USB output are outside this capture. The scheduled frame span is playback evidence. Exact correspondence to source samples requires cue alignment. Independent evaluator import requires a compatible live-capture adapter. Keep this artifact out of the training split and preserve the source fixture provenance in [the playback fixture manifest](android-playback-fixtures-v1.json).

To regenerate the handoff for a later accepted run, finalize its WAV and update its summary with the ADB analyzer before running the exporter.

```powershell
node tools/android-playback-validation.mjs analyze --log RUN/logcat.txt --wav RUN/output.wav --final-wav RUN/output-final.wav --out RUN/summary.json
node tools/export-android-playback-capture.mjs RUN APK docs/android-playback-fixtures-v1.json capture-handoff-v1.json
```

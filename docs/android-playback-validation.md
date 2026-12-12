
# Android AutoMix playback validation

**DO_NOT_RELEASE_ANDROID · PENDING_DEVICE_VALIDATION**

The validation debug APK uses package `com.ytmrs.lossless.playbackvalidation`. It runs the application's normal playback queue and MediaSession. The fixture activity and PCM output tap are debug-only. The APK can coexist with the user's installed app.

## Run on a device

1. Enable USB debugging, connect the device, accept its ADB prompt, and get the serial with `adb devices -l`.
2. Install the validation APK with `adb -s SERIAL install -r PATH_TO_APK`. Open the validation app to select or download local audio if using its library. Alternatively, provide a fixture directory containing media files and an `index.json` array. Each entry contains `id`, `title`, `artist`, `duration_sec` and `local_path`. Use the local filename as `local_path`. The offline resolver expects the filename stem to match `id` and accepts FLAC, MP3, M4A, WebM, Opus and TS filenames. The runner copies the files into the validation package and compares SHA-256 on the device. `--seed-from EMULATOR_SERIAL` copies an existing indexed library from a debug installation on an emulator.
3. From the worktree run the following in PowerShell or a shell with Node.js and ADB on PATH. Supply exact fixture titles in playback order and use at least four queue entries. Omit `--fixture-dir` after seeding.

```powershell
$queue = (('Title A', 'Title B', 'Title C') * 2) -join '|'
node tools/android-playback-validation.mjs run --serial SERIAL --fixture-dir PATH_TO_FIXTURES --out arm64-1.25x --fixture $queue --speed 1.25 --handoffs 3 --seconds 90
```

Repeat at 0.75, 1, 1.5 and 2× with fresh output directories. Use `--transition CROSSFADE` for Fixed Crossfade, `--onnx on` for the neural configuration, and `--route native --transition OFF --handoffs 0` for the native control. The installed build routes transition OFF to native. A shared-without-transition control requires a separate debug route override. Confirm which AutoMix strategies actually ran from the planner events.

The runner stops the validation package at the end of a run and restores its preferences. For seek, skip, pause/resume and lock-screen MediaSession controls, operate the validation instance while capture is active. Record the action times in the result bundle. Use a streamed fixture for the network interruption case. For native output, `MixCaptureActivity` can request Android MediaProjection with foreground user consent. The shared mixer tap records PCM submitted to AudioTrack. Pair it with AudioTrack logs and an audible or loopback check when testing device output.

## Export and inspect

Send the complete run directory including `run.json`, `logcat.txt`, `cpuinfo.txt`, `summary.json` and `output.wav` where captured. The runner analyzes each run automatically. Use this command to repeat analysis after export.

```powershell
node tools/android-playback-validation.mjs analyze --log arm64-1.25x/logcat.txt --wav arm64-1.25x/output.wav --out arm64-1.25x/reanalysis.json
```

The analyzer reports cumulative missing PCM frames, incidents, handoffs, PCM frame rates, ring occupancy, AudioTrack write stalls, clipping at the PCM16 rails and the longest interior near-silence. Timestamp gaps combine AudioTrack, scheduler and HAL time. CPU process samples and scheduler traces are required to distinguish those components. The tap header can lag the captured bytes while the app is still recording. The report exposes the mismatch. Capture acceptance also requires checking continuity against the fixture and planned fades, and checking the native route on equivalent material.

For scheduler evidence, add `--sched-seconds 25` to a run, and use the official Trace Processor with the included query. [Perfetto command-line analysis](https://perfetto.dev/docs/getting-started/command-line-analysis)

```powershell
trace_processor query --format csv -f tools/android-playback-scheduler.sql arm64-1.25x/scheduler.perfetto-trace
```

## Playback evidence

The five archived emulator captures in `multi-speed-summary.json` each contained one handoff and 144,750 to 742,715 missing active PCM frames. The files establish starvation at all five speeds in that environment. The trend alone cannot attribute the loss to the MP3 codec.

On the 2-vCPU emulator with MP3, shared mixer, ONNX off, and 2×, two handoffs completed with zero missing active PCM frames. AudioTrack recorded 71 slow writes with a maximum of 701 ms. Several early intervals had over 70,000 frames in the active ring while AudioTrack accepted about 1,900–4,600 output frames per second at 44.1 kHz. In the native 2× control with the same tracks, Media3 logged two sink underruns and AudioTrack logged a restart. The paired observations establish a separate output-pacing problem on that emulator. The host reached 100% CPU with four physical cores and eight logical processors while Gradle and other workloads were active. The dedicated AVD comparison below used a later host window.

On Galaxy S22 ARM64, the recovery baseline played a 21-entry MP3 queue at 2× using Samsung's `c2.sec.mp3.decoder.mpeg`. It completed 14 handoffs, with a longest consecutive streak of two and zero missing active PCM frames. Revisions 3, 6, 9, 12, 15 and 18 advanced via end of stream. The outgoing and incoming decks alternated on each of the 14 completed handoffs. All completed handoffs landed within 457 frames of their planned end. The tap recorded 7,550,464 frames at 44.1 kHz and zero samples at the PCM16 clipping rails. The retry deadline belonged to the prior preparation and carried across successful promotions. Clearing it on successful promotion allows subsequent short tracks to prepare immediately.

The native Galaxy S22 control at 2× reported five output-advancing events and zero sink underrun/restart warnings in the 32-second window. During the separate 20-second scheduler sample the ExoPlayer playback thread averaged 0.140 ms runnable wait with maximum 5.898 ms, and the MediaCodec loop averaged 0.174 ms with maximum 12.544 ms. These are scheduler wait times in a bounded trace. The native control has no WAV.

### Handoff timer and resource governor build

The governor defers background slice decoding and ONNX work when the active reserve is low, when incoming preroll is incomplete, or while an overlap is scheduled. The analysis decoder now runs on a dedicated background-priority worker. Its coroutine can suspend without changing the priority of shared IO workers. AudioTrack timestamp objects are reused per thread. The ring capacity and audio DSP parameters were held constant.

The corrected 2× run completed 20 consecutive Safe Fade handoffs on the Galaxy S22. The handoff endpoint error was 15–508 frames. The run logged zero missing active PCM frames and zero starvation incidents. The mixer produced an average of 44,099 output frames per second across 126 approximately steady observation intervals, and reached 215,572 accepted source frames per second in a producer burst. Average runnable wait in the captured scheduler window was 0.335 ms for the shared mixer thread and 0.086 ms for the MediaCodec loop. The tap had zero clipping-rail samples. Both sample steps that the tracer flagged matched 16,384 consecutive PCM16 frames in the baseline, where the same steps were inside a render block.

The corrected 1× and 1.5× runs also completed 20 consecutive handoffs each with zero missing active PCM frames. The single 1.5× block-boundary candidate matched 16,384 consecutive samples at six other positions within the repeated fixture. The first 1.25× run stayed READY with `playWhenReady=false`. Media3 filled the 262,144-frame active ring without any AudioTrack output. This startup failure yields a zero missing-frame counter because the render loop never consumed PCM.

The 2-vCPU FLAC and uncompressed PCM route comparison used the same 22.05 kHz mono signal, decoded from 16-bit FLAC into WAV. The FLAC run completed both fixed crossfades (zero missing active frames). The WAV bytes were seeded under the offline resolver's supported filename convention; Media3 identified the track as `audio/raw`. That run produced 301,056 tapped frames and completed zero handoffs before timeout. The scheduler trace showed up to 469 ms runnable wait for the shared mixer in that run. A background raw codec was also created. The run cannot isolate compressed-decoder overhead. With the ONNX setting enabled on the original emulator APK, the log showed a third MP3 codec creation, 43,008 tapped frames and zero completed handoffs in the 90-second capture. That emulator capture verified the setting and codec creation. ONNX inference was verified later on ARM64.

APK builds from the isolated Android source snapshot completed `:app:assembleDebug` and `:app:testDebugUnitTest` with 45 JVM tests passing. The measured handoffs and waveform evidence come from ADB runs against the debug APK.

### Dedicated AVD comparison

Both confirmed vCPU settings used fresh AVD storage, Android 35 x86_64, the handoff APK, the same three local MP3s, 2×, and ONNX off. In each case both handoffs completed with zero missing active frames and zero starvation incidents. Each row summarizes intervals in which output advanced. The host load differed across runs.

| Guest vCPU | Output frames/s, mean | Accepted source frames/s, mean | Consumed source frames/s, mean | Active ring frames, mean | Max AudioTrack write stall |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 28,251 | 36,238 | 51,676 | 182,720 | 125 ms |
| 4 | 38,187 | 50,622 | 72,833 | 164,080 | 150 ms |

The device confirmed `0-1` and `0-3` respectively. The attempt to boot with 8 requested cores exposed `0-5`. The emulator startup log explicitly caps this build at six cores. The physical S22 offers the separate ARM64 comparison. The scheduler and output data show that missed playback deadlines and slow output can occur with a populated PCM ring.

The 0.75× ARM64 run completed another 20 consecutive handoffs with zero missing active frames. Its block-boundary sample-step candidate matched 16,384 samples at a different block offset within the repeated fixture. Fixed Crossfade completed two handoffs at 2× with zero missing frames. The candidate's 32-second native control showed zero native underrun reports and zero AudioTrack restart warnings. An independent physical MediaSession run recorded pause, resume, fast-forward and next commands. Its pause and resume events match the active sink state changes. Fast-forward reached end of track and PCM subsequently resumed. The original mixed-rate FLAC attempt had zero device output after fixture launch and requires a retry.

Android 15 applies its foreground-app or foreground-service requirement to audio focus requests from apps targeting API 35. The debug fixture now waits for window focus before requesting playback and logs Media3's play-intent reason. The 1.25× evidence specifically records that the player stayed READY and paused. The OS focus-denial reason was not captured in that run. [Android 15 audio focus requirements](https://developer.android.com/about/versions/15/behavior-changes-15#restrictions_on_requesting_audio_focus)

Use `--reference-wav BASELINE.wav` to match sample windows around flagged boundaries. Use `--final-wav FINAL.wav` to export the identical PCM bytes with the RIFF header finalized.

### Foreground retry, analysis and tail drain

After the device was unlocked, the 1.25× retry reached 20 consecutive handoffs with zero missing active or incoming frames and no starvation incidents. Keyguard held window focus during the previous failure. The run harness temporarily kept the screen awake and restored the prior Android setting. APK fixture activities now keep their own window awake while visible.

The runtime successfully ran Beat This inference. The first Phrase Mix fixture lacked head analysis and chose Safe Fade. The shared-mixer preparation now starts the standby deck before waiting for a safe opportunity to run the head scan. On the same pair the head confidence reached 0.862 and the live planner chose Beat Match. The handoff completed with zero missing active or incoming frames. The tested fixture did not trigger Phrase Mix or a staged timeline.

At unity speed the original WSOLA control delivered 792,064 frames, versus 794,112 with WSOLA bypassed. This 2,048-frame difference was present in both the AudioTrack counter and WAV. The EOS correction gives the stretcher explicit end-of-input and waits for the mixer to finish rendering the tail before reporting EOS to Media3. The repeated test measured 794,112 frames for both routes. The 16-bit tap PCM differed by at most one LSB across the two WAVs. The JVM suite now includes 46 tests, including the tail regression.

On ARM64 the first HTTP interruption test disconnected before the source began to play. In the shorter 2.2-second interruption run the app resumed on a 206 response starting at byte 338,000. The tracer recorded one 17-frame starvation incident in playback, with the next valid block approximately 995 ms later. This incident predated source EOS. The recovery test requires a streamed fixture and the loopback-capable debug APK.

```powershell
node tools/android-playback-network.mjs --serial SERIAL --apk PATH_TO_APK --fixture-dir PATH_TO_FIXTURES --title 'Local MP3 title' --out http-test --drop-after-ms 5800 --drop-for-ms 2200
```

The S22's Samsung FLAC codec advertised float PCM but produced nonfinite input. The diagnostic capture measured 16,196 invalid input samples and 440,110 invalid output samples, with 16,059 PCM16 samples at a clipping rail. The PCM tap now survives invalid samples and the validator marks those runs as failed. Worktree code prefers Android's reference FLAC decoder on the affected S22 model when the shared route would otherwise select the Samsung component and the reference decoder exists. The native route keeps Media3's default codec selection. [Media3 decoder selection API](https://developer.android.com/reference/androidx/media3/exoplayer/DefaultRenderersFactory#setMediaCodecSelector(androidx.media3.exoplayer.mediacodec.MediaCodecSelector))

### Pre-Timeline recovery APK

`target/android-playback-validation/arm64-recovery-validation.apk` is a debuggable isolated-package build signed with the existing debug key. Its SHA-256 is `0A82AC0BFD2697626F810E2FB88D450FA446C9DD2F7EF8DF97AB0869CE3C9B10`. The build source is the isolated Android snapshot under `target/android-playback-validation/source/android`. The Git worktree changes include the playback implementation, the WSOLA regression test, the runner and this report. The logs and media under `target/android-playback-validation` are local test outputs.

Using the reference decoder on the S22, the 44.1, 48 and 96 kHz FLAC fixture completed both crossfades with zero missing outgoing or incoming PCM frames, zero invalid samples and zero samples at the clipping rails. Media3 selected `c2.android.flac.decoder` and provided float PCM on every deck, including the 24-bit FLAC track. The independent WAV control used PCM from libFLAC, and Media3 reported `audio/raw`. It also completed both crossfades with zero missing, invalid or clipping samples. The two PCM16 taps matched every sample across 308,699 frames from the initial track before crossfade. The PCM16 taps cannot attest to 24-bit output depth after the audio pipeline.

In the final HTTP loopback run the connection was interrupted for 2.2 seconds. Android resumed with a Range request and wrote 794,112 frames with zero missing PCM frames, starvation incidents, invalid samples or clipping-rail samples. The earlier short interruption recorded 17 missing frames. The longer interruption happened before playback could start. The harness removed the temporary ADB reverse binding after each test.

The final drain implementation repeated 20 consecutive 2× handoffs with zero missing active or incoming frames and zero invalid PCM. Together with earlier physical sweeps, all five playback rates completed at least 20 consecutive handoffs. Each run's build, strategy, output and counters are available in its evidence directory. The release gate remains set while live Multi-stage Automation and an isolated three-decoder load comparison are outstanding. The PCM tap records audio submitted to AudioTrack. Device speaker output was not captured independently.

### Pre-integration strategy coverage

On the final APK, the alternate Phrase Mix pair selected `PHRASE_MIX` at 1× with a 1.027027 beat ratio and a six-second planned overlap. It completed its physical handoff with zero missing active or incoming frames and zero clipped PCM16 samples. The application also selected and completed Beat Match, Fixed Crossfade and Safe Fade in physical captures. Three simultaneously running codec contexts were observed on the S22 in the learned-analysis cases. The controlled runs did not hold all other variables constant while changing the decoder count from one to two to three.

Before the timeline integration below, live Multi-stage Automation was blocked at the Android bridge. The production playback call in `AutoMixDeckBridge.beginSharedMix` does not supply `TransitionTimeline` to `SharedPcmMixerEngine.scheduleMix`. The pre-integration physical Phrase Mix trace reports `timeline=NONE stages=0`. The offline automation test is supplementary. The Android release markers stay at **DO_NOT_RELEASE_ANDROID · PENDING_DEVICE_VALIDATION**.

## TransitionTimeline on physical Android

The timeline APK SHA-256 is `1C6EE4870E5FC50FA7D3ECCE9A0A94DCB8F6D30D3554968C3B39D4584458B0D0`. It was built from the isolated recovery snapshot. The V2 planner chose `PHRASE_MIX` on S22 at 1×, and the shared mixer executed all three `PHRASE_BLEND` stages over 264,600 output frames. The matched fixture run logged a handoff 20 frames after the scheduled end, zero missing frames on either deck, zero starvation incidents, zero block-boundary discontinuity candidates and zero PCM16 clipping. Beat This analysis came from the on-device cache in this run.

The live WAV comparison took 0–30%, 30–75% and 75–100% windows from each run's scheduled overlap. RMS changed from −25.69 to −25.36 dBFS, −21.00 to −21.16 dBFS, and −15.65 to −15.70 dBFS, respectively. The runs used the same pair, seek, planned cue, initial ratio and overlap duration. The live overlap started at different absolute output frames. These results confirm a changed live signal. Sample-aligned parity with Rust and Kotlin offline output remains open. The matched capture, frame telemetry and per-stage report are in `target/android-playback-validation/arm64-timeline-phrase-matched`.

| Capability | Evidence |
| --- | --- |
| Physical PCM recovery | VERIFIED on the Galaxy S22 offline fixture at five speeds, prior to the Timeline APK |
| Production Phrase Blend | VERIFIED at 1× over three live stages on the Galaxy S22 |
| Other selected DJ automation | Pending a selected plan that carries those strategies through the Android bridge |
| Intelligent Looping and independent stem lanes | Unsupported by this stereo playback consumer |
| V3 selection | Pending the desktop wire adapter and a verified independent evaluator checkpoint |
| Technical release | DO_NOT_RELEASE_ANDROID · PENDING_DEVICE_VALIDATION |

### Output pacing follow-up

The archived 2-vCPU trace contains intervals with 80,514–262,144 frames in the active ring and zero newly missing active PCM frames, while AudioTrack wrote only 4,228–6,327 output frames/s at a configured 44.1 kHz. During those intervals the decoder sink accepted 22,194–78,064 source frames/s and the render path consumed 8,339–13,839 source frames/s. These intervals show output pacing under slowdown with sufficient queued PCM. In the separately bounded scheduler trace, maximum runnable delay was 27.48 ms in the mixer, 301.06 ms in the ExoPlayer playback thread and 310.53 ms in the MediaCodec loop. Codec output throughput, runnable wait and blocking AudioTrack writes are measured independently. The trace does not identify whether the remaining blocking time came from AudioFlinger, the emulator HAL or host virtualization. No new emulator load benchmark was run for this follow-up.

### Physical test environment

The S22 audio policy reported earpiece and speaker as available media outputs. No Bluetooth audio output or USB DAC was present. Battery observations made with USB attached reflect external power and cannot establish unplugged battery drain. The long-run harness records battery, thermal state, power state and app memory at the start and end, while the regular short runs retain the PCM tap.

### Timeline APK five-speed physical regression

The same Timeline APK completed 20 consecutive handoffs at each of 0.75×, 1×, 1.25×, 1.5× and 2×. Across the 100 handoffs the runner recorded zero missing active or incoming PCM frames, zero starvation incidents and zero clipping-rail samples. This sequence exercised the V2 fallback while the independent physical run exercised all three Phrase Blend stages. At each flagged block-boundary step, the analyzer found 16,384 identical frames at a different block position in the earlier capture or a repeated passage, which attributes the flag to block alignment. The script-produced summary is under the validation output root as timeline-speed-summary.json.

A descriptive codec-state analysis also found one 1.005-second window with three running MediaCodec threads. During it the full active ring held 262,144 frames and output advanced at about 42,285 frames/s with no newly missing frames. Encoder and analysis activity were not independently assigned in the observation. The controlled decoder-count / ONNX / background-analysis / WSOLA factorial remains unverified.

### Sustained physical playback

The Galaxy S22 Timeline APK completed the 30-minute stress run at 1×. It wrote 79,427,584 frames at 44.1 kHz (1,801.08 seconds) and completed 130 consecutive handoffs. Active and incoming missing PCM counts, starvation incidents and invalid PCM counts were zero. Thermal status was 0 at all samples. Battery temperature rose from 28.3 °C to 29.4 °C while powered by USB. App PSS was 154,247 KiB at start, peaked at 178,294 KiB and ended at 173,113 KiB. RSS ended below its starting value, while swap PSS increased. These samples show memory residency movement during the run and do not establish a leak or long-term stability.

The user cancelled the two-hour run. Its phase status is DEFERRED_NOT_REQUIRED_FOR_CURRENT_PHASE. The partial log shows Android entered Dozing while the validation MediaSession was playing after Home and Sleep. The captured segment recorded 15 handoffs and 9,357,824 output frames (about 212 seconds total), with zero missing active or incoming frames and zero starvation incidents. Treat this as a short screen-off/background check. Both the app and runner were stopped. The interrupted shell left the device's stay-awake-while-plugged-in setting enabled. The partial log and cancelled analysis remain available under arm64-timeline-stress-2h.

## Resource-efficient validation policy

The two-hour test is **DEFERRED_NOT_REQUIRED_FOR_CURRENT_PHASE**. Keep its partial capture as a short background/screen-off observation. The five-speed 100-handoff regression, three-stage physical Phrase Blend and 30-minute run remain valid for their measured fixture and APK. They do not establish long-duration stability.

Start with a test around the changed capability. Use 3–5 handoffs for a new strategy and 5–10 for a mixer or decoder change. Aim for 1–5 minutes per physical run. Retest only the affected paths. Extend the run when reproducing an intermittent failure or when shorter data cannot resolve the question. The runner defaults to 90 seconds and three handoffs.

Do not schedule long playback automatically. Consider it for a suspected leak, thermal or accumulating fault, major decoder or mixer lifecycle change, or a formal release risk. State the reason, time, resource impact and success criteria, then obtain explicit approval before passing the long-run opt-in. Two-hour, eight-hour and overnight tests are deferred for this phase.

### Short native regression

A 60-second Galaxy S22 run at 2× with AutoMix OFF and ONNX OFF logged five output-advancing events, zero native sink underruns, zero AudioTrack restart warnings and zero shared schedules. This confirms the native path for the measured fixture and archived Timeline APK. The native control has no PCM tap. See `arm64-short-native-bypass` in the validation output root.

### Short decoder-load comparisons

Reuse the archived unity-speed WSOLA bypass versus forced-WSOLA pair as the single-track control. Both runs ended at 794,112 frames and differed by at most one PCM16 LSB. Reuse the archived HTTP Range interruption on the matching fixture. Repeat either control only for a change that affects it.

For the remaining controlled load comparison, pair short windows on the same handset, APK, local input and output route. Count decoders delivering buffers in the measurement window and retain their roles (active, incoming, analysis). An allocated MediaCodec or a running thread alone does not define an active decoder. Start with sequential active-only, active plus incoming preparation, and active plus incoming plus real analysis decoding. Hold unity speed, codec, WSOLA, ONNX and analysis settings fixed in the matched windows. Collect source PCM produced/consumed, active and incoming ring occupancy, output frames and wall time, codec and app CPU, PSS, thermal state, AudioTrack write timing and governor deferrals. Change WSOLA, ONNX and analysis one at a time after establishing those decoder-role controls. If the governor defers the analysis producer, label that window as a governor deferral and keep it out of the matched three-decoder throughput comparison.

The current isolated APK can set ONNX and force WSOLA at unity. It cannot independently hold the analysis decoder active or set the decoder count. Keep the earlier three-codec event as an observation. The missing control is independent debug-only assignment of real decoder work with role telemetry. Production admission limits should stay enabled for governor acceptance.

### Capability status for this phase

| Capability | Status |
| --- | --- |
| Shared PCM recovery on Galaxy S22 | Verified for the archived fixtures and APKs. Five speeds, mixed sample rates, FLAC 16/24-bit and HTTP Range recovery retain their existing evidence. |
| Native bypass on Galaxy S22 | Verified for the 60-second 2× fixture by output events and sink logs. |
| V2 Safe Fade, Fixed Crossfade and Beat Match | Previously executed on S22. Their evidence does not establish coverage of V3 strategies. |
| Three-stage Phrase Blend | Verified on S22 for the pinned six-second V2-derived Phrase Mix and matching tap. |
| Remaining DJ strategy output | Pending selected-plan adapter and eligible fixtures. The Rust and Kotlin presets alone do not count as device runs. |
| Intelligent Looping | Falls back on Android because the mixer cannot schedule source loops for a timeline. |
| Android/Kotlin control interpolation | Shared normalized-knot lookup covered by a JVM regression. Cross-platform waveform parity remains pending a matched render and cue. |
| Controlled 1/2/3 decoder workload | Pending independent decoder-role controls. Keep the existing WSOLA control and codec observation. |
| Long-duration stability | DEFERRED_NOT_REQUIRED_FOR_CURRENT_PHASE. |

### Normalized-knot fix regression

The tracked Android build passed all 40 JVM tests. The isolated validation APK passed all 47 tests, including a regression with nonuniform knots shared by the live tempo sampler and offline Kotlin evaluator. Its SHA-256 is `4A9A5A4413DFB2E61D270E64A370C938CC4FC1B588C32E5026727C599E840D11`.

The Galaxy S22 on this APK completed five consecutive short equal-power V2 fallback handoffs at 2× and one targeted three-stage Phrase Blend handoff at 1× with a seek to 130 seconds. Both captures recorded zero missing active or incoming frames, starvation incidents, invalid PCM samples and clipping-rail samples. The fallback capture showed zero candidate discontinuities at block boundaries. In the Phrase Blend tap, the one reported boundary candidate was before the scheduled overlap and matched 16,384 identical frames at a non-block-aligned position in the prior same-fixture capture. The Phrase Blend overlap was 264,600 output frames at 44.1 kHz, rendered all three stages, and completed handoff 499 frames after the scheduled overlap end, within one 512-frame render block. The WAV and logs are under `arm64-short-curve-fallback` and `arm64-short-curve-phrase-verified`. This was a targeted regression of the existing strategy and fallback. Cross-platform waveform parity still requires an equivalent Rust render with the same plan.

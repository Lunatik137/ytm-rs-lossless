# Android playback handoff contract v1

This is the Android consumer contract for a selected transition. Candidate generation and ranking stay upstream. This contract is proposed for Agent 2 to review alongside the desktop V3 plan. The evaluator request and response format remains the existing evaluator contract v1.

| Field | Playback meaning |
| --- | --- |
| Plan and track identities | Queue revision, outgoing and incoming track IDs, and immutable selected candidate ID if available |
| Source coordinates | Outgoing overlap start and incoming cue in source milliseconds |
| Duration | Positive overlap in outgoing source milliseconds |
| Strategy | Resolved strategy identifier. V2 supplies Phrase Blend for an eligible Phrase Mix and retains its existing fallback for other plans |
| Curve | Finite, ordered normalized control points for gain A/B, relative incoming tempo, low/mid/high EQ A/B, cutoff A/B and echo send |
| Stages | Ordered normalized start/end and stable labels. The render clock binds those values to half-open output frame spans |
| Unsupported operations | A timeline requiring a source loop falls back to V2. Independent stem lanes require a stem input pipeline. Android currently uses stereo EQ and envelopes |
| End state | Handoff at the scheduled end. If the final relative tempo differs from unity, recovery starts at the last timeline ratio |

The Android service aligns the already selected plan's cue and uses the shared mixer frame clock to drive automation. EQ and filter controls are sampled every 64 output frames, gains and echo send interpolate per output frame, and incoming tempo updates per render block. Progress is independent of wall time and diagnostic logging.

Agent 2 can feed a validated timeline alongside the selected plan through `AutoMixDeckBridge.beginSharedMix`. The V3 wire adapter still needs agreement on field names, units and conversion with the desktop candidate schema. The bridge accepts consistent duration and cue and rejects unsupported loop stages. The current Android producer consumes only a V2 Phrase Mix resolved by the existing planner. It continues to honor saved Studio edits through the existing path.

All ranking, feature extraction, and optional evaluator calls belong upstream of the render thread. A future adapter should pin checkpoint and schema identifiers and fall back to V2 if the evaluator is unavailable or incompatible. The evidence exported by the Android runner consists of logcat, Perfetto when enabled, captured PCM, and declared fixture settings. A live PCM tap must carry provenance distinct from an offline evaluator render. No evaluator result or Human MOS is inferred from this evidence.

## Acceptance

See [Android validation results](android-playback-validation.md) for the earlier physical PCM recovery. Timeline acceptance requires physical capture from the APK implementing this contract, stage execution and waveform checks, plus the requested regression matrix. Keep `DO_NOT_RELEASE_ANDROID` and `PENDING_DEVICE_VALIDATION` until those checks pass.

### Rust and Kotlin alignment notes for Agent 2

The archived Rust Phrase Blend has stage starts 0, 0.30 and 0.75 with the same labels as the Kotlin preset. Android binds those boundaries to the already chosen 6,000 ms overlap. The archival Rust WAV uses 7,869 ms and a 1.020 initial ratio. The physical run uses 1.027027. These are useful for stage contract comparison. A waveform parity fixture should pass the same source hash, source cue, duration, ratio, output rate, and processing controls on both platforms.

The current Rust and Kotlin offline paths use progress-driven EQ profiles. The Android live renderer applies the explicit low/mid/high curve values and echo send. The desktop wire adapter needs to declare which values are authoritative for live parity. No musical ranking rule is proposed by this document.

The Android native and V2 fallback capabilities carry their independent production evidence. Strategies other than Phrase Blend need an eligible selected plan supplied by the producer and separate physical captures. The proposed playback boundary does not require training artifacts.

### V3 playback adapter review

Compared with Agent 2's `codex/automix-v3-production` at `2d20640` (`src/audio/automation.rs` and `docs/research/automix-v3-production-handoff.md`). The Rust struct serializes camelCase fields and SCREAMING_SNAKE_CASE strategy IDs. These fields are suitable inputs for an adapter; the desktop branch has yet to publish a selected production timeline envelope.

| Rust field | Android adapter rule |
| --- | --- |
| `strategy`, `eligible` | Map known strategy IDs and accept eligible plans only. Unknown IDs fall back to V2. |
| `durationMs`, `entrySkipMs` | Require equality with the selected Android plan's overlap and incoming cue. Bind the immutable plan and both track IDs to the queue revision before preparation. |
| `sampledCurve[].normT` | Interpolate between normalized knots with strict ordering and endpoints 0 and 1. Schedule against the shared output frame clock. |
| `sampledCurve` gains, EQ, cutoffs, tempo and echo | Map explicit controls. Tempo is relative to playback speed. The Android tempo bounds are 0.92 to 1.08. Declare filter mode, vocal protection, level trim, limiter, EQ cadence and echo behavior for waveform comparison. |
| `stages[]` | Map contiguous normalized intervals and stable labels. Timed DSP comes from the curve. Decline nonzero loop bars or stages that require source-loop scheduling. |
| `events[]`, `beatGridMs`, `downbeatsMs` | Diagnostics and offline alignment. They carry no independent commands on Android. If audible behavior depends on a discrete event, require an explicit supported operation before promotion. |
| `stemA`, `stemB` | Android mixes stereo deck PCM. Any timeline requiring independently processed stems must fall back. |
| `qualityScore`, `rationale`, `naturalFallbackPreferred`, `fallbackStrategy` | Keep upstream. Android retains its local V2 fallback. |

For a parity fixture, export the exact selected envelope and both source hashes with the reference WAV and overlap frame interval. Android should capture the same envelope at the same rate with equivalent DSP settings. Align the start against the source cue before comparing individual samples and stage boundaries. Preserve both WAVs, the alignment offset, stage timings, maximum and RMS sample differences, and any missing or clipped frames. Current capture only proves the three-stage Phrase Blend for the V2-derived eligible plan. The remaining strategies need the producer envelope and separate short physical captures before capability promotion.

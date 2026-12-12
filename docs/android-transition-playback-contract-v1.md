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

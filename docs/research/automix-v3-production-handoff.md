# AutoMix V3 evaluator and playback handoff

## Current evaluation policy

Evaluator V1 is restricted to shadow analysis. Its estimates, the earlier user Human Pilot, and any listening dashboard activity are excluded from optimization and production decisions. The dashboard remains available for optional inspection. The batch pipeline does not require a human ballot.

Agent 1 can consume the content-addressed `blind-listening.json` export in bounded slices. Agent 4 can attach provenance and reference diagnostics using the opaque sample IDs outside the blind payload. For optimization admission, provide a V2 review artifact keyed to the frozen model SHA-256. It records the independent evidence for professional references, expert preferences and independent technical validation, with held-out recording-family grouping documented in the linked reports. The search controller checks the review before enabling offline mutation from model feedback. Offline selection still needs regression and an explicit production promotion decision.

The review file consumed by `--v2-review` uses `schema_version` 1, `evaluator_generation` 2, `evaluator_release` equal to `automix-quality-ai-v2`, and `model_version` equal to the full verified SHA-256. The approval token is `approved_for_bounded_offline_optimization`. Set `human_pilot_used` to false and record `professional_references`, `expert_preferences`, and `independent_technical_validation` in `evaluation_sources`. Supply the reviewed evidence locations in `evidence`. Each native response must report the same V2 release in its diagnostic evidence. The current branch does not carry a V2 approval.

Reference timing and quality labels have different uses. Rights-cleared DJ audio and independent technical measurements support timing and fidelity checks. Expert preferences from material with documented provenance support musical ranking. UnmixDB's generated fades support cue and alignment tests with a known generator. They do not supply expert musical preferences. Keep reference families, source versions and treatment siblings together in the split.

Agent 4 reviewed this gate from `codex/automix-expert-reference` at `d670b30c18e3b73f795b49c70eb72b1da3e45ba0`. The audit supports technical and professional-reference shadow cohorts. It found insufficient rights-cleared expert preferences and independent holdout evidence for V2 optimization approval. The manifest location and gate were shared with Agent 1 and Agent 4.

### Windows gain lane

The opt-in `YTM_AUTOMIX_V3_LIVE_GAIN=1` applies the same timeline gain interpolation and overlap ceiling at the live stereo mixer callback and in the offline timeline renderer. The opt-in applies to local non-beat-matched AutoMix at unity speed and prepares the gain timeline on the engine control thread. The outgoing slot is published once and follows the outgoing deck. Seek replacement and gapless promotion fall back to the existing route. Playback OFF, Bit-Perfect and remote playback do not use this lane.

The flag is unset by default. Offline DSP continues to own filter, EQ, echo and tempo behavior for V3 candidates. Actual WASAPI capture of the new opt-in, hardware measurement of relative deck phase, a shared scheduler for cross-rate or beat-matched plans, full DSP timeline delivery and production selection remain open.

### Batch manifest and cost limits

`tools/prepare_automix_evaluator_batches.py EXISTING_TARGET OUTPUT` stages existing WAV/FLAC assets under opaque IDs and deduplicates exact bytes within each timing context. The separate local index joins IDs back to existing dashboards. Known V3 sample boundaries are exported when the normalized listening file has matching geometry. Legacy audio-only clips retain unknown timing and must not be used as exact cue validation. Run the adapter with `--listening --offset N --limit K` to process a slice. It writes observations marked `shadow_only` and does not compute pairwise preferences across unrelated pairs.

The export under `target/automix-v3-autonomous/listening` indexed 210 audio references across seven cohorts, including Batches 02–07 and the V2 triplets. It contains 177 distinct inputs and 36 exact transition windows. In a one-item check, the pinned V1 checkpoint `62e4ab0ec78b3e94541432b724ac7065228e02d130958a5eec1d4a313aabba41` received and reported the same 2.000–8.886 s window. This verifies transport and timing on that item.

Before rendering a candidate, the engine checks entry and exit margins, CPU budget and near-duplicates with the same strategy and substantially equivalent cue, overlap and tempo parameters. V1 runs one bounded search round. The V2 loop can mutate only supported technical/musical dimensions and retains its fixed reference and parent where feasible. Artifacts from a round remain local to review and never update playback automatically.

## Status

The frozen checkpoint can consume the blind v1 request in a limited offline run. Production acceptance is blocked on delivering a selected timeline through the Windows renderer and capturing that route. Android playback and evaluator training are separate workstreams.

The first commit on this branch, `280ef39`, snapshots the desktop pilot from the shared checkout. Integration work follows in a separate commit. The Android sources, evaluator training code, weights, datasets, existing listening batches and shared `main` checkout were used as read-only inputs.

## Evaluator interface

- An earlier V1 transport run used SHA-256 `afaf4ef78a919cbbdbeb5ec975f497ac17c636fec303d6d9f8297787167164fc`. It remains historical smoke evidence. The current V1 checkpoint is used for the shadow transport check above. Neither result enters the optimization target.
- The adapter uses decoded float32 stereo WAV, uses the exact render-frame overlap for inference, verifies the source and render assets, and allows only blind request fields. Agent 1's current API consumes the mixed signal. The original tracks are validated transport inputs for future source-aware evaluation. The adapter requires the original MERT and CLAP cache offline, uses one CPU thread and writes its feature caches to the integration run directory.
- Musical and dimension estimates are rescaled from Agent 1's documented units. Uncertainty is the complement of Agent 1's confidence and is an integration convention. Epistemic ensemble deviation remains in its original units in diagnostic evidence. The policy preserves engine and evaluator technical gates, abstains on low confidence, out-of-distribution inputs or pairwise disagreement, and records failure states while retaining the fixed technical fallback.
- A one-candidate integration run completed using real checkpoint inference on an existing FLAC benchmark transition. It exercised unit conversion, exact transition bounds, checkpoint identity and response validation. It was a transport test on the existing corpus. No new listening-quality claim is based on it.

## Incoming cues, mutation and corpus

- The earlier desktop analyzer calculated spectral summaries and tempo but left `rhythm` unset on this route. The former cue generator depended on learned section boundaries for alternatives beyond the leading silence marker. All five pilot pairs used zero incoming cue and a single distinct tempo curve per pair. An exact overlap PCM audit found 36 distinct PCM sequences across the 36 passing renders. This detects byte-identical renders and does not measure perceptual diversity.
- The cue generator now records the first audible window, measured or estimated beat anchors and available learned section markers. It preserves cue zero, rejects skips over audible or possibly vocal content, and reserves shortlist space for distinct cues before adding nearby variants. The focused Rust fixture checks a silent lead-in, an audible prefix, a vocal veto and missing PCM evidence. A real-music evaluation for instrumental pickup and preservation remains open.
- The search controller accepts only typed `vocal_handoff`, `bass_handoff` and `phrase_alignment` recommendations for mutation. Rust renders eligible neighbors with substantive cue, overlap or strategy changes. The reference candidate stays in the shortlist when one is available. No text response can directly edit filters, stems, files or model settings. The wall-time limit, Top-K limits, frozen checkpoint and repeated-mutation stop apply across rounds. The adapter's real beat diagnostic produced the phrase-alignment proposal used in the contract test. A complete learned re-render loop has yet to be validated.
- The source inventory verified 20 cached FLACs against SHA-256 and STREAMINFO, including 19 at 16-bit and one at 24-bit. Seventeen exact track IDs occur in Agent 1's manifest. The remaining three require recording-family review before entering any independent holdout. None are designated tuning or held-out data by the new inventory. Batch 06 and 07 from the earlier pilot remain available while lawful corpus expansion is pending.

## Production preparation

Windows now has opt-in `YTM_AUTOMIX_V3_OBSERVE=1` on the existing asynchronous head-scan path for AutoMix. It reports cue decisions using PCM from the normally resolved stream. It shares the existing decode budget, checks generation and expected queue key before publishing diagnostics, skips Bit-Perfect mode, and leaves playback selection on the existing path.

Windows currently drives live gain, tempo and a subset of EQ with `Meter` and its per-deck clocks. The offline Rust timeline renderer separately applies its own curve, filter and echo switches. Sending an offline winner into the current live plan as a duration/cue pair would drop audible automation. Production promotion requires one timeline execution interface shared by preview and live DSP, source-clock scheduling, versioned cancellation and actual output capture. Native AutoMix OFF verification and full regression remain pending for that integration. NN stems remain outside the live candidate path.

## Reproduction

Run `tools/automix_v3_evaluator_adapter.py REQUESTS RESPONSES FULL_SHA256 --evaluator-source <Agent-1 package> --checkpoint <trusted checkpoint>` using Agent 1's CPU environment and the local embedding cache. Use `tools/test_automix_v3_contract.py BATCH --model-version FULL_SHA256` on the single-request smoke batch. The smoke covers the valid response, unavailable or timed-out evaluator, malformed or version-mismatched response, low confidence, technical failure, pairwise disagreement and mutation mapping. Tests do not write scores or listening labels.

Local artifacts are under `target/automix-v3-contract-smoke/` in this worktree. Run the heavy 57,360/2,450-pair regression, new Batch 06/07 renders and stem ground-truth benchmark when training is idle. The timing numbers from previous pilot runs remain historical evidence.

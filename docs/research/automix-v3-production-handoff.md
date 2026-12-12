# AutoMix V3 evaluator and playback handoff

## Status

The frozen checkpoint can consume the blind v1 request in a limited offline run. Production acceptance is blocked on delivering a selected timeline through the Windows renderer and capturing that route. Android playback and evaluator training are separate workstreams.

The first commit on this branch, `280ef39`, snapshots the desktop pilot from the shared checkout. Integration work follows in a separate commit. The Android sources, evaluator training code, weights, datasets, existing listening batches and shared `main` checkout were used as read-only inputs.

## Evaluator interface

- The checkpoint `evaluator_v1.pt` was pinned to SHA-256 `afaf4ef78a919cbbdbeb5ec975f497ac17c636fec303d6d9f8297787167164fc`. The existing audit reports 38 held-out pairwise comparisons and 0.7368 derived accuracy. Its independent human pilot reports Spearman 0.1522 and 0.1947 on Batches 02 and 03. The checkpoint is suitable for limited contract verification. These results are insufficient to enable its ranking by default.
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

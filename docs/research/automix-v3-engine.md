# AutoMix V3 engine

## Current entry point

```text
ytm-rs.exe --automix-candidates TRACK_A TRACK_B OUTPUT_DIR [TOP_K] [DEADLINE_SECONDS]
```

The command decodes local source windows, runs the desktop PCM edge analyzer, proposes and prunes distinct cue, duration and strategy candidates, and renders a bounded shortlist. It shares the existing polyphase resampler, WSOLA, EQ, effects and limiter through the Rust timeline renderer. It runs before the desktop UI starts and writes versioned evaluator requests alongside the offline audio. The default limit is eight attempts, with a maximum of 32 and an aggregate render window budget of 180 seconds. The deadline is checked before each render rather than interrupting a render already in progress.

The fixed equal-power baseline uses the same resampling and output headroom with a direct mix during the overlap. The search uses observed section boundaries, meter, and available drift confidence. It proposes 2, 4, 8, 16 and 32 bar spans when the grid supports them. Strategy-specific limits and the available audio can collapse or prune those spans. Tempo synchronization requires confidence, bounded drift and a supported normal or half/double-time ratio. Intelligent looping is excluded from V3 until the engine can verify the loop region.

The cache keys source SHA-256 hashes, excerpt offsets, output sample rate, context size, renderer version, and full candidate definition. Cache entries use float32 WAV within the caller's output directory. Use a distinct output directory per pair. The technical evaluator detects nonfinite samples, full-scale sample peaks and prolonged runs below the PCM silence threshold. These checks do not estimate human preference, intersample true peak, or audible artifacts.

## Production scope and evidence

| Area | Current scope |
|---|---|
| Analysis | Uses the Windows PCM edge analyzer, including rhythm, local spectral, vocal and structure features where available. The Android Beat This! ONNX path is distinct. |
| Automation | Existing timeline generation and offline renderer. Exact cue-to-render alignment, full stem lane modulation, combinations and tempo recovery on WASAPI need separate validation. |
| Candidate selection | Deterministic technical gate plus a provisional heuristic choice. Learned response ranking is implemented beside the evaluator contract. Candidate mutation from returned diagnostics, iterative regression and promotion remain open. |
| Playback | Windows prior V2 WASAPI output and Android prior experiments remain separately attributed in the V2 reports. V3 renders alone cannot satisfy live playback or remove the Android release gate. |
| Blind listening | The batch builder verifies source hashes and declared licenses before using local FLACs. Batch 06 compares matching pairs from the earlier listening set. Batch 07 compares candidates from the same pair. Blind copies are matched by EBU R128 loudness subject to peak headroom. |
| Corpus | Current batch inputs come from the documented local listening corpus. Expanded genre coverage, independent Holdout and larger Top-K comparisons remain pending. |

## Pilot results

On five matching FLAC pairs from the V2 listening set, the V3 renderer produced 37 candidates. The technical gate kept 36. It rejected one build-up-to-drop transition with 58.125 ms of consecutive low-level samples in the overlap. Batch 06 contains 20 blind options across five pairs. Batch 07 contains the 36 passing options for those five pairs. The validation checked WAV headers, audio lengths, frame span continuity, request field allowlists and blind IDs against each answer key. See `target/automix-v3/listening-pilot/validation.json`.

All five pilot pairs varied the outgoing start. All retained an incoming cue of zero in the rendered shortlist. The pilot therefore covers different overlaps and outgoing placements, while nonzero incoming cues still need positive examples and independent validation.

An additional FFmpeg pass over all 56 blind WAVs confirmed the per-pair loudness targets at its 0.1 LU reporting resolution. The highest true peaks were −2.7 dBTP in Batch 06 and −2.6 dBTP in Batch 07.

The first pair produced 4, 8, 10 and 10 candidates at Top-K 4, 8, 16 and 32. All passed the technical gate and all four budgets selected the same provisional candidate. This was an incremental cache sweep on one pair. Wall time includes shared host load and cache reuse. Musical improvement is unmeasured.

The bounded search controller ran two rounds with Top-K 1 and 2 on the same sources. It selected the fixed baseline with one option available and the highest-priority technically passing strategy when the second option was rendered. No learned evaluator or human ratings were used.

The Rust suite passed 961 tests with 50 ignored and one fixture filtered out to preserve its V2 render directory. The full set included a test of all 13 timeline strategies on calibration signals and a V3 technical gate regression.

A separate regression replay through the existing Windows WASAPI playback engine completed 2/2 handoffs on FLAC sources. The fixture reported no mid-playback silence and zero sample jumps above 0.65 across 1,144,960 frames. FFmpeg oversampled true peak measured −0.9 dBTP. The WAV and report are `target/automix-v3/windows-regression.wav` and `windows-regression.json`. This verifies the existing live route with the current code built. The fixture uses local FLAC bytes and the live route still chooses its own plans.

## Neural stem research

Demucs and Open-Unmix are useful four-stem reference baselines. Check the exact model weight redistribution terms separately from source-code license. Review MDX, BS-RoFormer and Mel-Band RoFormer checkpoints for the number of target stems and their explicit weight terms before choosing a model. Use a separate CPU-only environment and an independently licensed mix with reference stems. Slakh2100 can supply aligned instrumental reference stems. Real vocals require a separate licensed reference. [Demucs](https://github.com/facebookresearch/demucs) · [Open-Unmix](https://github.com/sigsep/open-unmix-pytorch) · [Checkpoint inventory](https://github.com/ZFTurbo/Music-Source-Separation-Training/blob/main/docs/pretrained_models.md) · [Slakh](https://www.slakh.com/)

Open-Unmix UMX-HQ ran in a dedicated Python 3.11 environment with PyTorch CPU 2.8.0 and at most two inference threads. Its four official checkpoints matched their published SHA-256 prefixes. On 8 seconds of stereo FLAC at 44.1 kHz, the first inference took 8.07 seconds with a relative reconstruction residual of −35.02 dB. The first load included checkpoint downloads. No reference stems were available for that recording, so the run measures preparation and reconstruction. Bleed and SI-SDR remain unmeasured. [UMX-HQ checkpoint release and license](https://zenodo.org/records/3370489)

A repeat using cached weights took 0.64 s to load the model and 5.47 s for inference, with a peak process working set of 626 MiB. The reconstruction residual was unchanged. Local reports are `target/automix-v3/openunmix-cpu.json` and `openunmix-cpu-warm.json`.

A deployment candidate needs measured separation, bleed, reconstruction and phase consistency, as well as peak RAM, CPU, and preparation latency on transition-length windows. The prior HPSS and mid/side result remains a non-neural comparison. Stem processing remains off for the V3 listening renderer.

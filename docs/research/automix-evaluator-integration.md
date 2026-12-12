# AutoMix evaluator contract v1

The desktop engine exports `evaluation-requests.json` next to an `audio/` directory. Hand the evaluator the request file and the relative audio assets it references. The internal `engine-report.json` includes the strategy, candidate order, heuristic and technical diagnostics. Keep that file with the engine.

The [JSON Schema](automix-evaluator-v1.schema.json) defines the wire format for both arrays. Validate frame ordering, duration and cross-record references against the request batch as well.

## Request array

| Field | Type and meaning |
|---|---|
| `schema_version` | Integer, currently 1 |
| `candidate_id` | Opaque lowercase SHA-256 identifier, unique in the batch |
| `capture_type` | `offline_production_dsp_primitives` for the V3 exporter. A future capture producer must identify live captures separately. |
| `source_a`, `source_b`, `render` | Audio objects with relative `path`, `sample_rate_hz`, `channels`, `frames`, and `format`. Current exports are stereo `wav_float32_le`. |
| `source_a_excerpt_start_ms`, `source_b_excerpt_start_ms` | Locations of the source excerpts on their respective track clocks |
| `mix_out_source_ms`, `mix_in_source_ms` | Nominal outgoing overlap start and incoming cue on their respective track clocks |
| `before`, `transition`, `after` | Contiguous half-open intervals with integer `start_frame` and `end_frame` on the rendered audio clock. Slice the render to obtain the context. |

Request order follows opaque ID sorting. The offline renderer's context split is sample-indexed. Source cue times are expressed in whole milliseconds and should not be used as proof of physical playback alignment.

## Response array

| Field | Type and meaning |
|---|---|
| `schema_version`, `candidate_id` | Echo the matching request |
| `evaluator_type`, `model_version` | `learned` and an immutable model or checkpoint identifier |
| `technical_pass` | Boolean, owned by the evaluator |
| `musical_quality`, `confidence`, `uncertainty` | Finite numbers in [0, 1]. A higher uncertainty means less certainty. |
| `dimension_scores` | Object of named finite scores in [0, 1] |
| `pairwise_preferences` | Array of `other_candidate_id` and `probability_preferred` in [0, 1], relative to this candidate |
| `failure_timestamps_s` | Array of seconds measured from the first frame of the rendered audio |
| `diagnostic_evidence`, `recommended_changes` | Arrays of evidence and suggested edits for engine review |

Use `python tools/automix_v3_rank.py <batch> <responses.json> --model-version <checkpoint>` to join scores after inference. Ranking requires one response per candidate and both technical gates. Pairwise preferences are carried as evaluator evidence. Current ranking sorts the musical estimate, uncertainty, confidence and stable ID, in that order. If no candidate passes both gates it returns a null selection.

`tools/automix_v3_search.py` can widen Top-K across bounded rounds while reusing cache entries. If an adapter is supplied via `--evaluator`, its positional arguments are the request file, the response output path and the pinned model version. Each completed round snapshots its manifest and ranking. The controller stops when the wall-time budget is exhausted or widening emits the identical candidate set. This first controller widens a fixed search space and keeps any recommendations as evidence for future constrained mutation.

The adapter to the independent evaluator remains to be agreed. Its existing batch runner consumes individual audio files and emits its native result format. The V3 ranker expects a v1 response and will reject mixed model versions. Evaluator training, weights and dataset live outside this contract. Human MOS remains pending and has no field in a model response.

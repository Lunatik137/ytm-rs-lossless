# AutoMix evaluator contract v1

Contract v1 is a wire format. Evaluator V1 is allowed for shadow research only. It cannot change the technical selection or trigger candidate mutation. The CLI ranker reports a shadow candidate ID. For the independent V2 admission review and batch workflow, see [the current handoff](automix-v3-production-handoff.md#current-evaluation-policy).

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

Use `python tools/automix_v3_rank.py <batch> <responses.json> --model-version <checkpoint-sha256> --min-confidence <policy> --max-uncertainty <policy>` to join scores after inference. Ranking requires one response per candidate and both technical gates. Selection abstains when pairwise evidence contradicts the leading eligible scalar estimate or the remaining candidates fail confidence checks.

`tools/automix_v3_search.py` reuses cache entries across bounded rounds. If an executable adapter wrapper is supplied via `--evaluator`, its positional arguments are the request file, the response output path and the pinned model version. Provide the confidence policy with the same flags used for the ranker. When an accepted candidate carries a supported recommendation, the next round searches a bounded neighborhood around it. Technical fallback remains available on abstention or failure.

The same controller can run the included Agent 1 adapter directly with `--evaluator-python`, `--evaluator-source` and `--checkpoint`. It uses the full checkpoint SHA-256 supplied in `--model-version`.

The independent evaluator's native clip API is integrated through `tools/automix_v3_evaluator_adapter.py`. It has passed a limited offline test using a pinned Agent 1 checkpoint. Training data and weights live outside this worktree. Human MOS remains pending. [Handoff and current limits](automix-v3-production-handoff.md)

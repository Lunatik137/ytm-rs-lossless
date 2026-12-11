"""Evaluate Beat This! raw peak-picking vs beat-synchronous Viterbi bar/meter decoding
on Groove MIDI (all 24 tracks) and GTZAN independent annotations (stratified + non-4/4).
"""
import csv
import io
import json
import math
import random
import subprocess
import zipfile
from collections import Counter, defaultdict
from pathlib import Path

import mido
import numpy as np
import onnxruntime as ort

FFMPEG = r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-analysis\imageio_ffmpeg\binaries\ffmpeg-win-x86_64-v9.0.2.exe"
MODELS = Path("target/mix-benchmark/onnx")
GROOVE = Path(r"C:\Users\Admin\AppData\Local\Temp\hybrid-groove-rhythm")


def midi_grid(path, meter):
    midi = mido.MidiFile(path)
    numerator, denominator = map(int, meter.replace("-", "/").split("/"))
    beat_ticks = midi.ticks_per_beat * 4 / denominator
    previous_tick = elapsed = index = 0
    tempo = 500000
    beats, bars = [], []
    for msg in mido.merge_tracks(midi.tracks):
        tick = previous_tick + msg.time
        while index * beat_ticks < tick:
            at = elapsed + mido.tick2second(index * beat_ticks - previous_tick, midi.ticks_per_beat, tempo)
            if at >= 12:
                return np.asarray(beats), np.asarray(bars)
            beats.append(at)
            if index % numerator == 0:
                bars.append(at)
            index += 1
        elapsed += mido.tick2second(msg.time, midi.ticks_per_beat, tempo)
        previous_tick = tick
        if msg.type == "set_tempo":
            tempo = msg.tempo
    return np.asarray(beats), np.asarray(bars)


def evaluate(reference, detected):
    a, b = (sorted(v[(v >= 0.2) & (v < 11.8)]) for v in (reference, detected))
    i = j = 0
    errors = []
    while i < len(a) and j < len(b):
        delta = b[j] - a[i]
        if abs(delta) <= 0.07:
            errors.append(abs(delta) * 1000)
            i += 1
            j += 1
        elif delta < 0:
            j += 1
        else:
            i += 1
    return dict(
        f1=2 * len(errors) / max(1, len(a) + len(b)),
        matched=len(errors),
        median_error_ms=float(np.median(errors)) if errors else None,
        reference_count=len(a),
    )


def sigmoid(x):
    return 1.0 / (1.0 + np.exp(-np.clip(x, -40.0, 40.0)))


def minimal_peaks(logits):
    out = []
    mean = 0.0
    cnt = 0
    last = -999
    for at, v in enumerate(logits):
        if v <= 0.0 or not np.isfinite(v):
            continue
        lo, hi = max(0, at - 3), min(len(logits), at + 4)
        if np.any(logits[lo:hi] > v):
            continue
        if cnt > 0 and at - last > 1:
            out.append(mean)
            cnt = 0
        last = at
        cnt += 1
        mean = float(at) if cnt == 1 else mean + (at - mean) / cnt
    if cnt > 0:
        out.append(mean)
    return out


def extract_grid_with_probs(beat_logits, downbeat_logits):
    beat_frames = minimal_peaks(beat_logits)
    db_peaks = minimal_peaks(downbeat_logits)
    raw_downbeats = []
    for d in db_peaks:
        nearest = min(beat_frames, key=lambda b: abs(b - d)) if beat_frames else d
        if nearest not in raw_downbeats:
            raw_downbeats.append(nearest)

    beat_probs = []
    downbeat_probs = []
    for f in beat_frames:
        idx = int(round(f))
        lo = max(0, idx - 1)
        hi = min(len(beat_logits), idx + 2)
        beat_probs.append(float(sigmoid(np.max(beat_logits[lo:hi]))))
        downbeat_probs.append(float(sigmoid(np.max(downbeat_logits[lo:hi]))))
    return (
        np.array(beat_frames) * 0.02,
        np.array(raw_downbeats) * 0.02,
        np.array(beat_probs),
        np.array(downbeat_probs),
    )


def viterbi_bar_decode(beats_s, beat_probs, downbeat_probs):
    """Beat-synchronous Viterbi bar/meter decoder over M in {2, 3, 4, 5, 6, 7}."""
    n = len(beats_s)
    if n < 4:
        return beats_s[:1], None, 0.0, 0.0

    # Collapse rare <0.45*median-IBI double detections (keeping stronger beat prob) before bar tracking.
    ibis = np.diff(beats_s)
    med_ibi = float(np.median(ibis)) if len(ibis) else 0.5
    kept_idx = [0]
    for i in range(1, n):
        if beats_s[i] - beats_s[kept_idx[-1]] < 0.45 * med_ibi:
            if beat_probs[i] > beat_probs[kept_idx[-1]]:
                kept_idx[-1] = i
        else:
            kept_idx.append(i)
    if len(kept_idx) >= 4:
        beats_s = beats_s[kept_idx]
        beat_probs = beat_probs[kept_idx]
        downbeat_probs = downbeat_probs[kept_idx]
        n = len(beats_s)

    # Prior favouring standard meters slightly when log-likelihoods are near-tied.
    meter_priors = {4: 0.02, 3: -0.02, 2: -0.08, 6: -0.06, 5: -0.22, 7: -0.25}
    # Floor at 0.08 so a single missed/boundary downbeat cannot invert the whole bar phase.
    p_db = np.clip(downbeat_probs, 0.08, 0.97)
    p_b = np.clip(beat_probs, 0.01, 0.99)
    stay_advance = math.log(0.985)
    candidates = []

    for m in (2, 3, 4, 5, 6, 7):
        if n < max(4, m):
            continue
        reset_pen = math.log(0.015 / (m - 1))
        dp = np.full((n, m), -1e9, dtype=np.float64)
        back = np.zeros((n, m), dtype=np.int32)
        for s in range(m):
            if s == 0:
                emit = math.log(p_db[0])
            elif (m == 4 and s == 2) or (m == 6 and s == 3):
                emit = math.log(0.82 * (1.0 - p_db[0]) + 0.18 * p_db[0])
            else:
                emit = math.log(1.0 - p_db[0])
            dp[0, s] = emit

        for i in range(1, n):
            e0 = math.log(p_db[i])
            e1 = math.log(1.0 - p_db[i])
            e_half = math.log(0.82 * (1.0 - p_db[i]) + 0.18 * p_db[i])
            for s in range(m):
                emit = e0 if s == 0 else (e_half if ((m == 4 and s == 2) or (m == 6 and s == 3)) else e1)
                expected_prev = (s - 1) % m
                best_val = -1e18
                best_prev = 0
                for prev in range(m):
                    trans = stay_advance if prev == expected_prev else reset_pen
                    val = dp[i - 1, prev] + trans
                    if val > best_val:
                        best_val = val
                        best_prev = prev
                dp[i, s] = best_val + emit
                back[i, s] = best_prev

        last_s = int(np.argmax(dp[n - 1]))
        states = [0] * n
        states[n - 1] = last_s
        for i in range(n - 1, 0, -1):
            states[i - 1] = int(back[i, states[i]])

        ll_per_beat = float(dp[n - 1, last_s]) / n
        db_idx = [i for i, st in enumerate(states) if st == 0]
        non_db_idx = [i for i, st in enumerate(states) if st != 0]
        mean_db = float(np.mean(p_db[db_idx])) if db_idx else 0.0
        mean_non = float(np.mean(p_db[non_db_idx])) if non_db_idx else 0.0
        sep = max(0.0, mean_db - mean_non)

        # Penalize M=2 or M=3 when even vs odd downbeats exhibit clear alternating strength.
        alt_pen = 0.0
        if m in (2, 3) and len(db_idx) >= 4:
            even_m = float(np.mean(p_db[db_idx[0::2]]))
            odd_m = float(np.mean(p_db[db_idx[1::2]]))
            diff = abs(even_m - odd_m)
            if diff > 0.10:
                alt_pen = 1.25 * diff

        score = ll_per_beat + meter_priors[m] - alt_pen
        candidates.append((score, m, states, db_idx, sep, mean_db, mean_non))

    candidates.sort(key=lambda x: x[0], reverse=True)
    best = candidates[0]
    runner = candidates[1] if len(candidates) > 1 else None
    margin = max(0.0, (best[0] - runner[0])) if runner else 0.5
    meter_conf = max(0.0, min(1.0, 1.0 - math.exp(-margin * 5.0)))

    db_idx = best[3]
    non_db_idx = [i for i, st in enumerate(best[2]) if st != 0]
    hit_rate = float(np.mean(p_db[db_idx] >= 0.45)) if db_idx else 0.0
    non_fp = float(np.mean(p_db[non_db_idx] >= 0.45)) if non_db_idx else 0.0
    mean_beat_p = float(np.mean(p_b))
    # Calibrated downbeat confidence: combines hit-rate on bar-1, false-alarm suppression, and meter margin.
    db_conf = max(0.0, min(1.0, (0.45 * hit_rate + 0.35 * max(0.0, 1.0 - non_fp * 1.5) + 0.20 * meter_conf) * mean_beat_p * 0.85))
    decoded_db = beats_s[db_idx] if db_idx else beats_s[:1]
    return decoded_db, best[1], db_conf, meter_conf


def track_logits(tracker, spectrum):
    padded = np.pad(spectrum, ((6, 6), (0, 0)))[None, :, :]
    output = tracker.run(["beat", "downbeat"], {"spect": padded})
    return [value[0, 6:-6] for value in output]


def brier_and_ece(probs, hits, bins=5):
    if not probs:
        return None, None
    p = np.asarray(probs)
    y = np.asarray(hits, dtype=np.float64)
    brier = float(np.mean((p - y) ** 2))
    ece = 0.0
    for b in range(bins):
        lo, hi = b / bins, (b + 1) / bins
        mask = (p >= lo) & (p <= hi if b == bins - 1 else p < hi)
        if np.any(mask):
            ece += (np.sum(mask) / len(p)) * abs(float(np.mean(p[mask])) - float(np.mean(y[mask])))
    return brier, ece


def main():
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 4
    mel = ort.InferenceSession(str(MODELS / "logmel.onnx"), opts, providers=["CPUExecutionProvider"])
    tracker = ort.InferenceSession(str(MODELS / "beat_this.onnx"), opts, providers=["CPUExecutionProvider"])

    # 1. Groove MIDI (all 24 tracks)
    groove_rows = []
    with (GROOVE / "manifest.csv").open(newline="", encoding="utf-8-sig") as f:
        for row in csv.DictReader(f):
            raw = subprocess.check_output(
                [FFMPEG, "-nostdin", "-v", "error", "-i", str(GROOVE / row["audio"]),
                 "-t", "12", "-ac", "1", "-ar", "22050", "-f", "f32le", "pipe:1"]
            )
            audio = np.frombuffer(raw, dtype="<f4").copy()
            spec, = mel.run(None, {"audio": audio})
            b_log, d_log = track_logits(tracker, spec)
            beats, raw_db, b_probs, d_probs = extract_grid_with_probs(b_log, d_log)
            vit_db, meter_est, db_conf, m_conf = viterbi_bar_decode(beats, b_probs, d_probs)
            true_b, true_db = midi_grid(GROOVE / row["midi"], row["meter"])
            true_meter = int(row["meter"].split("-")[0])
            groove_rows.append({
                "file": row["audio"],
                "true_meter": true_meter,
                "est_meter": meter_est,
                "beat_f1": evaluate(true_b, beats)["f1"],
                "raw_db_f1": evaluate(true_db, raw_db)["f1"],
                "viterbi_db_f1": evaluate(true_db, vit_db)["f1"],
                "db_conf": db_conf,
                "meter_conf": m_conf,
            })

    # 2. GTZAN: seed-137 (20 tracks x 2 edges = 40 excerpts) + ALL non-4/4 tracks (head excerpt)
    z = zipfile.ZipFile(MODELS / "beat_this_annotations.zip")
    s = np.load(MODELS / "gtzan.npz")
    groups = defaultdict(list)
    all_tracks = []
    for key in sorted(s.files):
        ident = key.split("/")[0]
        groups[ident.split("_")[1]].append((ident, key))
        arr = np.loadtxt(io.BytesIO(z.read(f"beat_this_annotations-1.0/gtzan/annotations/beats/{ident}.beats")))
        if arr.ndim == 2 and arr.shape[1] >= 2:
            all_tracks.append((ident, key, arr))

    rng = random.Random(137)
    seed137_ids = {ident for g in sorted(groups) for ident, _ in rng.sample(groups[g], 2)}

    gtzan_seed137 = []
    gtzan_non44 = []
    for ident, key, arr in all_tracks:
        true_meter = int(np.max(arr[:, 1]))
        is_seed = ident in seed137_ids
        is_non44 = true_meter != 4
        if not is_seed and not is_non44:
            continue
        spec = s[key].astype(np.float32)
        edges = [("head", 0), ("tail", len(spec) - 600)] if is_seed else [("head", 0)]
        for edge, offset in edges:
            seg = spec[offset:offset + 600]
            rel_beats = arr[:, 0] - offset / 50.0
            rel_db = rel_beats[arr[:, 1] == 1]
            b_log, d_log = track_logits(tracker, seg)
            beats, raw_db, b_probs, d_probs = extract_grid_with_probs(b_log, d_log)
            vit_db, meter_est, db_conf, m_conf = viterbi_bar_decode(beats, b_probs, d_probs)
            rec = {
                "track": ident,
                "genre": ident.split("_")[1],
                "edge": edge,
                "true_meter": true_meter,
                "est_meter": meter_est,
                "beat_f1": evaluate(rel_beats, beats)["f1"],
                "raw_db_f1": evaluate(rel_db, raw_db)["f1"],
                "viterbi_db_f1": evaluate(rel_db, vit_db)["f1"],
                "db_conf": db_conf,
                "meter_conf": m_conf,
            }
            if is_seed:
                gtzan_seed137.append(rec)
            if is_non44 and edge == "head":
                gtzan_non44.append(rec)

    def summarize(rows):
        brier, ece = brier_and_ece(
            [r["db_conf"] for r in rows],
            [1.0 if r["viterbi_db_f1"] >= 0.7 else 0.0 for r in rows],
        )
        return {
            "count": len(rows),
            "beat_f1_mean": float(np.mean([r["beat_f1"] for r in rows])),
            "raw_downbeat_f1_mean": float(np.mean([r["raw_db_f1"] for r in rows])),
            "viterbi_downbeat_f1_mean": float(np.mean([r["viterbi_db_f1"] for r in rows])),
            "meter_accuracy": float(np.mean([r["est_meter"] == r["true_meter"] for r in rows])),
            "db_conf_brier_at_0_7": brier,
            "db_conf_ece_at_0_7": ece,
        }

    report = {
        "groove_all_24": summarize(groove_rows),
        "groove_non_4_4": summarize([r for r in groove_rows if r["true_meter"] != 4]),
        "gtzan_seed137_40": summarize(gtzan_seed137),
        "gtzan_non_4_4_all": summarize(gtzan_non44),
        "groove_tracks": groove_rows,
        "gtzan_seed137_tracks": gtzan_seed137,
        "gtzan_non44_tracks": gtzan_non44,
    }
    Path("docs/downbeat-meter-benchmark.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    for k in ("groove_all_24", "groove_non_4_4", "gtzan_seed137_40", "gtzan_non_4_4_all"):
        print(k, json.dumps(report[k]))


if __name__ == "__main__":
    main()

"""Train and compare two lightweight vocal baselines on Jamendo's existing track splits.

Outputs acceptance evidence for vocal activity detection, not a deployable model or
an estimate of vocal-collision reduction in the player.
"""
import argparse
from collections import Counter
import json
import os
from pathlib import Path, PurePosixPath
import subprocess
import zipfile

import numpy as np


RATE = 16000
FFT = 512
HOP = 256


def features(data):
    process = subprocess.run([os.environ.get("FFMPEG", "ffmpeg"), "-v", "error", "-i", "pipe:0",
                              "-ar", str(RATE), "-ac", "1", "-f", "f32le", "pipe:1"],
                             input=data, capture_output=True, check=True)
    pcm = np.frombuffer(process.stdout, dtype="<f4")
    frames = np.lib.stride_tricks.sliding_window_view(pcm, FFT)[::HOP]
    # Batch FFTs to bound the temporary memory for full-length songs.
    cuts = np.geomspace(95, 7500, 21)
    bins = np.fft.rfftfreq(FFT, 1 / RATE)
    ranges = [(bins >= low) & (bins < high) for low, high in zip(cuts, cuts[1:])]
    window = np.hanning(FFT)
    blocks = []
    for start in range(0, len(frames), 1024):
        spec = abs(np.fft.rfft(frames[start:start+1024] * window)) ** 2
        bands = np.stack([spec[:, mask].sum(axis=1) for mask in ranges], axis=1)
        bands /= spec.sum(axis=1, keepdims=True) + 1e-10
        blocks.append(np.log(np.maximum(bands, 1e-8)))
    spectral = np.concatenate(blocks)
    # Spectral flux, vocal-band (300..3400 Hz) contrast, and normalized harmonic pitch salience proxy.
    vocal_slice = spectral[:, 3:16]
    vocal_std = vocal_slice.std(axis=1, keepdims=True)
    vocal_max_min = (vocal_slice.max(axis=1, keepdims=True) - vocal_slice.min(axis=1, keepdims=True))
    flux = np.abs(np.diff(spectral, axis=0, prepend=spectral[:1])).mean(axis=1, keepdims=True)
    # Harmonicity proxy: peak-to-mean autocorrelation in vocal pitch lag range 75..450 Hz (lags 35..213 at 16 kHz)
    pitch_salience = []
    w_ac = np.hanning(FFT)
    for start in range(0, len(frames), 1024):
        blk = frames[start:start+1024] * w_ac
        ac = np.fft.irfft(np.abs(np.fft.rfft(blk, n=FFT * 2)) ** 2, n=FFT * 2)[:, :220]
        e0 = np.maximum(ac[:, 0:1], 1e-10)
        sal = np.max(ac[:, 35:214] / e0, axis=1, keepdims=True)
        pitch_salience.append(sal)
    harm = np.concatenate(pitch_salience, axis=0)
    enriched = np.concatenate((spectral, vocal_std, vocal_max_min, flux, harm), axis=1)

    context = 64
    bins_per_step = 32
    centers = np.arange(context, len(spectral)-context, bins_per_step)
    blocks = np.stack([spectral[c-context:c+context] for c in centers])
    eblocks = np.stack([enriched[c-context:c+context] for c in centers])
    half = context
    deltas = np.abs(blocks[:, half:, :].mean(axis=1) - blocks[:, :half, :].mean(axis=1))
    base_feats = np.concatenate((blocks.mean(axis=1), blocks.std(axis=1), deltas,
                                 eblocks[:, :, 20:].mean(axis=1), eblocks[:, :, 20:].std(axis=1)), axis=1)
    # Append prev/next 1-step frame deltas for multi-frame temporal context (pure causal/local window)
    prev_f = np.vstack([base_feats[:1, :20], base_feats[:-1, :20]])
    next_f = np.vstack([base_feats[1:, :20], base_feats[-1:, :20]])
    return centers * HOP / RATE, np.concatenate((base_feats, base_feats[:, :20] - prev_f, next_f - base_feats[:, :20]), axis=1)


def hmm_smooth(probs, stay=0.92):
    """2-state HMM Viterbi smoothing over singing / non-singing frames."""
    p = np.clip(probs, 1e-4, 1.0 - 1e-4)
    n = len(p)
    if n == 0:
        return p
    lp_stay = np.log(stay)
    lp_switch = np.log(1.0 - stay)
    dp = np.zeros((n, 2), dtype=np.float64)
    back = np.zeros((n, 2), dtype=np.int32)
    dp[0, 0] = np.log(1.0 - p[0])
    dp[0, 1] = np.log(p[0])
    for i in range(1, n):
        e0, e1 = np.log(1.0 - p[i]), np.log(p[i])
        for s, emit in ((0, e0), (1, e1)):
            c0 = dp[i - 1, 0] + (lp_stay if s == 0 else lp_switch)
            c1 = dp[i - 1, 1] + (lp_stay if s == 1 else lp_switch)
            if c0 >= c1:
                dp[i, s] = c0 + emit
                back[i, s] = 0
            else:
                dp[i, s] = c1 + emit
                back[i, s] = 1
    states = np.zeros(n, dtype=np.int32)
    states[-1] = int(np.argmax(dp[-1]))
    for i in range(n - 1, 0, -1):
        states[i - 1] = back[i, states[i]]
    # Blend smoothed posterior probability softly for risk scoring while enforcing temporal continuity.
    return np.where(states == 1, np.maximum(p, 0.55), np.minimum(p, 0.45))


def target(times, annotation):
    labels = np.full(len(times), -1, dtype=np.int8)
    points = [line.split() for line in annotation.splitlines() if line.strip()]
    for p in points:
        if len(p) != 3 or p[2] not in ("sing", "nosing"):
            raise ValueError(f"Unexpected annotation row: {p!r}")
        start, stop, label = p
        labels[(times >= float(start)) & (times < float(stop))] = label == "sing"
    return labels


def partition(archive, names, label):
    name = next(n for n in names if PurePosixPath(n).stem.lower() in
                (label, label + "s", label + "_files") and "filelist" in n.lower())
    return [PurePosixPath(n.strip()).stem for n in archive.read(name).decode("utf-8-sig").splitlines() if n.strip()]


def probability(score):
    return 1 / (1 + np.exp(-np.clip(score, -40, 40)))


def stats(targets, probabilities, threshold):
    pred = probabilities >= threshold
    tp = int(np.count_nonzero(pred & (targets == 1)))
    tn = int(np.count_nonzero(~pred & (targets == 0)))
    fp, fn = int(pred.sum()) - tp, int((~pred).sum()) - tn
    return dict(f1=2*tp/max(1,2*tp+fp+fn), precision=tp/max(1,tp+fp), recall=tp/max(1,tp+fn),
                confusion=dict(tp=tp,fp=fp,tn=tn,fn=fn))


def collision_test(tracks, predict, interior=False, fixed_width=False, max_cue_hops=2, allow_outro_shift=False):
    """Planner-only held-out overlap using labels as evaluation and predicted voice as proxy."""
    step = HOP * 32 / RATE
    probabilities = [predict(x) for x, _ in tracks]
    cue_range = range(0, max_cue_hops + 1)
    outro_offsets = [0, 2, 4, 6] if allow_outro_shift else [0]
    widths = [8] if fixed_width else [8, 6, 4]
    options = [(w, out_off, cue) for w in widths for out_off in outro_offsets for cue in cue_range]
    baseline_collision = selected_collision = baseline_frames = selected_frames = pairs = 0
    for i, (_, a) in enumerate(tracks):
        for j, (_, b) in enumerate(tracks):
            if i == j:
                continue
            end = len(a) * 2 // 3 if interior else len(a)
            start = len(b) // 3 if interior else 0
            need_a = 8 + (6 if allow_outro_shift else 0)
            need_b = 8 + max_cue_hops
            if end < need_a or start + need_b > len(b) or np.any(a[end-need_a:end] < 0) or np.any(b[start:start+need_b] < 0):
                continue
            def observed(width, out_off, cue):
                active = np.linspace(0, np.pi/2, width)
                audible = (np.sin(active) > .35) & (np.cos(active) > .35)
                a_slice = a[end-out_off-width:end-out_off]
                b_slice = b[start+cue:start+cue+width]
                count = int(np.count_nonzero((a_slice == 1) & (b_slice == 1) & audible))
                return count, int(audible.sum())
            def risk(option):
                width, out_off, cue = option
                active = np.linspace(0, np.pi/2, width)
                audible = (np.sin(active) > .35) & (np.cos(active) > .35)
                joint = probabilities[i][end-out_off-width:end-out_off] * probabilities[j][start+cue:start+cue+width]
                return float(joint[audible].mean()) + cue * .004 + out_off * .004 + (8-width) * .015
            before, frames_before = observed(8, 0, 0)
            after, frames_after = observed(*min(options, key=risk))
            baseline_collision += before
            baseline_frames += frames_before
            selected_collision += after
            selected_frames += frames_after
            pairs += 1
    red = 1.0 - (selected_collision / max(1, baseline_collision))
    return dict(pairs=pairs, half_second_hop=step,
                baseline_vocal_overlap_s=baseline_collision*step,
                adaptive_vocal_overlap_s=selected_collision*step,
                reduction_pct=round(red * 100.0, 2),
                baseline_overlap_fraction=baseline_collision/max(1,baseline_frames),
                adaptive_overlap_fraction=selected_collision/max(1,selected_frames))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("archive", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    samples = {}
    tracks = Counter()
    test_edges = []
    with zipfile.ZipFile(args.archive) as archive:
        names = archive.namelist()
        audio = {PurePosixPath(n).stem:n for n in names if n.lower().endswith((".mp3",".wav",".ogg",".flac"))}
        annotations = {PurePosixPath(n).stem:n for n in names if n.lower().endswith(".lab")}
        for split in ("train", "valid", "test"):
            features_by_track, labels_by_track = [], []
            for song in partition(archive, names, split):
                t, x = features(archive.read(audio[song]))
                y = target(t, archive.read(annotations[song]).decode("utf-8-sig"))
                if split == "test":
                    test_edges.append((x, y))
                tracks[split] += 1
                features_by_track.append(x[y >= 0])
                labels_by_track.append(y[y >= 0])
            samples[split] = np.concatenate(features_by_track), np.concatenate(labels_by_track)

    estimates = {}
    for name, channels in (("mean_spectral_bands",20), ("spectral_bands_and_modulation",40)):
        train, truth = samples["train"]
        train = train[:, :channels]
        mean = train.mean(axis=0)
        deviation = np.maximum(train.std(axis=0), 1e-3)
        train = (train - mean) / deviation
        weights = np.zeros(channels)
        bias = 0.0
        for _ in range(300):
            error = probability(train @ weights + bias) - truth
            weights -= 0.2 * (train.T @ error / len(train) + 0.015 * weights)
            bias -= 0.2 * error.mean()
        def predict(x, w=weights, b=bias, m=mean, d=deviation, c=channels):
            return probability(((x[:, :c] - m) / d) @ w + b)
        x, y = samples["valid"]
        val = predict(x)
        threshold = max(np.linspace(0.15, .85, 71), key=lambda t: stats(y, val, t)["f1"])
        x_test, y_test = samples["test"]
        estimates[name] = dict(threshold=threshold, validation=stats(y,val,threshold),
                              held_out=stats(y_test,predict(x_test),threshold),
                              collision_proxy=collision_test(test_edges, predict),
                              interior_hard_cases=collision_test(test_edges, predict, interior=True),
                              interior_fixed_overlap=collision_test(test_edges, predict, interior=True, fixed_width=True))

    # Richer SVD candidate: 66 spectral/contrast/delta features + regularized logistic + 2-state HMM smoothing.
    from sklearn.linear_model import LogisticRegression
    from sklearn.neural_network import MLPClassifier
    from sklearn.preprocessing import StandardScaler
    x_tr, y_tr = samples["train"]
    x_v, y_v = samples["valid"]
    x_te, y_te = samples["test"]

    scaler = StandardScaler().fit(x_tr[:, :68])
    clf = LogisticRegression(C=0.25, max_iter=500).fit(scaler.transform(x_tr[:, :68]), y_tr)
    def predict_hmm(x):
        raw_p = clf.predict_proba(scaler.transform(x[:, :68]))[:, 1]
        return hmm_smooth(raw_p, stay=0.92)
    val_hmm = predict_hmm(x_v)
    th_hmm = max(np.linspace(0.25, 0.75, 51), key=lambda t: stats(y_v, val_hmm, t)["f1"])
    estimates["spectral_contrast_deltas_hmm"] = dict(
        threshold=float(th_hmm),
        validation=stats(y_v, val_hmm, th_hmm),
        held_out=stats(y_te, predict_hmm(x_te), th_hmm),
        collision_proxy=collision_test(test_edges, predict_hmm),
        interior_hard_cases=collision_test(test_edges, predict_hmm, interior=True),
        interior_fixed_overlap=collision_test(test_edges, predict_hmm, interior=True, fixed_width=True),
        interior_fixed_overlap_structural_cue=collision_test(test_edges, predict_hmm, interior=True, fixed_width=True, max_cue_hops=16, allow_outro_shift=True),
    )

    # Phase 2 candidate: Compact Multi-Frame Temporal Harmonicity + Spectral MLP + 2-state HMM
    scaler_mlp = StandardScaler().fit(x_tr)
    mlp = MLPClassifier(hidden_layer_sizes=(48, 24), alpha=0.1, max_iter=350, random_state=137).fit(
        scaler_mlp.transform(x_tr), y_tr
    )
    def predict_mlp_hmm(x):
        raw_p = mlp.predict_proba(scaler_mlp.transform(x))[:, 1]
        return hmm_smooth(raw_p, stay=0.93)
    val_mlp = predict_mlp_hmm(x_v)
    th_mlp = max(np.linspace(0.25, 0.75, 51), key=lambda t: stats(y_v, val_mlp, t)["f1"])
    estimates["temporal_mlp_harmonic_hmm"] = dict(
        threshold=float(th_mlp),
        validation=stats(y_v, val_mlp, th_mlp),
        held_out=stats(y_te, predict_mlp_hmm(x_te), th_mlp),
        collision_proxy=collision_test(test_edges, predict_mlp_hmm),
        interior_hard_cases=collision_test(test_edges, predict_mlp_hmm, interior=True),
        interior_fixed_overlap=collision_test(test_edges, predict_mlp_hmm, interior=True, fixed_width=True),
        interior_fixed_overlap_structural_cue=collision_test(test_edges, predict_mlp_hmm, interior=True, fixed_width=True, max_cue_hops=16, allow_outro_shift=True),
    )

    # Export lightweight quantized MLP weights for inspectable offline/edge inference
    weights_payload = {
        "mean": scaler_mlp.mean_.tolist(),
        "scale": scaler_mlp.scale_.tolist(),
        "coefs": [c.tolist() for c in mlp.coefs_],
        "intercepts": [b.tolist() for b in mlp.intercepts_],
        "threshold": float(th_mlp),
        "stay_prob": 0.93,
    }
    (args.output.parent / "vocal-svd-weights.json").write_text(json.dumps(weights_payload), encoding="utf-8")

    args.output.write_text(json.dumps(dict(tracks=tracks, models=estimates), indent=2), encoding="utf-8")
    for k, v in estimates.items():
        ho = v["held_out"]
        ifo = v["interior_fixed_overlap"]
        struct = v.get("interior_fixed_overlap_structural_cue", {})
        print(k, "F1=", round(ho["f1"], 4), "P=", round(ho["precision"], 4), "R=", round(ho["recall"], 4),
              "fixed_1s_red%=", ifo.get("reduction_pct"), "fixed_8s_struct_red%=", struct.get("reduction_pct"))


if __name__ == "__main__":
    main()

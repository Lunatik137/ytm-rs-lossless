"""Compare rhythm models on the first 12 s of human drumming with MIDI clock labels."""
import argparse
import csv
import json
import os
from pathlib import Path
import time

import librosa
import mido
import numpy as np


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
        elapsed += mido.tick2second(msg.time,midi.ticks_per_beat,tempo)
        previous_tick = tick
        if msg.type == "set_tempo":
            tempo = msg.tempo
    return np.asarray(beats), np.asarray(bars)


def evaluate(reference, detected):
    # Trim common edges where models have different frame padding.
    a, b = (sorted(v[(v >= .2) & (v < 11.8)]) for v in (reference, detected))
    i = j = 0
    errors = []
    while i < len(a) and j < len(b):
        delta = b[j]-a[i]
        if abs(delta) <= .07:
            errors.append(abs(delta)*1000)
            i += 1
            j += 1
        elif delta < 0:
            j += 1
        else:
            i += 1
    return dict(f1=2*len(errors)/max(1,len(a)+len(b)), matched=len(errors),
                median_error_ms=float(np.median(errors)) if errors else None, reference_count=len(a))


def parse_ms(value):
    return np.array([float(x)/1000 for x in value.split("|") if x])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("folder",type=Path)
    p.add_argument("android_csv",type=Path)
    p.add_argument("output",type=Path)
    p.add_argument("--beat-this",action="store_true")
    args = p.parse_args()
    if args.beat_this:
        import torch
        from beat_this.inference import Audio2Beats
        torch.set_num_threads(min(4, os.cpu_count() or 1))
        learned = Audio2Beats(checkpoint_path="final0", device="cpu",dbn=False)
    with args.android_csv.open(newline="",encoding="utf-8-sig") as f:
        android = {row["file"]:row for row in csv.DictReader(f)}
    with (args.folder/"manifest.csv").open(newline="",encoding="utf-8-sig") as f:
        tracks = list(csv.DictReader(f))
    output = []
    for track in tracks:
        wav = args.folder / track["audio"]
        beat, down = midi_grid(args.folder/track["midi"],track["meter"])
        a = android[track["audio"]]
        mono, sr = librosa.load(wav, sr=22050, duration=12.0)
        start = time.perf_counter()
        tempo, indices = librosa.beat.beat_track(y=mono,sr=sr,trim=False)
        detections = [
            ("android", parse_ms(a["beat_ms"]), parse_ms(a["downbeat_ms"]),
             float(a["bpm"]) if a["bpm"] != "null" else None,float(a["elapsed_ms"])),
            ("librosa", librosa.frames_to_time(indices,sr=sr), None,
             float(np.asarray(tempo).ravel()[0]),(time.perf_counter()-start)*1000)]
        if args.beat_this:
            start = time.perf_counter()
            t, d = learned(mono, sr)
            estimated = 60/np.median(np.diff(t)) if len(t)>1 else None
            detections.append(("beat_this",t,d,float(estimated) if estimated is not None else None,
                               (time.perf_counter()-start)*1000))
        for name, beats, downbeats, bpm, elapsed in detections:
            ref_bpm = float(track["bpm"])
            output.append(dict(file=track["audio"],split=track["split"],meter=track["meter"],model=name,
                beat=evaluate(beat,beats),downbeat=evaluate(down,downbeats) if downbeats is not None else None,
                bpm=bpm,ref_bpm=ref_bpm,accurate=abs(bpm/ref_bpm-1)<=.04 if bpm else False,
                octave_tolerant=any(abs(bpm*factor/ref_bpm-1)<=.04 for factor in (.5,1,2)) if bpm else False,
                elapsed_ms=elapsed))
    args.output.write_text(json.dumps(output, indent=2),encoding="utf-8")


if __name__ == "__main__":
    main()

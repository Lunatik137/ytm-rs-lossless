"""Generate diagnostic marker WAVs or measure marker timing in an actual stereo capture.

Each deck has its own carrier. The beat detector uses cross-correlation against a
20 ms windowed pulse. Results describe capture timing with these calibration files.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import wave

import numpy as np
from scipy.io import wavfile
from scipy.signal import fftconvolve, find_peaks


CARRIERS = (880, 1760)
RATE = 48000


def pulse(sample_rate, carrier):
    points = np.arange(round(sample_rate * .02))
    return np.sin(2*np.pi*carrier*points/sample_rate) * np.hanning(len(points))


def generate(folder):
    folder.mkdir(parents=True, exist_ok=True)
    for index, (frequency,bpm) in enumerate(zip(CARRIERS,(120,124))):
        signal = np.zeros(RATE*24)
        template = pulse(RATE,frequency)
        for t in np.arange(.25,23.8,60/bpm):
            at = round(t*RATE)
            signal[at:at+len(template)] = template*.3
        with wave.open(str(folder/f"calibration-deck-{index+1}-{bpm}bpm.wav"),"wb") as output:
            output.setparams((1,2,RATE,0,"NONE","not compressed"))
            output.writeframes((32767*signal).astype("<i2").tobytes())


def score(path, start, stop):
    rate, raw = wavfile.read(str(path))
    data = raw[:, None] if raw.ndim == 1 else raw
    channels = data.shape[1]
    if data.dtype == np.int16:
        norm = data.astype(np.float64) / 32768.0
        full_scale_samples = int(np.count_nonzero((data == -32768) | (data == 32767)))
    elif data.dtype == np.int32:
        norm = data.astype(np.float64) / 2147483648.0
        full_scale_samples = int(np.count_nonzero(abs(norm) >= 0.9999))
    elif data.dtype.kind == "f":
        norm = data.astype(np.float64)
        full_scale_samples = int(np.count_nonzero(abs(norm) >= 0.9999))
    else:
        raise ValueError(f"Unsupported WAV dtype: {data.dtype}")
    if (start is None) != (stop is None):
        raise ValueError("Specify both window endpoints or allow automatic detection")
    if start is not None and not 0 <= start < stop <= len(data)/rate:
        raise ValueError("Select a capture window spanning the overlap")
    mono = norm.mean(axis=1)
    signals = []
    for carrier in CARRIERS:
        template = pulse(rate,carrier)
        response = fftconvolve(mono,template[::-1],mode="valid") / np.dot(template,template)
        peaks, _ = find_peaks(abs(response),height=.008,distance=.24*rate)
        signals.append(peaks/rate)
    if start is None and all(len(s) >= 2 for s in signals):
        start = max(s[0] for s in signals)
        stop = min(s[-1] for s in signals) + .0001
    if start is None or stop <= start:
        raise ValueError("Could not detect an audible overlap")
    a, b = [s[(s >= start) & (s < stop)] for s in signals]
    if len(a)<2 or len(b)<2:
        raise ValueError("Need both audible carriers and at least two beats from each deck in the selected window")
    offsets = np.array([(b[np.argmin(abs(b-t))]-t)*1000 for t in a])
    drift_ms_per_s = float(np.polyfit(a, offsets, 1)[0]) if len(a) >= 2 else 0.0
    diffs = np.abs(np.diff(norm, axis=0))
    max_step_jump = float(np.max(diffs)) if len(diffs) else 0.0
    discontinuity_count = int(np.count_nonzero(diffs > 0.45))

    true_peak_dbtp = None
    integrated_lufs = None
    ffmpeg = os.environ.get("FFMPEG", r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-analysis\imageio_ffmpeg\binaries\ffmpeg-win-x86_64-v9.0.2.exe")
    if Path(ffmpeg).is_file():
        res = subprocess.run([ffmpeg, "-nostdin", "-hide_banner", "-i", str(path), "-af", "ebur128=peak=true", "-f", "null", "-"],
                             capture_output=True, text=True)
        summary = res.stderr.rsplit("Summary:", 1)[-1]
        m_lufs = re.search(r"I:\s*([-\d.]+)\s*LUFS", summary)
        m_peak = re.search(r"Peak:\s*([-\d.]+)\s*dBFS", summary)
        if m_lufs:
            integrated_lufs = float(m_lufs.group(1))
        if m_peak:
            true_peak_dbtp = float(m_peak.group(1))

    return dict(sample_rate=rate,channels=channels,window_s=[start,stop],
                beat_ms_a=np.round(a*1000,2).tolist(),beat_ms_b=np.round(b*1000,2).tolist(),
                nearest_offset_ms=offsets.tolist(),
                median_abs_offset_ms=float(np.median(abs(offsets))),
                p95_abs_offset_ms=float(np.percentile(abs(offsets),95)),
                max_abs_offset_ms=float(np.max(abs(offsets))),
                beat_phase_drift_ms_per_s=drift_ms_per_s,
                bpm=[float(60/np.median(np.diff(times))) for times in signals],
                full_scale_samples=full_scale_samples,
                discontinuity_count=discontinuity_count,
                max_step_jump=max_step_jump,
                true_peak_dbtp=true_peak_dbtp,
                integrated_lufs=integrated_lufs)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    action = p.add_subparsers(dest="mode",required=True)
    gen = action.add_parser("generate")
    gen.add_argument("folder",type=Path)
    measure = action.add_parser("measure")
    measure.add_argument("capture",type=Path)
    measure.add_argument("--start",type=float)
    measure.add_argument("--stop",type=float)
    args = p.parse_args()
    if args.mode == "generate":
        generate(args.folder)
    else:
        print(json.dumps(score(args.capture,args.start,args.stop),indent=2))


if __name__ == "__main__":
    main()

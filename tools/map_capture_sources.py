"""Locate reference excerpts in a PCM capture and count full-scale frames by time."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import wave

import numpy as np
from scipy.signal import fftconvolve, resample_poly


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("capture", type=Path)
    p.add_argument("sources", type=Path, nargs="+")
    args = p.parse_args()
    with wave.open(str(args.capture),"rb") as f:
        if f.getframerate() != 48000 or f.getsampwidth() != 2:
            raise ValueError("Expected capture tool's stereo PCM16 at 48 kHz")
        pcm = np.frombuffer(f.readframes(f.getnframes()),dtype="<i2").reshape(-1,f.getnchannels())
    capture = resample_poly(pcm.mean(axis=1)/32768,1,6)
    clip_frames = np.flatnonzero(np.any((pcm == -32768) | (pcm == 32767),axis=1))
    secs, totals = np.unique(clip_frames//48000,return_counts=True)
    matches = []
    for path in args.sources:
        audio = subprocess.check_output([os.environ.get("FFMPEG","ffmpeg"),"-v","error","-i",str(path),
                                         "-t","4","-ac","1","-ar","8000","-f","f32le","-"])
        excerpt = np.frombuffer(audio,dtype="<f4")
        correlation = abs(fftconvolve(capture,excerpt[::-1],mode="valid"))
        energy = fftconvolve(capture**2,np.ones(len(excerpt)),mode="valid").clip(1e-10)
        match = correlation / np.sqrt(energy*(excerpt @ excerpt))
        at = int(match.argmax())
        matches.append(dict(source=path.name, approximate_offset_s=at/8000, similarity=float(match[at])))
    print(json.dumps(dict(matches=matches,full_scale_frames_by_second=dict(zip(secs.tolist(),totals.tolist()))),indent=2))


if __name__ == "__main__":
    main()

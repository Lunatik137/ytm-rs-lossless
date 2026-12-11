"""Build versioned Beat This! sidecars for approved local audio. Decodes PCM only in RAM."""
import argparse
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

import numpy as np
import torch
from beat_this.inference import Audio2Beats


def fingerprint(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("checkpoint",type=Path)
    p.add_argument("cache",type=Path)
    p.add_argument("audio",type=Path,nargs="+")
    args = p.parse_args()
    args.cache.mkdir(parents=True,exist_ok=True)
    torch.set_num_threads(min(4,os.cpu_count() or 1))
    model = None
    config = {"schema":1,"engine":"beat-this","package":importlib.metadata.version("beat-this"),
              "checkpoint_sha256":fingerprint(args.checkpoint),"sample_rate":22050,"seconds":16,"dbn":False}
    for path in args.audio:
        sha = fingerprint(path)
        for position in ("head","tail"):
            identity = dict(config,content_sha256=sha, position=position)
            identifier = hashlib.sha256(json.dumps(identity,sort_keys=True).encode()).hexdigest()
            dest = args.cache / (identifier+".json")
            if dest.exists():
                print(path.name,position,"cache_hit",identifier,flush=True)
                continue
            if model is None:
                model = Audio2Beats(checkpoint_path=str(args.checkpoint),device="cpu",dbn=False)
            command = [os.environ.get("FFMPEG","ffmpeg"),"-nostdin","-v","error"]
            if position == "tail":
                command += ["-sseof","-16"]
            audio = subprocess.check_output(command+["-i",str(path),"-t","16","-ac","1","-ar","22050","-f","f32le","-"])
            samples = np.frombuffer(audio,dtype="<f4").copy()
            start = time.perf_counter()
            beats, downbeats = model(samples,22050)
            if not np.isfinite(beats).all() or not np.isfinite(downbeats).all():
                raise ValueError("Model outputs must be finite")
            result = dict(identity,beats_s=beats.tolist(),downbeats_s=downbeats.tolist(),
                          inference_ms=(time.perf_counter()-start)*1000)
            with tempfile.NamedTemporaryFile("w",encoding="utf-8",dir=args.cache,delete=False) as f:
                json.dump(result,f,indent=2)
                temp = Path(f.name)
            temp.replace(dest)
            print(path.name,position,"computed",identifier,flush=True)


if __name__ == "__main__":
    main()

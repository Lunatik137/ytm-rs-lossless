"""Benchmark Open-Unmix inference on short local, licensed audio windows."""

import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import time

import numpy as np
import torch
from openunmix import umxhq


RATE = 44_100
STEMS = ("vocals", "drums", "bass", "other")


def decode(ffmpeg, path, start, duration):
    data = subprocess.check_output([
        ffmpeg, "-nostdin", "-loglevel", "error", "-ss", str(start), "-i", path,
        "-t", str(duration), "-ac", "2", "-ar", str(RATE), "-f", "f32le", "-"
    ])
    samples = np.frombuffer(data, dtype="<f4").reshape(-1, 2).T.copy()
    if not samples.size or not np.isfinite(samples).all():
        raise ValueError(f"No finite audio window in {path}")
    return torch.from_numpy(samples)


def db_ratio(numerator, denominator):
    return 10.0 * math.log10(max(1e-20, numerator) / max(1e-20, denominator))


def si_sdr(estimate, reference):
    estimate = estimate - estimate.mean()
    reference = reference - reference.mean()
    energy = reference.square().sum()
    if energy <= 1e-10:
        return None
    target = (estimate * reference).sum() / energy * reference
    return db_ratio(target.square().sum().item(), (estimate - target).square().sum().item())


def peak_rss_bytes():
    if os.name != "nt":
        import resource
        import sys
        size = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        return size if sys.platform == "darwin" else size * 1024
    import ctypes
    from ctypes import wintypes

    class ProcessMemoryCounters(ctypes.Structure):
        _fields_ = [
            ("size", wintypes.DWORD), ("page_faults", wintypes.DWORD),
            ("peak_working_set", ctypes.c_size_t), ("working_set", ctypes.c_size_t),
            ("peak_paged_pool", ctypes.c_size_t), ("paged_pool", ctypes.c_size_t),
            ("peak_nonpaged_pool", ctypes.c_size_t), ("nonpaged_pool", ctypes.c_size_t),
            ("pagefile", ctypes.c_size_t), ("peak_pagefile", ctypes.c_size_t),
        ]

    get_process = ctypes.windll.kernel32.GetCurrentProcess
    get_process.restype = wintypes.HANDLE
    get_memory = ctypes.windll.psapi.GetProcessMemoryInfo
    get_memory.argtypes = [wintypes.HANDLE, ctypes.POINTER(ProcessMemoryCounters), wintypes.DWORD]
    counters = ProcessMemoryCounters()
    counters.size = ctypes.sizeof(counters)
    if not get_memory(get_process(), ctypes.byref(counters), counters.size):
        raise ctypes.WinError()
    return counters.peak_working_set


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("report", type=Path)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--start", type=float, default=0)
    parser.add_argument("--seconds", type=float, default=8)
    parser.add_argument("--reference", type=Path, nargs=4, metavar=("VOCALS", "DRUMS", "BASS", "OTHER"))
    args = parser.parse_args()
    if not 0 <= args.start or not 1 <= args.seconds <= 24:
        parser.error("use a nonnegative start and an analysis window between 1 and 24 seconds")
    torch.set_num_threads(2)
    torch.set_num_interop_threads(1)
    mixture = decode(args.ffmpeg, args.source, args.start, args.seconds)
    started = time.perf_counter()
    separator = umxhq(device="cpu", niter=1).eval()
    load_seconds = time.perf_counter() - started
    started = time.perf_counter()
    cpu_start = time.process_time()
    with torch.inference_mode():
        estimates = separator.to_dict(separator(mixture.unsqueeze(0)))
    elapsed = time.perf_counter() - started
    cpu_seconds = time.process_time() - cpu_start
    estimates = {name: value.squeeze(0) for name, value in estimates.items()}
    if set(estimates) != set(STEMS) or any(value.shape != mixture.shape for value in estimates.values()):
        raise ValueError("Unexpected model stems or output dimensions")
    reconstructed = torch.stack(list(estimates.values())).sum(dim=0)
    if not reconstructed.isfinite().all():
        raise ValueError("Model produced nonfinite samples")
    metrics = {
        "model": "Open-Unmix umxhq",
        "device": "cpu",
        "torch_version": torch.__version__,
        "sample_rate_hz": RATE,
        "source": args.source.name,
        "start_s": args.start,
        "audio_seconds": mixture.shape[-1] / RATE,
        "initial_load_s": load_seconds,
        "inference_wall_s": elapsed,
        "inference_cpu_s": cpu_seconds,
        "peak_process_rss_bytes": peak_rss_bytes(),
        "reconstruction_error_relative_db": db_ratio(
            (reconstructed - mixture).square().sum().item(), mixture.square().sum().item()
        ),
        "stem_rms_dbfs": {name: db_ratio(value.square().mean().item(), 1.0) for name, value in estimates.items()},
        "reference_stems_supplied": bool(args.reference),
    }
    if args.reference:
        refs = [decode(args.ffmpeg, path, args.start, args.seconds) for path in args.reference]
        if any(reference.shape != mixture.shape for reference in refs):
            raise ValueError("Reference stems must be aligned and match the mixture duration")
        metrics["si_sdr_db"] = {name: si_sdr(estimates[name], ref) for name, ref in zip(STEMS, refs, strict=True)}
    args.report.write_text(json.dumps(metrics, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()

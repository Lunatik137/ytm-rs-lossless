"""Cross-Platform Production DSP Parity Benchmark: Kotlin SharedPcmMixerEngine vs Rust shared_mixer."""
import json
import os
from pathlib import Path
import subprocess
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
TMP = ROOT / "target" / "mix-benchmark" / "parity"
FFMPEG = os.environ.get(
    "FFMPEG",
    r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-analysis\imageio_ffmpeg\binaries\ffmpeg-win-x86_64-v9.0.2.exe",
)
FMA_DIR = Path(r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-fma")


def write_f32_le(path: Path, arr: np.ndarray):
    path.write_bytes(arr.astype("<f4").tobytes())


def read_f32_le(path: Path) -> np.ndarray:
    return np.frombuffer(path.read_bytes(), dtype="<f4")


def make_marker_track(bpm: float, sr: int, dur_s: float) -> np.ndarray:
    n = int(round(sr * dur_s))
    pcm = np.zeros(n * 2, dtype=np.float32)
    t = np.arange(n) / sr
    # Warm stereo pad bed + crisp sample-accurate click pulse every beat
    bed = 0.20 * np.sin(2 * np.pi * 110.0 * t) + 0.12 * np.sin(2 * np.pi * 220.0 * t)
    period = 60.0 / bpm
    b_idx = 0
    while b_idx * period < dur_s - 0.05:
        s0 = int(round(b_idx * period * sr))
        slen = min(int(0.015 * sr), n - s0)
        if slen > 0:
            env = np.exp(-np.arange(slen) / (0.004 * sr))
            bed[s0 : s0 + slen] += 0.55 * np.sin(2 * np.pi * 1000.0 * np.arange(slen) / sr) * env
        b_idx += 1
    pcm[0::2] = bed
    pcm[1::2] = bed
    return pcm


def decode_flac_clip(path: Path, sr: int, tail: bool, sec: float) -> np.ndarray:
    args = [FFMPEG, "-nostdin", "-v", "error"]
    if tail:
        args += ["-sseof", f"{-sec:.3f}"]
    args += ["-i", str(path), "-map", "0:a:0", "-t", f"{sec:.3f}", "-ar", str(sr), "-ac", "2", "-f", "f32le", "pipe:1"]
    proc = subprocess.run(args, capture_output=True, check=True)
    return np.frombuffer(proc.stdout, dtype="<f4").copy()


def read_wav_f32(path: Path) -> np.ndarray:
    raw = path.read_bytes()
    # Skip 44-byte RIFF IEEE-float WAV header
    return np.frombuffer(raw[44:], dtype="<f4").copy()


def write_wav_f32(path: Path, stereo: np.ndarray, rate: int):
    import struct
    data = stereo.astype("<f4").tobytes()
    hdr = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(data), b"WAVE", b"fmt ", 16, 3, 2, rate, rate * 8, 8, 32, b"data", len(data))
    path.write_bytes(hdr + data)


def main():
    TMP.mkdir(parents=True, exist_ok=True)
    flacs = sorted(FMA_DIR.glob("ia-*.flac")) if FMA_DIR.is_dir() else []

    cases = []
    # Case 1: 120 BPM vs 124 BPM Marker Beat Match @ 48 kHz
    p1_a = TMP / "c1_a.f32"
    p1_b = TMP / "c1_b.f32"
    write_f32_le(p1_a, make_marker_track(120.0, 48000, 10.0))
    write_f32_le(p1_b, make_marker_track(124.0, 48000, 10.0))
    cases.append({
        "id": "markers_120_124_beat_match", "pcm_a": str(p1_a), "pcm_b": str(p1_b),
        "rate_a": 48000, "rate_b": 48000, "out_rate": 48000, "kind": "BeatMatch",
        "blend_ms": 4000, "cue_ms": 0, "ratio": 120.0 / 124.0, "bpm": 120.0,
        "bass_swap": True, "filter_sweep": False, "echo_out": False, "vocal_duck_db": 0.0,
        "out_pcm": str(TMP / "c1_rust.f32"), "kotlin_kind": "BEAT_MATCH"
    })

    # Case 2: Correlated full-scale 0 dBFS peak protection
    n4 = 48000 * 6
    t4 = np.arange(n4) / 48000.0
    corr = np.zeros(n4 * 2, dtype=np.float32)
    sig = (0.7 * np.sin(2 * np.pi * 440.0 * t4) + 0.3 * np.sin(2 * np.pi * 1000.0 * t4)).astype(np.float32)
    corr[0::2] = sig; corr[1::2] = sig
    p2_a = TMP / "c2_corr.f32"
    write_f32_le(p2_a, corr)
    cases.append({
        "id": "correlated_0dbfs_crossfade", "pcm_a": str(p2_a), "pcm_b": str(p2_a),
        "rate_a": 48000, "rate_b": 48000, "out_rate": 48000, "kind": "Crossfade",
        "blend_ms": 4000, "cue_ms": 0, "ratio": 1.0, "bpm": None,
        "bass_swap": True, "filter_sweep": False, "echo_out": False, "vocal_duck_db": 0.0,
        "out_pcm": str(TMP / "c2_rust.f32"), "kotlin_kind": "CROSSFADE"
    })

    # Case 3: Echo Out + Filter Sweep Phrase Mix (44.1k -> 48k real FLAC if available, else 44.1k synth)
    if len(flacs) >= 2:
        fa = decode_flac_clip(flacs[0], 44100, tail=True, sec=9.0)
        fb = decode_flac_clip(flacs[1], 44100, tail=False, sec=9.0)
    else:
        fa = make_marker_track(122.0, 44100, 9.0)
        fb = make_marker_track(124.0, 44100, 9.0)
    p3_a = TMP / "c3_a_44k.f32"
    p3_b = TMP / "c3_b_44k.f32"
    write_f32_le(p3_a, fa); write_f32_le(p3_b, fb)
    cases.append({
        "id": "house_44k_to_48k_phrase_echo", "pcm_a": str(p3_a), "pcm_b": str(p3_b),
        "rate_a": 44100, "rate_b": 44100, "out_rate": 48000, "kind": "PhraseMix",
        "blend_ms": 4000, "cue_ms": 0, "ratio": 1.0, "bpm": 122.0,
        "bass_swap": True, "filter_sweep": True, "echo_out": True, "vocal_duck_db": -2.0,
        "out_pcm": str(TMP / "c3_rust.f32"), "kotlin_kind": "PHRASE_MIX"
    })

    cfg_path = TMP / "rust_parity_cfg.json"
    rust_report = TMP / "rust_parity_summary.json"
    cfg_path.write_text(json.dumps({"cases": cases, "report_out": str(rust_report)}, indent=2))

    # Run Rust parity harness (prefer freshly built test binary to avoid cargo lock if sources unchanged)
    env = dict(os.environ)
    env["YTM_PARITY_CFG"] = str(cfg_path)
    test_bins = sorted((ROOT / "target" / "debug" / "build" / "ytm-rs").glob("*/out/ytm_rs-*.exe"),
                       key=lambda p: p.stat().st_mtime, reverse=True)
    src_mtime = max((ROOT / "src" / "audio" / "shared_mixer.rs").stat().st_mtime,
                    (ROOT / "src" / "mix.rs").stat().st_mtime)
    if test_bins and test_bins[0].stat().st_mtime >= src_mtime:
        subprocess.run([str(test_bins[0]), "audio::shared_mixer::tests::cross_platform_parity_dump", "--exact"],
                       cwd=str(ROOT), env=env, check=True)
    else:
        subprocess.run(["cargo", "test", "--offline", "audio::shared_mixer::tests::cross_platform_parity_dump", "--", "--exact"],
                       cwd=str(ROOT), env=env, check=True)

    # Locate Kotlin benchmark classpath and execute matching renderOffline cases on JVM
    jdk = r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\jdk-17.0.21.1+2\bin\java.exe"
    cache = Path(r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\gradle-cache\caches\modules-2\files-2.1")
    stdlib = next(p for p in (cache / "org.jetbrains.kotlin/kotlin-stdlib").rglob("kotlin-stdlib-*.jar") if "sources" not in p.name and "jdk" not in p.name and "common" not in p.name)
    coro = next(p for p in (cache / "org.jetbrains.kotlinx/kotlinx-coroutines-core-jvm").rglob("kotlinx-coroutines-core-jvm-*.jar") if "sources" not in p.name)
    ser_core = next(p for p in (cache / "org.jetbrains.kotlinx/kotlinx-serialization-core-jvm").rglob("kotlinx-serialization-core-jvm-*.jar") if "sources" not in p.name)
    ser_json = next(p for p in (cache / "org.jetbrains.kotlinx/kotlinx-serialization-json-jvm").rglob("kotlinx-serialization-json-jvm-*.jar") if "sources" not in p.name)
    android_jar = Path(r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\android-sdk\platforms\android-35\android.jar")
    cp = f"target\\mix-benchmark\\bench-classes;android\\app\\build\\tmp\\kotlin-classes\\debug;{stdlib};{coro};{ser_core};{ser_json};{android_jar}"

    # Compile small inline Kotlin parity caller in TMP if needed, OR reuse SharedMixerBenchmark render via temp WAVs!
    # Reusing SharedMixerBenchmark directly guarantees 100% production SharedPcmMixerEngine code path!
    # Note SharedMixerBenchmark needs echoOut passed; update SharedMixerBenchmark or invoke Kotlin SharedPcmMixerEngine directly in Java:
    java_src = TMP / "KotlinParityRunner.java"
    java_src.write_text("""
import com.ytmrs.lossless.player.*;
import java.nio.*;
import java.nio.file.*;
public class KotlinParityRunner {
    static float[] readF32(String p) throws Exception {
        var b = Files.readAllBytes(Path.of(p));
        var fb = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer();
        float[] arr = new float[fb.remaining()]; fb.get(arr); return arr;
    }
    public static void main(String[] a) throws Exception {
        float[] pcmA = readF32(a[0]);
        float[] pcmB = readF32(a[1]);
        int rA = Integer.parseInt(a[2]), rB = Integer.parseInt(a[3]), rOut = Integer.parseInt(a[4]);
        MixPlanKind kind = MixPlanKind.valueOf(a[5]);
        int blendMs = Integer.parseInt(a[6]), cueMs = Integer.parseInt(a[7]);
        float ratio = Float.parseFloat(a[8]);
        Float bpm = a[9].equals("null") ? null : Float.parseFloat(a[9]);
        boolean bass = Boolean.parseBoolean(a[10]), sweep = Boolean.parseBoolean(a[11]), echo = Boolean.parseBoolean(a[12]);
        float vduck = Float.parseFloat(a[13]);
        boolean matched = kind == MixPlanKind.BEAT_MATCH || kind == MixPlanKind.PHRASE_MIX;
        var plan = new AutoMixPlan(kind, blendMs, cueMs, ratio, bpm, matched);
        float[] out = SharedPcmMixerEngine.renderOffline(pcmA, rA, pcmB, rB, plan, rOut, rOut * 2,
            true, bass, sweep, vduck, 1.0f, 1.0f, echo);
        var bb = ByteBuffer.allocate(out.length * 4).order(ByteOrder.LITTLE_ENDIAN);
        for (float v : out) bb.putFloat(v);
        Files.write(Path.of(a[14]), bb.array());
    }
}
""", encoding="utf-8")
    javac = jdk.replace("java.exe", "javac.exe")
    subprocess.run([javac, "-d", str(TMP), "-cp", cp, str(java_src)], cwd=str(ROOT), check=True)

    parity_rows = []
    for c in cases:
        kt_out_path = TMP / f"{c['id']}_kt.f32"
        subprocess.run([
            jdk, "-cp", f"{TMP};{cp}", "KotlinParityRunner",
            c["pcm_a"], c["pcm_b"], str(c["rate_a"]), str(c["rate_b"]), str(c["out_rate"]),
            c["kotlin_kind"], str(c["blend_ms"]), str(c["cue_ms"]), str(c["ratio"]),
            "null" if c["bpm"] is None else str(c["bpm"]),
            str(c["bass_swap"]).lower(), str(c["filter_sweep"]).lower(), str(c["echo_out"]).lower(),
            str(c["vocal_duck_db"]), str(kt_out_path)
        ], cwd=str(ROOT), check=True)

        rk = read_f32_le(kt_out_path)
        rr = read_f32_le(Path(c["out_pcm"]))
        n = min(len(rk), len(rr))
        rk_c, rr_c = rk[:n], rr[:n]
        corr = float(np.corrcoef(rk_c, rr_c)[0, 1]) if np.std(rk_c) > 1e-6 else 1.0
        mae = float(np.mean(np.abs(rk_c - rr_c)))
        rms_kt = 20.0 * float(np.log10(max(1e-7, np.sqrt(np.mean(rk_c ** 2)))))
        rms_rs = 20.0 * float(np.log10(max(1e-7, np.sqrt(np.mean(rr_c ** 2)))))
        tp_kt = 20.0 * float(np.log10(max(1e-7, np.max(np.abs(rk_c)))))
        tp_rs = 20.0 * float(np.log10(max(1e-7, np.max(np.abs(rr_c)))))
        parity_rows.append({
            "case_id": c["id"],
            "kotlin_frames": len(rk) // 2,
            "rust_frames": len(rr) // 2,
            "waveform_pearson_r": round(corr, 6),
            "mean_abs_sample_diff": round(mae, 6),
            "kotlin_rms_db": round(rms_kt, 3),
            "rust_rms_db": round(rms_rs, 3),
            "rms_delta_db": round(abs(rms_kt - rms_rs), 4),
            "kotlin_true_peak_dbtp": round(tp_kt, 3),
            "rust_true_peak_dbtp": round(tp_rs, 3),
            "within_tolerance": corr >= 0.99 and abs(rms_kt - rms_rs) <= 0.25 and tp_kt <= -0.98 and tp_rs <= -0.98,
        })

    report = {
        "benchmark": "cross_platform_kotlin_rust_parity_v1",
        "tolerance_spec": {"min_pearson_r": 0.99, "max_rms_delta_db": 0.25, "max_true_peak_dbtp": -0.98},
        "cases": parity_rows,
        "all_passed": all(r["within_tolerance"] for r in parity_rows),
    }
    out_file = ROOT / "docs" / "cross-platform-parity-report.json"
    out_file.write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report, indent=2))
    assert report["all_passed"]


if __name__ == "__main__":
    main()

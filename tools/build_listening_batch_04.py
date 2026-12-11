"""Build Production Hardening Blind Listening Batch 04 (A/B/C + Emulator Live Captures).

Preserves listening-batch-02 and listening-batch-03 completely untouched.
Uses the Production Hardened planner (`docs/android-planner-onnx-hardened.csv`) + full Kotlin DSP
(`PolyphaseResampler -> WsolaTimeStretcher +-11ms -> DynamicMixEq -> EchoOutEffect -> TruePeakLimiter`),
loudness-matched to -16 LUFS, randomized, with autosave/resume/partial export HTML UI,
and clearly separates `production_dsp_offline_render` vs `emulator_live_capture` cohorts.
"""
import argparse
import base64
import csv
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
TMP = ROOT / "target" / "mix-benchmark" / "batch04_tmp"
DEFAULT_FFMPEG = r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-analysis\imageio_ffmpeg\binaries\ffmpeg-win-x86_64-v9.0.2.exe"
JDK = Path(r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\jdk-17.0.21.1+2\bin\java.exe")
JAVAC = Path(str(JDK).replace("java.exe", "javac.exe"))


def read_csv(path: Path):
    with path.open(encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def ffmpeg_run(ffmpeg_exe: str, inp: Path, *args) -> subprocess.CompletedProcess:
    return subprocess.run(
        [ffmpeg_exe, "-nostdin", "-hide_banner", "-v", "warning", "-i", str(inp), "-map", "0:a:0", *args],
        capture_output=True, check=True,
    )


def measure(ffmpeg_exe: str, path: Path):
    p = subprocess.run(
        [ffmpeg_exe, "-nostdin", "-hide_banner", "-i", str(path), "-map", "0:a:0", "-af", "ebur128=peak=true", "-f", "null", "-"],
        capture_output=True, text=True, check=True,
    )
    summary = p.stderr.rsplit("Summary:", 1)[-1]
    lufs = float(re.search(r"I:\s*([-\d.]+) LUFS", summary).group(1))
    peak = float(re.search(r"Peak:\s*([-\d.]+) dBFS", summary).group(1))
    if not math.isfinite(peak) or lufs <= -70:
        raise ValueError(f"Unmeasurable loudness: {path}")
    return lufs, peak


def decode_tail_or_head_f32(ffmpeg_exe: str, src: Path, tail: bool, sec: float, sr: int = 48000) -> np.ndarray:
    args = [ffmpeg_exe, "-nostdin", "-v", "error"]
    if tail:
        args += ["-sseof", f"{-sec:.3f}"]
    args += ["-i", str(src), "-map", "0:a:0", "-t", f"{sec:.3f}", "-ar", str(sr), "-ac", "2", "-f", "f32le", "pipe:1"]
    p = subprocess.run(args, capture_output=True, check=True)
    return np.frombuffer(p.stdout, dtype="<f4").copy()


def write_wav_f32(path: Path, stereo: np.ndarray, sr: int = 48000):
    data = stereo.astype("<f4").tobytes()
    hdr = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(data), b"WAVE", b"fmt ", 16, 3, 2, sr, sr * 8, 8, 32, b"data", len(data))
    path.write_bytes(hdr + data)


def ensure_kotlin_runner(tmp: Path) -> str:
    tmp.mkdir(parents=True, exist_ok=True)
    cache = Path(r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\gradle-cache\caches\modules-2\files-2.1")
    stdlib = next(p for p in (cache / "org.jetbrains.kotlin/kotlin-stdlib").rglob("kotlin-stdlib-*.jar") if "sources" not in p.name and "jdk" not in p.name and "common" not in p.name)
    coro = next(p for p in (cache / "org.jetbrains.kotlinx/kotlinx-coroutines-core-jvm").rglob("kotlinx-coroutines-core-jvm-*.jar") if "sources" not in p.name)
    ser_core = next(p for p in (cache / "org.jetbrains.kotlinx/kotlinx-serialization-core-jvm").rglob("kotlinx-serialization-core-jvm-*.jar") if "sources" not in p.name)
    ser_json = next(p for p in (cache / "org.jetbrains.kotlinx/kotlinx-serialization-json-jvm").rglob("kotlinx-serialization-json-jvm-*.jar") if "sources" not in p.name)
    android_jar = Path(r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\android-sdk\platforms\android-35\android.jar")
    cp = f"android\\app\\build\\tmp\\kotlin-classes\\debug;{stdlib};{coro};{ser_core};{ser_json};{android_jar}"
    java_src = tmp / "Batch04Render.java"
    java_src.write_text("""
import com.ytmrs.lossless.player.*;
import java.nio.*;
import java.nio.file.*;
public class Batch04Render {
    static float[] readF32(String p) throws Exception {
        var b = Files.readAllBytes(Path.of(p));
        var fb = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer();
        float[] a = new float[fb.remaining()]; fb.get(a); return a;
    }
    public static void main(String[] a) throws Exception {
        float[] pcmA = readF32(a[0]);
        float[] pcmB = readF32(a[1]);
        MixPlanKind kind = MixPlanKind.valueOf(a[2]);
        int blendMs = Integer.parseInt(a[3]);
        int cueMs = Integer.parseInt(a[4]);
        float ratio = Float.parseFloat(a[5]);
        Float bpm = a[6].equals("null") ? null : Float.parseFloat(a[6]);
        boolean bass = Boolean.parseBoolean(a[7]);
        boolean sweep = Boolean.parseBoolean(a[8]);
        boolean echo = Boolean.parseBoolean(a[9]);
        float vduck = Float.parseFloat(a[10]);
        float trimA = Float.parseFloat(a[11]);
        float trimB = Float.parseFloat(a[12]);
        boolean matched = kind == MixPlanKind.BEAT_MATCH || kind == MixPlanKind.PHRASE_MIX;
        var plan = new AutoMixPlan(kind, blendMs, cueMs, ratio, bpm, matched);
        float[] out = SharedPcmMixerEngine.renderOffline(pcmA, 48000, pcmB, 48000, plan, 48000, 48000 * 3,
            true, bass, sweep, vduck, trimA, trimB, echo);
        var bb = ByteBuffer.allocate(out.length * 4).order(ByteOrder.LITTLE_ENDIAN);
        for (float v : out) bb.putFloat(v);
        Files.write(Path.of(a[13]), bb.array());
    }
}
""", encoding="utf-8")
    subprocess.run([str(JAVAC), "-d", str(tmp), "-cp", cp, str(java_src)], cwd=str(ROOT), check=True)
    return f"{tmp};{cp}"


def render_kotlin_offline(cp: str, ffmpeg_exe: str, src_a: Path, src_b: Path, out_wav: Path,
                          kind: str, blend_ms: int, cue_ms: int, ratio: float, bpm,
                          bass_swap: bool, filter_sweep: bool, echo_out: bool, vocal_duck: float,
                          trim_a: float, trim_b: float):
    fa = decode_tail_or_head_f32(ffmpeg_exe, src_a, True, 18.0, 48000)
    fb = decode_tail_or_head_f32(ffmpeg_exe, src_b, False, 18.0, 48000)
    pa = TMP / "tmp_a.f32"; pb = TMP / "tmp_b.f32"; po = TMP / "tmp_out.f32"
    pa.write_bytes(fa.astype("<f4").tobytes())
    pb.write_bytes(fb.astype("<f4").tobytes())
    subprocess.run([
        str(JDK), "-cp", cp, "Batch04Render",
        str(pa), str(pb), kind, str(blend_ms), str(cue_ms), f"{ratio:.6f}",
        "null" if bpm is None else f"{bpm:.3f}",
        str(bass_swap).lower(), str(filter_sweep).lower(), str(echo_out).lower(),
        f"{vocal_duck:.3f}", f"{trim_a:.4f}", f"{trim_b:.4f}", str(po)
    ], cwd=str(ROOT), check=True)
    arr = np.frombuffer(po.read_bytes(), dtype="<f4")
    # Reshape Nx2 stereo
    write_wav_f32(out_wav, arr, 48000)


def render_legacy_ffmpeg(ffmpeg_exe: str, src_a: Path, src_b: Path, out_flac: Path,
                         overlap_s: float, cue_s: float, ratio: float):
    fa = decode_tail_or_head_f32(ffmpeg_exe, src_a, True, 18.0, 48000)
    fb = decode_tail_or_head_f32(ffmpeg_exe, src_b, False, 18.0, 48000)
    pa = TMP / "leg_a.wav"; pb = TMP / "leg_b.wav"
    write_wav_f32(pa, fa, 48000); write_wav_f32(pb, fb, 48000)
    overlap_s = max(0.8, overlap_s)
    tempo = min(1.04, max(0.96, ratio if abs(ratio - 1.0) >= 0.002 else 1.0))
    b_chain = f"atrim=start={cue_s:.3f}:duration=9.0,asetpts=PTS-STARTPTS"
    if abs(tempo - 1.0) >= 0.002:
        b_chain += f",atempo={tempo:.6f}"
    flt = f"[0:a]atrim=start={max(0.0, len(fa)//96000 - 3.0 - overlap_s):.3f}:duration={3.0 + overlap_s:.3f},asetpts=PTS-STARTPTS[a0];[1:a]{b_chain}[b0];[a0][b0]acrossfade=d={overlap_s:.3f}:c1=qsin:c2=qsin[out]"
    subprocess.run([ffmpeg_exe, "-y", "-nostdin", "-v", "error", "-i", str(pa), "-i", str(pb),
                    "-filter_complex", flt, "-map", "[out]", "-c:a", "flac", str(out_flac)], check=True)


def loudness_trims(out_rms_str: str, in_rms_str: str):
    if out_rms_str in ("", "null") or in_rms_str in ("", "null"):
        return 1.0, 1.0
    o = float(out_rms_str); i = float(in_rms_str)
    delta = o - i
    half = max(-3.5, min(3.5, delta * 0.5))
    return float(10.0 ** (-half / 20.0)), float(10.0 ** (half / 20.0))


PAGE_B04 = """<!doctype html><html lang="vi"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Listening Batch 04 — Production Hardening (Blind Evaluation)</title><style>
body{max-width:54rem;margin:auto;padding:1.2rem;font:1rem/1.55 system-ui;background:#101216;color:#f1f3f5}
label,section{display:block;margin:1rem 0}section{padding:.9rem 1rem;border:1px solid #2b303a;border-radius:10px;background:#161920}
select,button{font:inherit;margin:.35rem .5rem .35rem 0;padding:.45rem .7rem;border-radius:6px}
.cohort{display:inline-block;padding:.2rem .55rem;border-radius:999px;background:#223042;color:#9cc4ff;font-size:.85rem}
table{border-collapse:collapse;width:100%;margin-top:1rem}th,td{border:1px solid #2f3542;padding:.45rem;text-align:left}
</style><h1>Nghe mù Batch 04 — Hybrid Smart Mix (Production Hardened)</h1>
<p>Đánh giá độc lập theo thang 1 (rất kém) đến 5 (rất tốt), với <strong>Giọng hát</strong> và <strong>Độ sạch</strong> là 5 = sạch, không chồng giọng khó chịu, không click/clipping. Các bản đã cân bằng loudness −16 LUFS và tráo ngẫu nhiên thứ tự phương án.</p>
<p id="progress" role="status"></p><main></main>
<button id="save">Ghi đánh giá cặp này</button>
<button id="json" disabled>Xuất JSON</button><button id="csv" disabled>Xuất CSV</button>
<label>Tiếp tục từ phiếu JSON đã lưu <input id="resume" type="file" accept=".json,application/json"></label>
<script>
const pairs=DATA, main=document.querySelector('main');
const batchId=BATCH_ID, storageKey='mix-listening-v4/'+batchId;
const save=document.querySelector('#save'), progress=document.querySelector('#progress');
const jsonExport=document.querySelector('#json'), csvExport=document.querySelector('#csv');
let scores=[], listener=crypto.randomUUID(), storageAvailable=true;
const fields={mos:'Tổng thể',natural:'Tự nhiên',rhythm:'Nhịp',harmony:'Hòa âm',vocals:'Giọng hát',artifacts:'Độ sạch'};
let idx=0, order, heard;
function restore(data){
 if(!Array.isArray(data)||data.length%1===1||data.length===0)throw new Error();
 const byPair=new Map();
 for(const row of data){if(row.batch_id&&row.batch_id!==batchId)throw new Error();
  if(!byPair.has(row.pair))byPair.set(row.pair,[]);byPair.get(row.pair).push(row)}
 const owner=data[0]?.listener;if(!owner)throw new Error();
 if(data.some(r=>r.listener!==owner))throw new Error();
 let completed=0;
 for(const p of pairs){const rows=byPair.get(p.pair);if(!rows)break;
  if(rows.length!==p.versions.length)throw new Error();completed++}
 scores=data.map(r=>({...r,batch_id:batchId}));listener=owner;idx=completed;
}
function persist(){try{localStorage.setItem(storageKey,JSON.stringify(scores));storageAvailable=true}catch{storageAvailable=false}}
try{const saved=localStorage.getItem(storageKey);if(saved)restore(JSON.parse(saved))}catch{storageAvailable=false}
document.querySelector('#resume').onchange=async e=>{
 const f=e.target.files[0];if(!f)return;
 try{restore(JSON.parse(await f.text()));persist();show()}catch{alert('Phiếu không khớp Batch 04.')}
 e.target.value='';
};
function el(tag,p,text){const n=document.createElement(tag);if(text)n.textContent=text;p.append(n);return n}
function choice(p,label,opts){const l=el('label',p,label+' '),s=el('select',l);for(const o of ['', ...opts])el('option',s,o);return s}
function show(){main.replaceChildren();
 progress.textContent=`Đã chấm ${idx}/${pairs.length} mẫu.`+(storageAvailable?'':' (Hãy xuất JSON để giữ tiến độ)');
 jsonExport.disabled=csvExport.disabled=idx===0;
 jsonExport.textContent=idx===pairs.length?'Xuất toàn bộ JSON':'Xuất JSON phần đã chấm';
 csvExport.textContent=idx===pairs.length?'Xuất toàn bộ CSV':'Xuất CSV phần đã chấm';
 if(idx===pairs.length){el('h2',main,'Đã hoàn thành Batch 04 — cảm ơn bạn! Xuất JSON để tổng hợp kết quả cùng Answer Key.');save.disabled=true;return}
 save.disabled=false;
 const p=pairs[idx];
 const perm=[...p.versions.keys()];
 for(let k=perm.length-1;k>0;k--){const j=crypto.getRandomValues(new Uint32Array(1))[0]%(k+1);[perm[k],perm[j]]=[perm[j],perm[k]]}
 order=perm; heard=perm.map(()=>false);
 el('h2',main,`Mẫu ${idx+1} / ${pairs.length} — ${p.pair}`);
 const badge=el('span',main,`Cohort: ${p.cohort_label} | ${p.quality} | ${p.genre}`);badge.className='cohort';
 const labels=['A','B','C'];
 order.forEach((vIdx,i)=>{
  const box=el('section',main);el('h3',box,'Phương án '+labels[i]);
  const pl=el('audio',box);pl.controls=true;pl.src='data:audio/flac;base64,'+p.versions[vIdx].audio;
  pl.onended=()=>heard[i]=true;
  pl.onplay=()=>main.querySelectorAll('audio').forEach(a=>{if(a!==pl)a.pause()});
  for(const [k,lb] of Object.entries(fields)) choice(box,lb,[1,2,3,4,5]).dataset.key=k;
 });
 choice(main,'Bạn chọn phương án nào hay nhất?',[...labels.slice(0,order.length),'Ngang nhau']).id='prefer';
}
save.onclick=()=>{
 if(heard.includes(false)||[...main.querySelectorAll('select')].some(s=>!s.value)){alert('Hãy nghe hết các phương án và chấm đủ tiêu chí.');return}
 const p=pairs[idx], pref=document.querySelector('#prefer').value, labels=['A','B','C'];
 main.querySelectorAll('section').forEach((box,i)=>{
  const v=p.versions[order[i]];
  const row={listener,batch_id:batchId,cohort:p.cohort,pair:p.pair,genre:p.genre,quality:p.quality,
   arm_slot:labels[i],variant_id:v.variant_id,preference:pref,gain_db:v.gain_db,measured_lufs:v.measured_lufs};
  box.querySelectorAll('select').forEach(s=>row[s.dataset.key]=Number(s.value));
  scores.push(row);
 });
 idx++;persist();show();
};
function download(ext,content){const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([content]));a.download=`listening-batch04-${listener}.${ext}`;a.click();setTimeout(()=>URL.revokeObjectURL(a.href),5000)}
jsonExport.onclick=()=>download('json',JSON.stringify(scores,null,2));
csvExport.onclick=()=>{const ks=Object.keys(scores[0]),q=x=>'"'+String(x).replaceAll('"','""')+'"';download('csv',[ks,...scores.map(r=>ks.map(k=>r[k]))].map(r=>r.map(q).join(',')).join('\\r\\n'))};
show();</script></html>"""


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--baseline-csv", type=Path, default=ROOT / "target/mix-benchmark/baseline.csv")
    p.add_argument("--production-csv", type=Path, default=ROOT / "docs/android-planner-onnx-hardened.csv")
    p.add_argument("--sources", type=Path, default=Path(r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-fma"))
    p.add_argument("--output", type=Path, default=ROOT / "target/mix-benchmark/listening-batch-04")
    args = p.parse_args()

    ffmpeg_exe = os.environ.get("FFMPEG", DEFAULT_FFMPEG)
    os.environ["FFMPEG"] = ffmpeg_exe
    TMP.mkdir(parents=True, exist_ok=True)
    args.output.mkdir(parents=True, exist_ok=True)

    mp3 = {r["id"].zfill(6) + ".mp3": r for r in read_csv(ROOT / "docs/fma-track-manifest.csv")}
    flac = {r["id"] + ".flac": r for r in read_csv(ROOT / "docs/house-lossless-measurements.csv")}
    tracks = mp3 | flac

    prod_rows = {(r["from"], r["to"]): r for r in read_csv(args.production_csv)}
    base_rows = {(r["from"], r["to"]): r for r in read_csv(args.baseline_csv)}

    chosen = []
    used_pairs = set()
    used_tracks = set()

    def pick(tag, pred):
        def prio(k):
            a, b = k
            both_f = (a in flac) + (b in flac)
            return (-both_f, (a in used_tracks) + (b in used_tracks), a, b)
        cands = [k for k, r in prod_rows.items() if k not in used_pairs and pred(k, r)]
        if cands:
            best = min(cands, key=prio)
            used_pairs.add(best)
            used_tracks.update(best)
            chosen.append((tag, best, prod_rows[best]))

    # 12 Offline Production Hardened Triplets
    pick("phrase_mix_meter3", lambda k, r: r["onnx_strategy"] == "PHRASE_MIX" and r.get("onnx_tail_meter") == "3")
    pick("phrase_mix_meter4_chorus", lambda k, r: r["onnx_strategy"] == "PHRASE_MIX" and r.get("onnx_section_role") == "CHORUS")
    pick("phrase_mix_intro_vocal_safe", lambda k, r: r["onnx_strategy"] == "PHRASE_MIX" and float(r.get("onnx_vocal_duck_db") or "0") < 0)
    pick("flac24_to_flac16", lambda k, r: flac.get(k[0], {}).get("bit_depth") == "24" and flac.get(k[1], {}).get("bit_depth") == "16")
    pick("flac16_to_flac24", lambda k, r: flac.get(k[0], {}).get("bit_depth") == "16" and flac.get(k[1], {}).get("bit_depth") == "24")
    pick("flac_beat_match_breakdown", lambda k, r: k[0] in flac and k[1] in flac and r["onnx_strategy"] == "BEAT_MATCH")
    pick("vocal_protection_beatmatch", lambda k, r: r["onnx_strategy"] == "BEAT_MATCH" and float(r.get("onnx_vocal_duck_db") or "0") <= -1.5)
    pick("echo_out_adaptive", lambda k, r: "ECHO_OUT" in r.get("onnx_technique_profile", "") and r["onnx_strategy"] == "ADAPTIVE_FADE")
    pick("dense_short_equal_power", lambda k, r: r["onnx_strategy"] == "SHORT_EQUAL_POWER_FALLBACK")
    pick("golden_pilot", lambda k, r: k == ("082834.mp3", "113927.mp3"))
    pick("reverse_pilot", lambda k, r: k == ("113927.mp3", "082834.mp3"))
    pick("cross_genre_lossless_lossy", lambda k, r: k[0] in flac and k[1] in mp3 and tracks[k[0]]["genre"] != tracks[k[1]]["genre"])

    cp = ensure_kotlin_runner(TMP)
    cases = []
    answer_key = []

    def encode_normalized(arm_specs, lufs_floor=-16.0):
        stats = [measure(ffmpeg_exe, p_file) for _, _, _, p_file in arm_specs]
        target_lufs = min(lufs_floor, *(l + min(0.0, -1.1 - pk) for l, pk in stats))
        vers = []; meta = []
        for idx_v, ((v_id, arm_name, strat_name, p_file), (lufs, peak)) in enumerate(zip(arm_specs, stats)):
            gain = target_lufs - lufs
            flac_bytes = ffmpeg_run(ffmpeg_exe, p_file, "-af", f"volume={gain}dB", "-c:a", "flac", "-f", "flac", "pipe:1").stdout
            vers.append({
                "variant_id": f"v{idx_v+1}", "gain_db": round(gain, 3),
                "measured_lufs": round(lufs, 3), "source_dbtp": round(peak, 3),
                "audio": base64.b64encode(flac_bytes).decode()
            })
            meta.append({
                "variant_id": f"v{idx_v+1}", "arm": arm_name, "strategy": strat_name,
                "file": p_file.name, "measured_lufs": round(lufs, 3), "source_dbtp": round(peak, 3), "gain_db": round(gain, 3)
            })
        return target_lufs, vers, meta

    for idx, (tag, (a, b), prow) in enumerate(chosen, 1):
        brow = base_rows[(a, b)]
        sa, sb = tracks[a], tracks[b]
        genre = f"{sa['genre']} -> {sb['genre']}"
        quality = " -> ".join(f"FLAC {tracks[x]['bit_depth']}-bit/{tracks[x]['sample_rate_hz']}Hz" if x in flac else "MP3 320k" for x in (a, b))
        pair_id = f"{Path(a).stem}-{Path(b).stem}"

        wav_fixed = args.output / f"{idx:02d}-fixed.wav"
        render_kotlin_offline(cp, ffmpeg_exe, args.sources / a, args.sources / b, wav_fixed,
                              "CROSSFADE", 4000, 0, 1.0, None, False, False, False, 0.0, 1.0, 1.0)

        wav_legacy = args.output / f"{idx:02d}-legacy.flac"
        render_legacy_ffmpeg(ffmpeg_exe, args.sources / a, args.sources / b, wav_legacy,
                             float(brow["overlap_ms"]) / 1000.0, float(brow["entry_ms"]) / 1000.0, float(brow["stretch_ratio"]))

        wav_prod = args.output / f"{idx:02d}-prod.wav"
        p_kind = prow["onnx_strategy"]
        blend_ms = int(float(prow.get("onnx_overlap_ms") or "4000"))
        cue_ms = int(float(prow.get("onnx_entry_ms") or "0"))
        ratio = float(prow.get("onnx_stretch_ratio") or "1.0")
        bpm_b = float(prow["head_bpm"]) if prow.get("head_bpm") not in ("", "null", None) else None
        tech = prow.get("onnx_technique_profile", "")
        bass = ("BASS_SWAP" in tech) or (p_kind in ("BEAT_MATCH", "PHRASE_MIX", "CROSSFADE"))
        sweep = ("FILTER_SWEEP" in tech) or (p_kind == "PHRASE_MIX")
        echo = "ECHO_OUT" in tech
        vduck = float(prow.get("onnx_vocal_duck_db") or "0")
        trim_a, trim_b = loudness_trims(prow.get("outgoing_rms_db", ""), prow.get("incoming_rms_db", ""))

        render_kotlin_offline(cp, ffmpeg_exe, args.sources / a, args.sources / b, wav_prod,
                              p_kind, blend_ms, cue_ms, ratio, bpm_b, bass, sweep, echo, vduck, trim_a, trim_b)

        arm_specs = [
            ("v1", "fixed_crossfade_4s", "CROSSFADE_4S", wav_fixed),
            ("v2", "legacy_hybrid_ffmpeg", brow["strategy"], wav_legacy),
            ("v3", "production_hardened_shared_mixer", f"{p_kind}[{tech or 'STD'}]", wav_prod),
        ]
        target_lufs, vers, meta = encode_normalized(arm_specs, lufs_floor=-16.0)
        cases.append({
            "pair": pair_id, "cohort": "production_dsp_offline_render",
            "cohort_label": "Production DSP Offline Render (48kHz SharedPcmMixer)",
            "genre": genre, "quality": quality, "versions": vers,
        })
        answer_key.append({
            "index": idx, "tag": tag, "cohort": "production_dsp_offline_render", "pair": pair_id,
            "from": a, "to": b, "genre": genre, "quality": quality,
            "target_lufs": round(target_lufs, 3), "arms": meta,
        })
        print(f"Batch 04 [{idx}/14] {tag}: {pair_id} ({p_kind}, cue={cue_ms}ms, overlap={blend_ms}ms, tech={tech})", flush=True)

    # 2 Emulator Live Capture items from real `AudioPlaybackCapture` recordings (clearly labeled!)
    live_specs = [
        ("emulator_live_real_music", "Real Music Live Capture (Mix Test Pipeline)", "FMA House/Electronic",
         "Android Emulator AudioPlaybackCapture 48kHz",
         ROOT / "target/mix-benchmark/shared-emulator-real.wav", (12.0, 22.0),
         ROOT / "target/mix-benchmark/emulator-headroom-final.wav", (12.0, 22.0),
         "production_shared_mixer_live_capture", "dual_clock_legacy_capture"),
        ("emulator_live_120_124_markers", "120/124 BPM Marker Live Capture (Beat Match 3.2ms p95)", "Calibration 120->124 BPM",
         "Android Emulator AudioPlaybackCapture 48kHz",
         ROOT / "target/mix-benchmark/shared-emulator-markers.wav", (4.0, 14.0),
         ROOT / "target/mix-benchmark/emulator-markers.wav", (4.0, 14.0),
         "production_shared_mixer_marker_2.3ms", "baseline_dual_clock_marker_215ms"),
    ]
    for l_idx, (pair_id, genre, _gshort, quality, p_new, w_new, p_old, w_old, label_new, label_old) in enumerate(live_specs, len(cases) + 1):
        if not (p_new.is_file() and p_old.is_file()):
            continue
        clip_new = args.output / f"{l_idx:02d}-live-new.wav"
        clip_old = args.output / f"{l_idx:02d}-live-old.wav"
        subprocess.run([ffmpeg_exe, "-y", "-nostdin", "-v", "error", "-ss", f"{w_new[0]}", "-to", f"{w_new[1]}", "-i", str(p_new), str(clip_new)], check=True)
        subprocess.run([ffmpeg_exe, "-y", "-nostdin", "-v", "error", "-ss", f"{w_old[0]}", "-to", f"{w_old[1]}", "-i", str(p_old), str(clip_old)], check=True)
        arm_specs = [
            ("v1", label_old, label_old, clip_old),
            ("v2", label_new, label_new, clip_new),
        ]
        target_lufs, vers, meta = encode_normalized(arm_specs, lufs_floor=-16.0)
        cases.append({
            "pair": pair_id, "cohort": "emulator_live_capture",
            "cohort_label": "Emulator Live Capture (Android AudioPlaybackCapture)",
            "genre": genre, "quality": quality, "versions": vers,
        })
        answer_key.append({
            "index": l_idx, "tag": pair_id, "cohort": "emulator_live_capture", "pair": pair_id,
            "from": p_old.name, "to": p_new.name, "genre": genre, "quality": quality,
            "target_lufs": round(target_lufs, 3), "arms": meta,
        })
        print(f"Batch 04 [{l_idx}/14] emulator_live_capture: {pair_id}", flush=True)

    manifest = [{
        "pair": c["pair"], "cohort": c["cohort"],
        "versions": [{"variant_id": v["variant_id"], "sha256": hashlib.sha256(v["audio"].encode()).hexdigest()} for v in c["versions"]]
    } for c in cases]
    batch_id = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()

    (args.output / "manifest.json").write_text(json.dumps({"batch_id": batch_id, "items": manifest}, indent=2), encoding="utf-8")
    (args.output / "answer-key.json").write_text(json.dumps({
        "status": "PENDING_HUMAN_VALIDATION",
        "batch_id": batch_id,
        "physical_device_capture": "PENDING_DEVICE_VALIDATION",
        "cases": answer_key,
    }, indent=2), encoding="utf-8")
    html = PAGE_B04.replace("BATCH_ID", json.dumps(batch_id), 1).replace(
        "DATA", json.dumps(cases, ensure_ascii=True).replace("<", "\\u003c"), 1
    )
    (args.output / "listening.html").write_text(html, encoding="utf-8")
    print("BATCH_04_READY", batch_id, f"items={len(cases)}")


if __name__ == "__main__":
    main()

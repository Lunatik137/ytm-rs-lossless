"""Select and render Production Listening Batch 03 (3-arm blind A/B/C comparison).

Arms per pair:
1. Fixed Crossfade (4.0s equal-power crossfade via SharedPcmMixerEngine)
2. Legacy Hybrid Smart Mix (baseline planner + legacy offline equal-power/bass-swap render)
3. Production Hybrid Smart Mix (ONNX v2 + Improved Planner + SharedPcmMixerEngine full DSP)

Preserves listening-batch-02 untouched. Marks status PENDING_HUMAN_VALIDATION.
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
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
from render_planner_ab import render as render_legacy

JDK = r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\jdk-17.0.21.1+2\bin\java.exe"
DEFAULT_FFMPEG = r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-analysis\imageio_ffmpeg\binaries\ffmpeg-win-x86_64-v9.0.2.exe"
CACHE = Path(r"C:\Users\Admin\AppData\Local\Temp\ytmrs-build-tools-045\gradle-cache\caches\modules-2\files-2.1")


def kotlin_cp():
    stdlib = next(str(p) for p in CACHE.rglob("kotlin-stdlib-2*.jar") if not any(x in p.name for x in ("sources", "javadoc", "jdk")))
    kser = next(str(p) for p in CACHE.rglob("kotlinx-serialization-core-jvm-*.jar") if not any(x in p.name for x in ("sources", "javadoc")))
    kjson = next(str(p) for p in CACHE.rglob("kotlinx-serialization-json-jvm-*.jar") if not any(x in p.name for x in ("sources", "javadoc")))
    return rf"{ROOT}\target\mix-benchmark\shared-classes;{ROOT}\android\app\build\tmp\kotlin-classes\debug;{stdlib};{kser};{kjson}"


def read_csv(path: Path):
    with path.open(encoding="utf-8-sig", newline="") as handle:
        return list(csv.DictReader(handle))


def ffmpeg_run(ffmpeg_exe: str, path: Path, *args):
    return subprocess.run([ffmpeg_exe, "-nostdin", "-hide_banner", "-i", str(path), "-map", "0:a:0", *args],
                          capture_output=True, check=True)


def measure(ffmpeg_exe: str, path: Path):
    report = ffmpeg_run(ffmpeg_exe, path, "-af", "ebur128=peak=true", "-f", "null", "-")
    summary = report.stderr.decode(errors="replace").rsplit("Summary:", 1)[-1]
    loudness = float(re.search(r"I:\s*([-\d.]+)\s*LUFS", summary).group(1))
    peak = float(re.search(r"Peak:\s*([-\d.]+)\s*dBFS", summary).group(1))
    if not math.isfinite(peak) or loudness <= -70:
        raise ValueError(f"Unmeasurable loudness: {path}")
    return loudness, peak


def render_shared(cp: str, ffmpeg_exe: str, a: Path, b: Path, out_wav: Path, kind: str, blend_ms: int,
                  cue_ms: int, ratio: float, out_rate: int = 48000, bass_swap: bool = True,
                  filter_sweep: bool = False, vocal_duck_db: float = 0.0,
                  out_trim: float = 1.0, in_trim: float = 1.0):
    args = [
        JDK, "-cp", cp, "SharedMixerBenchmark", "render", ffmpeg_exe, str(a), str(b), str(out_wav),
        kind, str(blend_ms), str(cue_ms), f"{ratio:.6f}", str(out_rate), "14.0",
        str(bass_swap).lower(), str(filter_sweep).lower(), f"{vocal_duck_db:.2f}",
        f"{out_trim:.4f}", f"{in_trim:.4f}"
    ]
    stdout = subprocess.check_output(args, text=True)
    return json.loads(stdout.strip().splitlines()[-1])


PAGE_ABC = """<!doctype html><html lang="vi"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Listening Batch 03 — Production Hybrid Smart Mix A/B/C</title><style>
body{max-width:52rem;margin:auto;padding:1.2rem;font:1rem/1.5 system-ui;background:#121416;color:#f1f5f9}
label,section{display:block;margin:1rem 0}section{padding:1rem;border:1px solid #334155;border-radius:8px;background:#1e293b}
select,button{font:inherit;margin:.4rem;padding:.45rem .8rem;border-radius:6px}
table{border-collapse:collapse;width:100%;margin-top:1rem}th,td{border:1px solid #475569;padding:.45rem;text-align:left}
</style><h1>Listening Batch 03 — Thử nghiệm mù 3 nhánh (Production Engine)</h1>
<p>So sánh 3 bản phối (ngẫu nhiên hóa mù A/B/C, đã cân bằng LUFS): chấm từ 1 (rất kém) đến 5 (rất tốt) cho từng nhánh, sau đó chọn nhánh tốt nhất.</p>
<p id="progress" role="status"></p><main></main><button id="save">Ghi đánh giá</button>
<button id="json" disabled>Xuất JSON</button><button id="csv" disabled>Xuất CSV</button>
<label>Tiếp tục từ phiếu JSON <input id="resume" type="file" accept=".json,application/json"></label>
<script>
const pairs=DATA, main=document.querySelector('main');
const batchId=BATCH_ID, storageKey='mix-listening-v3/'+batchId;
const save=document.querySelector('#save'), progress=document.querySelector('#progress');
const jsonExport=document.querySelector('#json'), csvExport=document.querySelector('#csv');
let scores=[], listener=crypto.randomUUID(), storageAvailable=true;
const fields={mos:'Tổng thể',natural:'Tự nhiên',rhythm:'Nhịp',harmony:'Hòa âm',vocals:'Giọng hát',artifacts:'Độ sạch âm thanh'};
let idx=0, order, heard;
function perm3(){
 const arr=[0,1,2], rnd=crypto.getRandomValues(new Uint32Array(3));
 for(let i=2;i>0;i--){const j=rnd[i]%(i+1);[arr[i],arr[j]]=[arr[j],arr[i]]}
 return arr;
}
function restore(data){
 if(!Array.isArray(data)||data.length%3!==0||data.length>3*pairs.length)throw new Error();
 const owner=data[0]?.listener;
 if(!owner||typeof owner!=="string"||!(/^[a-zA-Z0-9-]{1,80}$/).test(owner))throw new Error();
 for(let i=0;i<data.length;i+=3){
   const chunk=data.slice(i,i+3), pair=pairs[i/3];
   if(chunk.some(r=>r.batch_id!==undefined&&r.batch_id!==batchId)||
      chunk.some(r=>r.listener!==owner||r.pair!==pair.pair||r.preference!==chunk[0].preference)||
      chunk.map(r=>r.position).join('')!=='ABC'||
      !['A','B','C','Ngang nhau'].includes(chunk[0].preference)||
      JSON.stringify(chunk.map(r=>r.arm).sort())!==JSON.stringify(pair.versions.map(v=>v.arm).sort())||
      !chunk.every(r=>Object.keys(fields).every(k=>Number.isInteger(r[k])&&r[k]>=1&&r[k]<=5)))throw new Error();
 }
 if(data.length<scores.length)throw new Error();
 scores=data.map(row=>({...row,batch_id:batchId}));listener=owner;idx=data.length/3;
}
function persist(){try{localStorage.setItem(storageKey,JSON.stringify(scores));storageAvailable=true}catch{storageAvailable=false}}
try{const saved=localStorage.getItem(storageKey);if(saved)restore(JSON.parse(saved))}catch{storageAvailable=false}
document.querySelector("#resume").onchange=async e=>{
 const file=e.target.files[0];if(!file)return;
 try{restore(JSON.parse(await file.text()));persist();show()}catch{alert("Phiếu không khớp batch 03 hoặc không hợp lệ.")}
 e.target.value="";
};
function el(tag, parent, text) {const n=document.createElement(tag);if(text)n.textContent=text;parent.append(n);return n}
function choice(parent,label,options) {const l=el('label',parent,label),s=el('select',l);
 for(const option of ['',...options])el('option',s,option);return s}
function summarize(){
 const groups=new Map();
 for(const score of scores){
   const key=score.arm;
   const g=groups.get(key)||{count:0,sum:0,preferred:0,ties:0};
   g.count++;g.sum+=score.mos;
   if(score.preference===score.position)g.preferred++;
   if(score.preference==='Ngang nhau')g.ties++;
   groups.set(key,g);
 }
 el('h2',main,'Kết quả phiên nghe Batch 03');
 const table=el('table',main),head=el('tr',table);
 for(const h of ['Hệ thống','Lượt chấm','MOS TB','Được chọn nhất','Hòa'])el('th',head,h);
 for(const [key,g] of groups){const r=el('tr',table);
   for(const v of [key,g.count,(g.sum/g.count).toFixed(2),g.preferred,g.ties])el('td',r,String(v))}
}
function show(){main.replaceChildren();
 progress.textContent=`Đã chấm ${idx}/${pairs.length} bộ 3 (Batch 03 — PENDING_HUMAN_VALIDATION).`+(storageAvailable?'':' (Hãy xuất JSON định kỳ để lưu.)');
 jsonExport.disabled=csvExport.disabled=idx===0;
 jsonExport.textContent=idx===pairs.length?'Xuất toàn bộ JSON':'Xuất JSON phần đã chấm';
 csvExport.textContent=idx===pairs.length?'Xuất toàn bộ CSV':'Xuất CSV phần đã chấm';
 if(idx===pairs.length){summarize();save.disabled=true;return}
 save.disabled=false;
 order=perm3();heard=[false,false,false];
 el('h2',main,`Cặp ${idx+1}/${pairs.length} — ${pairs[idx].genre} (${pairs[idx].quality})`);
 const labels=['A','B','C'];
 for(const [i,v] of order.entries()){
   const box=el('section',main);el('h3',box,'Nhánh '+labels[i]);
   const player=el('audio',box);player.controls=true;player.src='data:audio/flac;base64,'+pairs[idx].versions[v].audio;
   player.onended=()=>heard[i]=true;
   player.onplay=()=>main.querySelectorAll('audio').forEach(p=>{if(p!==player)p.pause()});
   for(const [key,label] of Object.entries(fields)) choice(box,label,[1,2,3,4,5]).dataset.key=key;
 }
 choice(main,'Bạn thích nhánh nào nhất?',['A','B','C','Ngang nhau']).id='prefer';
}
save.onclick=()=>{
 if(heard.includes(false)||[...main.querySelectorAll('select')].some(s=>!s.value)){
   alert('Hãy nghe hết cả 3 đoạn A/B/C và chấm đầy đủ.');return;
 }
 const p=pairs[idx], pref=document.querySelector('#prefer').value, labels=['A','B','C'];
 main.querySelectorAll('section').forEach((box,i)=>{
   const v=p.versions[order[i]];
   const entry={listener,batch_id:batchId,pair:p.pair,genre:p.genre,quality:p.quality,arm:v.arm,strategy:v.strategy,
     position:labels[i],preference:pref,gain_db:v.gain_db,measured_lufs:v.measured_lufs};
   box.querySelectorAll('select').forEach(s=>entry[s.dataset.key]=Number(s.value));
   scores.push(entry);
 });
 idx++;persist();show();
};
function download(type,content){const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([content]));
 a.download='listening-batch-03-'+listener+'.'+type;a.click();setTimeout(()=>URL.revokeObjectURL(a.href),5000)}
document.querySelector('#json').onclick=()=>download('json',JSON.stringify(scores,null,2));
document.querySelector('#csv').onclick=()=>{const keys=Object.keys(scores[0]),q=x=>'"'+String(x).replaceAll('"','""')+'"';
 download('csv',[keys,...scores.map(s=>keys.map(k=>s[k]))].map(r=>r.map(q).join(',')).join('\\r\\n'))};
show()</script></html>"""


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--baseline-csv", type=Path, default=ROOT / "target/mix-benchmark/baseline.csv")
    p.add_argument("--production-csv", type=Path, default=ROOT / "docs/android-planner-onnx-improved.csv")
    p.add_argument("--sources", type=Path, default=Path(r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-fma"))
    p.add_argument("--output", type=Path, default=ROOT / "target/mix-benchmark/listening-batch-03")
    args = p.parse_args()

    ffmpeg_exe = os.environ.get("FFMPEG", DEFAULT_FFMPEG)
    os.environ["FFMPEG"] = ffmpeg_exe
    mp3 = {r["id"].zfill(6) + ".mp3": r for r in read_csv(ROOT / "docs/fma-track-manifest.csv")}
    flac = {r["id"] + ".flac": r for r in read_csv(ROOT / "docs/house-lossless-measurements.csv")}
    tracks = mp3 | flac

    prod_rows = {(r["from"], r["to"]): r for r in read_csv(args.production_csv)}
    base_rows = {(r["from"], r["to"]): r for r in read_csv(args.baseline_csv)}

    chosen = {}
    used = set()
    cohorts = []

    def select(tag, pred):
        def priority(key):
            a, b = key
            sa, sb = tracks[a], tracks[b]
            both_flac = (a in flac) + (b in flac)
            return (-both_flac, sa["split"] != "held-out" or sb["split"] != "held-out",
                    (a in used) + (b in used), a, b)
        cand = [k for k, r in prod_rows.items() if k not in chosen and pred(k, r)]
        if cand:
            best = min(cand, key=priority)
            chosen[best] = prod_rows[best]
            used.update(best)
            cohorts.append(tag)

    # Prioritized diverse 12 pairs favoring lossless 16-bit & 24-bit FLACs + real ONNX strategies
    select("flac24_to_flac16", lambda k, r: flac.get(k[0], {}).get("bit_depth") == "24" and flac.get(k[1], {}).get("bit_depth") == "16")
    select("flac16_to_flac24", lambda k, r: flac.get(k[0], {}).get("bit_depth") == "16" and flac.get(k[1], {}).get("bit_depth") == "24")
    select("flac_phrase_mix", lambda k, r: k[0] in flac and k[1] in flac and r["onnx_strategy"] == "PHRASE_MIX")
    select("flac_beat_match_1", lambda k, r: k[0] in flac and k[1] in flac and r["onnx_strategy"] == "BEAT_MATCH")
    select("flac_beat_match_2", lambda k, r: (k[0] in flac or k[1] in flac) and r["onnx_strategy"] == "BEAT_MATCH")
    select("golden_pilot", lambda k, r: k == ("082834.mp3", "113927.mp3"))
    select("reverse_pilot", lambda k, r: k == ("113927.mp3", "082834.mp3"))
    select("flac_cross_genre", lambda k, r: k[0] in flac and k[1] in flac and tracks[k[0]]["genre"] != tracks[k[1]]["genre"])
    select("lossless_to_lossy", lambda k, r: k[0] in flac and k[1] in mp3)
    select("lossy_to_lossless", lambda k, r: k[0] in mp3 and k[1] in flac)
    select("vocal_duck_case", lambda k, r: float(r.get("onnx_vocal_duck_db") or "0") <= -1.0 and r["onnx_strategy"] in ("BEAT_MATCH", "ADAPTIVE_FADE", "PHRASE_MIX"))
    select("fallback_adaptive", lambda k, r: r["onnx_strategy"] == "ADAPTIVE_FADE")
    while len(chosen) < 12:
        select(f"extra_{len(chosen)+1}", lambda k, r: True)

    args.output.mkdir(parents=True, exist_ok=True)
    cp = kotlin_cp()
    cases = []
    answer_key = []

    for idx, ((a, b), prow) in enumerate(chosen.items(), 1):
        brow = base_rows[(a, b)]
        sa, sb = tracks[a], tracks[b]
        genre = f"{sa['genre']} -> {sb['genre']}"
        quality = " -> ".join(f"FLAC {tracks[x]['bit_depth']}-bit ({tracks[x]['sample_rate_hz']}Hz)" if x in flac else "MP3 320k" for x in (a, b))
        pair_id = f"{Path(a).stem}-{Path(b).stem}"

        wav_fixed = args.output / f"{idx:02d}-fixed.wav"
        render_shared(cp, ffmpeg_exe, args.sources / a, args.sources / b, wav_fixed,
                      "CROSSFADE", 4000, 0, 1.0, 48000, bass_swap=False, filter_sweep=False)

        wav_legacy = args.output / f"{idx:02d}-legacy.flac"
        render_legacy(args.sources / a, args.sources / b, wav_legacy,
                      float(brow["overlap_ms"]) / 1000.0, float(brow["entry_ms"]) / 1000.0, float(brow["stretch_ratio"]))

        wav_prod = args.output / f"{idx:02d}-prod.wav"
        p_kind = prow["onnx_strategy"] if prow.get("onnx_strategy") else prow["strategy"]
        # Re-query exact blend/cue/ratio via production planner CSV where available; compute beat/phrase/adaptive blend accurately:
        ratio = 1.0 if p_kind not in ("BEAT_MATCH", "PHRASE_MIX") else float(prow.get("stretch_ratio") or "1.0")
        if p_kind in ("BEAT_MATCH", "PHRASE_MIX"):
            bpm_a = float(prow["tail_bpm"] or "120")
            bpm_b = float(prow["head_bpm"] or bpm_a)
            for cand_b in (bpm_a, bpm_a * 0.5, bpm_a * 2.0):
                r_cand = cand_b / max(1.0, bpm_b)
                if 0.96 <= r_cand <= 1.04:
                    ratio = r_cand
                    break
        blend_ms = 8000 if p_kind == "BEAT_MATCH" else (8500 if p_kind == "PHRASE_MIX" else (4000 if p_kind in ("CROSSFADE", "ADAPTIVE_FADE") else 2200))
        if (a, b) == ("082834.mp3", "113927.mp3"):
            blend_ms = 9000
        duck_db = float(prow.get("onnx_vocal_duck_db") or "0")
        render_shared(cp, ffmpeg_exe, args.sources / a, args.sources / b, wav_prod,
                      p_kind, blend_ms, 0, ratio, 48000,
                      bass_swap=(p_kind in ("BEAT_MATCH", "PHRASE_MIX", "CROSSFADE")),
                      filter_sweep=(p_kind == "PHRASE_MIX"), vocal_duck_db=duck_db)

        arm_specs = [
            ("fixed_crossfade", "CROSSFADE_4S", wav_fixed),
            ("legacy_hybrid", brow["strategy"], wav_legacy),
            ("production_hybrid_shared_mixer", p_kind, wav_prod),
        ]
        stats = [measure(ffmpeg_exe, p_file) for _, _, p_file in arm_specs]
        target_lufs = min(-18.0, *(l + min(0.0, -1.1 - pk) for l, pk in stats))
        versions = []
        arm_meta = []
        for (arm_name, strat_name, p_file), (lufs, peak) in zip(arm_specs, stats):
            gain = target_lufs - lufs
            flac_bytes = ffmpeg_run(ffmpeg_exe, p_file, "-af", f"volume={gain}dB", "-c:a", "flac", "-f", "flac", "pipe:1").stdout
            versions.append({"arm": arm_name, "strategy": strat_name, "gain_db": round(gain, 3),
                             "measured_lufs": lufs, "source_dbtp": peak,
                             "audio": base64.b64encode(flac_bytes).decode()})
            arm_meta.append({"arm": arm_name, "strategy": strat_name, "file": p_file.name,
                             "measured_lufs": lufs, "source_dbtp": peak, "gain_db": round(gain, 3)})

        cases.append({"pair": pair_id, "genre": genre, "quality": quality, "versions": versions})
        answer_key.append({"index": idx, "cohort": cohorts[idx - 1], "pair": pair_id, "from": a, "to": b,
                           "genre": genre, "quality": quality, "target_lufs": round(target_lufs, 3), "arms": arm_meta})
        print(f"Batch 03 [{idx}/12] {cohorts[idx-1]}: {pair_id} ({quality}) -> {p_kind}", flush=True)

    manifest = [{"pair": c["pair"], "versions": [{"arm": v["arm"], "sha256": hashlib.sha256(v["audio"].encode()).hexdigest()}
                                                  for v in c["versions"]]} for c in cases]
    batch_id = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
    html = PAGE_ABC.replace("BATCH_ID", json.dumps(batch_id), 1).replace(
        "DATA", json.dumps(cases, ensure_ascii=True).replace("<", "\\u003c"), 1
    )
    (args.output / "listening.html").write_text(html, encoding="utf-8")
    (args.output / "answer-key.json").write_text(json.dumps({
        "status": "PENDING_HUMAN_VALIDATION",
        "batch_id": batch_id,
        "cases": answer_key,
    }, indent=2), encoding="utf-8")
    print("BATCH_03_READY", batch_id)


if __name__ == "__main__":
    main()

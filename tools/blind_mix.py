"""Create an offline listening session from two actual renders of each transition.

Usage: python tools/blind_mix.py pairs.csv session.html
CSV columns: pair,genre,quality,strategy_a,file_a,strategy_b,file_b.
Paths are relative to the CSV. Requires FFmpeg with ebur128.
"""
import argparse
import base64
import csv
import hashlib
import json
import math
import os
import re
import subprocess
from pathlib import Path


def ffmpeg(path, *args):
    return subprocess.run([os.environ.get("FFMPEG", "ffmpeg"), "-nostdin", "-hide_banner", "-i", str(path),
                           "-map", "0:a:0", *args], capture_output=True, check=True)


def measure(path):
    report = ffmpeg(path, "-af", "ebur128=peak=true", "-f", "null", "-")
    summary = report.stderr.decode(errors="replace").rsplit("Summary:", 1)[-1]
    loudness = float(re.search(r"I:\s*([-\d.]+) LUFS", summary)[1])
    peak = float(re.search(r"Peak:\s*([-\d.]+) dBFS", summary)[1])
    if not math.isfinite(peak) or loudness <= -70:
        raise ValueError(f"Unmeasurable programme loudness: {path}")
    return loudness, peak


def prepare(row, root):
    paths = [root / row[f"file_{side}"] for side in "ab"]
    stats = [measure(path) for path in paths]
    target = min(-18, *(loudness + min(0, -1.1 - peak) for loudness, peak in stats))
    versions = []
    for side, path, (loudness, peak) in zip("ab", paths, stats):
        gain = target - loudness
        data = ffmpeg(path, "-af", f"volume={gain}dB", "-c:a", "flac",
                      "-f", "flac", "pipe:1").stdout
        versions.append(dict(strategy=row[f"strategy_{side}"], gain_db=gain,
                             measured_lufs=loudness, source_dbtp=peak,
                             audio=base64.b64encode(data).decode()))
    return dict(pair=row["pair"], genre=row["genre"], quality=row["quality"],
                attribution=row.get("attribution", ""), versions=versions)


PAGE = """<!doctype html><html lang="vi"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Nghe thử chuyển bài</title><style>
body{max-width:48rem;margin:auto;padding:1rem;font:1rem/1.5 system-ui;background:#121416;color:white}
label,section{display:block;margin:1rem 0}select,button{font:inherit;margin:.4rem;padding:.4rem}
</style><h1>Nghe thử chuyển bài</h1><p>Nghe cả hai đoạn, có thể nghe lại.
Chấm từ 1 (rất kém) đến 5 (rất tốt). Với giọng hát và tạp âm, 5 là sạch và rõ.</p>
<p id="progress" role="status"></p><main></main><button id="save">Ghi đánh giá</button>
<button id="json" disabled>Xuất JSON</button><button id="csv" disabled>Xuất CSV</button>
<label>Tiếp tục từ phiếu JSON <input id="resume" type="file" accept=".json,application/json"></label>
<script>
const pairs=DATA, main=document.querySelector('main');
const batchId=BATCH_ID, storageKey='mix-listening-v2/'+batchId;
const save=document.querySelector('#save'), progress=document.querySelector('#progress');
const jsonExport=document.querySelector('#json'), csvExport=document.querySelector('#csv');
let scores=[], listener=crypto.randomUUID(), storageAvailable=true;
const fields={mos:'Tổng thể',natural:'Tự nhiên',rhythm:'Nhịp',harmony:'Hòa âm',vocals:'Giọng hát',artifacts:'Độ sạch âm thanh'};
let idx=0, order, heard;
function restore(data){
 if(!Array.isArray(data)||data.length%2!==0||data.length>2*pairs.length)throw new Error();
 const owner=data[0]?.listener;
 if(!owner||typeof owner!=="string"||!(/^[a-zA-Z0-9-]{1,80}$/).test(owner))throw new Error();
 for(let i=0;i<data.length;i+=2){
   const [a,b]=[data[i],data[i+1]],pair=pairs[i/2];
   if([a,b].some(row=>row.batch_id!==undefined&&row.batch_id!==batchId)||
      a.listener!==owner||b.listener!==owner||a.pair!==pair.pair||b.pair!==pair.pair||a.position!=="A"||b.position!=="B"||a.preference!==b.preference||
      !["A","B","Ngang nhau"].includes(a.preference)||
      JSON.stringify([a.strategy,b.strategy].sort())!==JSON.stringify(pair.versions.map(v=>v.strategy).sort())||
      ![a,b].every(r=>Object.keys(fields).every(k=>Number.isInteger(r[k])&&r[k]>=1&&r[k]<=5)))throw new Error();
 }
 if(data.length<scores.length)throw new Error();
 if(!scores.every((r,i)=>r.listener===data[i].listener&&r.position===data[i].position&&r.strategy===data[i].strategy&&r.preference===data[i].preference&&Object.keys(fields).every(k=>r[k]===data[i][k])))throw new Error();
 scores=data.map(row=>({...row,batch_id:batchId}));listener=owner;idx=data.length/2;
}
function persist(){try{localStorage.setItem(storageKey,JSON.stringify(scores));storageAvailable=true}catch{storageAvailable=false}}
try{const saved=localStorage.getItem(storageKey);if(saved)restore(JSON.parse(saved))}catch{storageAvailable=false}
document.querySelector("#resume").onchange=async e=>{
 const file=e.target.files[0];if(!file)return;
 try{restore(JSON.parse(await file.text()));persist();show()}catch{alert("Phiếu không khớp batch hoặc sẽ ghi đè đánh giá đã lưu.")}
 e.target.value="";
};
function el(tag, parent, text) {const n=document.createElement(tag);if(text)n.textContent=text;parent.append(n);return n}
function choice(parent,label,options) {const l=el('label',parent,label),s=el('select',l);
 for(const option of ['',...options])el('option',s,option);return s}
function summarize(){
 const groups=new Map();
 for(const score of scores){
   const key=JSON.stringify([score.genre,score.quality,score.strategy]);
   const group=groups.get(key)||{count:0,sum:0,preferred:0,ties:0};
   group.count++;group.sum+=score.mos;
   if(score.preference===score.position)group.preferred++;
   if(score.preference==='Ngang nhau')group.ties++;
   groups.set(key,group)
 }
 el('h2',main,'Kết quả phiên nghe');
 const table=el('table',main),head=el('tr',table);
 for(const h of ['Thể loại','Nguồn','Cách phối','Lượt chấm','MOS','Ưa thích','Hòa'])el('th',head,h);
 for(const [key,g] of groups){const r=el('tr',table);
   for(const v of [...JSON.parse(key),g.count,(g.sum/g.count).toFixed(2),g.preferred,g.ties])el('td',r,String(v))}
 for(const p of pairs){if(p.attribution)el('p',main,p.attribution)}
}
function show(){main.replaceChildren();
 progress.textContent=`Đã chấm ${idx}/${pairs.length} cặp.`+(storageAvailable?'':' Trình duyệt chưa lưu cục bộ. Hãy xuất JSON để tiếp tục lần sau.');
 jsonExport.disabled=csvExport.disabled=idx===0;
 jsonExport.textContent=idx===pairs.length?'Xuất toàn bộ JSON':'Xuất JSON phần đã chấm';
 csvExport.textContent=idx===pairs.length?'Xuất toàn bộ CSV':'Xuất CSV phần đã chấm';
 if(idx===pairs.length){summarize();save.disabled=true;return}
 save.disabled=false;
 order=(crypto.getRandomValues(new Uint8Array(1))[0]&1)?[1,0]:[0,1];heard=[false,false];
 el('h2',main,'Cặp '+(idx+1)+' / '+pairs.length);
 for(const [i,v] of order.entries()){const box=el('section',main);el('h3',box,i?'B':'A');
 const player=el('audio',box);player.controls=true;player.src='data:audio/flac;base64,'+pairs[idx].versions[v].audio;
 player.onended=()=>heard[i]=true;player.onplay=()=>main.querySelectorAll('audio').forEach(p=>{if(p!==player)p.pause()});
 for(const [key,label] of Object.entries(fields)) choice(box,label,[1,2,3,4,5]).dataset.key=key}
 choice(main,'Bạn thích đoạn nào hơn?',['A','B','Ngang nhau']).id='prefer'}
save.onclick=()=>{if(heard.includes(false)||[...main.querySelectorAll('select')].some(s=>!s.value)){
 alert('Hãy nghe hết và chấm cả hai đoạn.');return}
 const p=pairs[idx], pref=document.querySelector('#prefer').value;
 main.querySelectorAll('section').forEach((box,i)=>{const v=p.versions[order[i]];
 const entry={listener,batch_id:batchId,pair:p.pair,genre:p.genre,quality:p.quality,strategy:v.strategy,
 position:i?'B':'A',preference:pref,gain_db:v.gain_db,measured_lufs:v.measured_lufs};
 box.querySelectorAll('select').forEach(s=>entry[s.dataset.key]=Number(s.value));scores.push(entry)});
 idx++;persist();show()};
function download(type,content){const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([content]));
 a.download='listening-'+listener+'.'+type;a.click();setTimeout(()=>URL.revokeObjectURL(a.href),5000)}
document.querySelector('#json').onclick=()=>download('json',JSON.stringify(scores,null,2));
document.querySelector('#csv').onclick=()=>{const keys=Object.keys(scores[0]),q=x=>'"'+String(x).replaceAll('"','""')+'"';
 download('csv',[keys,...scores.map(s=>keys.map(k=>s[k]))].map(r=>r.map(q).join(',')).join('\\r\\n'))};
show()</script></html>"""


def write_session(pairs, output):
    manifest = [{key: row[key] for key in ("pair", "genre", "quality")} |
                {"variants": [{"strategy": variant["strategy"],
                               "audio_sha256": hashlib.sha256(variant["audio"].encode()).hexdigest()}
                              for variant in row["versions"]]} for row in pairs]
    batch_id = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
    data = json.dumps(pairs, ensure_ascii=True).replace("<", "\\u003c")
    page = PAGE.replace("BATCH_ID", json.dumps(batch_id), 1).replace("DATA", data, 1)
    output.write_text(page, encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pairs", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with args.pairs.open(encoding="utf-8-sig", newline="") as source:
        pairs = [prepare(row, args.pairs.parent) for row in csv.DictReader(source)]
    if not pairs:
        parser.error("No transition pairs")
    write_session(pairs, args.output)


if __name__ == "__main__":
    main()

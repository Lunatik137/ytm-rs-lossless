import { readFile } from "node:fs/promises";
import { join } from "node:path";

const [before, after] = process.argv.slice(2);
if (!before || !after) throw new Error("Pass baseline and automated run directories");

async function load(directory) {
    const summary = JSON.parse(await readFile(join(directory, "summary.json"), "utf8"));
    if (summary.schedules !== 1 || summary.handoffs !== 1) {
        throw new Error("Expected exactly one schedule and handoff in " + directory);
    }
    const [, start, length] = summary.scheduleEvents[0].match(/startMasterFrame=(\d+) durationFrames=(\d+)/) ?? [];
    if (!start || !length) throw new Error("Missing frame span in " + directory);
    const pcm = await readFile(join(directory, "output.wav"));
    const channels = pcm.readUInt16LE(22);
    const rate = pcm.readUInt32LE(24);
    if (channels !== 2 || pcm.readUInt16LE(34) !== 16 || pcm.toString("ascii", 36, 40) !== "data") {
        throw new Error("Expected a stereo PCM16 mixer tap");
    }
    if (pcm.length < 44 + (+start + +length) * 4) throw new Error("Tap does not cover the overlap");
    return { summary, start: +start, length: +length, pcm, rate };
}

const [baseline, automated] = await Promise.all([load(before), load(after)]);
if (baseline.rate !== automated.rate || baseline.length !== automated.length ||
    baseline.summary.completedPlans[0]?.strategy !== "PHRASE_MIX" ||
    automated.summary.completedPlans[0]?.timeline !== "PHRASE_BLEND") {
    throw new Error("Expected equivalent Phrase Mix frame spans, baseline and automated");
}

function measure(run, from, to) {
    let energy = 0;
    let peak = 0;
    for (let frame = from; frame < to; frame++) {
        const pos = 44 + (run.start + frame) * 4;
        for (let channel = 0; channel < 2; channel++) {
            const sample = run.pcm.readInt16LE(pos + channel * 2) / 32768;
            energy += sample * sample;
            peak = Math.max(peak, Math.abs(sample));
        }
    }
    return { rmsDbfs: 10 * Math.log10(energy / ((to - from) * 2)), peak };
}

const boundaries = [0, 0.30, 0.75, 1];
const results = boundaries.slice(1).map((end, stage) => {
    const startFrame = Math.round(boundaries[stage] * baseline.length);
    const endFrame = Math.round(end * baseline.length);
    return { stage, startFrame, endFrame, baseline: measure(baseline, startFrame, endFrame),
        automated: measure(automated, startFrame, endFrame) };
});
console.log(JSON.stringify({ units: "digital PCM16 tap", outputRate: automated.rate,
    baselineOverlapStart: baseline.start, automatedOverlapStart: automated.start,
    planned: automated.summary.completedPlans[0], stages: results }, null, 2));

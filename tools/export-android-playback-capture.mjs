import { readFile, writeFile } from "node:fs/promises";
import { createHash } from "node:crypto";
import { basename, join } from "node:path";

const [runDir, apkPath, fixtureManifest, output] = process.argv.slice(2);
if (!runDir || !apkPath || !fixtureManifest || !output || basename(output) !== output) {
    throw new Error("Pass run directory, APK, fixture manifest and a manifest filename");
}
const json = async (path) => JSON.parse(await readFile(path, "utf8"));
const [run, summary, wav, apk, fixtures] = await Promise.all([
    json(join(runDir, "run.json")), json(join(runDir, "summary.json")),
    readFile(join(runDir, "output-final.wav")), readFile(apkPath), json(fixtureManifest),
]);
const sha256 = data => createHash("sha256").update(data).digest("hex");
if (wav.length < 44 || wav.toString("ascii", 0, 4) !== "RIFF" ||
    wav.toString("ascii", 8, 16) !== "WAVEfmt " || wav.toString("ascii", 36, 40) !== "data" ||
    wav.readUInt16LE(20) !== 1 || wav.readUInt16LE(34) !== 16 ||
    wav.readUInt32LE(4) !== wav.length - 8 || wav.readUInt32LE(40) !== wav.length - 44) {
    throw new Error("Expected a finalized PCM16 capture");
}
const channels = wav.readUInt16LE(22);
const frames = (wav.length - 44) / (2 * channels);
const rate = wav.readUInt32LE(24);
if (!Number.isSafeInteger(frames) || !rate || frames !== summary.wav?.frames) {
    throw new Error("WAV length disagrees with the run summary");
}
const fixture = fixtures.cases.find(entry => entry.speed === run.speed && entry.seek_ms === (run.seek?.targetMs ?? null) &&
    entry.inputs.map(input => input.title).join("|") === run.fixtureTitles.join("|"));
if (!fixture) throw new Error("No pinned source fixture matches the observed queue");
if (run.emulator !== false || !/^arm64-v8a(?:,|$)/.test(run.abi) || summary.schedules !== 1 || summary.handoffs !== 1 || summary.missingFrames !== 0 ||
    summary.incomingMissingFrames !== 0 || summary.starvationIncidents !== 0 ||
    summary.invalidInputPcmSamples !== 0 || summary.invalidOutputPcmSamples !== 0 ||
    summary.wav.clippedSamples !== 0 ||
    !summary.completedPlans[0]?.renderedStages ||
    summary.completedPlans[0].renderedStages !== summary.completedPlans[0].stages) {
    throw new Error("Expected a completed and clean physical automation capture");
}
const plan = summary.completedPlans[0];
const timing = summary.scheduleEvents[0].match(/startMasterFrame=(\d+) durationFrames=(\d+)/);
if (!timing || +timing[1] + +timing[2] !== plan.plannedEndFrame || plan.plannedEndFrame > frames) {
    throw new Error("The recorded schedule does not fit inside the WAV");
}
const result = {
    schema_version: 1,
    capture_type: "android_live_audiotrack_pcm_tap",
    render: { path: "output-final.wav", sha256: sha256(wav), sample_rate_hz: rate,
        channels, frames, format: "wav_pcm16_le" },
    apk: { filename: basename(apkPath), sha256: sha256(apk) },
    fixture, device_abi: run.abi, physical_device: !run.emulator,
    playback_speed: run.speed, strategy: plan.strategy, timeline: plan.timeline,
    capture_frame_clock: "run output frame clock, includes playback and seek context",
    transition: { start_frame: +timing[1], end_frame: plan.plannedEndFrame },
    handoff_frame: plan.handoffFrame, rendered_stages: plan.renderedStages,
    evidence: { log: "logcat.txt", summary: "summary.json", arguments: "run.json" },
};
await writeFile(join(runDir, output), JSON.stringify(result, null, 2) + "\n", { flag: "wx" });

import { spawn, spawnSync } from "node:child_process";
import { createWriteStream, mkdtempSync, unlinkSync, rmdirSync, writeFileSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { once } from "node:events";
import { basename, join } from "node:path";
import { tmpdir } from "node:os";
import { createHash, randomUUID } from "node:crypto";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";
import { parseArgs } from "node:util";

const pkg = "com.ytmrs.lossless";
const prefs = "shared_prefs/ytm_rs_android.xml";
const options = Object.fromEntries([
    "serial", "package", "adb", "out", "apk", "fixture", "seconds", "speed",
    "route", "transition", "onnx", "handoffs", "log", "wav", "seed-from", "fixture-dir", "sched-seconds", "reference-wav", "final-wav", "media-keys", "seek-after-ms", "seek-to-ms", "beat-models-from", "debug-http-port",
].map(key => [key, { type: "string" }]));
options["force-wsola"] = { type: "boolean" };
options["no-tap"] = { type: "boolean" };
options["approved-long-run"] = { type: "boolean" };
const { values: args, positionals: [command] } = parseArgs({ options, allowPositionals: true });

const quote = value => "'" + value.replaceAll("'", "'\\''") + "'";
const xmlEscape = value => value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
const xmlDecode = value => value.replace(/&(lt|gt|amp|quot|apos);/g, (_, key) =>
    ({ lt: "<", gt: ">", amp: "&", quot: '"', apos: "'" })[key]);
const tags = ["RecoveryFixture:I", "MixTrace:D", "MixAudio:D", "MixPlanner:D",
    "MixCapture:I", "BeatThis:D", "ExoPlayerImpl:I", "MediaCodec:I", "CCodec:I", "AudioTrack:W", "AndroidRuntime:E", "*:S"];

function adbAt(serial, ...parameters) {
    const result = spawnSync(args.adb ?? "adb", ["-s", serial, ...parameters], {
        windowsHide: true, timeout: 120_000, maxBuffer: 256 * 1024 * 1024,
    });
    if (result.error || result.status !== 0) {
        throw new Error(result.error?.message ?? result.stderr.toString().trim());
    }
    return result.stdout;
}

function appFile(serial, packageName, path) {
    return adbAt(serial, "exec-out", "run-as", packageName, "cat", path);
}

function putAppFile(serial, packageName, path, data) {
    const directory = mkdtempSync(join(tmpdir(), "android-playback-"));
    const local = join(directory, "transfer");
    const remote = "/data/local/tmp/ytmrs-playback-" + randomUUID();
    try {
        writeFileSync(local, data);
        adbAt(serial, "push", local, remote);
        const command = "run-as " + packageName + " sh -c " + quote("cat " + remote + " > " + quote(path));
        adbAt(serial, "shell", "-T", command);
    } finally {
        try {
            adbAt(serial, "shell", "rm", "-f", remote);
        } finally {
            unlinkSync(local);
            rmdirSync(directory);
        }
    }
}

function analyze(log, wav, reference) {
    const snapshots = [];
    const handoffs = [];
    const schedules = [];
    const completedPlans = [];
    let pendingPlan;
    const failures = [];
    const inputRates = new Map();
    let neuralInferences = 0;
    let neuralPreemptions = 0;
    let nativeSinkUnderruns = 0;
    let audioTrackRestartWarnings = 0;
    let outputAdvancingEvents = 0;
    for (const line of log.split(/\r?\n/)) {
        const event = line.indexOf('MixTrace: {"type":"ev"');
        if (event >= 0 && line.includes('"kind":"sink_configure"')) {
            const payload = JSON.parse(line.slice(event + "MixTrace: ".length));
            inputRates.set(payload.slot + ":" + payload.gen, payload.a0);
        }
        const trace = line.indexOf('MixTrace: {"type":"snap"');
        if (trace >= 0) {
            const timestamp = line.match(/^\d+-\d+ (\d+):(\d+):(\d+\.\d+)/);
            const payload = JSON.parse(line.slice(trace + "MixTrace: ".length));
            if (timestamp) {
                const [, hours, minutes, seconds] = timestamp;
                snapshots.push({ ...payload, seconds: +hours * 3600 + +minutes * 60 + +seconds });
            }
        }
        if (/BeatThis\s*:.*\bevent=inference\b/.test(line)) neuralInferences++;
        if (/BeatThis\s*:.*\breason=audio_critical_preempt\b/.test(line)) neuralPreemptions++;
        if (line.includes('"event":"underrun"')) nativeSinkUnderruns++;
        if (line.includes("restartIfDisabled") && line.includes("underrun")) audioTrackRestartWarnings++;
        if (line.includes('"event":"output_advancing"')) outputAdvancingEvents++;
        if (line.includes("event=shared_mixer_scheduled")) {
            schedules.push(line);
            const timing = line.match(/startMasterFrame=(\d+) durationFrames=(\d+)/);
            pendingPlan = timing ? { plannedEndFrame: +timing[1] + +timing[2] } : {};
            const timeline = line.match(/timeline=([A-Z_0-9]+) stages=(\d+)/);
            if (timeline) Object.assign(pendingPlan, { timeline: timeline[1], stages: +timeline[2] });
        }
        if (pendingPlan && line.includes('MixPlanner: {') && line.includes('"sharedMixerEngine":true')) {
            const plan = JSON.parse(line.slice(line.indexOf("{")));
            Object.assign(pendingPlan, { revision: plan.revision, strategy: plan.strategy });
        }
        if (line.includes("event=shared_mixer_handoff")) {
            handoffs.push(line);
            const frame = line.match(/ masterFrame=(\d+)/);
            const executed = line.match(/ renderedStages=(\d+)/);
            if (pendingPlan) {
                completedPlans.push({
                    ...pendingPlan,
                    handoffFrame: frame ? +frame[1] : null,
                    renderedStages: executed ? +executed[1] : null,
                    frameError: frame && pendingPlan.plannedEndFrame != null ?
                        +frame[1] - pendingPlan.plannedEndFrame : null,
                });
            }
            pendingPlan = undefined;
        }
        if (line.includes("FATAL EXCEPTION") || line.includes("fixture_failed")) failures.push(line);
    }

    const writeStalls = [...log.matchAll(/"kind":"audiotrack_write_stall","a0":(\d+)/g)]
        .map(match => Number(match[1]));
    const intervals = [];
    let previous;
    for (const snap of snapshots) {
        const active = snap.mixer.decks.find(deck => deck.slot === snap.mixer.activeSlot);
        const elapsed = previous && (snap.seconds - previous.snap.seconds + 86400) % 86400;
        if (elapsed > 0 && previous?.active.slot === active.slot && previous.active.gen === active.gen) {
            const old = previous.active;
            const accepted = active.sinkAcc - old.sinkAcc;
            if (accepted >= 0 && active.ringC >= old.ringC) {
                const inputRate = inputRates.get(active.slot + ":" + active.gen);
                intervals.push({
                    seconds: snap.seconds, slot: active.slot, gen: active.gen,
                    inputRate: inputRate ?? null,
                    acceptedPcmFramesPerSecond: accepted / elapsed,
                    pcmProductionRealtimeFactor: inputRate ? accepted / elapsed / inputRate : null,
                    consumedPcmFramesPerSecond: (active.ringC - old.ringC) / elapsed,
                    decoderBuffersPerSecond: (active.decOut - old.decOut) / elapsed,
                    ringOccupancyFrames: active.ringOcc,
                    outputFramesPerSecond: (snap.mixer.trackWritten - previous.snap.mixer.trackWritten) / elapsed,
                    backpressureCalls: active.bp - old.bp,
                    newMissingFrames: Math.max(0, snap.mixer.missingFrames - previous.snap.mixer.missingFrames),
                });
            }
        }
        previous = { snap, active };
    }
    const max = key => {
        const values = snapshots.map(snap => snap.mixer[key]).filter(Number.isFinite);
        return values.length ? Math.max(...values) : null;
    };
    let consecutiveHandoffs = 0;
    let streak = 0;
    let revision;
    for (const plan of completedPlans) {
        streak = Number.isInteger(plan.revision) ? (revision + 1 === plan.revision ? streak + 1 : 1) : 0;
        consecutiveHandoffs = Math.max(consecutiveHandoffs, streak);
        revision = plan.revision;
    }
    return {
        fixtureStarted: log.includes("offline queue size="), schedules: schedules.length,
        handoffs: handoffs.length, consecutiveHandoffs, completedPlans, handoffEvents: handoffs, scheduleEvents: schedules, failures,
        nativeSinkUnderruns, audioTrackRestartWarnings, outputAdvancingEvents,
        neuralInferences, neuralPreemptions,
        snapshots: snapshots.length, outputRate: snapshots.at(-1)?.mixer.rate ?? null, audioTrackWriteStalls: writeStalls.length,
        maxAudioTrackWriteStallMs: writeStalls.length ? Math.max(...writeStalls) : null,
        writtenFrames: max("trackWritten"),
        missingFrames: max("missingFrames"), incomingMissingFrames: max("incomingMissingFrames"),
        invalidInputPcmSamples: max("invalidInputPcmSamples"), invalidOutputPcmSamples: max("invalidOutputPcmSamples"),
        starvationIncidents: max("incidents"),
        blockDiscontinuityCandidates: max("disc"),
        wav: wav ? inspectWav(wav, reference) : null, intervals,
    };
}

function inspectWav(data, reference) {
    if (data.length < 44 || data.toString("ascii", 0, 4) !== "RIFF" ||
        data.toString("ascii", 8, 16) !== "WAVEfmt " || data.readUInt16LE(20) !== 1 ||
        data.readUInt16LE(34) !== 16 || data.toString("ascii", 36, 40) !== "data") {
        throw new Error("Expected the app's PCM16 WAV");
    }
    const channels = data.readUInt16LE(22);
    const rate = data.readUInt32LE(24);
    const stride = channels * 2;
    if (channels < 1 || rate < 1 || (data.length - 44) % stride) throw new Error("Truncated WAV frame");
    let clippedSamples = 0;
    let silenceFrames = 0;
    let longestInteriorSilence = 0;
    let heardAudio = false;
    let peak = 0;
    let maxAdjacentJump = 0;
    let interiorAdjacentJumps = 0;
    const blockBoundaryCandidates = [];
    const previous = new Int16Array(channels);
    const frames = (data.length - 44) / stride;
    for (let frame = 0; frame < frames; frame++) {
        const offset = 44 + frame * stride;
        let framePeak = 0;
        let jump = 0;
        for (let channel = 0; channel < channels; channel++) {
            const value = data.readInt16LE(offset + channel * 2);
            if (value === -32768 || value === 32767) clippedSamples++;
            framePeak = Math.max(framePeak, Math.abs(value));
            jump = Math.max(jump, Math.abs(value - previous[channel]));
            previous[channel] = value;
        }
        if (frame > 0) {
            maxAdjacentJump = Math.max(maxAdjacentJump, jump);
            if (jump > 0.55 * 32768) {
                if (frame % 512 === 0) blockBoundaryCandidates.push({ frame, jump: jump / 32768 });
                else interiorAdjacentJumps++;
            }
        }
        peak = Math.max(peak, framePeak);
        if (framePeak <= 10) {
            if (heardAudio) silenceFrames++;
        } else {
            heardAudio = true;
            longestInteriorSilence = Math.max(longestInteriorSilence, silenceFrames);
            silenceFrames = 0;
        }
    }
    if (reference) {
        if (reference.length < 44 || reference.readUInt16LE(22) !== channels ||
            reference.readUInt32LE(24) !== rate || reference.readUInt16LE(34) !== 16) {
            throw new Error("Reference WAV format must match the candidate WAV");
        }
        for (const candidate of blockBoundaryCandidates) {
            const halfWindow = Math.min(8192, candidate.frame, frames - candidate.frame);
            const start = 44 + (candidate.frame - halfWindow) * stride;
            const end = 44 + (candidate.frame + halfWindow) * stride;
            const match = reference.indexOf(data.subarray(start, end), 44);
            if (match >= 0 && (match - 44) % stride === 0) {
                candidate.referenceFrame = (match - 44) / stride + halfWindow;
                candidate.referenceBlockOffset = candidate.referenceFrame % 512;
                candidate.referenceIdenticalFrames = halfWindow * 2;
            }
        }
    }
    return {
        rate, channels, frames, maxAdjacentJump: maxAdjacentJump / 32768,
        interiorAdjacentJumps, blockBoundaryCandidates,
        headerMatchesFile: data.readUInt32LE(4) === data.length - 8 &&
            data.readUInt32LE(40) === data.length - 44,
        peakDbfs: peak ? 20 * Math.log10(peak / 32768) : null,
        clippedSamples, longestInteriorSilenceMs: longestInteriorSilence * 1000 / rate,
    };
}

async function run() {
    const packageName = args.package ?? pkg + ".playbackvalidation";
    const speed = Number(args.speed ?? 1.25);
    const target = Number(args.handoffs ?? 3);
    const seconds = Number(args.seconds ?? 90);
    if (seconds > 300 && !args["approved-long-run"]) {
        throw new Error("Runs longer than five minutes require explicit approval before using --approved-long-run");
    }
    const schedSeconds = Number(args["sched-seconds"] ?? 0);
    const httpPort = Number(args["debug-http-port"] ?? 0);
    if (!Number.isInteger(httpPort) || httpPort < 0 || httpPort > 65535) {
        throw new Error("Invalid loopback HTTP fixture port");
    }
    const hasSeek = args["seek-after-ms"] != null || args["seek-to-ms"] != null;
    const seekAfter = Number(args["seek-after-ms"]);
    const seekTarget = Number(args["seek-to-ms"]);
    if (hasSeek && (!Number.isInteger(seekAfter) || !Number.isInteger(seekTarget) ||
        seekAfter < 0 || seekAfter >= seconds * 1000 || seekTarget < 0 || seekTarget > 2147483647)) {
        throw new Error("Supply valid --seek-after-ms and --seek-to-ms together");
    }
    const actionList = args["media-keys"]?.split(",").map(entry => {
        const match = entry.match(/^(\d+):([a-z-]+)$/);
        if (!match || !["pause", "play", "next", "previous", "rewind", "fast-forward"].includes(match[2])) {
            throw new Error("Invalid media key entry: " + entry);
        }
        return { atSeconds: +match[1], key: match[2] };
    }) ?? [];
    actionList.sort((first, second) => first.atSeconds - second.atSeconds);
    if (actionList.at(-1)?.atSeconds >= seconds || (actionList.length && target !== 0)) {
        throw new Error("Media keys require --handoffs 0 and timestamps inside the run window");
    }
    const transition = args.transition ?? "AUTOMIX";
    const route = args.route ?? "shared";
    const capture = route === "shared" && !args["no-tap"];
    const onnx = args.onnx ?? "off";
    if (args["force-wsola"] && (speed !== 1 || route !== "shared")) {
        throw new Error("The debug WSOLA ablation uses the shared route at 1x");
    }
    if (!args.serial || !args.out || !args.fixture || ![0.75, 1, 1.25, 1.5, 2].includes(speed) ||
        !["OFF", "CROSSFADE", "AUTOMIX"].includes(transition) || !["native", "shared"].includes(route) ||
        !["on", "off"].includes(onnx) || !Number.isInteger(target) || target < 0 ||
        !Number.isFinite(seconds) || seconds <= 0 ||
        !Number.isInteger(schedSeconds) || schedSeconds < 0 || schedSeconds > seconds || !/^[a-z][a-z0-9_.]+$/.test(packageName)) {
        throw new Error("Supply --serial, --out, --fixture, and valid run options");
    }

    if (route === "shared" && transition === "OFF") {
        throw new Error("The existing APK routes transition OFF to the native sink");
    }
    const adb = (...parameters) => adbAt(args.serial, ...parameters);
    const shell = (...parameters) => adb("shell", ...parameters).toString().trim();
    const activity = packageName + "/" + pkg + ".RecoveryFixtureActivity";
    if (args.apk) console.log(adb("install", "-r", args.apk).toString().trim());
    if (!shell("cmd", "package", "resolve-activity", "--user", "0", "-n", activity).includes("RecoveryFixtureActivity")) {
        throw new Error("RecoveryFixtureActivity is unavailable in the installed APK");
    }
    await mkdir(args.out, { recursive: false });
    shell("am", "force-stop", "--user", "0", packageName);
    const appShell = (...parameters) => shell("run-as", packageName, ...parameters);
    appShell("mkdir", "-p", "shared_prefs", "files/downloads");
    if (args["seed-from"] || args["fixture-dir"]) {
        if (!packageName.endsWith(".playbackvalidation")) throw new Error("Seeding requires the isolated validation package");
        const source = args["seed-from"];
        const folder = args["fixture-dir"];
        const index = JSON.parse(folder ? await readFile(join(folder, "index.json"), "utf8") :
            appFile(source, pkg, "files/downloads/index.json"));
        for (const item of index) {
            const file = basename(item.local_path.replaceAll("\\", "/"));
            if (!/^[a-zA-Z0-9._-]+\.(mp3|wav|flac)$/.test(file)) throw new Error("Unexpected fixture filename");
            const relative = "files/downloads/" + file;
            const data = folder ? await readFile(join(folder, file)) : appFile(source, pkg, relative);
            putAppFile(args.serial, packageName, relative, data);
            const hash = bytes => createHash("sha256").update(bytes).digest("hex");
            const expected = folder ? hash(data) :
                adbAt(source, "shell", "run-as", pkg, "sha256sum", relative).toString().split(/\s+/)[0];
            const copied = appShell("sha256sum", relative).split(/\s+/)[0];
            if (hash(data) !== expected || copied !== expected) throw new Error("Fixture checksum mismatch: " + file);
            item.local_path = "/data/user/0/" + packageName + "/" + relative;
        }
        putAppFile(args.serial, packageName, "files/downloads/index.json", JSON.stringify(index));
    }
    if (args["beat-models-from"]) {
        if (!packageName.endsWith(".playbackvalidation")) throw new Error("Model seeding requires the isolated validation package");
        const source = args["beat-models-from"];
        appShell("mkdir", "-p", "files/beat-this");
        for (const name of ["logmel.onnx", "beat_this.onnx"]) {
            const path = "files/beat-this/" + name;
            const expected = adbAt(source, "shell", "run-as", pkg, "sha256sum", path).toString().split(/\s+/)[0];
            const data = appFile(source, pkg, path);
            if (createHash("sha256").update(data).digest("hex") !== expected) {
                throw new Error("Source Beat This model checksum mismatch: " + name);
            }
            putAppFile(args.serial, packageName, path, data);
            if (appShell("sha256sum", path).split(/\s+/)[0] !== expected) {
                throw new Error("Copied Beat This model checksum mismatch: " + name);
            }
        }
    }
    const abi = shell("getprop", "ro.product.cpu.abilist");
    const guest = shell("getprop", "ro.kernel.qemu") === "1";
    const cores = shell("cat", "/sys/devices/system/cpu/online");
    const fixtureTitles = args.fixture.split("|");
    const index = JSON.parse(appFile(args.serial, packageName, "files/downloads/index.json"));
    for (const title of fixtureTitles) {
        if (!index.some(track => track.title === title)) throw new Error("Fixture not indexed: " + title);
    }
    const wavName = "recovery-tap-" + Date.now() + ".wav";
    const path = "/data/user/0/" + packageName + "/files/" + wavName;
    const settingsEntry = /<string name="app_settings_v1">([\s\S]*?)<\/string>/;
    const existing = appShell("ls", "shared_prefs").split(/\r?\n/).includes("ytm_rs_android.xml");
    const original = existing ? appFile(args.serial, packageName, prefs) : null;
    const xml = original?.toString() ?? '<?xml version="1.0" encoding="utf-8"?><map></map>';
    const match = xml.match(settingsEntry);
    const settings = match ? JSON.parse(xmlDecode(match[1])) : {};
    Object.assign(settings, {
        playbackSpeed: speed, sharedPcmMixer: route === "shared", transitionMode: transition,
        onnxRhythmAnalysis: onnx === "on", autoplay: false, autoCheckUpdates: false, autoInstallUpdates: false,
    });
    const entry = '<string name="app_settings_v1">' + xmlEscape(JSON.stringify(settings)) + "</string>";
    const configured = match ? xml.replace(settingsEntry, () => entry) : xml.replace("</map>", entry + "</map>");
    const logPath = join(args.out, "logcat.txt");
    async function resourceSnapshot(label) {
        const commands = [["battery"], ["thermalservice"], ["power"], ["meminfo", packageName]];
        const output = {};
        for (const parameters of commands) {
            try {
                output[parameters[0]] = shell("dumpsys", ...parameters);
            } catch (error) {
                output[parameters[0]] = { error: error.message };
            }
        }
        await writeFile(join(args.out, "resources-" + label + ".json"), JSON.stringify(output, null, 2));
    }
    const clock = shell("date", quote("+%m-%d %H:%M:%S.000"));
    let logger, output, closed;
    let perfetto;
    const traceRemote = "/data/misc/perfetto-traces/ytmrs-" + randomUUID() + ".perfetto-trace";
    const actions = [];
    let handoffs = 0;
    let fixtureStarted = false;
    let fixtureStartedAt;
    let outputHasFrames = false;
    let fatal = false;
    let wav;
    try {
        putAppFile(args.serial, packageName, prefs, configured);
        await writeFile(join(args.out, "run.json"), JSON.stringify({
            packageName, abi, emulator: guest, onlineCpus: cores, speed, route, transition, onnx,
            targetHandoffs: target, durationLimitSeconds: seconds, fixtureTitles,
            capture, forceWsola: !!args["force-wsola"], seek: hasSeek ? { afterMs: seekAfter, targetMs: seekTarget } : null,
        }, null, 2));
        output = createWriteStream(logPath, { flags: "wx" });
        logger = spawn(args.adb ?? "adb", ["-s", args.serial, "logcat", "-T", clock, "-v", "threadtime", "-s", ...tags],
            { windowsHide: true });
        closed = once(logger, "close");
        logger.stderr.pipe(output, { end: false });
        const lines = createInterface({ input: logger.stdout });
        lines.on("line", line => {
            output.write(line + "\n");
            if (line.includes("offline queue size=")) {
                fixtureStarted = true;
                fixtureStartedAt ??= Date.now();
            }
            if (/"trackWritten":[1-9]\d*/.test(line)) outputHasFrames = true;
            if (line.includes("FATAL EXCEPTION") || line.includes("fixture_failed")) fatal = true;
            if (line.includes("event=shared_mixer_handoff")) console.log("handoff", ++handoffs);
        });
        const started = shell("am", "start", "--user", "0", "-W", "-n", activity,
            "--es", "fixtureNames", quote(args.fixture),
            ...(httpPort ? ["--ei", "httpFixturePort", String(httpPort)] : []),
            ...(args["force-wsola"] ? ["--ez", "forceWsolaAtUnity", "true"] : []),
            ...(hasSeek ? ["--ei", "seekAfterMs", String(seekAfter), "--ei", "seekToMs", String(seekTarget)] : []),
            ...(capture ? ["--es", "tapWavPath", path] : []));
        if (started.includes("Error:")) throw new Error(started);
        console.log(started);
        if (schedSeconds) {
            perfetto = shell("perfetto", "--background-wait", "-t", schedSeconds + "s", "-b", "32mb", "-o",
                traceRemote, "sched/sched_switch", "sched/sched_waking", "sched/sched_wakeup",
                "power/cpu_frequency", "audio").match(/^\d+$/m)?.[0];
            if (!perfetto) throw new Error("Perfetto did not return a background PID");
        }
        const startTime = Date.now();
        const deadline = startTime + seconds * 1000;
        let startResources = false;
        let nextResourceSnapshot = startTime + 300000;
        let resourceSnapshotIndex = 1;
        while (Date.now() < deadline && !fatal && logger.exitCode === null && (target === 0 || handoffs < target)) {
            if (route === "shared" && !guest && fixtureStartedAt &&
                Date.now() - fixtureStartedAt > 30000 && !outputHasFrames) {
                console.error("Fixture started but AudioTrack wrote no PCM for 30 seconds");
                break;
            }
            if (!startResources && args["no-tap"] && outputHasFrames) {
                startResources = true;
                await resourceSnapshot("start");
            }
            if (startResources && Date.now() >= nextResourceSnapshot) {
                await resourceSnapshot(String(resourceSnapshotIndex++).padStart(2, "0"));
                nextResourceSnapshot += 300000;
            }
            const next = actionList[actions.length];
            if (next && Date.now() >= startTime + next.atSeconds * 1000) {
                const focus = shell("dumpsys", "media_session").split(/\r?\n/)
                    .find(line => line.trim().startsWith("Media button session is "));
                if (!focus?.trim().startsWith("Media button session is " + packageName + "/")) {
                    throw new Error("The validation package does not own the media-button session");
                }
                const deviceTime = shell("date", quote("+%m-%d %H:%M:%S"));
                shell("cmd", "media_session", "dispatch", next.key);
                actions.push({ ...next, deviceTime });
                await writeFile(join(args.out, "media-keys.json"), JSON.stringify(actions, null, 2));
            }
            await delay(1000);
        }
        await writeFile(join(args.out, "cpuinfo.txt"), shell("dumpsys", "cpuinfo"));
        if (args["no-tap"]) await resourceSnapshot("end");
        if (capture) {
            try {
                wav = appFile(args.serial, packageName, "files/" + wavName);
                await writeFile(join(args.out, "output.wav"), wav);
            } catch (error) {
                console.error("Output tap:", error.message);
            }
        }
    } finally {
        try {
            if (perfetto) {
                try {
                    try { shell("kill", "-TERM", perfetto); } catch { /* Timed trace may have already stopped. */ }
                    await delay(1000);
                    adb("pull", traceRemote, join(args.out, "scheduler.perfetto-trace"));
                } catch (error) {
                    console.error("Perfetto:", error.message);
                } finally {
                    shell("rm", "-f", traceRemote);
                }
            }
            shell("am", "force-stop", "--user", "0", packageName);
            if (original) putAppFile(args.serial, packageName, prefs, original);
            else appShell("rm", "-f", prefs);
        } finally {
            if (logger) {
                logger.kill();
                await closed;
                output.end();
                await once(output, "finish");
            }
        }
    }
    const result = analyze(await readFile(logPath, "utf8"), wav);
    if (args["no-tap"] && route === "shared" && seconds >= 60) {
        result.outputDurationSeconds = result.outputRate ? result.writtenFrames / result.outputRate : null;
        result.minimumOutputDurationSeconds = seconds - 20;
        if (!(result.outputDurationSeconds >= result.minimumOutputDurationSeconds)) process.exitCode = 1;
    }
    await writeFile(join(args.out, "summary.json"), JSON.stringify(result, null, 2));
    console.log({ fixtureStarted, handoffs, missingFrames: result.missingFrames, wav: result.wav });
    if (!fixtureStarted || fatal || result.consecutiveHandoffs < target || !result.outputAdvancingEvents) process.exitCode = 1;
    if (route === "shared" && (result.missingFrames !== 0 || result.starvationIncidents !== 0 ||
        (result.incomingMissingFrames ?? 0) !== 0 || (result.invalidInputPcmSamples ?? 0) !== 0 ||
        (result.invalidOutputPcmSamples ?? 0) !== 0 ||
        !result.writtenFrames || (capture && (!result.wav?.frames || result.wav.clippedSamples > 0)))) process.exitCode = 1;
}

if (command === "run") {
    await run();
} else if (command === "analyze" && args.log) {
    const wav = args.wav ? await readFile(args.wav) : null;
    const reference = args["reference-wav"] ? await readFile(args["reference-wav"]) : null;
    const report = analyze(await readFile(args.log, "utf8"), wav, reference);
    if (args["final-wav"]) {
        if (!wav || !report.wav) throw new Error("--final-wav requires --wav");
        wav.writeUInt32LE(wav.length - 8, 4);
        wav.writeUInt32LE(wav.length - 44, 40);
        await writeFile(args["final-wav"], wav, { flag: "wx" });
    }
    const json = JSON.stringify(report, null, 2);
    if (args.out) await writeFile(args.out, json + "\n");
    else console.log(json);
} else {
    throw new Error("Use run --serial SERIAL --out DIR --fixture 'Title A|Title B' or analyze --log LOG [--wav WAV]");
}

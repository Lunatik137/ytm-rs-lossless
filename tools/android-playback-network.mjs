import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const options = Object.fromEntries(["serial", "apk", "fixture-dir", "title", "out", "drop-after-ms", "drop-for-ms"]
    .map(key => [key, { type: "string" }]));
const { values: args } = parseArgs({ options });
const { serial, apk, title, out } = args;
const folder = args["fixture-dir"];
const delayBeforeDrop = Number(args["drop-after-ms"] ?? 4500);
const dropDuration = Number(args["drop-for-ms"] ?? 5500);
if (!serial || !apk || !title || !out || !folder ||
    !Number.isInteger(delayBeforeDrop) || delayBeforeDrop < 1000 ||
    !Number.isInteger(dropDuration) || dropDuration < 1000) {
    throw new Error("Supply --serial, --apk, --fixture-dir, --title, and --out");
}

const catalog = JSON.parse(await readFile(join(folder, "index.json"), "utf8"));
const track = catalog.find(item => item.title === title);
if (!track || !/^[a-zA-Z0-9_-]+$/.test(track.id)) throw new Error("Missing or invalid fixture track");
const filename = basename(track.local_path.replaceAll("\\", "/"));
if (!filename.endsWith(".mp3")) throw new Error("The interruption fixture requires an MP3");
const data = await readFile(join(folder, filename));
const expectedPath = "/" + track.id;
const events = [];
let outageStart = Infinity;
let outageEnd = Infinity;
let dropTimer;

const server = createServer((request, response) => {
    const now = Date.now();
    if (request.url !== expectedPath) {
        response.writeHead(404).end();
        return;
    }
    const range = request.headers.range?.match(/^bytes=(\d+)-(\d*)$/);
    const start = range ? +range[1] : 0;
    const end = range?.[2] ? Math.min(data.length - 1, +range[2]) : data.length - 1;
    if (now >= outageStart && now < outageEnd) {
        events.push({ event: "rejected_during_outage", time: now, start });
        request.socket.destroy();
        return;
    }
    if (request.method !== "GET" || start < 0 || end < start) {
        response.writeHead(416).end();
        return;
    }
    if (!dropTimer) {
        outageStart = now + delayBeforeDrop;
        outageEnd = outageStart + dropDuration;
        dropTimer = setTimeout(() => {
            events.push({ event: "connection_dropped", time: Date.now() });
            server.closeAllConnections();
        }, delayBeforeDrop);
    }
    const status = range ? 206 : 200;
    events.push({ event: "request", time: now, start, end, status });
    response.writeHead(status, {
        "Accept-Ranges": "bytes",
        "Content-Type": "audio/mpeg",
        "Content-Length": end - start + 1,
        ...(range ? { "Content-Range": "bytes " + start + "-" + end + "/" + data.length } : {}),
    });
    let offset = start;
    const sender = setInterval(() => {
        if (offset > end) {
            response.end();
            return;
        }
        const next = Math.min(offset + 6500, end + 1);
        response.write(data.subarray(offset, next));
        offset = next;
    }, 100);
    response.on("close", () => {
        clearInterval(sender);
        events.push({ event: "request_closed", time: Date.now(), bytesSent: offset - start, start });
    });
});

server.listen(0, "127.0.0.1");
await once(server, "listening");
const port = server.address().port;
const forward = "tcp:" + port;
const adb = (...commands) => {
    const result = spawnSync("adb", ["-s", serial, ...commands], { windowsHide: true, encoding: "utf8" });
    if (result.error || result.status !== 0) throw new Error(result.error?.message ?? result.stderr.trim());
};
let forwarded = false;
try {
    adb("reverse", "--no-rebind", forward, forward);
    forwarded = true;
    const runner = join(dirname(fileURLToPath(import.meta.url)), "android-playback-validation.mjs");
    const child = spawn(process.execPath, [runner, "run", "--serial", serial, "--apk", apk,
        "--fixture-dir", folder, "--out", out, "--fixture", title, "--speed", "1",
        "--route", "shared", "--transition", "CROSSFADE", "--seconds", "45", "--handoffs", "0",
        "--debug-http-port", String(port)], { stdio: "inherit", windowsHide: true });
    const [status] = await once(child, "close");
    const resumed = events.some(event => event.event === "request" && event.time >= outageEnd && event.start > 0);
    await writeFile(join(out, "http-interruption.json"), JSON.stringify({
        plannedDropMs: dropDuration, resumedWithRange: resumed, events,
    }, null, 2));
    console.log({ playbackExit: status, resumedWithRange: resumed });
    if (status !== 0 || !resumed) process.exitCode = 1;
} finally {
    if (dropTimer) clearTimeout(dropTimer);
    server.closeAllConnections();
    server.close();
    if (forwarded) adb("reverse", "--remove", forward);
}

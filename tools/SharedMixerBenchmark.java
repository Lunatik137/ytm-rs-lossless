import com.ytmrs.lossless.player.AutoMixPlan;
import com.ytmrs.lossless.player.MixPlanKind;
import com.ytmrs.lossless.player.SharedPcmMixerEngine;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * Offline JVM driver invoking the production Kotlin SharedPcmMixerEngine.renderOffline
 * pipeline (PolyphaseResampler -> WsolaTimeStretcher -> DynamicMixEq -> TruePeakLimiter).
 */
public class SharedMixerBenchmark {
    record DecodedPcm(float[] samples, int rate, int channels) {}

    static DecodedPcm decodePcm(String ffmpeg, Path path, boolean tail, double seconds) throws Exception {
        var args = new ArrayList<>(List.of(ffmpeg, "-nostdin", "-v", "error"));
        if (tail && seconds > 0) args.addAll(List.of("-sseof", String.format(Locale.ROOT, "%.3f", -seconds)));
        args.addAll(List.of("-i", path.toString(), "-map", "0:a:0"));
        if (seconds > 0) args.addAll(List.of("-t", String.format(Locale.ROOT, "%.3f", seconds)));
        args.addAll(List.of("-ac", "2", "-f", "f32le", "pipe:1"));

        var probeArgs = List.of(ffmpeg, "-nostdin", "-v", "error", "-i", path.toString(), "-map", "0:a:0",
            "-t", "0.02", "-ac", "2", "-f", "null", "-");
        // Probe native sample rate via ffprobe-less ffmpeg stderr header or use explicit rate probe.
        int nativeRate = probeRate(ffmpeg, path);
        var process = new ProcessBuilder(args).redirectError(ProcessBuilder.Redirect.INHERIT).start();
        byte[] raw = process.getInputStream().readAllBytes();
        if (process.waitFor() != 0) throw new IOException("FFmpeg decode failed: " + path);
        var buf = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer();
        float[] pcm = new float[buf.remaining()];
        buf.get(pcm);
        return new DecodedPcm(pcm, nativeRate, 2);
    }

    static int probeRate(String ffmpeg, Path path) throws Exception {
        var p = new ProcessBuilder(ffmpeg, "-nostdin", "-hide_banner", "-i", path.toString())
            .redirectErrorStream(true).start();
        String out = new String(p.getInputStream().readAllBytes());
        p.waitFor();
        var m = java.util.regex.Pattern.compile("Audio:.*?(\\d+)\\s*Hz").matcher(out);
        return m.find() ? Integer.parseInt(m.group(1)) : 48000;
    }

    static void writeWav16(Path path, float[] stereo, int rate) throws IOException {
        int dataBytes = stereo.length * 2;
        var hdr = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN);
        hdr.put("RIFF".getBytes()).putInt(36 + dataBytes).put("WAVEfmt ".getBytes())
            .putInt(16).putShort((short) 1).putShort((short) 2).putInt(rate).putInt(rate * 4)
            .putShort((short) 4).putShort((short) 16).put("data".getBytes()).putInt(dataBytes);
        var pcm = ByteBuffer.allocate(dataBytes).order(ByteOrder.LITTLE_ENDIAN);
        for (float s : stereo) {
            int q = Math.round(Math.max(-1f, Math.min(1f, s)) * 32767f);
            pcm.putShort((short) Math.max(-32768, Math.min(32767, q)));
        }
        try (var out = Files.newOutputStream(path)) {
            out.write(hdr.array());
            out.write(pcm.array());
        }
    }

    static void writeWavF32(Path path, float[] stereo, int rate) throws IOException {
        int dataBytes = stereo.length * 4;
        var hdr = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN);
        hdr.put("RIFF".getBytes()).putInt(36 + dataBytes).put("WAVEfmt ".getBytes())
            .putInt(16).putShort((short) 3).putShort((short) 2).putInt(rate).putInt(rate * 8)
            .putShort((short) 8).putShort((short) 32).put("data".getBytes()).putInt(dataBytes);
        var pcm = ByteBuffer.allocate(dataBytes).order(ByteOrder.LITTLE_ENDIAN);
        for (float s : stereo) pcm.putFloat(s);
        try (var out = Files.newOutputStream(path)) {
            out.write(hdr.array());
            out.write(pcm.array());
        }
    }

    static double[] stats(float[] pcm) {
        double maxAbs = 0;
        int clipCount = 0;
        int discCount = 0;
        double maxJump = 0;
        for (int i = 0; i < pcm.length; i++) {
            double a = Math.abs(pcm[i]);
            if (a > maxAbs) maxAbs = a;
            if (a >= 0.9999) clipCount++;
            if (i >= 2) {
                double jump = Math.abs(pcm[i] - pcm[i - 2]);
                if (jump > maxJump) maxJump = jump;
                if (jump > 0.65) discCount++;
            }
        }
        return new double[]{maxAbs, clipCount, discCount, maxJump};
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            throw new IllegalArgumentException("Usage: render <ffmpeg> <aPath> <bPath> <outWav> <kind> <blendMs> <cueMs> <ratio> [rateOut] [tailSec] | selftest <ffmpeg> <outDir>");
        }
        String mode = args[0];
        String ffmpeg = args[1];
        if (mode.equals("render")) {
            Path aPath = Path.of(args[2]);
            Path bPath = Path.of(args[3]);
            Path outPath = Path.of(args[4]);
            MixPlanKind kind = MixPlanKind.valueOf(args[5]);
            int blendMs = Integer.parseInt(args[6]);
            int cueMs = Integer.parseInt(args[7]);
            float ratio = Float.parseFloat(args[8]);
            int outRate = args.length > 9 ? Integer.parseInt(args[9]) : 48000;
            double tailSec = args.length > 10 ? Double.parseDouble(args[10]) : (blendMs / 1000.0 + 3.0);
            boolean matched = kind == MixPlanKind.BEAT_MATCH || kind == MixPlanKind.PHRASE_MIX;
            boolean bassSwap = args.length > 11 ? Boolean.parseBoolean(args[11]) : (matched || kind == MixPlanKind.CROSSFADE);
            boolean filterSweep = args.length > 12 ? Boolean.parseBoolean(args[12]) : (kind == MixPlanKind.PHRASE_MIX);
            float vocalDuckDb = args.length > 13 ? Float.parseFloat(args[13]) : 0f;
            float outTrim = args.length > 14 ? Float.parseFloat(args[14]) : 1f;
            float inTrim = args.length > 15 ? Float.parseFloat(args[15]) : 1f;

            DecodedPcm a = decodePcm(ffmpeg, aPath, true, tailSec);
            DecodedPcm b = decodePcm(ffmpeg, bPath, false, blendMs / 1000.0 + cueMs / 1000.0 + 3.5);
            AutoMixPlan plan = new AutoMixPlan(kind, blendMs, cueMs, ratio, null, matched);
            float[] out = SharedPcmMixerEngine.renderOffline(
                a.samples(), a.rate(), b.samples(), b.rate(), plan, outRate, outRate * 2,
                true, bassSwap, filterSweep, vocalDuckDb, outTrim, inTrim
            );
            writeWavF32(outPath, out, outRate);
            double[] st = stats(out);
            System.out.printf(Locale.ROOT, "{\"frames\":%d,\"rate\":%d,\"max_abs\":%.6f,\"clip\":%d,\"discontinuities\":%d,\"max_jump\":%.6f}%n",
                out.length / 2, outRate, st[0], (int) st[1], (int) st[2], st[3]);
        } else if (mode.equals("correlated")) {
            // Two identical full-scale 440 Hz + 1 kHz correlated signals at multiple input gains (-12, -6, 0, +3 dB).
            Path outDir = Path.of(args[2]);
            Files.createDirectories(outDir);
            int rate = 48000;
            int frames = rate * 8;
            float[] base = new float[frames * 2];
            for (int f = 0; f < frames; f++) {
                float s = (float) (0.7 * Math.sin(2 * Math.PI * 440.0 * f / rate) + 0.3 * Math.sin(2 * Math.PI * 1000.0 * f / rate));
                base[f * 2] = s;
                base[f * 2 + 1] = s;
            }
            double[] gainsDb = {-12.0, -6.0, 0.0, 3.0};
            var results = new ArrayList<String>();
            for (double db : gainsDb) {
                float g = (float) Math.pow(10.0, db / 20.0);
                float[] scaled = new float[base.length];
                for (int i = 0; i < base.length; i++) scaled[i] = base[i] * g;
                AutoMixPlan plan = new AutoMixPlan(MixPlanKind.CROSSFADE, 4000, 0, 1.0f, null, false);
                float[] out = SharedPcmMixerEngine.renderOffline(scaled, rate, scaled, rate, plan, rate, rate,
                    true, true, false, 0f, 1f, 1f);
                Path wav = outDir.resolve(String.format(Locale.ROOT, "corr_%.0fdb.wav", db));
                writeWavF32(wav, out, rate);
                double[] st = stats(out);
                results.add(String.format(Locale.ROOT, "{\"gain_db\":%.1f,\"max_abs\":%.6f,\"clip\":%d,\"discontinuities\":%d}",
                    db, st[0], (int) st[1], (int) st[2]));
            }
            System.out.println("[" + String.join(",", results) + "]");
        } else if (mode.equals("soak")) {
            // Accelerated multi-duration soak simulation: soak <outDir> <minutes1> <minutes2> <minutes3>
            // Generates 30m / 2h / 8h worth of continuous transitions across 44.1k, 48k, 96k rates and all MixPlanKinds.
            int[] durationsMin = new int[args.length - 2];
            for (int k = 2; k < args.length; k++) durationsMin[k - 2] = Integer.parseInt(args[k]);
            int[] inRates = {44100, 48000, 96000};
            MixPlanKind[] kinds = {MixPlanKind.BEAT_MATCH, MixPlanKind.PHRASE_MIX, MixPlanKind.CROSSFADE,
                MixPlanKind.ADAPTIVE_FADE, MixPlanKind.SHORT_EQUAL_POWER_FALLBACK};
            int outRate = 48000;
            // Pre-build 10s buffers at 44.1k, 48k, 96k to exercise real PolyphaseResampler + WSOLA + Eq + EchoOut + Limiter.
            float[][] synth = new float[inRates.length][];
            for (int r = 0; r < inRates.length; r++) {
                int sr = inRates[r];
                int n = sr * 10;
                float[] buf = new float[n * 2];
                for (int f = 0; f < n; f++) {
                    float kick = (f % (sr / 2) < sr / 20) ? (float) (0.45 * Math.sin(2 * Math.PI * 65.0 * f / sr)) : 0f;
                    float pad = (float) (0.25 * Math.sin(2 * Math.PI * 220.0 * f / sr) + 0.15 * Math.sin(2 * Math.PI * 1100.0 * f / sr));
                    buf[f * 2] = (kick + pad) * 0.7f;
                    buf[f * 2 + 1] = (kick + pad) * 0.7f;
                }
                synth[r] = buf;
            }
            Runtime rt = Runtime.getRuntime();
            var jsonRows = new ArrayList<String>();
            for (int mins : durationsMin) {
                // Each transition models 120s of playlist playback (1 transition per 2 min track average) using full 8-12s mix render.
                int transitions = Math.max(1, mins / 2);
                long heapStart = rt.totalMemory() - rt.freeMemory();
                double maxAbs = 0.0;
                double maxBlockUs = 0.0;
                long totalFrames = 0;
                int clipCount = 0;
                int nanCount = 0;
                int discCount = 0;
                for (int t = 0; t < transitions; t++) {
                    int rA = t % inRates.length;
                    int rB = (t + 1) % inRates.length;
                    MixPlanKind kind = kinds[t % kinds.length];
                    boolean matched = kind == MixPlanKind.BEAT_MATCH || kind == MixPlanKind.PHRASE_MIX;
                    float ratio = matched ? (1.0f + ((t % 5) - 2) * 0.01f) : 1.0f;
                    int blendMs = kind == MixPlanKind.SHORT_EQUAL_POWER_FALLBACK ? 2200 : 4000;
                    AutoMixPlan plan = new AutoMixPlan(kind, blendMs, 250, ratio, 120f, matched);
                    long t0 = System.nanoTime();
                    float[] out = SharedPcmMixerEngine.renderOffline(
                        synth[rA], inRates[rA], synth[rB], inRates[rB], plan, outRate, outRate,
                        true, kind != MixPlanKind.CROSSFADE, kind == MixPlanKind.PHRASE_MIX,
                        (t % 3 == 0) ? -2.0f : 0f, 0.95f, 1.0f, kind == MixPlanKind.ADAPTIVE_FADE
                    );
                    long elapsedNs = System.nanoTime() - t0;
                    int frames = out.length / 2;
                    totalFrames += frames;
                    double usPer512Block = (elapsedNs / 1000.0) / Math.max(1.0, frames / 512.0);
                    if (usPer512Block > maxBlockUs) maxBlockUs = usPer512Block;
                    for (int i = 0; i < out.length; i++) {
                        float v = out[i];
                        if (!Float.isFinite(v)) { nanCount++; continue; }
                        double a = Math.abs(v);
                        if (a > maxAbs) maxAbs = a;
                        if (a >= 0.9999) clipCount++;
                        if (i >= 2 && Float.isFinite(out[i - 2])) {
                            if (Math.abs(v - out[i - 2]) > 0.45) discCount++;
                        }
                    }
                }
                long heapEnd = rt.totalMemory() - rt.freeMemory();
                double maxDbtp = maxAbs > 1e-9 ? 20.0 * Math.log10(maxAbs) : -120.0;
                jsonRows.add(String.format(Locale.ROOT,
                    "{\"target_minutes\":%d,\"transitions\":%d,\"rendered_frames\":%d,\"max_abs\":%.6f,\"max_dbtp\":%.3f,\"clips\":%d,\"nan_or_inf\":%d,\"discontinuities\":%d,\"max_us_per_512_block\":%.2f,\"heap_delta_kb\":%d}",
                    mins, transitions, totalFrames, maxAbs, maxDbtp, clipCount, nanCount, discCount, maxBlockUs, (heapEnd - heapStart) / 1024));
            }
            String report = "[\n  " + String.join(",\n  ", jsonRows) + "\n]";
            Files.writeString(Path.of(args[1]), report);
            System.out.println(report);
        }
    }
}

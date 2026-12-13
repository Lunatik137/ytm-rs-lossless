import com.ytmrs.lossless.data.TransitionMode;
import com.ytmrs.lossless.player.AutoMixPlan;
import com.ytmrs.lossless.player.AutoMixPlanner;
import com.ytmrs.lossless.player.BeatAnalysis;
import com.ytmrs.lossless.player.SpectralVocalTracker;
import com.ytmrs.lossless.player.Tonality;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/** Runs the shipped Android planner on the first 12 and last 16 seconds of real recordings.
 * Arguments: FFmpeg executable, directory of source files, output CSV. No network is used.
 */
public class MixPlannerBenchmark {
    static final AutoMixPlanner planner = AutoMixPlanner.INSTANCE;

    record AnalyzedSlice(BeatAnalysis analysis, float[] levels) {}

    static AnalyzedSlice analyzeSlice(String ffmpeg, Path path, boolean tail) throws Exception {
        var args = new ArrayList<>(List.of(ffmpeg, "-nostdin", "-v", "error"));
        if (tail) args.addAll(List.of("-sseof", "-16"));
        args.addAll(List.of("-i", path.toString(), "-map", "0:a:0", "-t", tail ? "16" : "12",
                "-ar", "48000", "-ac", "2", "-f", "f32le", "pipe:1"));
        var process = new ProcessBuilder(args).redirectError(ProcessBuilder.Redirect.INHERIT).start();
        var pcm = ByteBuffer.wrap(process.getInputStream().readAllBytes()).order(ByteOrder.LITTLE_ENDIAN);
        if (process.waitFor() != 0) throw new IOException("Decode failed for " + path.getFileName());
        int width = 48 * 2 * AutoMixPlanner.WINDOW_MS;
        var levels = new float[pcm.remaining() / (width * Float.BYTES)];
        if (levels.length == 0) throw new IOException("Empty audio in " + path.getFileName());
        Tonality tonality = new Tonality(48000);
        SpectralVocalTracker vocalTracker = new SpectralVocalTracker(48000);
        for (int w = 0; w < levels.length; w++) {
            double sum = 0;
            for (int n = 0; n < width; n += 2) {
                float left = pcm.getFloat(), right = pcm.getFloat();
                float mono = (left + right) * 0.5f;
                tonality.sample(mono);
                vocalTracker.sample(mono);
                sum += left * left + right * right;
            }
            levels[w] = (float)(20 * Math.log10(Math.max(1e-6, Math.sqrt(sum / width))));
        }
        var sv = vocalTracker.finish();
        BeatAnalysis base = planner.analyzePcmLevels(levels, AutoMixPlanner.WINDOW_MS, AutoMixPlanner.SILENCE_DB)
            .withLocalKey(tonality.estimate())
            .withSpectral(sv.getVocalMean(), sv.getVocalProfile(), sv.getCentroidHz(),
                sv.getLowRatio(), sv.getMidRatio(), sv.getHighRatio(), sv.getStructuralFeatures(), 500);
        return new AnalyzedSlice(base, levels);
    }

    static BeatAnalysis analyze(String ffmpeg, Path path, boolean tail) throws Exception {
        return analyzeSlice(ffmpeg, path, tail).analysis();
    }

    record Edges(BeatAnalysis head, BeatAnalysis tail, BeatAnalysis learnedHead, BeatAnalysis learnedTail) {}

    static java.util.Map<String, com.ytmrs.lossless.player.BeatThisRuntime.Grid> readGrids(Path file) throws IOException {
        var result = new java.util.HashMap<String, com.ytmrs.lossless.player.BeatThisRuntime.Grid>();
        try (var rows = Files.lines(file)) {
            rows.skip(1).forEach(row -> {
                var fields = row.split(",", -1);
                if (fields.length != 4 && fields.length != 6) {
                    throw new IllegalArgumentException("Invalid beat grid row: " + row);
                }
                List<Float> beats = times(fields[2]);
                List<Float> downbeats = times(fields[3]);
                List<Float> beatProbs = fields.length == 6 ? times(fields[4]) : List.of();
                List<Float> dbProbs = fields.length == 6 ? times(fields[5]) : List.of();
                var grid = new com.ytmrs.lossless.player.BeatThisRuntime.Grid(beats, downbeats, beatProbs, dbProbs, List.of());
                if (result.put(fields[0] + ":" + fields[1], grid) != null) throw new IllegalArgumentException("Duplicate beat grid: " + row);
            });
        }
        return result;
    }

    static List<Float> times(String column) {
        if (column.isBlank()) return List.of();
        return java.util.Arrays.stream(column.split("\\|")).map(Float::parseFloat).toList();
    }

    static void allPairs(String[] args, List<Path> paths) throws Exception {
        var edges = new ArrayList<Edges>();
        boolean compare = args.length == 5;
        var grids = compare ? readGrids(Path.of(args[4])) : java.util.Map.<String, com.ytmrs.lossless.player.BeatThisRuntime.Grid>of();
        for (Path path : paths) {
            var head = analyzeSlice(args[0], path, false);
            var tail = analyzeSlice(args[0], path, true);
            var learnedHead = compare ? com.ytmrs.lossless.player.RhythmEvidenceKt.withLearnedGrid(head.analysis(),
                java.util.Objects.requireNonNull(grids.get(path.getFileName() + ":head")), false, head.levels(), AutoMixPlanner.WINDOW_MS) : null;
            var learnedTail = compare ? com.ytmrs.lossless.player.RhythmEvidenceKt.withLearnedGrid(tail.analysis(),
                java.util.Objects.requireNonNull(grids.get(path.getFileName() + ":tail")), true, tail.levels(), AutoMixPlanner.WINDOW_MS) : null;
            edges.add(new Edges(head.analysis(), tail.analysis(), learnedHead, learnedTail));
        }
        long count = 0;
        var playlistSamples = new java.util.LinkedHashMap<String, String>();
        var onnxPlaylistSamples = new java.util.LinkedHashMap<String, String>();
        var shuffled = new ArrayList<Integer>();
        for (int i = 0; i < paths.size(); i++) shuffled.add(i);
        java.util.Collections.shuffle(shuffled, new java.util.Random(137));
        for (int start = 0; start + 16 <= shuffled.size(); start += 16) {
            var playlist = shuffled.subList(start, start + 16);
            var features = playlist.stream().map(i -> new com.ytmrs.lossless.player.TrackEdges(edges.get(i).head(), edges.get(i).tail())).toList();
            var optimized = com.ytmrs.lossless.player.SmartQueue.INSTANCE.order(features, java.util.Set.of(0, 1));
            for (int k = 1; k < playlist.size(); k++) {
                playlistSamples.merge(playlist.get(k-1) + ":" + playlist.get(k), "original", (a,b) -> a + "|" + b);
                playlistSamples.merge(playlist.get(optimized.get(k-1)) + ":" + playlist.get(optimized.get(k)), "reordered", (a,b) -> a + "|" + b);
            }
            if (compare) {
                var onnxFeatures = playlist.stream().map(i -> new com.ytmrs.lossless.player.TrackEdges(edges.get(i).learnedHead(), edges.get(i).learnedTail())).toList();
                var onnxOptimized = com.ytmrs.lossless.player.SmartQueue.INSTANCE.order(onnxFeatures, java.util.Set.of(0, 1));
                for (int k = 1; k < playlist.size(); k++) {
                    onnxPlaylistSamples.merge(playlist.get(k-1) + ":" + playlist.get(k), "original", (a,b) -> a + "|" + b);
                    onnxPlaylistSamples.merge(playlist.get(onnxOptimized.get(k-1)) + ":" + playlist.get(onnxOptimized.get(k)), "reordered", (a,b) -> a + "|" + b);
                }
            }
        }
        try (var writer = Files.newBufferedWriter(Path.of(args[2]))) {
            writer.write("from,to,strategy,missing_analysis,missing_tempo,weak_tail,weak_head,stretch_rejected,tonal_conflict,"
                + "tail_bpm,head_bpm,tail_grid_conf,head_grid_conf,tail_key,head_key,tail_key_conf,head_key_conf,"
                + "tail_phase_ms,head_phase_ms,overlap_ms,entry_ms,stretch_ratio,reason,unstable_tempo,tail_meter,head_meter,tail_meter_conf,head_meter_conf,tail_section_count,head_section_count,tail_local_drift_pct,head_local_drift_pct,playlist_sample,considered,beat_grid_score,energy_match_score,phrase_status,android_default_strategy,fixed_fade_rejection,outgoing_rms_db,incoming_rms_db,natural_fade_ms,onnx_strategy,onnx_beat_eligible,onnx_phrase_status,onnx_tail_grid_conf,onnx_head_grid_conf,onnx_tail_downbeat_count,onnx_head_downbeat_count,onnx_tail_meter,onnx_head_meter,onnx_tail_downbeat_conf,onnx_head_downbeat_conf,onnx_beat_gate_reasons,onnx_tail_meter_conf,onnx_head_meter_conf,onnx_tail_phrase_conf,onnx_head_phrase_conf,onnx_tail_section_count,onnx_head_section_count,onnx_vocal_duck_db,onnx_playlist_sample,onnx_overlap_ms,onnx_entry_ms,onnx_stretch_ratio,onnx_section_role,onnx_technique_profile\n");
            for (int i = 0; i < paths.size(); i++) {
                for (int j = 0; j < paths.size(); j++) {
                    if (i == j) continue;
                    var tail = edges.get(i).tail();
                    var head = edges.get(j).head();
                    var gate = planner.beatEligibility(tail, head);
                    var plan = planner.planAutoMix(TransitionMode.AUTOMIX, 5, false, false, tail, head, 16000, 8000);
                    var playbackPlan = planner.planAutoMix(TransitionMode.AUTOMIX, 5, false, false, tail, head, 16000, 8000, false);
                    var ka = tail.getKey();
                    var kb = head.getKey();
                    var blockers = new ArrayList<String>();
                    if (gate.getMissingAnalysis()) blockers.add("missing_analysis");
                    if (gate.getMissingTempo()) blockers.add("missing_tempo");
                    if (gate.getWeakOutgoingGrid()) blockers.add("weak_tail");
                    if (gate.getWeakIncomingGrid()) blockers.add("weak_head");
                    if (gate.getStretchOutsideLimit()) blockers.add("stretch_limit");
                    if (gate.getTonalConflict()) blockers.add("tonal_conflict");
                    var ra = tail.getRhythm();
                    var rb = head.getRhythm();
                    if (gate.getUnstableTempo()) blockers.add("unstable_tempo");
                    double beatScore = Math.min(tail.getConfidence(), head.getConfidence());
                    double energyScore = tail.getEndRmsDb() == null || head.getStartRmsDb() == null ? -1 :
                        Math.max(0, 1 - Math.abs(tail.getEndRmsDb() - head.getStartRmsDb()) / 24);
                    writer.write(String.join(",", List.of(paths.get(i).getFileName().toString(), paths.get(j).getFileName().toString(),
                        plan.getKind().toString(), String.valueOf(gate.getMissingAnalysis()), String.valueOf(gate.getMissingTempo()),
                        String.valueOf(gate.getWeakOutgoingGrid()), String.valueOf(gate.getWeakIncomingGrid()),
                        String.valueOf(gate.getStretchOutsideLimit()), String.valueOf(gate.getTonalConflict()),
                        String.valueOf(tail.getBpm()), String.valueOf(head.getBpm()), String.valueOf(tail.getConfidence()),
                        String.valueOf(head.getConfidence()), keyName(ka), keyName(kb),
                        ka == null ? "" : String.valueOf(ka.getConfidence()), kb == null ? "" : String.valueOf(kb.getConfidence()),
                        String.valueOf(tail.getBeatPhaseMs()), String.valueOf(head.getBeatPhaseMs()),
                        String.valueOf(plan.getBlendMs()), String.valueOf(plan.getEntrySkipMs()),
                        String.valueOf(plan.getInitialTempoRatio()), blockers.isEmpty() ? "eligible" : String.join("|", blockers), String.valueOf(gate.getUnstableTempo()),
                        ra == null ? "" : String.valueOf(ra.getMeter()), rb == null ? "" : String.valueOf(rb.getMeter()),
                        ra == null ? "" : String.valueOf(ra.getMeterConfidence()), rb == null ? "" : String.valueOf(rb.getMeterConfidence()),
                        ra == null ? "" : String.valueOf(ra.getSectionChangesMs().size()), rb == null ? "" : String.valueOf(rb.getSectionChangesMs().size()),
                        ra == null ? "" : String.valueOf(ra.getDriftPercent()), rb == null ? "" : String.valueOf(rb.getDriftPercent()), playlistSamples.getOrDefault(i + ":" + j, ""),
                        "SAFE_FADE|FIXED_CROSSFADE|ADAPTIVE_FADE|BEAT_MATCH|PHRASE_MIX", String.valueOf(beatScore),
                        energyScore < 0 ? "" : String.valueOf(energyScore),
                        planner.phraseRejection(tail, head, 16000, 8000), playbackPlan.getKind().toString(),
                        java.util.Objects.toString(planner.fixedFadeRejection(tail, head), "eligible"),
                        String.valueOf(tail.getEndRmsDb()), String.valueOf(head.getStartRmsDb()),
                        String.valueOf(tail.getNaturalFadeMs()))));
                    if (compare) {
                        var learnedTail = edges.get(i).learnedTail();
                        var learnedHead = edges.get(j).learnedHead();
                        var learnedPlan = planner.planAutoMix(TransitionMode.AUTOMIX, 5, false, false, learnedTail, learnedHead, 16000, 8000);
                        var learnedGate = planner.beatEligibility(learnedTail, learnedHead);
                        var learnedBlockers = new ArrayList<String>();
                        if (learnedGate.getMissingAnalysis()) learnedBlockers.add("missing_analysis");
                        if (learnedGate.getMissingTempo()) learnedBlockers.add("missing_tempo");
                        if (learnedGate.getWeakOutgoingGrid()) learnedBlockers.add("weak_tail");
                        if (learnedGate.getWeakIncomingGrid()) learnedBlockers.add("weak_head");
                        if (learnedGate.getStretchOutsideLimit()) learnedBlockers.add("stretch_limit");
                        if (learnedGate.getTonalConflict()) learnedBlockers.add("tonal_conflict");
                        if (learnedGate.getUnstableTempo()) learnedBlockers.add("unstable_tempo");
                        var ta = learnedTail.getRhythm();
                        var hb = learnedHead.getRhythm();
                        var learnedProfile = planner.profileFor(learnedPlan, learnedTail, learnedHead);
                        String headRole = hb != null && !hb.getSectionBoundaries().isEmpty()
                            ? hb.getSectionBoundaries().get(0).getRole().name() : "";
                        writer.write("," + String.join(",", List.of(learnedPlan.getKind().name(), String.valueOf(learnedGate.getEligible()),
                            planner.phraseRejection(learnedTail, learnedHead, 16000, 8000),
                            String.valueOf(learnedTail.getConfidence()), String.valueOf(learnedHead.getConfidence()),
                            ta == null ? "0" : String.valueOf(ta.getDownbeatsMs().size()), hb == null ? "0" : String.valueOf(hb.getDownbeatsMs().size()),
                            ta == null ? "" : String.valueOf(ta.getMeter()), hb == null ? "" : String.valueOf(hb.getMeter()),
                            ta == null ? "" : String.valueOf(ta.getDownbeatConfidence()), hb == null ? "" : String.valueOf(hb.getDownbeatConfidence()),
                            String.join("|", learnedBlockers),
                            ta == null ? "" : String.valueOf(ta.getMeterConfidence()), hb == null ? "" : String.valueOf(hb.getMeterConfidence()),
                            ta == null ? "" : String.valueOf(ta.getPhraseConfidence()), hb == null ? "" : String.valueOf(hb.getPhraseConfidence()),
                            ta == null ? "0" : String.valueOf(ta.getSectionChangesMs().size()), hb == null ? "0" : String.valueOf(hb.getSectionChangesMs().size()),
                            String.valueOf(learnedProfile.getVocalDuckDb()),
                            onnxPlaylistSamples.getOrDefault(i + ":" + j, ""),
                            String.valueOf(learnedPlan.getBlendMs()), String.valueOf(learnedPlan.getEntrySkipMs()),
                            String.valueOf(learnedPlan.getInitialTempoRatio()), headRole,
                            String.join("|", learnedProfile.getTechniques()))));
                    } else writer.write(",".repeat(25));
                    writer.newLine();
                    count++;
                }
            }
        }
        System.out.printf("%d recordings, %d decoded excerpts, %d directed decisions%n", paths.size(), edges.size() * 2, count);
    }

    static String millis(List<Integer> items) {
        return items.stream().map(Object::toString).collect(java.util.stream.Collectors.joining("|"));
    }

    static String keyName(com.ytmrs.lossless.player.LocalKey key) {
        return key == null ? "" : key.getRoot() + (key.getMinor() ? "m" : "M");
    }

    static void diagnosePairs(String ffmpeg, Path sourcesDir, Path gridsCsv, Path rejectionsCsv, Path outJsonl) throws Exception {
        var grids = readGrids(gridsCsv);
        var pairs = new ArrayList<String[]>();
        try (var lines = Files.lines(rejectionsCsv)) {
            lines.skip(1).filter(l -> !l.isBlank()).forEach(line -> {
                var fields = line.split(",", -1);
                if (fields.length >= 2) {
                    pairs.add(new String[]{fields[0].trim(), fields[1].trim()});
                }
            });
        }
        var headCache = new java.util.HashMap<String, BeatAnalysis>();
        var tailCache = new java.util.HashMap<String, BeatAnalysis>();
        for (var pair : pairs) {
            for (int side = 0; side < 2; side++) {
                String name = pair[side];
                if (side == 0 && !tailCache.containsKey(name)) {
                    var tail = analyzeSlice(ffmpeg, sourcesDir.resolve(name), true);
                    var grid = java.util.Objects.requireNonNull(grids.get(name + ":tail"), "Missing tail grid for " + name);
                    tailCache.put(name, com.ytmrs.lossless.player.RhythmEvidenceKt.withLearnedGrid(
                        tail.analysis(), grid, true, tail.levels(), AutoMixPlanner.WINDOW_MS));
                } else if (side == 1 && !headCache.containsKey(name)) {
                    var head = analyzeSlice(ffmpeg, sourcesDir.resolve(name), false);
                    var grid = java.util.Objects.requireNonNull(grids.get(name + ":head"), "Missing head grid for " + name);
                    headCache.put(name, com.ytmrs.lossless.player.RhythmEvidenceKt.withLearnedGrid(
                        head.analysis(), grid, false, head.levels(), AutoMixPlanner.WINDOW_MS));
                }
            }
        }
        if (outJsonl.getParent() != null) Files.createDirectories(outJsonl.getParent());
        int selected = 0;
        var reasons = new java.util.LinkedHashMap<String, Integer>();
        try (var writer = Files.newBufferedWriter(outJsonl)) {
            for (var pair : pairs) {
                var tailA = tailCache.get(pair[0]);
                var headB = headCache.get(pair[1]);
                var diag = planner.diagnosePhraseSearch(tailA, headB, 16000L, 8000);
                writer.write(diag.toJsonLine(pair[0], pair[1]));
                writer.newLine();
                if (diag.getSelectedPlanKind() != null) {
                    selected++;
                } else {
                    String r = java.util.Objects.toString(diag.getGateRejectionReason(), "unknown");
                    reasons.merge(r, 1, Integer::sum);
                }
            }
        }
        System.out.printf(Locale.ROOT, "Diagnosed %d pairs: selected=%d, rejected=%d, reasons=%s%n",
            pairs.size(), selected, pairs.size() - selected, reasons);
    }

    public static void main(String[] args) throws Exception {
        if (args.length == 6 && args[0].equals("--diagnose-pairs")) {
            diagnosePairs(args[1], Path.of(args[2]), Path.of(args[3]), Path.of(args[4]), Path.of(args[5]));
            return;
        }
        if (args.length == 4 && args[3].equals("--rhythm")) {
            try (var writer = Files.newBufferedWriter(Path.of(args[2])); var files = Files.list(Path.of(args[1]))) {
                writer.write("file,bpm,confidence,beat_ms,downbeat_ms,elapsed_ms\n");
                for (Path path : files.filter(f -> f.getFileName().toString().endsWith(".wav")).sorted().toList()) {
                    long start = System.nanoTime();
                    var analysis = analyze(args[0], path, false);
                    var rhythm = analysis.getRhythm();
                    var beats = rhythm == null ? "" : millis(rhythm.getObservedBeatsMs());
                    var downbeats = rhythm == null ? "" : millis(rhythm.getDownbeatsMs());
                    writer.write(String.format(Locale.ROOT, "%s,%s,%s,%s,%s,%.2f%n", path.getFileName(),
                            analysis.getBpm(), analysis.getConfidence(), beats, downbeats, (System.nanoTime()-start)/1e6));
                }
            }
            return;
        }
        if (args.length != 3 && args.length != 5) throw new IllegalArgumentException("Expected ffmpeg, directory, output CSV, and optionally two filenames");
        List<Path> paths;
        try (var files = Files.list(Path.of(args[1]))) {
            paths = files.filter(p -> p.getFileName().toString().matches("([0-9]{6}\\.mp3|ia-[a-f0-9]{40}\\.flac)")).sorted().toList();
        }
        if (args.length == 5 && !args[3].equals("--onnx-grid")) {
            Path source = Path.of(args[1]);
            paths = List.of(source.resolve(args[3]), source.resolve(args[4]));
        }
        if (args.length == 3 || args[3].equals("--onnx-grid")) {
            allPairs(args, paths);
            return;
        }
        if (paths.size() < 2) throw new IllegalArgumentException("At least two recordings required");
        try (var writer = Files.newBufferedWriter(Path.of(args[2]))) {
            writer.write("from,to,kind,tail_bpm_est,head_bpm_est,tail_confidence,head_confidence,overlap_ms,entry_ms,tempo_ratio,decode_analysis_plan_ms\n");
            for (int i = 0; i < paths.size(); i++) {
                Path a = paths.get(i), b = paths.get((i + 1) % paths.size());
                long started = System.nanoTime();
                var tail = analyze(args[0], a, true);
                var head = analyze(args[0], b, false);
                AutoMixPlan p = planner.planAutoMix(TransitionMode.AUTOMIX, 5, false, false, tail, head, 16000, 8000);
                writer.write(String.format(Locale.ROOT,"%s,%s,%s,%s,%s,%.4f,%.4f,%d,%d,%.5f,%.2f%n",
                        a.getFileName(), b.getFileName(), p.getKind(), tail.getBpm(), head.getBpm(),
                        tail.getConfidence(), head.getConfidence(), p.getBlendMs(), p.getEntrySkipMs(),
                        p.getInitialTempoRatio(), (System.nanoTime() - started) / 1e6));
                writer.flush();
            }
        }
    }
}

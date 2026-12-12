//! Bounded, offline AutoMix search. The desktop playback thread never calls this module.

use std::collections::HashSet;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, ensure};
use rodio::{Decoder, Source};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use super::analyze_mix_edge;
use super::automation::{DjStrategy, TransitionTimeline, build_strategy_timeline, render_timeline};
use crate::mix::BeatAnalysis;

const VERSION: u32 = 1;
const DSP_VERSION: &str = "timeline-offline-v1";
const RATE: u32 = 48_000;
const CONTEXT_MS: u32 = 2_000;
const EDGE: Duration = Duration::from_secs(70);
const MAX_RENDER_MS: u64 = 180_000;

pub(super) mod incoming;

struct TrackEdge {
    hash: String,
    pcm: Vec<f32>,
    rate: u32,
    start_ms: u64,
    analysis: BeatAnalysis,
    levels_db: Vec<f32>,
}

impl TrackEdge {
    fn open(path: &Path, tail: bool) -> Result<Self> {
        let mut decoder = Decoder::try_from(File::open(path)?)?;
        let rate = decoder.sample_rate().get();
        let channels = usize::from(decoder.channels().get());
        ensure!((1..=2).contains(&channels), "candidate renderer supports mono or stereo");
        let from = if tail {
            decoder.total_duration().context("source has no seekable duration")?.saturating_sub(EDGE)
        } else {
            Duration::ZERO
        };
        if !from.is_zero() {
            decoder.try_seek(from)?;
        }
        let limit = EDGE.as_secs() as usize * rate as usize * channels;
        let decoded: Vec<_> = decoder.take(limit).collect();
        let decoded = &decoded[..decoded.len() / channels * channels];
        let pcm = if channels == 1 {
            decoded.iter().flat_map(|&value| [value, value]).collect()
        } else {
            decoded.to_vec()
        };
        ensure!(pcm.len() >= rate as usize * 4 && pcm.iter().all(|x| x.is_finite()), "invalid or short audio");
        let duration = Duration::from_secs_f64((pcm.len() / 2) as f64 / f64::from(rate));
        let mut source = rodio::buffer::SamplesBuffer::new(
            rodio::ChannelCount::new(2).unwrap(), rodio::SampleRate::new(rate).unwrap(), pcm.clone(),
        );
        let (levels_db, analysis) = analyze_mix_edge(&mut source, duration);
        let mut file = BufReader::new(File::open(path)?);
        let mut digest = Sha256::new();
        let mut block = [0; 64 * 1024];
        loop {
            let count = file.read(&mut block)?;
            if count == 0 { break; }
            digest.update(&block[..count]);
        }
        Ok(Self { hash: format!("{:x}", digest.finalize()), pcm, rate, start_ms: from.as_millis() as u64, analysis, levels_db })
    }

    fn len_ms(&self) -> u32 {
        (self.pcm.len() as u64 / 2 * 1000 / u64::from(self.rate)) as u32
    }
}

#[derive(Clone, Serialize)]
struct Candidate {
    out_ms: u32,
    timeline: TransitionTimeline,
    fixed: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Mutation {
    focus: Focus,
    out_ms: u32,
    in_ms: u32,
    overlap_ms: u32,
    strategy: DjStrategy,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Focus { VocalHandoff, BassHandoff, PhraseAlignment }

impl Mutation {
    fn is_parent(&self, candidate: &Candidate) -> bool {
        self.out_ms == candidate.out_ms && self.in_ms == candidate.timeline.entry_skip_ms
            && self.overlap_ms == candidate.timeline.duration_ms && self.strategy == candidate.timeline.strategy
    }

    fn accepts(&self, candidate: &Candidate, beat_ms: u32) -> bool {
        let timeline = &candidate.timeline;
        let shifted_cue = self.in_ms.abs_diff(timeline.entry_skip_ms) >= 350;
        let shifted_out = self.out_ms.abs_diff(candidate.out_ms) >= beat_ms.max(350);
        let shifted_overlap = self.overlap_ms.abs_diff(timeline.duration_ms) >= beat_ms.max(350);
        let different_strategy = timeline.strategy != self.strategy;
        match self.focus {
            Focus::VocalHandoff =>
                shifted_cue || (shifted_overlap && timeline.duration_ms < self.overlap_ms)
                || (different_strategy && matches!(timeline.strategy, DjStrategy::VocalHandoff
                    | DjStrategy::VocalCallAndResponse | DjStrategy::InstrumentalBridge)),
            Focus::BassHandoff => different_strategy && timeline.strategy == DjStrategy::BassHandoff,
            Focus::PhraseAlignment => shifted_cue || shifted_out || shifted_overlap,
        }
    }
}

fn same_render_neighborhood(a: &Candidate, b: &Candidate) -> bool {
    a.fixed == b.fixed
        && a.timeline.strategy == b.timeline.strategy
        && a.out_ms.abs_diff(b.out_ms) < 350
        && a.timeline.entry_skip_ms.abs_diff(b.timeline.entry_skip_ms) < 350
        && a.timeline.duration_ms.abs_diff(b.timeline.duration_ms) < 350
        && (a.timeline.initial_tempo_ratio - b.timeline.initial_tempo_ratio).abs() < 0.002
}

fn frame(ms: u32, rate: u32) -> usize {
    (u64::from(ms) * u64::from(rate) / 1000) as usize
}

fn candidates(a: &TrackEdge, b: &TrackEdge, incoming_cues: &[incoming::Cue]) -> Vec<Candidate> {
    let tail = &a.analysis;
    let head = &b.analysis;
    let end = a.len_ms().saturating_sub(tail.trailing_silence_ms);
    let fixed_duration = 3_000u32.min(end.saturating_sub(CONTEXT_MS));
    let mut fixed = build_strategy_timeline(DjStrategy::HarmonicBlend, None, None, fixed_duration, 0, 1.0, RATE);
    fixed.duration_ms = fixed_duration;
    fixed.entry_skip_ms = 0;
    fixed.initial_tempo_ratio = 1.0;
    fixed.quality_score = 0.0;
    for k in &mut fixed.sampled_curve {
        let angle = k.norm_t * std::f32::consts::FRAC_PI_2;
        k.gain_a = angle.cos().max(0.0);
        k.gain_b = angle.sin();
        k.tempo_ratio = 1.0;
        k.low_eq_a = 0.0;
        k.mid_eq_a = 0.0;
        k.high_eq_a = 0.0;
        k.low_eq_b = 0.0;
        k.mid_eq_b = 0.0;
        k.high_eq_b = 0.0;
        k.bass_handoff_active = false;
        k.vocal_handoff_active = false;
        k.filter_cutoff_hz_a = 0.0;
        k.filter_cutoff_hz_b = 0.0;
        k.echo_send_a = 0.0;
    }
    let mut list = vec![Candidate { out_ms: end.saturating_sub(fixed_duration), timeline: fixed, fixed: true }];
    let mut outgoing = Vec::new();
    let mut spans = vec![4_200];
    if let Some(grid) = &tail.rhythm {
        outgoing.extend(grid.section_boundaries.iter().filter(|mark| mark.delta_db <= 0.0)
            .map(|mark| mark.time_ms).filter(|&ms| ms + 2_400 < end).rev().take(4));
        if let Some(meter) = grid.meter.filter(|_| grid.meter_confidence >= 0.5) {
            let bar_ms = tail.beat_period_ms * meter;
            if bar_ms > 0 {
                spans.extend([2, 4, 8, 16, 32].map(|bars| bars * bar_ms)
                    .into_iter().filter(|&ms| (2_400..=60_000).contains(&ms)));
            }
        }
    }
    spans.sort_unstable();
    spans.dedup();
    let tempo = tail.bpm.zip(head.bpm)
        .filter(|_| tail.confidence >= 0.5 && head.confidence >= 0.5)
        .filter(|_| [tail, head].iter().all(|edge| edge.rhythm.as_ref()
            .and_then(|grid| grid.drift_percent).is_some_and(|drift| drift.abs() <= 3.0)))
        .and_then(|(a, b)| [a / b, 2.0 * a / b, a / (2.0 * b)].into_iter()
            .find(|ratio| (0.96..=1.04).contains(ratio)))
        .unwrap_or(1.0);
    let mut eligible = Vec::new();
    let mut keys = HashSet::new();
    for span in spans {
        for cue in incoming_cues.iter().filter(|cue| cue.accepted).map(|cue| cue.ms) {
            for strategy in DjStrategy::ALL {
                // This engine requires a verified loop region before it can trim or repeat source PCM.
                if strategy == DjStrategy::IntelligentLooping { continue; }
                let tl = build_strategy_timeline(strategy, Some(tail), Some(head), span, cue, tempo, RATE);
                if !tl.eligible || tl.natural_fallback_preferred || (strategy == DjStrategy::TempoBridge && tempo == 1.0) { continue; }
                let nominal = end.saturating_sub(tl.duration_ms);
                for at in outgoing.iter().copied().filter(|&at| at.abs_diff(nominal) <= 4_000).take(2)
                    .chain(std::iter::once(nominal)) {
                    if at + tl.duration_ms > end || !keys.insert((strategy, at, cue, tl.duration_ms)) { continue; }
                    eligible.push(Candidate { out_ms: at, timeline: tl.clone(), fixed: false });
                }
            }
        }
    }
    // Reserve a slot for every distinct cue before adding repeated cues. This
    // ordering is for coverage under a render budget, independent of quality.
    let mut cues = HashSet::new();
    let mut strategies = HashSet::new();
    let (cue_leaders, rest): (Vec<_>, Vec<_>) = eligible.into_iter()
        .partition(|c| cues.insert(c.timeline.entry_skip_ms));
    strategies.extend(cue_leaders.iter().map(|c| c.timeline.strategy));
    let (strategy_leaders, rest): (Vec<_>, Vec<_>) = rest.into_iter()
        .partition(|c| strategies.insert(c.timeline.strategy));
    list.extend(cue_leaders);
    list.extend(strategy_leaders);
    list.extend(rest);
    list
}

#[derive(Serialize)]
struct AudioAsset {
    path: String,
    sample_rate_hz: u32,
    channels: u8,
    frames: usize,
    format: &'static str,
}

#[derive(Serialize)]
struct Span {
    start_frame: usize,
    end_frame: usize,
}

#[derive(Serialize)]
struct Request<'a> {
    schema_version: u32,
    candidate_id: String,
    capture_type: &'static str,
    source_a: &'a AudioAsset,
    source_b: &'a AudioAsset,
    source_a_excerpt_start_ms: u64,
    source_b_excerpt_start_ms: u64,
    render: AudioAsset,
    mix_out_source_ms: u64,
    mix_in_source_ms: u64,
    before: Span,
    transition: Span,
    after: Span,
}

#[derive(Serialize)]
struct Technical {
    passed: bool,
    sample_peak: Option<f32>,
    transition_silence_ms: f64,
}

fn technical(audio: &[f32], start: usize, stop: usize) -> Technical {
    let mut peak = 0.0f32;
    let mut finite = true;
    for sample in audio {
        peak = peak.max(sample.abs());
        finite &= sample.is_finite();
    }
    let mut longest = 0;
    let mut silence = 0;
    for samples in audio[start * 2..stop * 2].chunks_exact(2) {
        silence = if samples.iter().all(|x| x.abs() < 0.0001) { silence + 1 } else { 0 };
        longest = longest.max(silence);
    }
    let ms = longest as f64 * 1000.0 / f64::from(RATE);
    Technical { passed: finite && peak > 0.0001 && peak < 1.0 && ms < 50.0, sample_peak: finite.then_some(peak), transition_silence_ms: ms }
}

fn audio_asset(dir: &Path, name: &str, rate: u32, pcm: &[f32]) -> Result<AudioAsset> {
    let relative = format!("audio/{name}.wav");
    let path = dir.join(&relative);
    if !path.exists() {
        let size = u32::try_from(pcm.len() * 4)?;
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
        let temp = path.with_extension(format!("{nonce}.tmp"));
        let result = (|| -> Result<()> {
            let mut file = BufWriter::new(File::create(&temp)?);
            file.write_all(b"RIFF")?;
            file.write_all(&(size + 36).to_le_bytes())?;
            file.write_all(b"WAVEfmt \x10\x00\x00\x00\x03\x00\x02\x00")?;
            file.write_all(&rate.to_le_bytes())?;
            file.write_all(&(rate * 8).to_le_bytes())?;
            file.write_all(b"\x08\x00\x20\x00data")?;
            file.write_all(&size.to_le_bytes())?;
            for sample in pcm {
                file.write_all(&sample.to_le_bytes())?;
            }
            file.flush()?;
            drop(file);
            match fs::rename(&temp, &path) {
                Err(_) if path.exists() => fs::remove_file(&temp)?,
                result => result?,
            }
            Ok(())
        })();
        if result.is_err() { let _ = fs::remove_file(&temp); }
        result?;
    }
    Ok(AudioAsset { path: relative, sample_rate_hz: rate, channels: 2, frames: pcm.len() / 2, format: "wav_float32_le" })
}

pub(crate) fn run_cli(args: impl Iterator<Item = OsString>) -> Result<()> {
    let args: Vec<_> = args.collect();
    ensure!((3..=6).contains(&args.len()), "usage: --automix-candidates TRACK_A TRACK_B OUTPUT_DIR [TOP_K] [DEADLINE_SECONDS] [MUTATION_JSON]");
    let top_k = args.get(3).map(|s| s.to_string_lossy().parse::<usize>()).transpose()?.unwrap_or(8);
    let seconds = args.get(4).map(|s| s.to_string_lossy().parse::<u64>()).transpose()?.unwrap_or(90);
    ensure!((1..=32).contains(&top_k) && (1..=3_600).contains(&seconds), "invalid budget");
    let mutation: Option<Mutation> = args.get(5).map(|path| -> Result<_> {
        Ok(serde_json::from_reader(BufReader::new(File::open(path)?))?)
    }).transpose()?;
    let deadline = Instant::now() + Duration::from_secs(seconds);
    let a = TrackEdge::open(Path::new(&args[0]), true).context("analyze outgoing source")?;
    let b = TrackEdge::open(Path::new(&args[1]), false).context("analyze incoming source")?;
    ensure!(a.hash != b.hash, "source pair contains the same recording file twice");
    let dir = PathBuf::from(&args[2]);
    fs::create_dir_all(dir.join("audio"))?;
    let a_asset = audio_asset(&dir, &format!("{}-{}-{}", a.hash, a.start_ms, DSP_VERSION), a.rate, &a.pcm)?;
    let b_asset = audio_asset(&dir, &format!("{}-0-{}", b.hash, DSP_VERSION), b.rate, &b.pcm)?;
    let mut requests = Vec::new();
    let mut internal = Vec::new();
    let mut selected = None;
    let mut used_ms = 0;
    let mut attempts = 0;
    let mut neighborhoods = Vec::new();
    let mut pruned_near_duplicates = 0;
    let incoming_cues = incoming::discover(&b.analysis, &b.levels_db, super::MIX_ANALYSIS_WINDOW_MS);
    let mut shortlist = candidates(&a, &b, &incoming_cues);
    if let Some(edit) = &mutation {
        shortlist.retain(|candidate| candidate.fixed || edit.is_parent(candidate)
            || edit.accepts(candidate, a.analysis.beat_period_ms));
        shortlist.sort_by_key(|candidate| if candidate.fixed { 0 } else if edit.is_parent(candidate) { 1 } else { 2 });
    }
    for candidate in shortlist {
        if attempts >= top_k || Instant::now() >= deadline { break; }
        let duration = candidate.timeline.duration_ms;
        let context = frame(CONTEXT_MS, RATE);
        let out_end = candidate.out_ms + duration;
        // Allow additional input for WSOLA synthesis lookahead and maximum permitted speed.
        let b_end = candidate.timeline.entry_skip_ms + ((duration + CONTEXT_MS) * 108 / 100) + 100;
        let cost = u64::from(duration + 2 * CONTEXT_MS);
        if duration < 500 || candidate.out_ms < CONTEXT_MS + 5 || b_end > b.len_ms()
            || out_end > a.len_ms() || used_ms + cost > MAX_RENDER_MS { continue; }
        if neighborhoods.iter().any(|other| same_render_neighborhood(&candidate, other)) {
            pruned_near_duplicates += 1;
            continue;
        }
        used_ms += cost;
        attempts += 1;
        let cache_key = serde_json::to_vec(&(DSP_VERSION, RATE, CONTEXT_MS, &a.hash, &b.hash, a.start_ms, b.start_ms, &candidate))?;
        let digest = format!("{:x}", Sha256::digest(cache_key));
        let path = dir.join("audio").join(format!("{digest}.wav"));
        let expected = context * 2 + frame(duration, RATE);
        let cached = match fs::read(path) {
            Ok(raw) => {
                ensure!(raw.len() == 44 + expected * 8 && raw.starts_with(b"RIFF"), "invalid cached audio for candidate {digest}");
                Some(raw)
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(error) => return Err(error.into()),
        };
        let pcm = if let Some(bytes) = cached {
            bytes[44..].chunks_exact(4).map(|s| f32::from_le_bytes(s.try_into().unwrap())).collect()
        } else {
            let from_a = frame(candidate.out_ms - CONTEXT_MS - 5, a.rate) * 2;
            let to_a = frame(out_end, a.rate) * 2;
            let to_b = frame(b_end, b.rate) * 2;
            render_timeline(&a.pcm[from_a..to_a], a.rate, &b.pcm[..to_b], b.rate,
                &candidate.timeline, RATE, context, candidate.fixed)
        };
        if pcm.len() != expected * 2 { continue; }
        let start = context;
        let end = start + frame(duration, RATE);
        let verdict = technical(&pcm, start, end);
        neighborhoods.push(candidate.clone());
        let render = audio_asset(&dir, &digest, RATE, &pcm)?;
        let request = Request {
            schema_version: VERSION, candidate_id: digest.clone(), capture_type: "offline_production_dsp_primitives",
            source_a: &a_asset, source_b: &b_asset, render,
            source_a_excerpt_start_ms: a.start_ms, source_b_excerpt_start_ms: b.start_ms,
            mix_out_source_ms: a.start_ms + u64::from(candidate.out_ms),
            mix_in_source_ms: b.start_ms + u64::from(candidate.timeline.entry_skip_ms),
            before: Span { start_frame: 0, end_frame: start },
            transition: Span { start_frame: start, end_frame: end },
            after: Span { start_frame: end, end_frame: expected },
        };
        if verdict.passed && candidate.fixed {
            selected = Some(digest.clone());
        }
        internal.push(serde_json::json!({"id": digest, "candidate": candidate, "technical": verdict}));
        requests.push(request);
    }
    // Keep the blind payload independent of the planner's internal ranking.
    requests.sort_by(|a, b| a.candidate_id.cmp(&b.candidate_id));
    fs::write(dir.join("evaluation-requests.json"), serde_json::to_vec_pretty(&requests)?)?;
    fs::write(dir.join("engine-report.json"), serde_json::to_vec_pretty(&serde_json::json!({
        "schema_version": VERSION, "dsp_version": DSP_VERSION, "evaluator": "deterministic_technical_only",
        "requested_top_k": top_k, "render_attempts": attempts, "render_budget_ms_used": used_ms,
        "pruned_near_duplicate_candidates": pruned_near_duplicates,
        "provisional_selection": selected, "incoming_cues": incoming_cues, "items": internal
    }))?)?;
    ensure!(!requests.is_empty(), "no candidate could be rendered within the configured budget");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn technical_gate_detects_silence_within_overlap_only() {
        let mut samples = vec![0.2; 4_800 * 2];
        samples[..2_400 * 2].fill(0.0);
        assert!(technical(&samples, 2_400, 4_800).passed);
        let verdict = technical(&samples, 0, 4_800);
        assert!(!verdict.passed);
        assert_eq!(verdict.transition_silence_ms, 50.0);
        samples[4_900] = f32::NAN;
        let verdict = technical(&samples, 2_400, 4_800);
        assert!(!verdict.passed);
        assert_eq!(verdict.sample_peak, None);
    }
}

//! Queue mix modes (AI Mix, Artist, Album, Mood, Genre, Similar/Autoplay) and
//! AutoMix transition cue math (tempo/beat onset estimation & intro/outro cue detection).

use std::collections::{HashMap, HashSet, VecDeque};
use std::f64::consts::PI;
use std::path::Path;

use realfft::RealFftPlanner;
use sha2::{Digest, Sha256};

use crate::model::Track;

pub const MOOD_PRESETS: [&str; 8] = [
    "Chill",
    "Energy",
    "Focus",
    "Late Night",
    "Melancholic",
    "Workout",
    "Romance",
    "Party",
];

pub const GENRE_PRESETS: [&str; 10] = [
    "Pop",
    "V-Pop",
    "Ballad",
    "Indie",
    "R&B",
    "Hip-Hop",
    "EDM",
    "Lo-Fi",
    "Rock",
    "Jazz",
];

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub enum QueueMixMode {
    #[default]
    Similar,
    AiMix,
    Artist,
    Album,
    Mood(String),
    Genre(String),
}

impl QueueMixMode {
    pub fn key(&self) -> String {
        match self {
            Self::Similar => "similar".to_owned(),
            Self::AiMix => "ai".to_owned(),
            Self::Artist => "artist".to_owned(),
            Self::Album => "album".to_owned(),
            Self::Mood(m) => format!("mood:{m}"),
            Self::Genre(g) => format!("genre:{g}"),
        }
    }

    pub fn from_key(raw: &str) -> Self {
        let s = raw.trim();
        if s == "ai" {
            Self::AiMix
        } else if s == "artist" {
            Self::Artist
        } else if s == "album" {
            Self::Album
        } else if let Some(m) = s.strip_prefix("mood:") {
            let v = m.trim();
            Self::Mood(if v.is_empty() { MOOD_PRESETS[0].to_owned() } else { v.to_owned() })
        } else if let Some(g) = s.strip_prefix("genre:") {
            let v = g.trim();
            Self::Genre(if v.is_empty() { GENRE_PRESETS[0].to_owned() } else { v.to_owned() })
        } else {
            Self::Similar
        }
    }

    pub fn short_label(&self) -> String {
        match self {
            Self::Similar => crate::tr!("queue-mix-similar").to_owned(),
            Self::AiMix => crate::tr!("queue-mix-ai").to_owned(),
            Self::Artist => crate::tr!("queue-mix-artist").to_owned(),
            Self::Album => crate::tr!("queue-mix-album").to_owned(),
            Self::Mood(m) => format!("{}: {m}", crate::tr!("queue-mix-mood")),
            Self::Genre(g) => format!("{}: {g}", crate::tr!("queue-mix-genre")),
        }
    }
}

fn norm_key_part(s: &str) -> String {
    s.trim()
        .to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric() || c.is_whitespace())
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn track_dedupe_signature(t: &Track) -> String {
    let title = norm_key_part(&t.title);
    let artist = t.artists.first().map(|a| norm_key_part(&a.name)).unwrap_or_default();
    format!("{title}::{artist}")
}

/// Deduplicates candidate tracks against `seed` and interleaves across pools and primary
/// artists so recommendations flow naturally without repeating the same artist back-to-back.
pub fn diversity_interleave(
    seed: &Track,
    pools: Vec<Vec<Track>>,
    keep_artist_focus: bool,
    limit: usize,
) -> Vec<Track> {
    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut seen_sigs: HashSet<String> = HashSet::new();
    seen_ids.insert(seed.id.clone());
    seen_sigs.insert(track_dedupe_signature(seed));

    let mut clean_pools: Vec<VecDeque<Track>> = Vec::with_capacity(pools.len());
    for pool in pools {
        let mut q = VecDeque::new();
        for t in pool {
            if t.id.is_empty() || t.title.trim().is_empty() {
                continue;
            }
            let sig = track_dedupe_signature(&t);
            if seen_ids.insert(t.id.clone()) && seen_sigs.insert(sig) {
                q.push_back(t);
            }
        }
        if !q.is_empty() {
            clean_pools.push(q);
        }
    }

    if clean_pools.is_empty() || limit == 0 {
        return Vec::new();
    }

    // First round-robin pull from pools while enforcing max variety when desired.
    let mut raw = Vec::new();
    while raw.len() < limit * 2 && clean_pools.iter().any(|p| !p.is_empty()) {
        for pool in &mut clean_pools {
            if let Some(t) = pool.pop_front() {
                raw.push(t);
            }
        }
    }

    if keep_artist_focus {
        raw.truncate(limit);
        return raw;
    }

    // Spread tracks by the same primary artist across the list.
    let mut buckets: HashMap<String, VecDeque<Track>> = HashMap::new();
    let mut artist_order: VecDeque<String> = VecDeque::new();
    for t in raw {
        let a = t
            .artists
            .first()
            .map(|x| norm_key_part(&x.name))
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| t.id.clone());
        if !buckets.contains_key(&a) {
            artist_order.push_back(a.clone());
        }
        buckets.entry(a).or_default().push_back(t);
    }

    let mut out = Vec::with_capacity(limit);
    let mut last_artist = String::new();
    while out.len() < limit && !artist_order.is_empty() {
        let n = artist_order.len();
        let mut picked = false;
        for _ in 0..n {
            let Some(artist) = artist_order.pop_front() else { break };
            if artist == last_artist && artist_order.iter().any(|other| other != &last_artist) {
                artist_order.push_back(artist);
                continue;
            }
            if let Some(q) = buckets.get_mut(&artist)
                && let Some(t) = q.pop_front()
            {
                last_artist = artist.clone();
                out.push(t);
                if !q.is_empty() {
                    artist_order.push_back(artist);
                } else {
                    buckets.remove(&artist);
                }
                picked = true;
                break;
            }
        }
        if !picked {
            break;
        }
    }
    out
}

/// Persisted playback transition mode shared across UI and audio pipeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TransitionMode {
    Off,
    Crossfade,
    #[default]
    AutoMix,
}

impl TransitionMode {
    pub fn from_key(key: &str) -> Option<Self> {
        match key.trim().to_ascii_lowercase().as_str() {
            "off" => Some(Self::Off),
            "crossfade" => Some(Self::Crossfade),
            "automix" => Some(Self::AutoMix),
            _ => None,
        }
    }

    pub fn key(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Crossfade => "crossfade",
            Self::AutoMix => "automix",
        }
    }

    /// Migrates legacy boolean flags (`crossfade`, `automix`) into `TransitionMode`.
    pub fn migrate(mode_key: Option<&str>, legacy_crossfade: Option<bool>, legacy_automix: Option<bool>) -> Self {
        if let Some(m) = mode_key.and_then(Self::from_key) {
            return m;
        }
        match (legacy_automix, legacy_crossfade) {
            (Some(true), _) => Self::AutoMix,
            (_, Some(true)) => Self::Crossfade,
            (Some(false), Some(false)) | (Some(false), None) | (None, Some(false)) => Self::Off,
            (None, None) => Self::AutoMix,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum SectionRole {
    #[default]
    Intro,
    Verse,
    Chorus,
    Breakdown,
    Outro,
}

#[derive(Debug, Clone, Copy, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct SectionBoundary {
    pub time_ms: u32,
    pub novelty: f32,
    pub role: SectionRole,
    pub delta_db: f32,
}

#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct LocalKey {
    pub root: usize,
    pub minor: bool,
    pub confidence: f64,
}

impl LocalKey {
    pub fn camelot_code(&self) -> u32 {
        // Map chromatic root C=0..B=11 into Camelot 1..12 matching Kotlin Tonality
        let base = if self.minor { (self.root + 3) % 12 } else { self.root };
        ((base * 7) % 12) as u32 + 1
    }

    pub fn is_compatible(&self, other: &Self) -> bool {
        if self.confidence < 0.12 || other.confidence < 0.12 {
            return true;
        }
        let a = self.camelot_code() as i32;
        let b = other.camelot_code() as i32;
        if self.minor == other.minor {
            let diff = ((a - b).abs()).min(12 - (a - b).abs());
            diff <= 1
        } else {
            a == b
        }
    }
}

/// 36-bin Goertzel chroma + Krumhansl-Kessler local key estimator matching Kotlin `Tonality`.
pub struct Tonality {
    rates: [f64; 36],
    s1: [f64; 36],
    s2: [f64; 36],
    energies: [f64; 36],
    samples: usize,
}

impl Tonality {
    pub fn new(sample_rate: u32) -> Self {
        let sr = sample_rate.max(8_000) as f64;
        let mut rates = [0.0f64; 36];
        for bin in 0..36 {
            let semi = bin as f64 - 9.0; // A4=440 down/up across 3 octaves (C3..B5)
            let freq = 261.6255653 * 2.0f64.powf(bin as f64 / 12.0) * 0.5;
            let _ = semi;
            rates[bin] = 2.0 * (2.0 * PI * freq / sr).cos();
        }
        Self { rates, s1: [0.0; 36], s2: [0.0; 36], energies: [0.0; 36], samples: 0 }
    }

    pub fn sample(&mut self, mono: f32) {
        let x = mono as f64;
        for b in 0..36 {
            let s = x + self.rates[b] * self.s1[b] - self.s2[b];
            self.s2[b] = self.s1[b];
            self.s1[b] = s;
        }
        self.samples += 1;
        if self.samples >= 4096 {
            self.flush_block();
        }
    }

    fn flush_block(&mut self) {
        if self.samples == 0 {
            return;
        }
        for b in 0..36 {
            let e = (self.s1[b] * self.s1[b] + self.s2[b] * self.s2[b] - self.rates[b] * self.s1[b] * self.s2[b]).max(0.0);
            self.energies[b] += e;
            self.s1[b] = 0.0;
            self.s2[b] = 0.0;
        }
        self.samples = 0;
    }

    pub fn estimate(mut self) -> Option<LocalKey> {
        self.flush_block();
        let mut chroma = [0.0f64; 12];
        for b in 0..36 {
            chroma[b % 12] += self.energies[b];
        }
        let tot: f64 = chroma.iter().sum();
        if tot <= 1e-12 {
            return None;
        }
        for c in &mut chroma {
            *c /= tot;
        }
        const MAJOR: [f64; 12] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88];
        const MINOR: [f64; 12] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17];
        let corr = |profile: &[f64; 12], shift: usize| -> f64 {
            let p_mean = profile.iter().sum::<f64>() / 12.0;
            let c_mean = 1.0 / 12.0;
            let mut num = 0.0;
            let mut da = 0.0;
            let mut db = 0.0;
            for i in 0..12 {
                let x = chroma[(i + shift) % 12] - c_mean;
                let y = profile[i] - p_mean;
                num += x * y;
                da += x * x;
                db += y * y;
            }
            num / (da * db).sqrt().max(1e-12)
        };
        let mut best = LocalKey::default();
        let mut best_c = -2.0;
        let mut second_c = -2.0;
        for root in 0..12 {
            for &(prof, is_min) in &[(&MAJOR, false), (&MINOR, true)] {
                let r = corr(prof, root);
                if r > best_c {
                    second_c = best_c;
                    best_c = r;
                    best = LocalKey { root, minor: is_min, confidence: 0.0 };
                } else if r > second_c {
                    second_c = r;
                }
            }
        }
        best.confidence = (best_c.max(0.0) * (best_c - second_c).max(0.0) * 3.0).clamp(0.0, 1.0);
        Some(best)
    }
}

#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct RhythmEvidence {
    pub observed_beats_ms: Vec<u32>,
    pub local_tempo_bpm: Vec<f32>,
    pub drift_percent: Option<f32>,
    pub meter: Option<u32>,
    pub meter_confidence: f32,
    pub downbeats_ms: Vec<u32>,
    pub section_changes_ms: Vec<u32>,
    pub section_rises_ms: Vec<u32>,
    pub downbeat_confidence: Option<f32>,
    pub phrase_confidence: Option<f32>,
    pub section_boundaries: Vec<SectionBoundary>,
}

/// Bounded PCM analysis summary for a track tail (outgoing A) or head (incoming B).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct BeatAnalysis {
    pub bpm: Option<f32>,
    pub confidence: f32,
    pub beat_phase_ms: u32,
    pub beat_period_ms: u32,
    pub leading_silence_ms: u32,
    pub trailing_silence_ms: u32,
    pub natural_fade_ms: u32,
    pub slice_start_ms: u64,
    pub start_rms_db: Option<f32>,
    pub end_rms_db: Option<f32>,
    pub rhythm: Option<RhythmEvidence>,
    pub waveform: Vec<f32>,
    pub key: Option<LocalKey>,
    pub vocal_activity_mean: f32,
    pub vocal_activity_profile: Vec<f32>,
    pub spectral_centroid_hz: f32,
    pub low_energy_ratio: f32,
    pub mid_energy_ratio: f32,
    pub high_energy_ratio: f32,
    pub structural_features: Vec<f32>,
    pub structural_step_ms: u32,
    pub svd_vocal_mean: Option<f32>,
    pub svd_vocal_profile: Vec<f32>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DecodedBars {
    pub downbeats_ms: Vec<u32>,
    pub meter: Option<u32>,
    pub downbeat_confidence: f32,
    pub meter_confidence: f32,
}

/// Beat-synchronous Viterbi bar-phase and meter decoder over M in {2, 3, 4, 5, 6, 7}.
pub fn decode_viterbi_bars(beats_ms: &[f32], beat_probs: &[f32], downbeat_probs: &[f32]) -> DecodedBars {
    if beats_ms.len() < 4 || downbeat_probs.len() != beats_ms.len() {
        return DecodedBars { downbeats_ms: vec![], meter: None, downbeat_confidence: 0.0, meter_confidence: 0.0 };
    }
    if downbeat_probs.iter().filter(|&&p| p >= 0.35).count() < 2 {
        return DecodedBars { downbeats_ms: vec![], meter: None, downbeat_confidence: 0.0, meter_confidence: 0.0 };
    }
    let mut ibis: Vec<f32> = beats_ms.windows(2).map(|w| w[1] - w[0]).collect();
    ibis.sort_by(|a, b| a.total_cmp(b));
    let med_ibi = ibis.get(ibis.len() / 2).copied().unwrap_or(500.0);
    let mut kept = vec![0usize];
    for i in 1..beats_ms.len() {
        let last = *kept.last().unwrap();
        if beats_ms[i] - beats_ms[last] < 0.45 * med_ibi {
            if beat_probs.get(i).copied().unwrap_or(0.5) > beat_probs.get(last).copied().unwrap_or(0.5) {
                *kept.last_mut().unwrap() = i;
            }
        } else {
            kept.push(i);
        }
    }
    let n = kept.len();
    if n < 4 {
        return DecodedBars { downbeats_ms: vec![], meter: None, downbeat_confidence: 0.0, meter_confidence: 0.0 };
    }
    let b_ms: Vec<f32> = kept.iter().map(|&i| beats_ms[i]).collect();
    let p_b: Vec<f64> = kept.iter().map(|&i| beat_probs.get(i).copied().unwrap_or(0.85).clamp(0.01, 0.99) as f64).collect();
    let p_db: Vec<f64> = kept.iter().map(|&i| downbeat_probs[i].clamp(0.08, 0.97) as f64).collect();

    let meter_priors = [(4usize, 0.02), (3, -0.02), (2, -0.08), (6, -0.06), (5, -0.22), (7, -0.25)];
    let stay_adv = 0.985f64.ln();
    struct Cand { score: f64, meter: usize, db_idx: Vec<usize>, non_db_idx: Vec<usize> }
    let mut cands = Vec::new();
    for &(m, prior) in &meter_priors {
        if n < m.max(4) { continue; }
        let reset_pen = (0.015 / (m - 1) as f64).ln();
        let mut dp = vec![vec![-1e9f64; m]; n];
        let mut back = vec![vec![0usize; m]; n];
        let emit_fn = |i: usize, s: usize| -> f64 {
            let p = p_db[i];
            if s == 0 {
                p.ln()
            } else if (m == 4 && s == 2) || (m == 6 && s == 3) {
                (0.82 * (1.0 - p) + 0.18 * p).ln()
            } else {
                (1.0 - p).ln()
            }
        };
        for s in 0..m { dp[0][s] = emit_fn(0, s); }
        for i in 1..n {
            for s in 0..m {
                let expected_prev = (s + m - 1) % m;
                let mut best_p = f64::NEG_INFINITY;
                let mut best_prev = 0usize;
                for prev in 0..m {
                    let tr = if prev == expected_prev { stay_adv } else { reset_pen };
                    let cand = dp[i - 1][prev] + tr;
                    if cand > best_p { best_p = cand; best_prev = prev; }
                }
                dp[i][s] = best_p + emit_fn(i, s);
                back[i][s] = best_prev;
            }
        }
        let mut best_s = 0usize;
        let mut best_val = f64::NEG_INFINITY;
        for s in 0..m {
            if dp[n - 1][s] > best_val { best_val = dp[n - 1][s]; best_s = s; }
        }
        let mut states = vec![0usize; n];
        states[n - 1] = best_s;
        for i in (1..n).rev() { states[i - 1] = back[i][states[i]]; }
        let mut db_idx = Vec::new();
        let mut non_db_idx = Vec::new();
        for (i, &st) in states.iter().enumerate() {
            if st == 0 { db_idx.push(i); } else { non_db_idx.push(i); }
        }
        let mut alt_pen = 0.0f64;
        if (m == 2 || m == 3) && db_idx.len() >= 4 {
            let mut even_sum = 0.0; let mut even_cnt = 0usize;
            let mut odd_sum = 0.0; let mut odd_cnt = 0usize;
            for (k, &di) in db_idx.iter().enumerate() {
                if k % 2 == 0 { even_sum += p_db[di]; even_cnt += 1; } else { odd_sum += p_db[di]; odd_cnt += 1; }
            }
            let diff = ((even_sum / even_cnt.max(1) as f64) - (odd_sum / odd_cnt.max(1) as f64)).abs();
            if diff > 0.10 { alt_pen = 1.25 * diff; }
        }
        cands.push(Cand { score: best_val / n as f64 + prior - alt_pen, meter: m, db_idx, non_db_idx });
    }
    if cands.is_empty() {
        return DecodedBars { downbeats_ms: vec![], meter: None, downbeat_confidence: 0.0, meter_confidence: 0.0 };
    }
    cands.sort_by(|a, b| b.score.total_cmp(&a.score));
    let best = &cands[0];
    let margin = cands.get(1).map(|r| (best.score - r.score).max(0.0)).unwrap_or(0.5);
    let meter_conf = (1.0 - (-margin * 5.0).exp()).clamp(0.0, 1.0) as f32;
    let hit_rate = if best.db_idx.is_empty() { 0.0 } else {
        best.db_idx.iter().filter(|&&i| p_db[i] >= 0.45).count() as f64 / best.db_idx.len() as f64
    };
    let non_fp = if best.non_db_idx.is_empty() { 0.0 } else {
        best.non_db_idx.iter().filter(|&&i| p_db[i] >= 0.45).count() as f64 / best.non_db_idx.len() as f64
    };
    let mean_bp = p_b.iter().sum::<f64>() / p_b.len() as f64;
    let db_conf = (((0.45 * hit_rate + 0.35 * (1.0 - non_fp * 1.5).max(0.0) + 0.20 * meter_conf as f64) * mean_bp * 0.85) as f32).clamp(0.0, 1.0);
    let decoded_ms: Vec<u32> = best.db_idx.iter().map(|&i| b_ms[i].round().max(0.0) as u32).collect();
    let accepted_meter = if decoded_ms.len() >= 2 && meter_conf >= 0.20 { Some(best.meter as u32) } else { None };
    DecodedBars {
        downbeats_ms: decoded_ms,
        meter: accepted_meter,
        downbeat_confidence: db_conf,
        meter_confidence: if accepted_meter.is_some() { meter_conf } else { 0.0 },
    }
}

/// Optional Beat This! ONNX sidecar grid cached by content SHA-256 + model checksum.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearnedBeatGrid {
    pub beats: Vec<f32>,
    pub downbeats: Vec<f32>,
    #[serde(default)]
    pub beat_probs: Vec<f32>,
    #[serde(default)]
    pub downbeat_probs: Vec<f32>,
}

fn segment_foote_ssm(
    downbeats_ms: &[u32],
    meter: Option<u32>,
    structural_features: &[f32],
    step_ms: u32,
) -> (Vec<u32>, Vec<u32>, Vec<SectionBoundary>, f32) {
    const STRIDE: usize = 16;
    if meter.is_none() || downbeats_ms.len() < 3 || step_ms == 0 || structural_features.len() < STRIDE * 4 {
        return (vec![], vec![], vec![], 0.0);
    }
    let num_steps = structural_features.len() / STRIDE;
    let total_ms = num_steps as u32 * step_ms;
    let mut spans: Vec<(u32, u32)> = Vec::new();
    for w in downbeats_ms.windows(2) {
        if w[1] > w[0] { spans.push((w[0], w[1])); }
    }
    if let Some(&last_db) = downbeats_ms.last()
        && total_ms.saturating_sub(last_db) >= 800
        && spans.len() >= 2
    {
        spans.push((last_db, total_ms));
    }
    let m = spans.len();
    if m < 3 { return (vec![], vec![], vec![], 0.0); }

    let mut vecs = vec![[0.0f64; STRIDE]; m];
    let mut bar_rms = vec![-30.0f32; m];
    let mut bar_low = vec![0.3f32; m];
    let w_chroma = 0.50f64.sqrt();
    let w_timbre = 0.35f64.sqrt();
    let w_rms = 0.15f64.sqrt();
    for b in 0..m {
        let (s_ms, e_ms) = spans[b];
        let f0 = ((s_ms / step_ms) as usize).min(num_steps - 1);
        let f1 = (((e_ms + step_ms - 1) / step_ms) as usize).clamp(f0 + 1, num_steps);
        let mut acc = [0.0f64; STRIDE];
        for step in f0..f1 {
            let base = step * STRIDE;
            for d in 0..STRIDE { acc[d] += structural_features[base + d] as f64; }
        }
        let cnt = (f1 - f0).max(1) as f64;
        for d in 0..STRIDE { acc[d] /= cnt; }
        let cn = acc[0..12].iter().map(|v| v * v).sum::<f64>().sqrt().max(1e-9);
        for d in 0..12 { vecs[b][d] = (acc[d] / cn) * w_chroma; }
        let tn = acc[12..15].iter().map(|v| v * v).sum::<f64>().sqrt().max(1e-9);
        for d in 12..15 { vecs[b][d] = (acc[d] / tn) * w_timbre; }
        let rms_db = acc[15] as f32;
        bar_rms[b] = rms_db;
        bar_low[b] = acc[12] as f32;
        vecs[b][15] = (((rms_db as f64 + 45.0) / 35.0).clamp(0.0, 1.0)) * w_rms;
        let vn = vecs[b].iter().map(|v| v * v).sum::<f64>().sqrt().max(1e-9);
        for v in &mut vecs[b] { *v /= vn; }
    }

    let mut ssm = vec![vec![0.0f64; m]; m];
    for i in 0..m {
        ssm[i][i] = 1.0;
        for j in (i + 1)..m {
            let dot: f64 = (0..STRIDE).map(|d| vecs[i][d] * vecs[j][d]).sum::<f64>().clamp(0.0, 1.0);
            ssm[i][j] = dot;
            ssm[j][i] = dot;
        }
    }

    let ksize = 2usize.min((m / 2).max(1));
    let mut novelty = vec![0.0f32; m - 1];
    for b in 0..(m - 1) {
        let lo = b.saturating_sub(ksize - 1);
        let hi = (b + 1 + ksize).min(m);
        let (mut wb, mut nb) = (0.0, 0usize);
        for i in lo..=b { for j in lo..=b { wb += ssm[i][j]; nb += 1; } }
        let (mut wa, mut na) = (0.0, 0usize);
        for i in (b + 1)..hi { for j in (b + 1)..hi { wa += ssm[i][j]; na += 1; } }
        let (mut cr, mut nc) = (0.0, 0usize);
        for i in lo..=b { for j in (b + 1)..hi { cr += ssm[i][j]; nc += 1; } }
        if nb > 0 && na > 0 && nc > 0 {
            let within = 0.5 * (wb / nb as f64 + wa / na as f64);
            let cross = cr / nc as f64;
            let rms_j = ((bar_rms[b + 1] - bar_rms[b]).abs() as f64 / 8.0).min(1.0);
            novelty[b] = (((within - cross) * 1.8 + 0.15 * rms_j).max(0.0)) as f32;
        }
    }
    let mut boundaries = Vec::new();
    for b in 0..novelty.len() {
        let l_ok = b == 0 || novelty[b] >= novelty[b - 1];
        let r_ok = b + 1 == novelty.len() || novelty[b] >= novelty[b + 1];
        if l_ok && r_ok && novelty[b] >= 0.25 {
            let delta = bar_rms[b + 1] - bar_rms[b];
            let bar_idx = b + 1;
            let role = if bar_idx <= 2 && bar_rms[bar_idx] < -18.0 {
                SectionRole::Intro
            } else if delta >= 2.5 || (bar_low[bar_idx] >= 0.34 && delta >= 0.5) {
                SectionRole::Chorus
            } else if delta <= -3.0 || bar_low[bar_idx] < 0.16 {
                SectionRole::Breakdown
            } else if bar_idx >= m.saturating_sub(2) && delta < -1.0 {
                SectionRole::Outro
            } else {
                SectionRole::Verse
            };
            boundaries.push(SectionBoundary { time_ms: spans[b].1, novelty: novelty[b], role, delta_db: delta });
        }
    }
    let max_nov = novelty.iter().copied().fold(0.0f32, f32::max);
    let mut sorted = novelty.clone();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let med_nov = sorted.get(sorted.len() / 2).copied().unwrap_or(0.0);
    let prom = (max_nov - med_nov).max(0.0);
    let p_conf = if !boundaries.is_empty() { (max_nov * 1.45 + prom * 0.65).clamp(0.0, 1.0) } else { max_nov.min(0.38) };
    let changes: Vec<u32> = boundaries.iter().map(|x| x.time_ms).collect();
    let rises: Vec<u32> = boundaries.iter().filter(|x| matches!(x.role, SectionRole::Chorus | SectionRole::Verse) || x.delta_db >= -1.5).map(|x| x.time_ms).collect();
    (changes, rises, boundaries, p_conf)
}

impl BeatAnalysis {
    /// Applies a cached or ONNX-derived beatgrid onto a legacy `BeatAnalysis` envelope,
    /// preserving leading/trailing silence and natural fade measurements with safe fallback.
    pub fn with_learned_grid(&self, grid: &LearnedBeatGrid, is_tail: bool) -> Self {
        if grid.beats.len() < 8 || grid.beats.windows(2).any(|w| w[1] <= w[0]) {
            return self.clone();
        }
        let intervals: Vec<f32> = grid.beats.windows(2).map(|w| w[1] - w[0]).collect();
        let edge_len = intervals.len().min(8);
        let mut edge: Vec<f32> = if is_tail {
            intervals[intervals.len() - edge_len..].to_vec()
        } else {
            intervals[..edge_len].to_vec()
        };
        edge.sort_by(|a, b| a.total_cmp(b));
        let raw_period = edge[edge.len() / 2];
        if raw_period <= 1.0 {
            return self.clone();
        }
        let tempo = 60_000.0 / raw_period;
        let factor = if (60.0..=190.0).contains(&tempo) {
            1.0
        } else if (60.0..=190.0).contains(&(tempo * 0.5)) {
            2.0
        } else if (60.0..=190.0).contains(&(tempo * 2.0)) {
            0.5
        } else {
            return self.clone();
        };
        let period = raw_period * factor;
        let tol = (raw_period * 0.07).max(30.0);
        let stability = edge.iter().filter(|&&d| (d - raw_period).abs() <= tol).count() as f32 / edge.len() as f32;
        let mean_err = edge.iter().map(|&d| (d - raw_period).abs()).sum::<f32>() / edge.len() as f32;
        let ibi_conf = (stability * (1.0 - (mean_err / tol).clamp(0.0, 1.0))).clamp(0.0, 1.0);
        let bp_mean = if !grid.beat_probs.is_empty() {
            (grid.beat_probs.iter().sum::<f32>() / grid.beat_probs.len() as f32).clamp(0.0, 1.0)
        } else {
            ibi_conf
        };
        let conf = if !grid.beat_probs.is_empty() {
            (0.85 * ibi_conf + 0.15 * bp_mean).clamp(0.0, 1.0)
        } else {
            ibi_conf
        };

        let beat_probs = if grid.beat_probs.len() == grid.beats.len() {
            grid.beat_probs.clone()
        } else {
            vec![0.85f32; grid.beats.len()]
        };
        let db_probs = if grid.downbeat_probs.len() == grid.beats.len() {
            grid.downbeat_probs.clone()
        } else {
            grid.beats
                .iter()
                .map(|b| if grid.downbeats.iter().any(|d| (d - b).abs() <= 1.0) { 0.92 } else { 0.08 })
                .collect()
        };
        let decoded = if (factor - 1.0).abs() < 1e-4 {
            decode_viterbi_bars(&grid.beats, &beat_probs, &db_probs)
        } else {
            DecodedBars {
                downbeats_ms: grid.downbeats.iter().map(|d| d.round().max(0.0) as u32).collect(),
                meter: None,
                downbeat_confidence: 0.0,
                meter_confidence: 0.0,
            }
        };

        let (changes, rises, boundaries, p_conf) =
            segment_foote_ssm(&decoded.downbeats_ms, decoded.meter, &self.structural_features, self.structural_step_ms);

        let local: Vec<f32> = intervals
            .windows(4)
            .step_by(2)
            .map(|w| 60_000.0 / (w.iter().sum::<f32>() / 4.0 * factor))
            .collect();
        let drift = if local.len() >= 2 {
            let rel = if is_tail { &local[local.len().saturating_sub(4)..] } else { &local[..local.len().min(4)] };
            let avg = rel.iter().sum::<f32>() / rel.len() as f32;
            if avg > 0.0 {
                let hi = rel.iter().copied().fold(f32::NEG_INFINITY, f32::max);
                let lo = rel.iter().copied().fold(f32::INFINITY, f32::min);
                Some(100.0 * (hi - lo) / avg)
            } else {
                None
            }
        } else {
            None
        };

        let anchor = if is_tail { *grid.beats.last().unwrap() } else { grid.beats[0] };
        let mut next = self.clone();
        next.bpm = Some(60_000.0 / period);
        next.confidence = conf;
        next.beat_period_ms = period.round().max(1.0) as u32;
        next.beat_phase_ms = (anchor.rem_euclid(period)).round() as u32;
        next.rhythm = Some(RhythmEvidence {
            observed_beats_ms: grid.beats.iter().map(|b| b.round().max(0.0) as u32).collect(),
            local_tempo_bpm: local,
            drift_percent: drift,
            meter: decoded.meter,
            meter_confidence: decoded.meter_confidence,
            downbeats_ms: if !decoded.downbeats_ms.is_empty() {
                decoded.downbeats_ms
            } else {
                grid.downbeats.iter().map(|d| d.round().max(0.0) as u32).collect()
            },
            section_changes_ms: changes,
            section_rises_ms: rises,
            downbeat_confidence: Some(decoded.downbeat_confidence),
            phrase_confidence: Some(p_conf),
            section_boundaries: boundaries,
        });
        next
    }
}

/// Strategy resolved for transitioning from track A to track B.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum MixPlanKind {
    GaplessSequentialAlbum,
    GaplessRepeatOne,
    GaplessBitPerfect,
    PhraseMix,
    BeatMatch,
    AdaptiveFade,
    ShortEqualPowerFallback,
    Crossfade,
    StandardCut,
}

/// Concrete execution plan computed before launching/blending track B.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AutoMixPlan {
    pub kind: MixPlanKind,
    pub blend_ms: u32,
    pub entry_skip_ms: u32,
    pub initial_tempo_ratio: f32,
    pub effective_b_bpm: Option<f32>,
    pub matched: bool,
}

/// Estimates `(bpm, confidence [0..=1], beat_phase_ms)` from per-window onset energy flux.
pub fn estimate_bpm_with_confidence(flux: &[f32], window_ms: u32) -> (Option<f32>, f32, u32) {
    if flux.len() < 32 || window_ms == 0 {
        return (None, 0.0, 0);
    }
    let min_lag = (60_000.0 / (180.0 * window_ms as f32)).round() as usize;
    let max_lag = (60_000.0 / (65.0 * window_ms as f32)).round() as usize;
    let min_lag = min_lag.max(2);
    let max_lag = max_lag.min(flux.len() / 2);
    if max_lag <= min_lag {
        return (None, 0.0, 0);
    }

    let mean = flux.iter().copied().sum::<f32>() / flux.len() as f32;
    let centered: Vec<f32> = flux.iter().map(|v| (*v - mean).max(0.0)).collect();
    let total_energy: f32 = centered.iter().map(|v| v * v).sum();
    if total_energy <= 1e-9 {
        return (None, 0.0, 0);
    }

    let mut best_lag = 0usize;
    let mut best_score = 0.0f32;
    let mut second_score = 0.0f32;
    for lag in min_lag..=max_lag {
        let mut dot = 0.0f32;
        let count = centered.len() - lag;
        for i in 0..count {
            dot += centered[i] * centered[i + lag];
        }
        // Normalize by overlapping energy count so longer lags remain comparable.
        let scale = centered.len() as f32 / count.max(1) as f32;
        let norm = (dot / total_energy) * scale.sqrt();
        if norm > best_score {
            second_score = best_score;
            best_score = norm;
            best_lag = lag;
        } else if norm > second_score && lag.abs_diff(best_lag) > 2 {
            second_score = norm;
        }
    }

    if best_lag == 0 || best_score < 0.14 {
        return (None, best_score.clamp(0.0, 1.0), 0);
    }

    // Fold onset flux modulo best_lag to pick dominant beat phase inside one period.
    let mut phase_bins = vec![0.0f32; best_lag];
    for (idx, val) in centered.iter().enumerate() {
        phase_bins[idx % best_lag] += *val;
    }
    let best_phase_bin = phase_bins
        .iter()
        .enumerate()
        .max_by(|a, b| a.1.total_cmp(b.1))
        .map(|(i, _)| i)
        .unwrap_or(0);
    let beat_phase_ms = best_phase_bin as u32 * window_ms;

    let mut bpm = 60_000.0 / (best_lag as f32 * window_ms as f32);
    while bpm < 75.0 {
        bpm *= 2.0;
    }
    while bpm > 175.0 {
        bpm *= 0.5;
    }
    let margin = (best_score - second_score).max(0.0);
    let confidence = (best_score * 0.75 + margin * 0.5).clamp(0.0, 1.0);
    (Some(bpm), confidence, beat_phase_ms)
}

/// Estimates tempo in `[65.0..=180.0]` BPM from per-window energy onset flux values
/// (e.g. `window_ms = 50` ms = 20 Hz frame rate) via normalized autocorrelation.
#[cfg(test)]
pub fn estimate_bpm_from_flux(flux: &[f32], window_ms: u32) -> Option<f32> {
    estimate_bpm_with_confidence(flux, window_ms).0
}

/// Analyzes bounded per-window dBFS RMS levels from tail A or head B without allocations on audio path.
/// Strips only true silence below `silence_db` (keeping musical intros intact).
pub fn analyze_pcm_levels(levels_db: &[f32], window_ms: u32, silence_db: f32) -> BeatAnalysis {
    if levels_db.is_empty() || window_ms == 0 {
        return BeatAnalysis::default();
    }
    let leading_windows = levels_db.iter().take_while(|&&db| db <= silence_db).count();
    let trailing_windows = levels_db.iter().rev().take_while(|&&db| db <= silence_db).count();
    let leading_silence_ms = leading_windows as u32 * window_ms;
    let trailing_silence_ms = trailing_windows as u32 * window_ms;

    let active_end = levels_db.len().saturating_sub(trailing_windows);
    let mut amps = Vec::with_capacity(levels_db.len());
    for &db in levels_db {
        amps.push(if db <= -90.0 { 0.0 } else { 10.0f32.powf(db / 20.0) });
    }
    let mut flux = Vec::with_capacity(amps.len());
    let mut prev = 0.0f32;
    for amp in amps {
        flux.push((amp - prev).max(0.0));
        prev = amp;
    }

    let (bpm, confidence, beat_phase_ms) = estimate_bpm_with_confidence(&flux, window_ms);
    let beat_period_ms = bpm
        .filter(|&b| b > 0.0)
        .map(|b| (60_000.0 / b).round() as u32)
        .unwrap_or(0);

    // Measure natural outro fade length before trailing silence by comparing body energy.
    let active_slice = &levels_db[leading_windows.min(active_end)..active_end];
    let natural_fade_ms = if active_slice.len() >= 16 {
        let mid_end = (active_slice.len() / 2).max(1);
        let body_avg = active_slice[..mid_end].iter().copied().sum::<f32>() / mid_end as f32;
        let fade_threshold = body_avg - 8.0;
        let faded_tail = active_slice.iter().rev().take_while(|&&db| db <= fade_threshold).count();
        faded_tail as u32 * window_ms
    } else {
        0
    };

    let edge_windows = (1000 / window_ms).max(1) as usize;
    let edge_power_db = |start: usize, stop: usize| -> Option<f32> {
        if stop <= start { return None; }
        let p: f64 = levels_db[start..stop].iter().map(|&d| 10.0f64.powf(d as f64 / 10.0)).sum();
        Some((10.0 * (p / (stop - start) as f64).max(1e-12).log10()) as f32)
    };
    let bins = levels_db.len().min(128);
    let mut waveform = Vec::with_capacity(bins);
    for i in 0..bins {
        let s = i * levels_db.len() / bins;
        let e = (i + 1) * levels_db.len() / bins;
        let peak = levels_db[s..e].iter().copied().fold(-120.0f32, f32::max);
        waveform.push(10.0f32.powf(peak / 20.0).clamp(0.0, 1.0));
    }

    BeatAnalysis {
        bpm,
        confidence,
        beat_phase_ms: if beat_period_ms > 0 { beat_phase_ms % beat_period_ms } else { 0 },
        beat_period_ms,
        leading_silence_ms,
        trailing_silence_ms,
        natural_fade_ms,
        start_rms_db: edge_power_db(leading_windows, active_end.min(leading_windows + edge_windows)),
        end_rms_db: edge_power_db(leading_windows.max(active_end.saturating_sub(edge_windows)), active_end),
        waveform,
        ..BeatAnalysis::default()
    }
}

/// Resolves whether two adjacent queue tracks belong consecutively to the same album.
pub fn is_sequential_album_pair(curr: &Track, next: &Track, shuffled: bool) -> bool {
    if shuffled || curr.id == next.id {
        return false;
    }
    let same_album = match (&curr.album, &next.album) {
        (Some(a), Some(b)) => match (a.id.as_deref().map(str::trim), b.id.as_deref().map(str::trim)) {
            (Some(ida), Some(idb)) if !ida.is_empty() && !idb.is_empty() => ida == idb,
            _ => {
                let na = a.name.trim().to_ascii_lowercase();
                let nb = b.name.trim().to_ascii_lowercase();
                !na.is_empty() && na == nb && !curr.artists.is_empty() && curr.artist_line().eq_ignore_ascii_case(&next.artist_line())
            }
        },
        _ => false,
    };
    if !same_album {
        return false;
    }
    match (curr.track_nr, next.track_nr) {
        (Some(a), Some(b)) => b == a.saturating_add(1),
        _ => true,
    }
}

/// Chooses the best beat-matched tempo multiplier in `[0.96, 1.04]` supporting direct,
/// half-time, and double-time matches. Returns `(ratio_for_deck_b, effective_b_bpm)`.
pub fn match_bpm_ratio(bpm_a: f32, bpm_b: f32) -> Option<(f32, f32)> {
    if !(60.0..=190.0).contains(&bpm_a) || !(60.0..=190.0).contains(&bpm_b) {
        return None;
    }
    let candidates = [bpm_a, bpm_a * 0.5, bpm_a * 2.0];
    let mut best: Option<(f32, f32, f32)> = None;
    for target in candidates {
        let ratio = target / bpm_b;
        if (0.96..=1.04).contains(&ratio) {
            let delta = (ratio - 1.0).abs();
            if best.is_none_or(|(_, _, d)| delta < d) {
                best = Some((ratio, target, delta));
            }
        }
    }
    best.map(|(ratio, effective_bpm, _)| (ratio, effective_bpm))
}

pub fn playback_level(protect_headroom: bool) -> f32 {
    if protect_headroom { 0.7498942 } else { 1.0 }
}

pub fn loudness_match_trims(outgoing_rms_db: Option<f32>, incoming_rms_db: Option<f32>) -> (f32, f32) {
    let (Some(out_db), Some(in_db)) = (outgoing_rms_db, incoming_rms_db) else {
        return (1.0, 1.0);
    };
    let delta = (out_db - in_db).clamp(-6.0, 6.0);
    let half = (delta * 0.5).clamp(-3.5, 3.5);
    let out_trim = 10.0f32.powf((-half).min(0.0) / 20.0).clamp(0.668, 1.0);
    let in_trim = 10.0f32.powf(half.clamp(-3.5, 3.5) / 20.0).clamp(0.668, 1.496);
    (out_trim, in_trim)
}

pub fn vocal_duck_db(tail_a: Option<&BeatAnalysis>, head_b: Option<&BeatAnalysis>) -> f32 {
    let out_v = tail_a.and_then(|a| a.svd_vocal_mean.or(Some(a.vocal_activity_mean))).unwrap_or(0.0);
    let in_v = head_b.and_then(|b| b.svd_vocal_mean.or(Some(b.vocal_activity_mean))).unwrap_or(0.0);
    let collision = out_v.min(in_v);
    if collision < 0.35 { 0.0 } else { -((collision - 0.35) / 0.65).clamp(0.0, 1.0) * 3.5 }
}

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct MixTechniqueProfile {
    pub techniques: Vec<String>,
    pub eligibility: bool,
    pub confidence: f32,
    pub risk_score: f32,
    pub bass_swap: bool,
    pub filter_sweep: bool,
    pub echo_out: bool,
    pub vocal_duck_db: f32,
    pub harmonic_compatible: bool,
    pub quality_score: f32,
    pub fallback_strategy: MixPlanKind,
}

pub fn profile_for(plan: &AutoMixPlan, tail_a: Option<&BeatAnalysis>, head_b: Option<&BeatAnalysis>) -> MixTechniqueProfile {
    let ka = tail_a.and_then(|a| a.key.as_ref());
    let kb = head_b.and_then(|b| b.key.as_ref());
    let harmonic_compat = match (ka, kb) {
        (Some(a), Some(b)) if a.confidence >= 0.12 && b.confidence >= 0.12 => a.is_compatible(b),
        _ => true,
    };
    let out_low = tail_a.map(|a| a.low_energy_ratio).unwrap_or(0.33);
    let in_low = head_b.map(|b| b.low_energy_ratio).unwrap_or(0.33);
    let bass_swap = (plan.matched || out_low >= 0.30 || in_low >= 0.30) && plan.kind != MixPlanKind::Crossfade;
    let has_breakdown = tail_a.and_then(|a| a.rhythm.as_ref())
        .map(|r| r.section_boundaries.iter().any(|sb| sb.role == SectionRole::Breakdown)).unwrap_or(false)
        || tail_a.map(|a| a.natural_fade_ms >= 3500).unwrap_or(false);
    let duck = vocal_duck_db(tail_a, head_b);
    let echo_out = !plan.matched && plan.kind == MixPlanKind::AdaptiveFade && !has_breakdown
        && tail_a.and_then(|a| a.end_rms_db).unwrap_or(-60.0) >= -26.0;
    let filter_sweep = !harmonic_compat && plan.kind != MixPlanKind::Crossfade;

    let mut techs = Vec::new();
    if plan.kind == MixPlanKind::PhraseMix { techs.push("PHRASE_ALIGN".into()); }
    if plan.matched { techs.push("BEAT_SYNC".into()); }
    if harmonic_compat { techs.push("HARMONIC_MATCH".into()); }
    if bass_swap { techs.push("BASS_SWAP".into()); }
    if filter_sweep { techs.push("FILTER_SWEEP".into()); }
    if echo_out { techs.push("ECHO_OUT".into()); }
    if has_breakdown { techs.push("BREAKDOWN_BLEND".into()); }
    if duck <= -0.5 { techs.push("VOCAL_SAFE_EQ".into()); }
    if plan.kind == MixPlanKind::ShortEqualPowerFallback { techs.push("DENSE_SHORT_BLEND".into()); }

    let beat_conf = tail_a.map(|a| a.confidence).unwrap_or(0.0).min(head_b.map(|b| b.confidence).unwrap_or(0.0));
    let conf = if plan.matched { beat_conf } else { 0.72 };
    let risk = (if !harmonic_compat { 0.35 } else { 0.0 } + (-duck / 3.5) * 0.25).clamp(0.0, 1.0);
    let q_score = (conf * 0.6 + if harmonic_compat { 0.25 } else { 0.05 } + (1.0 - risk) * 0.15).clamp(0.0, 1.0);
    MixTechniqueProfile {
        techniques: techs,
        eligibility: plan.kind != MixPlanKind::StandardCut,
        confidence: conf,
        risk_score: risk,
        bass_swap,
        filter_sweep,
        echo_out,
        vocal_duck_db: duck,
        harmonic_compatible: harmonic_compat,
        quality_score: q_score,
        fallback_strategy: if bass_swap { MixPlanKind::ShortEqualPowerFallback } else { MixPlanKind::AdaptiveFade },
    }
}

pub fn assess_phrase(a: &BeatAnalysis, b: &BeatAnalysis, ratio: f32, bpm: f32, remaining_ms: u32, max_cue_ms: u32) -> Result<AutoMixPlan, &'static str> {
    let tail = a.rhythm.as_ref().ok_or("missing_outgoing_rhythm")?;
    let head = b.rhythm.as_ref().ok_or("missing_incoming_rhythm")?;
    let meter = tail.meter.ok_or("missing_outgoing_meter")?;
    if head.meter.is_none() { return Err("missing_incoming_meter"); }
    if Some(meter) != head.meter { return Err("meter_mismatch"); }
    let db_conf = tail.downbeat_confidence.unwrap_or(0.0).min(head.downbeat_confidence.unwrap_or(0.0));
    if db_conf < 0.45 { return Err("low_downbeat_confidence"); }
    if tail.meter_confidence.min(head.meter_confidence) < 0.35 { return Err("low_meter_confidence"); }
    let phrase_conf = tail.phrase_confidence.unwrap_or(0.0).min(head.phrase_confidence.unwrap_or(0.0));
    if phrase_conf < 0.40 { return Err("low_phrase_confidence"); }

    let max_safe_cue = max_cue_ms.min(7500);
    let first_early_vocal = b.vocal_activity_profile.iter().position(|&v| v >= 0.58).filter(|&idx| idx <= 3);
    let vocal_limit = first_early_vocal
        .map(|idx| (b.leading_silence_ms + 1200).max(idx as u32 * 500 + 300))
        .unwrap_or(max_safe_cue);
    let cue_win_end = max_safe_cue.min(vocal_limit).max(b.leading_silence_ms);

    let mut cues: Vec<u32> = head.section_rises_ms.iter().copied().filter(|&c| c >= b.leading_silence_ms && c <= cue_win_end).collect();
    if let Some(&db0) = head.downbeats_ms.first()
        && b.start_rms_db.unwrap_or(-60.0) >= -28.0
        && db0 >= b.leading_silence_ms
        && db0 <= cue_win_end.min(b.leading_silence_ms + 900)
        && !cues.contains(&db0)
    {
        cues.push(db0);
    }
    if tail.section_changes_ms.is_empty() || (head.section_rises_ms.is_empty() && cues.is_empty()) {
        return Err("missing_section_boundary");
    }
    if cues.is_empty() { return Err("no_unprotected_cue_in"); }

    let tail_len = if a.slice_start_ms > 0 { remaining_ms.saturating_sub(a.slice_start_ms as u32) } else { remaining_ms.min(16000) };
    let tol_ms = ((a.beat_period_ms as f32 * 0.45).round() as u32).max(150);
    let cap_rem = if remaining_ms > 600 { remaining_ms - 500 } else { remaining_ms };
    let mut best: Option<(u32, u32, f64)> = None;

    for bars in [4u32, 8, 16, 32] {
        let dur = (bars as f32 * meter as f32 * 60_000.0 / bpm).round() as u32;
        if !(2400..=24000).contains(&dur) || dur > cap_rem { continue; }
        let target_offset = tail_len.saturating_sub(dur);
        let Some(&matched_b) = tail.section_changes_ms.iter().min_by_key(|&&b_ms| target_offset.abs_diff(b_ms)) else { continue };
        let align_err = target_offset.abs_diff(matched_b) as f64;
        if align_err > tol_ms as f64 { continue; }
        for &cue in &cues {
            let v_risk = if a.vocal_activity_profile.is_empty() || b.vocal_activity_profile.is_empty() {
                a.vocal_activity_mean.min(b.vocal_activity_mean) as f64
            } else {
                let steps = (dur / 500).clamp(2, 16) as usize;
                let mut sum = 0.0f64;
                for k in 0..steps {
                    let ia = ((target_offset as usize + k * 500) / 500).min(a.vocal_activity_profile.len() - 1);
                    let ib = ((cue as usize + k * 500) / 500).min(b.vocal_activity_profile.len() - 1);
                    sum += a.vocal_activity_profile[ia].min(b.vocal_activity_profile[ib]) as f64;
                }
                sum / steps as f64
            };
            let dur_bonus = if (4..=8).contains(&bars) { 0.15 } else { 0.05 };
            let score = 1.0 - (align_err / tol_ms as f64) * 0.35 - v_risk * 0.65 - (cue as f64 / 10000.0) * 0.15 + dur_bonus;
            if best.is_none_or(|(_, _, s)| score > s) {
                best = Some((dur, cue, score));
            }
        }
    }
    let (dur, cue, _) = best.ok_or("no_aligned_section_within_buffer")?;
    Ok(AutoMixPlan {
        kind: MixPlanKind::PhraseMix,
        blend_ms: dur,
        entry_skip_ms: cue,
        initial_tempo_ratio: ratio,
        effective_b_bpm: Some(bpm),
        matched: true,
    })
}

fn select_best_fallback_plan(
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    silence_skip: u32,
    natural_fade: u32,
    remaining_a_ms: u32,
) -> AutoMixPlan {
    let cap_blend = |ms: u32| -> u32 {
        if remaining_a_ms == 0 { ms } else if remaining_a_ms < 1500 { remaining_a_ms } else { ms.min(remaining_a_ms).max(1500) }
    };
    let (Some(a), Some(b)) = (tail_a, head_b) else {
        let fallback_ms = if natural_fade >= 3500 { 3500 } else { 4200 };
        return AutoMixPlan { kind: MixPlanKind::ShortEqualPowerFallback, blend_ms: cap_blend(fallback_ms), entry_skip_ms: silence_skip, initial_tempo_ratio: 1.0, effective_b_bpm: tail_a.and_then(|x| x.bpm), matched: false };
    };
    let (Some(out_db), Some(in_db)) = (a.end_rms_db, b.start_rms_db) else {
        let fallback_ms = if natural_fade >= 3500 { 3500 } else { 4200 };
        return AutoMixPlan { kind: MixPlanKind::ShortEqualPowerFallback, blend_ms: cap_blend(fallback_ms), entry_skip_ms: silence_skip, initial_tempo_ratio: 1.0, effective_b_bpm: a.bpm, matched: false };
    };
    let min_edge_db = out_db.min(in_db);
    let delta_db = (out_db - in_db).abs();
    let sparse = min_edge_db <= -30.0;
    let fixed_allowed = !sparse && delta_db <= 6.0 && natural_fade < 3500;
    let (ka, kb) = (a.key.as_ref(), b.key.as_ref());
    let tonal_conflict = ka.is_some() && kb.is_some() && ka.unwrap().confidence >= 0.12 && kb.unwrap().confidence >= 0.12 && !ka.unwrap().is_compatible(kb.unwrap());
    let tonal_match = ka.is_some() && kb.is_some() && ka.unwrap().confidence >= 0.12 && kb.unwrap().confidence >= 0.12 && ka.unwrap().is_compatible(kb.unwrap());
    let tempo_compat = a.bpm.zip(b.bpm).is_some_and(|(ba, bb)| match_bpm_ratio(ba, bb).is_some());
    let vocal_clash = a.vocal_activity_mean.min(b.vocal_activity_mean);
    let strong_rhythm = a.confidence.max(b.confidence) >= 0.55;
    let dense_rhythmic = min_edge_db >= -18.0 && !tempo_compat && ((strong_rhythm && a.low_energy_ratio.max(b.low_energy_ratio) >= 0.34) || tonal_conflict);
    let density = ((min_edge_db + 36.0) / 24.0).clamp(0.0, 1.0);
    let ideal_adaptive = (4800.0 - 3000.0 * density).round() as i32;

    let mut cands: Vec<(MixPlanKind, u32, u32, f64)> = Vec::new();
    if fixed_allowed {
        for ms in [3000u32, 4000, 5000] {
            let mut s = 1.0 - (ms as i32 - 4000).abs() as f64 / 5000.0;
            s += 0.25 * (1.0 - (delta_db as f64 / 6.0).clamp(0.0, 1.0)) + 0.22;
            if tempo_compat { s += 0.12; }
            if tonal_match { s += 0.10; }
            if tonal_conflict { s -= 0.45 * (ms as f64 / 4000.0); }
            if dense_rhythmic { s -= 0.42; }
            if vocal_clash > 0.45 { s -= 0.40 * (vocal_clash - 0.45) as f64 * (ms as f64 / 4000.0); }
            cands.push((MixPlanKind::Crossfade, ms, 0, s));
        }
    }
    if sparse {
        for ms in [2200u32, 3000, 4000, 4800] {
            let mut s = 0.85 - (ms as i32 - ideal_adaptive).abs() as f64 / 3600.0;
            s += 0.20 * ((-min_edge_db - 30.0) / 15.0).clamp(0.0, 1.0) as f64;
            if tonal_conflict { s -= 0.30 * (ms as f64 / 4000.0); }
            if vocal_clash > 0.45 { s -= 0.25 * (vocal_clash - 0.45) as f64 * (ms as f64 / 4000.0); }
            cands.push((MixPlanKind::AdaptiveFade, ms, silence_skip, s));
        }
    } else {
        for ms in [1800u32, 2200, 2800] {
            let mut s = 0.72 - (ms as i32 - 2200).abs() as f64 / 3000.0;
            if delta_db > 6.0 { s += 0.30 * ((delta_db - 6.0) / 12.0).clamp(0.0, 1.0) as f64; }
            if natural_fade >= 3500 { s += 0.20; }
            if tonal_conflict { s += 0.22; }
            if vocal_clash > 0.45 { s += 0.20 * (vocal_clash - 0.45) as f64; }
            if dense_rhythmic { s += 0.52; } else if fixed_allowed { s -= 0.35; }
            cands.push((MixPlanKind::ShortEqualPowerFallback, ms, silence_skip, s));
        }
    }
    let best = cands.into_iter().max_by(|x, y| x.3.total_cmp(&y.3)).unwrap();
    AutoMixPlan { kind: best.0, blend_ms: cap_blend(best.1), entry_skip_ms: best.2, initial_tempo_ratio: 1.0, effective_b_bpm: a.bpm, matched: false }
}

/// Computes the deterministic AutoMix plan matching Android `AutoMixPlanner` parity.
#[allow(clippy::too_many_arguments)]
pub fn plan_automix(
    mode: TransitionMode,
    crossfade_secs: u32,
    bit_perfect: bool,
    repeat_one: bool,
    sequential_album: bool,
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    remaining_a_ms: u32,
    head_b_max_seek_ms: u32,
) -> AutoMixPlan {
    if bit_perfect {
        return AutoMixPlan {
            kind: MixPlanKind::GaplessBitPerfect,
            blend_ms: 0,
            entry_skip_ms: 0,
            initial_tempo_ratio: 1.0,
            effective_b_bpm: None,
            matched: false,
        };
    }
    if repeat_one {
        return AutoMixPlan {
            kind: MixPlanKind::GaplessRepeatOne,
            blend_ms: 0,
            entry_skip_ms: 0,
            initial_tempo_ratio: 1.0,
            effective_b_bpm: None,
            matched: false,
        };
    }
    match mode {
        TransitionMode::Off => AutoMixPlan {
            kind: MixPlanKind::StandardCut,
            blend_ms: 0,
            entry_skip_ms: 0,
            initial_tempo_ratio: 1.0,
            effective_b_bpm: None,
            matched: false,
        },
        TransitionMode::Crossfade => {
            let requested = crossfade_secs.clamp(1, 12) * 1000;
            let blend_ms = if remaining_a_ms == 0 {
                requested
            } else {
                requested.min(remaining_a_ms.max(500))
            };
            let entry_skip_ms = head_b
                .map(|b| b.leading_silence_ms.min(head_b_max_seek_ms))
                .unwrap_or(0);
            AutoMixPlan {
                kind: MixPlanKind::Crossfade,
                blend_ms,
                entry_skip_ms,
                initial_tempo_ratio: 1.0,
                effective_b_bpm: None,
                matched: false,
            }
        }
        TransitionMode::AutoMix => {
            if sequential_album {
                return AutoMixPlan {
                    kind: MixPlanKind::GaplessSequentialAlbum,
                    blend_ms: 0,
                    entry_skip_ms: 0,
                    initial_tempo_ratio: 1.0,
                    effective_b_bpm: None,
                    matched: false,
                };
            }
            let silence_skip = head_b
                .map(|b| b.leading_silence_ms.min(head_b_max_seek_ms))
                .unwrap_or(0);
            let natural_fade = tail_a.map(|a| a.natural_fade_ms).unwrap_or(0);
            let cap_blend = |ms: u32| -> u32 {
                if remaining_a_ms == 0 {
                    ms
                } else if remaining_a_ms < 1500 {
                    remaining_a_ms
                } else {
                    ms.min(remaining_a_ms).max(1500)
                }
            };

            if let (Some(a), Some(b)) = (tail_a, head_b)
                && a.confidence >= 0.65
                && b.confidence >= 0.65
                && a.rhythm.as_ref().and_then(|r| r.drift_percent).is_none_or(|d| d < 6.0)
                && b.rhythm.as_ref().and_then(|r| r.drift_percent).is_none_or(|d| d < 6.0)
                && a.key.as_ref().zip(b.key.as_ref()).is_none_or(|(ka, kb)| ka.confidence < 0.12 || kb.confidence < 0.12 || ka.is_compatible(kb))
                && let (Some(bpm_a), Some(bpm_b)) = (a.bpm, b.bpm)
                && let Some((ratio, eff_bpm)) = match_bpm_ratio(bpm_a, bpm_b)
            {
                if let Ok(phrase_plan) = assess_phrase(a, b, ratio, eff_bpm, remaining_a_ms, head_b_max_seek_ms) {
                    return phrase_plan;
                }
                let base_ms = automix_transition_ms(8_000, natural_fade, Some(eff_bpm));
                let period = b.beat_period_ms.clamp(1, 1000);
                let phase_nudge = (b.beat_phase_ms % period + period - silence_skip % period) % period;
                let entry_skip_ms = silence_skip.saturating_add(phase_nudge).min(head_b_max_seek_ms);
                return AutoMixPlan {
                    kind: MixPlanKind::BeatMatch,
                    blend_ms: cap_blend(base_ms),
                    entry_skip_ms,
                    initial_tempo_ratio: ratio,
                    effective_b_bpm: Some(eff_bpm),
                    matched: true,
                };
            }

            select_best_fallback_plan(tail_a, head_b, silence_skip, natural_fade, remaining_a_ms)
        }
    }
}

/// Lightweight 3-band spectral + decimated 12-bin Goertzel chroma structural tracker matching Kotlin.
pub struct SpectralVocalTracker {
    sample_rate: usize,
    alpha_low: f32,
    alpha_high: f32,
    block_size: usize,
    goertzel_coeffs: [f32; 12],
    g_s1: [f32; 12],
    g_s2: [f32; 12],
    decim_count: usize,
    lp_low: f32,
    lp_high: f32,
    block_low_e: f64,
    block_mid_e: f64,
    block_high_e: f64,
    block_n: usize,
    total_low_e: f64,
    total_mid_e: f64,
    total_high_e: f64,
    vocal_blocks: Vec<f32>,
    structural_features: Vec<f32>,
    prev_mid_ratio: f32,
}

pub struct SpectralSummary {
    pub vocal_mean: f32,
    pub vocal_profile: Vec<f32>,
    pub centroid_hz: f32,
    pub low_ratio: f32,
    pub mid_ratio: f32,
    pub high_ratio: f32,
    pub structural_features: Vec<f32>,
}

impl SpectralVocalTracker {
    pub fn new(rate: u32) -> Self {
        let sr = rate.max(8_000) as usize;
        let chroma_rate = (sr as f64 / 4.0).max(2000.0);
        let mut coeffs = [0.0f32; 12];
        for (pc, slot) in coeffs.iter_mut().enumerate() {
            let freq = 130.81278265 * 2.0f64.powf(pc as f64 / 12.0) * 2.0;
            *slot = (2.0 * (2.0 * PI * freq / chroma_rate).cos()) as f32;
        }
        Self {
            sample_rate: sr,
            alpha_low: (1.0 - (-2.0 * PI * 250.0 / sr as f64).exp()) as f32,
            alpha_high: (1.0 - (-2.0 * PI * 3400.0 / sr as f64).exp()) as f32,
            block_size: (sr / 2).max(1024),
            goertzel_coeffs: coeffs,
            g_s1: [0.0; 12],
            g_s2: [0.0; 12],
            decim_count: 0,
            lp_low: 0.0,
            lp_high: 0.0,
            block_low_e: 0.0,
            block_mid_e: 0.0,
            block_high_e: 0.0,
            block_n: 0,
            total_low_e: 0.0,
            total_mid_e: 0.0,
            total_high_e: 0.0,
            vocal_blocks: Vec::with_capacity(32),
            structural_features: Vec::with_capacity(32 * 16),
            prev_mid_ratio: 0.0,
        }
    }

    pub fn sample(&mut self, mono: f32) {
        self.lp_low += self.alpha_low * (mono - self.lp_low);
        self.lp_high += self.alpha_high * (mono - self.lp_high);
        let low = self.lp_low;
        let high = mono - self.lp_high;
        let mid = self.lp_high - self.lp_low;
        self.block_low_e += (low * low) as f64;
        self.block_mid_e += (mid * mid) as f64;
        self.block_high_e += (high * high) as f64;
        if (self.decim_count & 3) == 0 {
            for pc in 0..12 {
                let s = mono + self.goertzel_coeffs[pc] * self.g_s1[pc] - self.g_s2[pc];
                self.g_s2[pc] = self.g_s1[pc];
                self.g_s1[pc] = s;
            }
        }
        self.decim_count += 1;
        self.block_n += 1;
        if self.block_n >= self.block_size {
            self.flush_block();
        }
    }

    fn flush_block(&mut self) {
        let total = (self.block_low_e + self.block_mid_e + self.block_high_e).max(1e-12);
        let mid_r = (self.block_mid_e / total) as f32;
        let low_r = (self.block_low_e / total) as f32;
        let high_r = (self.block_high_e / total) as f32;
        let mod_flux = (mid_r - self.prev_mid_ratio).abs();
        self.prev_mid_ratio = mid_r;
        self.vocal_blocks.push((mid_r * 1.15 - low_r * 0.35 + mod_flux * 0.8).clamp(0.0, 1.0));
        if self.structural_features.len() < 64 * 16 {
            let mut c_e = [0.0f64; 12];
            let mut c_sq = 0.0f64;
            for pc in 0..12 {
                let s1 = self.g_s1[pc] as f64;
                let s2 = self.g_s2[pc] as f64;
                let e = (s1 * s1 + s2 * s2 - self.goertzel_coeffs[pc] as f64 * s1 * s2).max(0.0);
                c_e[pc] = e;
                c_sq += e * e;
            }
            let c_norm = c_sq.sqrt().max(1e-9);
            for pc in 0..12 { self.structural_features.push((c_e[pc] / c_norm) as f32); }
            self.structural_features.push(low_r);
            self.structural_features.push(mid_r);
            self.structural_features.push(high_r);
            let rms = (total / self.block_n.max(1) as f64).sqrt().max(1e-6);
            self.structural_features.push((20.0 * rms.log10()) as f32);
        }
        self.g_s1 = [0.0; 12];
        self.g_s2 = [0.0; 12];
        self.total_low_e += self.block_low_e;
        self.total_mid_e += self.block_mid_e;
        self.total_high_e += self.block_high_e;
        self.block_low_e = 0.0;
        self.block_mid_e = 0.0;
        self.block_high_e = 0.0;
        self.block_n = 0;
    }

    pub fn finish(mut self) -> SpectralSummary {
        if self.block_n >= self.block_size / 4 {
            self.flush_block();
        }
        let tot = (self.total_low_e + self.total_mid_e + self.total_high_e).max(1e-12);
        let l = (self.total_low_e / tot) as f32;
        let m = (self.total_mid_e / tot) as f32;
        let h = (self.total_high_e / tot) as f32;
        let mean_v = if self.vocal_blocks.is_empty() { 0.0 } else { self.vocal_blocks.iter().sum::<f32>() / self.vocal_blocks.len() as f32 };
        let _ = self.sample_rate;
        SpectralSummary {
            vocal_mean: mean_v,
            vocal_profile: self.vocal_blocks,
            centroid_hz: l * 150.0 + m * 1400.0 + h * 5500.0,
            low_ratio: l,
            mid_ratio: m,
            high_ratio: h,
            structural_features: self.structural_features,
        }
    }
}

/// Pure-Rust Singing Voice Detection runtime (`temporal_mlp_harmonic_hmm`: 108 -> 48 -> 24 -> 1 + HMM)
/// matching Android `VocalSvdModel.kt` weights from `docs/vocal-svd-weights.json`.
#[derive(Clone, serde::Deserialize)]
pub struct VocalSvdModel {
    mean: Vec<f32>,
    scale: Vec<f32>,
    coefs: [Vec<Vec<f32>>; 3],
    intercepts: [Vec<f32>; 3],
    pub threshold: f32,
    #[serde(default = "default_stay")]
    stay_prob: f32,
}

fn default_stay() -> f32 { 0.93 }

impl VocalSvdModel {
    pub fn from_json_str(raw: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str(raw)
    }

    pub fn analyze(&self, pcm: &[f32], sample_rate: u32) -> Option<(f32, Vec<f32>)> {
        const RATE: usize = 16_000;
        const FFT: usize = 512;
        const HOP: usize = 256;
        const CONTEXT: usize = 64;
        const BINS_PER_STEP: usize = 32;
        const BANDS: usize = 20;
        if pcm.len() < sample_rate as usize * 2 { return None; }
        let mono16k: Vec<f32> = if sample_rate as usize == RATE {
            pcm.to_vec()
        } else {
            let out_len = (pcm.len() as u64 * RATE as u64 / sample_rate as u64) as usize;
            if out_len < FFT * 4 { return None; }
            let step = sample_rate as f64 / RATE as f64;
            (0..out_len).map(|i| {
                let p = i as f64 * step;
                let i0 = (p as usize).min(pcm.len() - 1);
                let i1 = (i0 + 1).min(pcm.len() - 1);
                let frac = (p - i0 as f64) as f32;
                pcm[i0] + (pcm[i1] - pcm[i0]) * frac
            }).collect()
        };
        if mono16k.len() <= FFT { return None; }
        let num_raw = (mono16k.len() - FFT) / HOP + 1;
        if num_raw <= CONTEXT * 2 + 4 { return None; }

        let mut planner = RealFftPlanner::<f32>::new();
        let rfft512 = planner.plan_fft_forward(FFT);
        let rfft1024 = planner.plan_fft_forward(FFT * 2);
        let irfft1024 = planner.plan_fft_inverse(FFT * 2);

        let hann: Vec<f32> = (0..FFT).map(|n| (0.5 - 0.5 * (2.0 * PI * n as f64 / (FFT - 1) as f64).cos()) as f32).collect();
        let edges: Vec<f64> = (0..=BANDS).map(|k| 95.0 * (7500.0f64 / 95.0).powf(k as f64 / 20.0)).collect();
        let df = RATE as f64 / FFT as f64;
        let band_ranges: Vec<(usize, usize)> = (0..BANDS).map(|b| {
            let mut lo = None; let mut hi = 0usize;
            for bin in 0..=FFT / 2 {
                let f = bin as f64 * df;
                if f >= edges[b] && f < edges[b + 1] {
                    if lo.is_none() { lo = Some(bin); }
                    hi = bin + 1;
                }
            }
            let l = lo.unwrap_or_else(|| ((((edges[b] + edges[b + 1]) * 0.5) / df).round() as usize).clamp(0, FFT / 2));
            (l, hi.max(l + 1))
        }).collect();

        let mut spectral = vec![[0.0f32; BANDS]; num_raw];
        let mut enriched = vec![[0.0f32; 4]; num_raw];
        let mut in512 = vec![0.0f32; FFT];
        let mut out512 = rfft512.make_output_vec();
        let mut in1024 = vec![0.0f32; FFT * 2];
        let mut out1024 = rfft1024.make_output_vec();
        let mut ac_buf = vec![0.0f32; FFT * 2];

        for f in 0..num_raw {
            let base = f * HOP;
            in1024.fill(0.0);
            for k in 0..FFT {
                let s = mono16k[base + k] * hann[k];
                in512[k] = s;
                in1024[k] = s;
            }
            let _ = rfft512.process(&mut in512, &mut out512);
            let mut power = [0.0f64; FFT / 2 + 1];
            let mut tot = 0.0f64;
            for (b, c) in out512.iter().enumerate() {
                let p = (c.re * c.re + c.im * c.im) as f64;
                power[b] = p;
                tot += p;
            }
            let denom = tot + 1e-10;
            for (band, &(lo, hi)) in band_ranges.iter().enumerate() {
                let sb: f64 = power[lo..hi].iter().sum();
                spectral[f][band] = (sb / denom).max(1e-8).ln() as f32;
            }
            let v_slice = &spectral[f][3..16];
            let v_mean = v_slice.iter().sum::<f32>() / 13.0;
            let v_std = (v_slice.iter().map(|v| (v - v_mean).powi(2)).sum::<f32>() / 13.0).sqrt();
            let v_min = v_slice.iter().copied().fold(f32::INFINITY, f32::min);
            let v_max = v_slice.iter().copied().fold(f32::NEG_INFINITY, f32::max);
            let flux = if f == 0 { 0.0 } else {
                (0..BANDS).map(|k| (spectral[f][k] - spectral[f - 1][k]).abs()).sum::<f32>() / BANDS as f32
            };
            let _ = rfft1024.process(&mut in1024, &mut out1024);
            for c in &mut out1024 {
                c.re = c.re * c.re + c.im * c.im;
                c.im = 0.0;
            }
            let _ = irfft1024.process(&mut out1024, &mut ac_buf);
            let e0 = ac_buf[0].max(1e-10);
            let harm = ac_buf[35..=213].iter().map(|&v| v / e0).fold(0.0f32, f32::max);
            enriched[f] = [v_std, v_max - v_min, flux, harm];
        }

        let centers: Vec<usize> = (CONTEXT..(num_raw - CONTEXT)).step_by(BINS_PER_STEP).collect();
        if centers.is_empty() { return None; }
        let m = centers.len();
        let mut base_mean20 = vec![[0.0f32; BANDS]; m];
        let mut feats = vec![[0.0f32; 108]; m];
        let inv_w = 1.0 / (CONTEXT * 2) as f32;
        let inv_h = 1.0 / CONTEXT as f32;
        for (i, &c) in centers.iter().enumerate() {
            for k in 0..BANDS {
                let (mut sum, mut pre, mut post) = (0.0f32, 0.0f32, 0.0f32);
                for t in (c - CONTEXT)..(c + CONTEXT) {
                    let v = spectral[t][k];
                    sum += v;
                    if t < c { pre += v; } else { post += v; }
                }
                let mu = sum * inv_w;
                base_mean20[i][k] = mu;
                feats[i][k] = mu;
                let var = ((c - CONTEXT)..(c + CONTEXT)).map(|t| (spectral[t][k] - mu).powi(2)).sum::<f32>() * inv_w;
                feats[i][20 + k] = var.sqrt();
                feats[i][40 + k] = (post * inv_h - pre * inv_h).abs();
            }
            for e in 0..4 {
                let mu = ((c - CONTEXT)..(c + CONTEXT)).map(|t| enriched[t][e]).sum::<f32>() * inv_w;
                feats[i][60 + e] = mu;
                let var = ((c - CONTEXT)..(c + CONTEXT)).map(|t| (enriched[t][e] - mu).powi(2)).sum::<f32>() * inv_w;
                feats[i][64 + e] = var.sqrt();
            }
        }
        for i in 0..m {
            let prev = base_mean20[i.saturating_sub(1)];
            let next = base_mean20[(i + 1).min(m - 1)];
            for k in 0..BANDS {
                feats[i][68 + k] = base_mean20[i][k] - prev[k];
                feats[i][88 + k] = next[k] - base_mean20[i][k];
            }
        }

        let raw_probs: Vec<f32> = feats.iter().map(|x| {
            let mut h0 = self.intercepts[0].clone();
            for i in 0..108 {
                let xi = (x[i] - self.mean[i]) / self.scale[i].max(1e-6);
                for (j, slot) in h0.iter_mut().enumerate() { *slot += xi * self.coefs[0][i][j]; }
            }
            for v in &mut h0 { if *v < 0.0 { *v = 0.0; } }
            let mut h1 = self.intercepts[1].clone();
            for (i, &v) in h0.iter().enumerate() {
                if v > 0.0 {
                    for (j, slot) in h1.iter_mut().enumerate() { *slot += v * self.coefs[1][i][j]; }
                }
            }
            for v in &mut h1 { if *v < 0.0 { *v = 0.0; } }
            let mut logit = self.intercepts[2][0];
            for (i, &v) in h1.iter().enumerate() { logit += v * self.coefs[2][i][0]; }
            (1.0 / (1.0 + (-logit.clamp(-40.0, 40.0) as f64).exp())) as f32
        }).collect();

        // 2-state Viterbi HMM smoother
        let stay = (self.stay_prob as f64).ln();
        let switch = (1.0 - self.stay_prob as f64).max(1e-6).ln();
        let mut dp = vec![[0.0f64; 2]; m];
        let mut back = vec![[0usize; 2]; m];
        let p0 = (raw_probs[0] as f64).clamp(1e-4, 1.0 - 1e-4);
        dp[0][0] = (1.0 - p0).ln();
        dp[0][1] = p0.ln();
        for i in 1..m {
            let pi = (raw_probs[i] as f64).clamp(1e-4, 1.0 - 1e-4);
            let e0 = (1.0 - pi).ln();
            let e1 = pi.ln();
            if dp[i - 1][0] + stay >= dp[i - 1][1] + switch { dp[i][0] = dp[i - 1][0] + stay + e0; back[i][0] = 0; } else { dp[i][0] = dp[i - 1][1] + switch + e0; back[i][0] = 1; }
            if dp[i - 1][0] + switch >= dp[i - 1][1] + stay { dp[i][1] = dp[i - 1][0] + switch + e1; back[i][1] = 0; } else { dp[i][1] = dp[i - 1][1] + stay + e1; back[i][1] = 1; }
        }
        let mut st = vec![0usize; m];
        st[m - 1] = usize::from(dp[m - 1][1] > dp[m - 1][0]);
        for i in (1..m).rev() { st[i - 1] = back[i][st[i]]; }
        let smoothed: Vec<f32> = raw_probs.iter().enumerate().map(|(i, &p)| if st[i] == 1 { p.max(0.55) } else { p.min(0.45) }).collect();
        let mean_prob = (smoothed.iter().sum::<f32>() / smoothed.len() as f32).clamp(0.0, 1.0);
        Some((mean_prob, smoothed))
    }
}

/// Content SHA-256 + model version + config keyed Beat This! ONNX grid cache (`beat-this-v2`).
pub struct BeatThisCache;

impl BeatThisCache {
    pub fn key_for_pcm(pcm: &[f32], model_version: &str, config_tag: &str) -> String {
        let mut h = Sha256::new();
        h.update(format!("{model_version}|{config_tag}|").as_bytes());
        for &s in pcm {
            h.update(s.to_le_bytes());
        }
        format!("{:x}", h.finalize())
    }

    pub fn load(cache_dir: &Path, key: &str) -> Option<LearnedBeatGrid> {
        let path = cache_dir.join(format!("{key}.json"));
        let raw = std::fs::read_to_string(path).ok()?;
        serde_json::from_str(&raw).ok()
    }

    pub fn save(cache_dir: &Path, key: &str, grid: &LearnedBeatGrid) -> std::io::Result<()> {
        std::fs::create_dir_all(cache_dir)?;
        let path = cache_dir.join(format!("{key}.json"));
        let tmp = cache_dir.join(format!("{key}.json.tmp"));
        std::fs::write(&tmp, serde_json::to_string(grid).map_err(std::io::Error::other)?)?;
        std::fs::rename(tmp, path)
    }
}

/// Five energy-journey profiles for SmartQueue optimization matching Android parity.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum EnergyJourney {
    #[default]
    Balanced,
    Rise,
    Peak,
    Chill,
    Wave,
}

#[derive(Debug, Clone)]
pub struct QueueEdge<'a> {
    pub head: &'a BeatAnalysis,
    pub tail: &'a BeatAnalysis,
    pub duration_ms: u32,
    pub artist: &'a str,
    pub genre: &'a str,
    pub album: &'a str,
}

pub struct SmartQueue;

impl SmartQueue {
    pub fn edge_score(a: &QueueEdge<'_>, b: &QueueEdge<'_>) -> f64 {
        let tempo = match (a.tail.bpm, b.head.bpm) {
            (Some(ba), Some(bb)) => match match_bpm_ratio(ba, bb) {
                Some((r, _)) => (1.0 - ((r - 1.0).abs() as f64) / 0.04).clamp(0.0, 1.0)
                    * a.tail.confidence.min(b.head.confidence) as f64,
                None => 0.0,
            },
            _ => 0.0,
        };
        let harmony = match (&a.tail.key, &b.head.key) {
            (Some(ka), Some(kb)) if ka.is_compatible(kb) => ka.confidence.min(kb.confidence),
            _ => 0.0,
        };
        let energy = match (a.tail.end_rms_db, b.head.start_rms_db) {
            (Some(e), Some(s)) => (1.0 - ((e - s).abs() as f64) / 24.0).clamp(0.0, 1.0),
            _ => 0.0,
        };
        let plan = plan_automix(TransitionMode::AutoMix, 5, false, false, false, Some(a.tail), Some(b.head), a.duration_ms, 8000);
        let transition = match plan.kind {
            MixPlanKind::PhraseMix => 0.25,
            MixPlanKind::BeatMatch => 0.16,
            MixPlanKind::AdaptiveFade => 0.03,
            _ => 0.0,
        };
        let vocal_penalty = (a.tail.vocal_activity_mean.min(b.head.vocal_activity_mean) as f64 - 0.45).max(0.0) * 0.18;
        let artist_div = if !a.artist.is_empty() && a.artist.eq_ignore_ascii_case(b.artist) && !(!a.album.is_empty() && a.album == b.album) { -0.10 } else { 0.03 };
        let genre_cont = if !a.genre.is_empty() && a.genre.eq_ignore_ascii_case(b.genre) { 0.05 } else { 0.0 };
        (0.25 * tempo + 0.20 * harmony + 0.15 * energy + transition + artist_div + genre_cont - vocal_penalty).max(0.0)
    }

    pub fn order(edges: &[QueueEdge<'_>], locked: &HashSet<usize>, journey: EnergyJourney) -> Vec<usize> {
        let n = edges.len();
        if n <= 2 { return (0..n).collect(); }
        let mut matrix = vec![vec![0.0f64; n]; n];
        for i in 0..n {
            for j in 0..n {
                if i != j { matrix[i][j] = Self::edge_score(&edges[i], &edges[j]); }
            }
        }
        let pref = |idx: usize, pos: usize| -> f64 {
            if journey == EnergyJourney::Balanced { return 0.0; }
            let (Some(h), Some(t)) = (edges[idx].head.start_rms_db, edges[idx].tail.end_rms_db) else { return 0.0; };
            let measured = (((h + t) * 0.5 + 38.0) / 28.0).clamp(0.0, 1.0) as f64;
            let at = pos as f64 / (n - 1).max(1) as f64;
            let desired = match journey {
                EnergyJourney::Balanced => measured,
                EnergyJourney::Rise => at,
                EnergyJourney::Peak => 1.0 - (2.0 * at - 1.0).abs(),
                EnergyJourney::Chill => 1.0 - at * 0.75,
                EnergyJourney::Wave => 0.5 + 0.4 * (at * 2.0 * PI).sin(),
            };
            -0.08 * (desired - measured).abs()
        };
        let total = |ord: &[usize]| -> f64 {
            ord.windows(2).map(|w| matrix[w[0]][w[1]]).sum::<f64>()
                + ord.iter().enumerate().map(|(p, &i)| pref(i, p)).sum::<f64>()
        };
        let mut ord: Vec<usize> = (0..n).collect();
        let orig = total(&ord);
        let free: Vec<usize> = (1..n).filter(|i| !locked.contains(i)).collect();
        let mut best_score = total(&ord);
        for _ in 0..3 {
            for a in 0..free.len() {
                for b in (a + 1)..free.len() {
                    ord.swap(free[a], free[b]);
                    let s = total(&ord);
                    if s > best_score + 1e-8 { best_score = s; } else { ord.swap(free[a], free[b]); }
                }
            }
        }
        if best_score > orig + 1e-8 { ord } else { (0..n).collect() }
    }
}

/// Studio Mix preset & Undo/Redo state matching Android `StudioTransition.kt` & `StudioDialog.kt`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum StudioPreset {
    #[default]
    AutoMix,
    SmoothClub,
    QuickCut,
    EchoBreakdown,
    VocalSafe,
}

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct StudioMixConfig {
    pub overlap_ms: u32,
    pub cue_in_ms: u32,
    pub cue_out_offset_ms: u32,
    pub beat_sync: bool,
    pub pitch_lock: bool,
    pub bass_swap: bool,
    pub filter_sweep: bool,
    pub echo_out: bool,
    pub vocal_duck_db: f32,
    pub preset: StudioPreset,
}

impl Default for StudioMixConfig {
    fn default() -> Self {
        Self {
            overlap_ms: 4000,
            cue_in_ms: 0,
            cue_out_offset_ms: 0,
            beat_sync: true,
            pitch_lock: true,
            bass_swap: true,
            filter_sweep: false,
            echo_out: false,
            vocal_duck_db: 0.0,
            preset: StudioPreset::AutoMix,
        }
    }
}

impl StudioMixConfig {
    pub fn apply_preset(&mut self, preset: StudioPreset) {
        self.preset = preset;
        match preset {
            StudioPreset::AutoMix => *self = Self::default(),
            StudioPreset::SmoothClub => {
                self.overlap_ms = 8000; self.beat_sync = true; self.bass_swap = true;
                self.filter_sweep = true; self.echo_out = false; self.vocal_duck_db = -1.5;
            }
            StudioPreset::QuickCut => {
                self.overlap_ms = 2000; self.beat_sync = false; self.bass_swap = true;
                self.filter_sweep = false; self.echo_out = false; self.vocal_duck_db = 0.0;
            }
            StudioPreset::EchoBreakdown => {
                self.overlap_ms = 4800; self.beat_sync = true; self.bass_swap = false;
                self.filter_sweep = true; self.echo_out = true; self.vocal_duck_db = -1.0;
            }
            StudioPreset::VocalSafe => {
                self.overlap_ms = 3200; self.beat_sync = true; self.bass_swap = true;
                self.filter_sweep = false; self.echo_out = false; self.vocal_duck_db = -3.2;
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct StudioHistory {
    past: Vec<StudioMixConfig>,
    pub current: StudioMixConfig,
    future: Vec<StudioMixConfig>,
}

impl StudioHistory {
    pub fn new(initial: StudioMixConfig) -> Self { Self { past: Vec::new(), current: initial, future: Vec::new() } }
    pub fn push(&mut self, next: StudioMixConfig) {
        if next != self.current {
            self.past.push(self.current.clone());
            self.current = next;
            self.future.clear();
        }
    }
    pub fn undo(&mut self) -> bool {
        if let Some(prev) = self.past.pop() {
            self.future.push(self.current.clone());
            self.current = prev;
            true
        } else { false }
    }
    pub fn redo(&mut self) -> bool {
        if let Some(nxt) = self.future.pop() {
            self.past.push(self.current.clone());
            self.current = nxt;
            true
        } else { false }
    }
}

/// Equal-power AutoMix gains with overlap headroom dip (`1.0 - 0.14 * sin(p * PI)`)
/// to prevent peak clipping when both tracks overlap cleanly in V1 (no bass-swap/filter).
pub fn automix_gains(p: f32) -> (f32, f32) {
    let t = p.clamp(0.0, 1.0);
    let angle = t * std::f32::consts::FRAC_PI_2;
    let headroom = 1.0 - 0.14 * (t * std::f32::consts::PI).sin();
    (angle.cos() * headroom, angle.sin() * headroom)
}

/// Deck B playback speed multiplier over normalized transition progress `p` `[0..=1]`.
/// Holds `initial_ratio` while deck A's beat dominates (`p <= 0.55`), then glides smoothly to `1.0`.
pub fn automix_tempo_at(p: f32, initial_ratio: f32) -> f32 {
    let r = initial_ratio.clamp(0.96, 1.04);
    if (r - 1.0).abs() < 0.002 {
        return 1.0;
    }
    let t = p.clamp(0.0, 1.0);
    if t <= 0.55 {
        return r;
    }
    let u = ((t - 0.55) / 0.45).clamp(0.0, 1.0);
    let smooth = u * u * (3.0 - 2.0 * u);
    r + (1.0 - r) * smooth
}

/// Chooses an intelligent AutoMix blend length in milliseconds `[3500..=9000]`
/// considering user base fade setting, detected natural outro decay, and track tempo.
pub fn automix_transition_ms(base_ms: u32, natural_fade_ms: u32, bpm: Option<f32>) -> u32 {
    let target = base_ms.clamp(3500, 9500) as f32;
    if natural_fade_ms >= 4200 {
        // Track already fades smoothly: blend quicker so energy stays buoyant.
        return natural_fade_ms.clamp(3500, 4800);
    }
    if let Some(bpm) = bpm.filter(|&b| (65.0..=180.0).contains(&b)) {
        let beat_ms = 60_000.0 / bpm;
        let mut best_ms = target;
        let mut best_dist = f32::MAX;
        for beats in [4.0f32, 8.0, 12.0, 16.0] {
            let cand = beats * beat_ms;
            if (3800.0..=9500.0).contains(&cand) {
                let d = (cand - target).abs();
                if d < best_dist {
                    best_dist = d;
                    best_ms = cand;
                }
            }
        }
        return best_ms.round().clamp(3500.0, 9500.0) as u32;
    }
    target.round().clamp(4000.0, 8000.0) as u32
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Link;

    fn song(id: &str, title: &str, artist: &str) -> Track {
        Track {
            id: id.into(),
            title: title.into(),
            artists: vec![Link { name: artist.into(), id: None }],
            ..Default::default()
        }
    }

    fn album_song(id: &str, album_id: &str, track_nr: u16) -> Track {
        Track {
            id: id.into(),
            title: format!("Track {track_nr}"),
            artists: vec![Link { name: "Artist".into(), id: Some("ar1".into()) }],
            album: Some(Link { name: "Album".into(), id: Some(album_id.into()) }),
            track_nr: Some(track_nr),
            ..Default::default()
        }
    }

    #[test]
    fn queue_mix_mode_roundtrips_keys() {
        for mode in [
            QueueMixMode::Similar,
            QueueMixMode::AiMix,
            QueueMixMode::Artist,
            QueueMixMode::Album,
            QueueMixMode::Mood("Late Night".into()),
            QueueMixMode::Genre("V-Pop".into()),
        ] {
            assert_eq!(QueueMixMode::from_key(&mode.key()), mode);
        }
    }

    #[test]
    fn transition_mode_roundtrips_and_migrates() {
        for m in [TransitionMode::Off, TransitionMode::Crossfade, TransitionMode::AutoMix] {
            assert_eq!(TransitionMode::from_key(m.key()), Some(m));
        }
        assert_eq!(TransitionMode::migrate(None, Some(true), Some(false)), TransitionMode::Crossfade);
        assert_eq!(TransitionMode::migrate(None, Some(false), Some(false)), TransitionMode::Off);
        assert_eq!(TransitionMode::migrate(None, None, None), TransitionMode::AutoMix);
        assert_eq!(TransitionMode::migrate(Some("crossfade"), Some(false), Some(true)), TransitionMode::Crossfade);
    }

    #[test]
    fn diversity_interleave_deduplicates_and_spreads_artists() {
        let seed = song("s1", "Midnight", "Artist A");
        let pool1 = vec![
            song("s1", "Midnight", "Artist A"), // same id dropped
            song("x1", "Midnight", "Artist A"), // same title+artist dropped
            song("a1", "Alpha", "Artist A"),
            song("a2", "Beta", "Artist A"),
            song("b1", "Gamma", "Artist B"),
        ];
        let pool2 = vec![song("c1", "Delta", "Artist C"), song("b1", "Gamma", "Artist B")];
        let out = diversity_interleave(&seed, vec![pool1, pool2], false, 10);
        assert_eq!(out.len(), 4);
        assert!(!out.iter().any(|t| t.title == "Midnight"));
        for pair in out.windows(2) {
            assert_ne!(pair[0].artist_line(), pair[1].artist_line());
        }
    }

    #[test]
    fn automix_bpm_and_transition_length_align_to_beats() {
        // 120 BPM = 1 beat every 500 ms = every 10 windows at 50 ms resolution.
        let mut flux = vec![0.02f32; 80];
        for i in (0..flux.len()).step_by(10) {
            flux[i] = 1.0;
        }
        assert!(estimate_bpm_from_flux(&flux, 50).is_some());
        let (bpm, conf, phase) = estimate_bpm_with_confidence(&flux, 50);
        let bpm = bpm.unwrap();
        assert!((bpm - 120.0).abs() < 6.0, "got bpm {bpm}");
        assert!(conf >= 0.35, "expected clear confidence, got {conf}");
        assert_eq!(phase, 0);
        let ms = automix_transition_ms(6000, 1200, Some(120.0));
        assert_eq!(ms, 6000);
        assert_eq!(automix_transition_ms(6000, 4500, Some(120.0)), 4500);
    }

    #[test]
    fn automix_plans_beatmatch_halftime_fallback_and_gapless() {
        let tail_122 = BeatAnalysis {
            bpm: Some(122.0),
            confidence: 0.72,
            beat_phase_ms: 0,
            beat_period_ms: 492,
            leading_silence_ms: 0,
            trailing_silence_ms: 300,
            natural_fade_ms: 1000,
            ..BeatAnalysis::default()
        };
        let head_126 = BeatAnalysis {
            bpm: Some(126.0),
            confidence: 0.68,
            beat_phase_ms: 150,
            beat_period_ms: 476,
            leading_silence_ms: 400,
            trailing_silence_ms: 0,
            natural_fade_ms: 0,
            ..BeatAnalysis::default()
        };
        // Close BPM -> beat match + phase align + tempo stretch inside [0.96, 1.04].
        let p = plan_automix(TransitionMode::AutoMix, 6, false, false, false, Some(&tail_122), Some(&head_126), 16_000, 12_000);
        assert_eq!(p.kind, MixPlanKind::BeatMatch);
        assert!(p.matched);
        assert!((p.initial_tempo_ratio - (122.0 / 126.0)).abs() < 0.002);
        assert_eq!(p.entry_skip_ms, 626);

        // Half-time / double-time: 140 BPM tail -> 71 BPM head => 70 / 71 ≈ 0.986.
        let tail_140 = BeatAnalysis { bpm: Some(140.0), confidence: 0.7, ..tail_122.clone() };
        let head_71 = BeatAnalysis { bpm: Some(71.0), confidence: 0.7, leading_silence_ms: 200, beat_phase_ms: 100, beat_period_ms: 845, ..head_126.clone() };
        let p_half = plan_automix(TransitionMode::AutoMix, 6, false, false, false, Some(&tail_140), Some(&head_71), 16_000, 12_000);
        assert_eq!(p_half.kind, MixPlanKind::BeatMatch);
        assert!((p_half.initial_tempo_ratio - (70.0 / 71.0)).abs() < 0.002);

        // Too wide BPM gap or low confidence -> ShortEqualPowerFallback, keeps musical intro intact.
        let head_low_conf = BeatAnalysis { bpm: Some(124.0), confidence: 0.10, leading_silence_ms: 350, ..head_126.clone() };
        let p_fallback = plan_automix(TransitionMode::AutoMix, 6, false, false, false, Some(&tail_122), Some(&head_low_conf), 16_000, 12_000);
        assert_eq!(p_fallback.kind, MixPlanKind::ShortEqualPowerFallback);
        assert!(!p_fallback.matched);
        assert_eq!(p_fallback.initial_tempo_ratio, 1.0);
        assert_eq!(p_fallback.entry_skip_ms, 350);

        // Sequential album, Repeat One, and Bit-Perfect stay gapless.
        assert_eq!(plan_automix(TransitionMode::AutoMix, 6, false, false, true, Some(&tail_122), Some(&head_126), 16_000, 12_000).kind, MixPlanKind::GaplessSequentialAlbum);
        assert_eq!(plan_automix(TransitionMode::AutoMix, 6, false, true, false, Some(&tail_122), Some(&head_126), 16_000, 12_000).kind, MixPlanKind::GaplessRepeatOne);
        assert_eq!(plan_automix(TransitionMode::AutoMix, 6, true, false, false, Some(&tail_122), Some(&head_126), 16_000, 12_000).kind, MixPlanKind::GaplessBitPerfect);
    }

    #[test]
    fn automix_curves_have_headroom_and_tempo_glide() {
        let (ga0, gb0) = automix_gains(0.0);
        assert!((ga0 - 1.0).abs() < 1e-5 && gb0.abs() < 1e-5);
        let (ga_mid, gb_mid) = automix_gains(0.5);
        assert!((ga_mid - gb_mid).abs() < 1e-5);
        // Overlap headroom reduces midpoint sum below unattenuated sqrt(2) ≈ 1.414.
        assert!(ga_mid + gb_mid < 1.25);

        assert!((automix_tempo_at(0.30, 1.03) - 1.03).abs() < 1e-5);
        let mid_glide = automix_tempo_at(0.775, 1.03);
        assert!(mid_glide < 1.03 && mid_glide > 1.0);
        assert!((automix_tempo_at(1.0, 1.03) - 1.0).abs() < 1e-5);
    }

    #[test]
    fn sequential_album_detects_adjacent_album_tracks() {
        let t1 = album_song("a", "alb1", 1);
        let t2 = album_song("b", "alb1", 2);
        let t4 = album_song("c", "alb1", 4);
        assert!(is_sequential_album_pair(&t1, &t2, false));
        assert!(!is_sequential_album_pair(&t1, &t2, true));
        assert!(!is_sequential_album_pair(&t1, &t4, false));
    }

    #[test]
    fn analyze_pcm_levels_preserves_intro_beyond_true_silence() {
        // 500ms true silence (-70 dB), then musical intro (-22 dB with 120 BPM pulses)
        let mut db = vec![-70.0f32; 10];
        for i in 0..80 {
            db.push(if i % 10 == 0 { -12.0 } else { -26.0 });
        }
        let res = analyze_pcm_levels(&db, 50, -60.0);
        assert_eq!(res.leading_silence_ms, 500);
        assert!(res.bpm.is_some());
    }

    #[test]
    fn learned_beat_grid_roundtrips_json_and_updates_bpm_with_safe_fallback() {
        let raw = r#"{"beats":[100,600,1100,1600,2100,2600,3100,3600,4100],"downbeats":[100,2100]}"#;
        let grid: LearnedBeatGrid = serde_json::from_str(raw).unwrap();
        let base = BeatAnalysis { leading_silence_ms: 80, ..BeatAnalysis::default() };
        let updated = base.with_learned_grid(&grid, false);
        assert!((updated.bpm.unwrap() - 120.0).abs() < 0.01);
        assert_eq!(updated.beat_phase_ms, 100);
        assert_eq!(updated.leading_silence_ms, 80);
        assert!(updated.confidence >= 0.9);
        // Short/empty grid falls back cleanly to base analysis.
        let short = LearnedBeatGrid { beats: vec![100.0, 600.0], ..Default::default() };
        assert_eq!(base.with_learned_grid(&short, false), base);
    }

    #[test]
    fn phrase_mix_foote_ssm_works_for_4_4_and_3_4_with_strict_gates() {
        // Synthesize 8 bars of 3/4 @ 120 BPM (1.5s/bar = 12s) with a chord/timbral shift at bar 4 (6.0s).
        let build_3_4_analysis = |low_ratio_a: f32, low_ratio_b: f32| -> BeatAnalysis {
            let mut feats = Vec::new();
            for step in 0..24 {
                let is_second = step >= 12;
                let mut chroma = [0.05f32; 12];
                if is_second { chroma[7] = 1.0; chroma[11] = 0.8; } else { chroma[0] = 1.0; chroma[4] = 0.8; }
                feats.extend_from_slice(&chroma);
                let l = if is_second { low_ratio_b } else { low_ratio_a };
                feats.extend_from_slice(&[l, 0.45, 0.55 - l, -14.0]);
            }
            let beats: Vec<f32> = (0..24).map(|i| i as f32 * 500.0).collect();
            let dbs: Vec<f32> = (0..24).step_by(3).map(|i| i as f32 * 500.0).collect();
            let grid = LearnedBeatGrid {
                beats: beats.clone(),
                downbeats: dbs,
                beat_probs: vec![0.95; beats.len()],
                downbeat_probs: (0..24).map(|i| if i % 3 == 0 { 0.92 } else { 0.05 }).collect(),
            };
            BeatAnalysis {
                start_rms_db: Some(-14.0),
                end_rms_db: Some(-14.0),
                structural_features: feats,
                structural_step_ms: 500,
                ..BeatAnalysis::default()
            }.with_learned_grid(&grid, false)
        };
        let tail_a = build_3_4_analysis(0.22, 0.40);
        let head_b = build_3_4_analysis(0.18, 0.42);
        let r_a = tail_a.rhythm.as_ref().unwrap();
        assert_eq!(r_a.meter, Some(3));
        assert!(r_a.phrase_confidence.unwrap_or(0.0) >= 0.40, "got p_conf {:?}", r_a.phrase_confidence);
        let plan = plan_automix(TransitionMode::AutoMix, 5, false, false, false, Some(&tail_a), Some(&head_b), 12_000, 8_000);
        assert_eq!(plan.kind, MixPlanKind::PhraseMix);
        assert_eq!(plan.blend_ms, 6000); // 4 bars of 3/4 @ 120 BPM = 6000 ms
    }

    #[test]
    fn vocal_svd_model_parses_weights_and_scores_signal() {
        let path = Path::new("docs/vocal-svd-weights.json");
        if let Ok(raw) = std::fs::read_to_string(path) {
            let model = VocalSvdModel::from_json_str(&raw).expect("parse vocal weights");
            let rate = 16_000u32;
            let pcm: Vec<f32> = (0..(rate * 4)).map(|i| 0.35 * (2.0 * std::f32::consts::PI * 300.0 * i as f32 / rate as f32).sin()).collect();
            let res = model.analyze(&pcm, rate);
            assert!(res.is_some());
            let (mean, prof) = res.unwrap();
            assert!((0.0..=1.0).contains(&mean));
            assert!(!prof.is_empty());
        }
    }

    #[test]
    fn smart_queue_5_journeys_and_studio_history_work() {
        let mut t1 = BeatAnalysis { bpm: Some(120.0), confidence: 0.9, start_rms_db: Some(-10.0), end_rms_db: Some(-10.0), ..BeatAnalysis::default() };
        t1.low_energy_ratio = 0.35;
        let t2 = BeatAnalysis { bpm: Some(122.0), confidence: 0.9, start_rms_db: Some(-22.0), end_rms_db: Some(-22.0), ..BeatAnalysis::default() };
        let t3 = BeatAnalysis { bpm: Some(121.0), confidence: 0.9, start_rms_db: Some(-11.0), end_rms_db: Some(-11.0), ..BeatAnalysis::default() };
        let edges = vec![
            QueueEdge { head: &t1, tail: &t1, duration_ms: 180_000, artist: "A", genre: "House", album: "1" },
            QueueEdge { head: &t2, tail: &t2, duration_ms: 180_000, artist: "B", genre: "House", album: "2" },
            QueueEdge { head: &t3, tail: &t3, duration_ms: 180_000, artist: "C", genre: "House", album: "3" },
        ];
        for j in [EnergyJourney::Balanced, EnergyJourney::Rise, EnergyJourney::Peak, EnergyJourney::Chill, EnergyJourney::Wave] {
            let ord = SmartQueue::order(&edges, &HashSet::new(), j);
            assert_eq!(ord.len(), 3);
            assert_eq!(ord[0], 0);
        }

        let mut hist = StudioHistory::new(StudioMixConfig::default());
        let mut next = hist.current.clone();
        next.apply_preset(StudioPreset::SmoothClub);
        hist.push(next);
        assert_eq!(hist.current.overlap_ms, 8000);
        assert!(hist.undo());
        assert_eq!(hist.current.overlap_ms, 4000);
        assert!(hist.redo());
        assert_eq!(hist.current.overlap_ms, 8000);
    }
}

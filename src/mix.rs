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
        ((base * 7 + 7) % 12) as u32 + 1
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
    pub edge_zone_bpm: Option<f32>,
    pub edge_zone_conf: f32,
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
    pub outgoing_cue_ms: Option<u64>,
    pub kind: MixPlanKind,
    pub blend_ms: u32,
    pub entry_skip_ms: u32,
    pub initial_tempo_ratio: f32,
    pub effective_b_bpm: Option<f32>,
    pub matched: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MixPlannerOpts {
    pub octave_safe_conf: bool,
    pub extract_rhythm: bool,
    pub foote_structural_refine: bool,
    pub full_tail_context: bool,
    pub local_overlap_profile: bool,
    pub drift_bounded_beatmatch: bool,
    pub contextual_cue_b: bool,
    pub balanced_local_bass_swap: bool,
    pub fade_and_local_conf_guard: bool,
    pub safe_ambient_cue_fallback: bool,
    pub active_zone_rhythm: bool,
    pub harmonic_comb_tempo: bool,
    pub strict_fallback_cue_gate: bool,
    pub conservative_zone_rescue: bool,
    pub guarded_phrase_mix: bool,
    pub overlap_edge_tempo_guard: bool,
}

impl MixPlannerOpts {
    pub const fn baseline() -> Self {
        Self {
            octave_safe_conf: false,
            extract_rhythm: false,
            foote_structural_refine: false,
            full_tail_context: false,
            local_overlap_profile: false,
            drift_bounded_beatmatch: false,
            contextual_cue_b: false,
            balanced_local_bass_swap: false,
            fade_and_local_conf_guard: false,
            safe_ambient_cue_fallback: false,
            active_zone_rhythm: false,
            harmonic_comb_tempo: false,
            strict_fallback_cue_gate: false,
            conservative_zone_rescue: false,
            guarded_phrase_mix: false,
            overlap_edge_tempo_guard: false,
        }
    }

    pub const fn ablation_a() -> Self {
        Self {
            octave_safe_conf: true,
            extract_rhythm: true,
            foote_structural_refine: true,
            full_tail_context: false,
            local_overlap_profile: false,
            drift_bounded_beatmatch: false,
            contextual_cue_b: false,
            balanced_local_bass_swap: false,
            fade_and_local_conf_guard: false,
            safe_ambient_cue_fallback: false,
            active_zone_rhythm: false,
            harmonic_comb_tempo: false,
            strict_fallback_cue_gate: false,
            conservative_zone_rescue: false,
            guarded_phrase_mix: false,
            overlap_edge_tempo_guard: false,
        }
    }

    pub const fn ablation_ab() -> Self {
        Self {
            octave_safe_conf: true,
            extract_rhythm: true,
            foote_structural_refine: true,
            full_tail_context: true,
            local_overlap_profile: false,
            drift_bounded_beatmatch: false,
            contextual_cue_b: false,
            balanced_local_bass_swap: false,
            fade_and_local_conf_guard: false,
            safe_ambient_cue_fallback: false,
            active_zone_rhythm: false,
            harmonic_comb_tempo: false,
            strict_fallback_cue_gate: false,
            conservative_zone_rescue: false,
            guarded_phrase_mix: false,
            overlap_edge_tempo_guard: false,
        }
    }

    pub const fn ablation_abc() -> Self {
        Self {
            octave_safe_conf: true,
            extract_rhythm: true,
            foote_structural_refine: true,
            full_tail_context: true,
            local_overlap_profile: true,
            drift_bounded_beatmatch: false,
            contextual_cue_b: false,
            balanced_local_bass_swap: false,
            fade_and_local_conf_guard: false,
            safe_ambient_cue_fallback: true,
            active_zone_rhythm: false,
            harmonic_comb_tempo: false,
            strict_fallback_cue_gate: false,
            conservative_zone_rescue: false,
            guarded_phrase_mix: false,
            overlap_edge_tempo_guard: false,
        }
    }

    pub const fn ablation_d1() -> Self {
        let mut o = Self::ablation_abc();
        o.drift_bounded_beatmatch = true;
        o
    }

    pub const fn ablation_d2() -> Self {
        let mut o = Self::ablation_abc();
        o.contextual_cue_b = true;
        o
    }

    pub const fn ablation_d3() -> Self {
        let mut o = Self::ablation_abc();
        o.balanced_local_bass_swap = true;
        o
    }

    pub const fn ablation_d12() -> Self {
        let mut o = Self::ablation_abc();
        o.drift_bounded_beatmatch = true;
        o.contextual_cue_b = true;
        o
    }

    pub const fn ablation_d13() -> Self {
        let mut o = Self::ablation_abc();
        o.drift_bounded_beatmatch = true;
        o.balanced_local_bass_swap = true;
        o
    }

    pub const fn ablation_d23() -> Self {
        let mut o = Self::ablation_abc();
        o.contextual_cue_b = true;
        o.balanced_local_bass_swap = true;
        o
    }

    pub const fn ablation_d123() -> Self {
        let mut o = Self::ablation_abc();
        o.drift_bounded_beatmatch = true;
        o.contextual_cue_b = true;
        o.balanced_local_bass_swap = true;
        o
    }

    /// Strategy guard + D1/D3 without ambient fallback cue skipping (isolates guard).
    pub const fn ablation_g_guard() -> Self {
        let mut o = Self::ablation_d13();
        o.fade_and_local_conf_guard = true;
        o.safe_ambient_cue_fallback = false;
        o
    }

    /// Isolated safe_ambient_cue on sparse fallback only (all else matches baseline).
    pub const fn ablation_f_amb() -> Self {
        let mut o = Self::baseline();
        o.safe_ambient_cue_fallback = true;
        o
    }

    /// Combined strategy guard + D1/D3 + safe_ambient_cue fallback.
    pub const fn ablation_gf_comb() -> Self {
        let mut o = Self::ablation_d13();
        o.fade_and_local_conf_guard = true;
        o.safe_ambient_cue_fallback = true;
        o
    }

    /// R1: isolated active transition-zone rhythm/confidence refinement on top of GF_comb.
    pub const fn ablation_r1_zone() -> Self {
        let mut o = Self::ablation_gf_comb();
        o.active_zone_rhythm = true;
        o
    }

    /// R2: isolated unbiased harmonic-comb tempo + metric ambiguity guard on top of GF_comb.
    pub const fn ablation_r2_comb() -> Self {
        let mut o = Self::ablation_gf_comb();
        o.harmonic_comb_tempo = true;
        o
    }

    /// R3: isolated strict fallback intro cue gate on top of GF_comb.
    pub const fn ablation_r3_cue() -> Self {
        let mut o = Self::ablation_gf_comb();
        o.strict_fallback_cue_gate = true;
        o
    }

    pub const fn ablation_r12() -> Self {
        let mut o = Self::ablation_r1_zone();
        o.harmonic_comb_tempo = true;
        o
    }

    pub const fn ablation_r13() -> Self {
        let mut o = Self::ablation_r1_zone();
        o.strict_fallback_cue_gate = true;
        o
    }

    pub const fn ablation_r23() -> Self {
        let mut o = Self::ablation_r2_comb();
        o.strict_fallback_cue_gate = true;
        o
    }

    pub const fn ablation_r123() -> Self {
        let mut o = Self::ablation_r1_zone();
        o.harmonic_comb_tempo = true;
        o.strict_fallback_cue_gate = true;
        o
    }

    /// V5_zone: conservative active-zone rescue ONLY when global confidence < 0.65.
    pub const fn ablation_v5_zone() -> Self {
        let mut o = Self::ablation_gf_comb();
        o.conservative_zone_rescue = true;
        o
    }

    /// V5_pguard: drift/fade-guarded PhraseMix matching BeatMatch constraints.
    pub const fn ablation_v5_pguard() -> Self {
        let mut o = Self::ablation_gf_comb();
        o.guarded_phrase_mix = true;
        o
    }

    /// V5_edge: edge-zone tempo/polyrhythm consistency guard before committing BeatMatch/PhraseMix.
    pub const fn ablation_v5_edge() -> Self {
        let mut o = Self::ablation_gf_comb();
        o.overlap_edge_tempo_guard = true;
        o
    }

    pub const fn ablation_v5_gf_zp() -> Self {
        let mut o = Self::ablation_v5_zone();
        o.guarded_phrase_mix = true;
        o
    }

    pub const fn ablation_v5_gf_zpe() -> Self {
        let mut o = Self::ablation_v5_gf_zp();
        o.overlap_edge_tempo_guard = true;
        o
    }

    pub const fn ablation_v5_r3_zp() -> Self {
        let mut o = Self::ablation_v5_gf_zp();
        o.strict_fallback_cue_gate = true;
        o
    }

    pub const fn ablation_v5_r3_zpe() -> Self {
        let mut o = Self::ablation_v5_r3_zp();
        o.overlap_edge_tempo_guard = true;
        o
    }

    pub const fn ablation_v5_basecue_zp() -> Self {
        let mut o = Self::ablation_v5_gf_zp();
        o.safe_ambient_cue_fallback = false;
        o
    }

    pub const fn ablation_v5_basecue_zpe() -> Self {
        let mut o = Self::ablation_v5_basecue_zp();
        o.overlap_edge_tempo_guard = true;
        o
    }
}

impl Default for MixPlannerOpts {
    fn default() -> Self {
        Self::baseline()
    }
}

/// Estimates `(bpm, confidence [0..=1], beat_phase_ms)` from per-window onset energy flux.
pub fn estimate_bpm_with_confidence(flux: &[f32], window_ms: u32) -> (Option<f32>, f32, u32) {
    estimate_bpm_with_confidence_opts_full(flux, window_ms, true, false)
}

pub fn estimate_bpm_with_confidence_opts(flux: &[f32], window_ms: u32, octave_safe_conf: bool) -> (Option<f32>, f32, u32) {
    estimate_bpm_with_confidence_opts_full(flux, window_ms, octave_safe_conf, false)
}

pub fn estimate_bpm_with_confidence_opts_full(
    flux: &[f32],
    window_ms: u32,
    octave_safe_conf: bool,
    harmonic_comb_tempo: bool,
) -> (Option<f32>, f32, u32) {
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
    // Spread narrow transients over adjacent 10 ms windows so the same beat
    // still correlates when it lands on opposite sides of a window boundary.
    let centered = if window_ms <= 10 {
        centered.iter().enumerate().map(|(i, v)| {
            let left = i.checked_sub(1).map_or(0.0, |j| centered[j]);
            let right = centered.get(i + 1).copied().unwrap_or(0.0);
            0.25 * left + 0.5 * v + 0.25 * right
        }).collect()
    } else { centered };
    let total_energy: f32 = centered.iter().map(|v| v * v).sum();
    if total_energy <= 1e-9 {
        return (None, 0.0, 0);
    }

    let sub_min = if harmonic_comb_tempo { (min_lag / 2).max(2) } else { min_lag };
    let mut best_lag = 0usize;
    let mut best_score = 0.0f32;
    let mut correlations = vec![0.0; max_lag + 1];
    for lag in sub_min..=max_lag {
        let count = centered.len() - lag;
        let mut dot = 0.0f32;
        if harmonic_comb_tempo {
            let (mut e1, mut e2) = (0.0f32, 0.0f32);
            for i in 0..count {
                let a = centered[i];
                let b = centered[i + lag];
                dot += a * b;
                e1 += a * a;
                e2 += b * b;
            }
            let den = (e1 * e2).sqrt();
            correlations[lag] = if den > 1e-9 { dot / den } else { 0.0 };
        } else {
            for i in 0..count {
                dot += centered[i] * centered[i + lag];
            }
            // Normalize by overlapping energy count so longer lags remain comparable.
            let scale = centered.len() as f32 / count.max(1) as f32;
            correlations[lag] = (dot / total_energy) * scale.sqrt();
        }
        if lag >= min_lag && correlations[lag] > best_score {
            best_score = correlations[lag];
            best_lag = lag;
        }
    }

    if harmonic_comb_tempo && best_lag >= min_lag {
        let mut best_comb = -1.0f32;
        for lag in min_lag..=max_lag {
            let c_half = correlations.get(lag / 2).copied().unwrap_or(0.0);
            let c_double = if lag * 2 <= max_lag { correlations[lag * 2] } else { 0.0 };
            let oct_partner = c_half.max(c_double);
            let comb = correlations[lag] + 0.22 * oct_partner;
            if comb > best_comb {
                best_comb = comb;
                best_lag = lag;
            }
        }
        best_score = correlations[best_lag];
    }

    if best_lag == 0 || best_score < 0.14 {
        return (None, best_score.clamp(0.0, 1.0), 0);
    }

    // Refine the autocorrelation peak between analysis windows. A rounded lag
    // accumulates phase error over the entire outro even when the tempo is steady.
    let offset = if best_lag > min_lag && best_lag < max_lag {
        let (left, right) = (correlations[best_lag - 1], correlations[best_lag + 1]);
        let curvature = left - 2.0 * best_score + right;
        if curvature < -1e-6 { (0.5 * (left - right) / curvature).clamp(-0.5, 0.5) } else { 0.0 }
    } else { 0.0 };
    let mut bpm = 60_000.0 / ((best_lag as f32 + offset) * window_ms as f32);
    while bpm < 75.0 {
        bpm *= 2.0;
    }
    while bpm > 175.0 {
        bpm *= 0.5;
    }

    // Fold against the refined period so later onsets still vote for the same phase.
    let period = 60_000.0 / (bpm * window_ms as f32);
    let bins = (period.round() as usize).max(2);
    let mut phase_bins = vec![0.0f32; bins];
    for (idx, val) in centered.iter().enumerate() {
        let phase = (idx as f32 / period).fract() * bins as f32;
        let bin = phase.floor() as usize;
        phase_bins[bin % bins] += val * (1.0 - phase.fract());
        phase_bins[(bin + 1) % bins] += val * phase.fract();
    }
    let best_phase_bin = phase_bins
        .iter()
        .enumerate()
        .max_by(|a, b| a.1.total_cmp(b.1))
        .map(|(i, _)| i)
        .unwrap_or(0);
    let beat_phase_ms = (best_phase_bin as f32 * period * window_ms as f32 / bins as f32).round() as u32;
    let shoulder = if octave_safe_conf { (best_lag / 8).max(4) } else { 2 };
    let second_score = correlations.iter().enumerate()
        .filter(|&(lag, _)| {
            if lag < min_lag || lag.abs_diff(best_lag) <= shoulder {
                return false;
            }
            if octave_safe_conf {
                let ratio = lag as f32 / best_lag as f32;
                let near_metric_harmonic = (0.44..=0.56).contains(&ratio)
                    || (0.63..=0.78).contains(&ratio)
                    || (1.28..=1.58).contains(&ratio)
                    || (1.85..=2.15).contains(&ratio);
                if near_metric_harmonic {
                    return false;
                }
            }
            true
        })
        .map(|(_, &score)| score)
        .fold(0.0f32, f32::max);
    let octave_bonus = if octave_safe_conf {
        let double_corr = correlations.get(best_lag * 2).copied().unwrap_or(0.0);
        let half_corr = correlations.get(best_lag / 2).copied().unwrap_or(0.0);
        let sesqui_corr = correlations.get(((best_lag as f32) * 1.5).round() as usize).copied().unwrap_or(0.0);
        let h_peak = double_corr.max(half_corr).max(sesqui_corr);
        if h_peak >= 0.25 { 0.16 * h_peak } else { 0.0 }
    } else {
        0.0
    };
    let phase_bonus = if octave_safe_conf {
        let phase_mean = phase_bins.iter().sum::<f32>() / bins as f32;
        let phase_peak_ratio = if phase_mean > 1e-9 { phase_bins[best_phase_bin] / phase_mean } else { 1.0 };
        ((phase_peak_ratio - 1.5) * 0.08).clamp(0.0, 0.18)
    } else {
        0.0
    };
    let margin = (best_score - second_score).max(0.0);
    let margin_w = if octave_safe_conf { 0.55 } else { 0.50 };
    let metric_conflict_pen = if harmonic_comb_tempo {
        let poly_peak = correlations.iter().enumerate()
            .filter(|&(lag, _)| {
                lag >= min_lag && lag.abs_diff(best_lag) > shoulder && {
                    let ratio = lag as f32 / best_lag as f32;
                    (0.63..=0.78).contains(&ratio) || (1.28..=1.58).contains(&ratio)
                }
            })
            .map(|(_, &s)| s)
            .fold(0.0f32, f32::max);
        if poly_peak >= best_score * 0.75 { 0.14 } else { 0.0 }
    } else {
        0.0
    };
    let confidence = ((best_score * 0.75 + margin * margin_w + octave_bonus + phase_bonus).clamp(0.0, 1.0) - metric_conflict_pen).max(0.0);
    (Some(bpm), confidence, beat_phase_ms)
}

/// Port of Kotlin `RhythmEvidence.kt::measureRhythm`: tracks observed onset peaks near the
/// fitted beat grid, estimates local tempo & drift, and infers meter when accents clearly separate.
pub fn measure_rhythm(
    levels: &[f32],
    flux: &[f32],
    window_ms: u32,
    period_ms: f32,
    phase_ms: u32,
) -> RhythmEvidence {
    if flux.is_empty() || window_ms == 0 || period_ms <= 1.0 {
        return RhythmEvidence::default();
    }
    let w_ms = window_ms as f32;
    let radius = (45 / window_ms).max(1) as usize;
    let floor = flux.iter().copied().sum::<f32>() / flux.len() as f32;
    let max_idx = flux.len() - 1;
    let mut beats: Vec<u32> = Vec::new();
    let mut accents: Vec<f32> = Vec::new();
    let mut real_beats: Vec<u32> = Vec::new();
    let mut pos = (phase_ms as f32) % period_ms;
    while pos < (flux.len() * window_ms as usize) as f32 {
        let center = (pos / w_ms).round().clamp(0.0, max_idx as f32) as usize;
        let start = center.saturating_sub(radius);
        let end = (center + radius).min(max_idx);
        let mut attack = start;
        for idx in (start + 1)..=end {
            if flux[idx] > flux[attack] {
                attack = idx;
            }
        }
        let present = flux[attack] > floor && flux[attack] > 0.0;
        let ms = if present { attack as u32 * window_ms } else { pos.round().max(0.0) as u32 };
        beats.push(ms);
        accents.push(if present { flux[attack] } else { 0.0 });
        if present {
            real_beats.push(ms);
        }
        pos += period_ms;
    }

    let local: Vec<f32> = if beats.len() >= 9 {
        (0..=(beats.len() - 9)).step_by(4).filter_map(|i| {
            let group = &beats[i..i + 9];
            if accents[i] > 0.0 && accents[i + 8] > 0.0 && group[8] > group[0] {
                Some(480_000.0 / (group[8] - group[0]) as f32)
            } else {
                None
            }
        }).collect()
    } else {
        Vec::new()
    };
    let drift = if local.len() >= 2 {
        let avg = local.iter().sum::<f32>() / local.len() as f32;
        let hi = local.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        let lo = local.iter().copied().fold(f32::INFINITY, f32::min);
        if avg > 0.0 { Some(100.0 * (hi - lo) / avg) } else { None }
    } else {
        None
    };

    let mean_acc = if accents.is_empty() { 0.0 } else { accents.iter().sum::<f32>() / accents.len() as f32 };
    let mut hypotheses: Vec<(u32, usize, f32)> = Vec::new();
    for &meter in &[2u32, 3, 4, 5, 6, 7] {
        if accents.len() < 4 * meter as usize || mean_acc <= 0.0 {
            continue;
        }
        for offset in 0..meter as usize {
            let selected: Vec<f32> = accents.iter().enumerate()
                .filter(|(idx, _)| idx % meter as usize == offset)
                .map(|(_, &v)| v)
                .collect();
            if selected.is_empty() { continue; }
            let prom = selected.iter().filter(|&&v| v >= mean_acc * 1.15).count() as f32 / selected.len() as f32;
            let sel_avg = selected.iter().sum::<f32>() / selected.len() as f32;
            let contrast = ((sel_avg / mean_acc - 1.0) / (meter as f32 - 1.0)).clamp(0.0, 1.0);
            hypotheses.push((meter, offset, contrast * prom));
        }
    }
    hypotheses.sort_by(|a, b| b.2.total_cmp(&a.2));
    let candidate = hypotheses.first().copied();
    let runner_score = hypotheses.get(1).map(|x| x.2).unwrap_or(0.0);
    let margin = candidate.map(|c| c.2 - runner_score).unwrap_or(0.0);
    let accepted = candidate.filter(|c| {
        c.2 >= 0.30
            && margin >= 0.12
            && (real_beats.len() as f32) >= (beats.len() as f32 * 0.7).ceil()
            && drift.is_some_and(|d| d < 5.5)
    });
    let downbeats: Vec<u32> = match accepted {
        Some((m, off, _)) => beats.iter().enumerate().filter(|(i, _)| i % m as usize == off).map(|(_, &ms)| ms).collect(),
        None => Vec::new(),
    };
    let half_window = (1200 / window_ms).max(1) as usize;
    let mut changes = Vec::new();
    let mut rises = Vec::new();
    for &ms in &downbeats {
        let at = (ms / window_ms) as usize;
        if at < half_window || at + half_window > levels.len() { continue; }
        let pre = levels[at - half_window..at].iter().sum::<f32>() / half_window as f32;
        let post = levels[at..at + half_window].iter().sum::<f32>() / half_window as f32;
        let delta = post - pre;
        if delta.abs() >= 6.0 {
            changes.push(ms);
            if delta >= 6.0 { rises.push(ms); }
        }
    }
    let meter_conf = accepted.map(|c| c.2).unwrap_or(0.0);
    let db_conf = if accepted.is_some() { (meter_conf * 0.85).clamp(0.0, 1.0) } else { 0.0 };
    let phrase_conf = if accepted.is_some() && !changes.is_empty() { (db_conf * 0.75).clamp(0.0, 1.0) } else { 0.0 };
    RhythmEvidence {
        observed_beats_ms: real_beats,
        local_tempo_bpm: local,
        drift_percent: drift,
        meter: accepted.map(|c| c.0),
        meter_confidence: meter_conf,
        downbeats_ms: downbeats,
        section_changes_ms: changes,
        section_rises_ms: rises,
        downbeat_confidence: Some(db_conf),
        phrase_confidence: Some(phrase_conf),
        section_boundaries: Vec::new(),
    }
}

impl BeatAnalysis {
    /// Upgrades `rhythm` section boundaries using multi-feature Foote SSM (`structural_features`)
    /// when available, and infers 4/4 phase-locked bars on confident beats when broadband flux
    /// accents alone were ambiguous due to brick-wall mastering compression.
    pub fn refine_rhythm_with_structural(&mut self, levels_db: &[f32], window_ms: u32) {
        let Some(ref mut r) = self.rhythm else { return; };
        if self.structural_step_ms == 0 || self.structural_features.len() < 4 * 16 {
            return;
        }
        // If measure_rhythm found clear confident beats & stable drift but broadband kick compression
        // masked beat-1 accent contrast, score the 4 phase alignments of 4/4 bars by structural SSM contrast.
        if r.meter.is_none()
            && self.confidence >= 0.65
            && self.beat_period_ms > 0
            && r.observed_beats_ms.len() >= 12
            && r.drift_percent.is_none_or(|d| d < 5.5)
        {
            let period = self.beat_period_ms as f32;
            let total_ms = (levels_db.len() as u32).saturating_mul(window_ms);
            let mut grid_beats = Vec::new();
            let mut t = (self.beat_phase_ms % self.beat_period_ms) as f32;
            while t < total_ms as f32 {
                grid_beats.push(t.round() as u32);
                t += period;
            }
            if grid_beats.len() >= 12 {
                let mut best_off = 0usize;
                let mut best_pconf = -1.0f32;
                let mut best_seg = (Vec::new(), Vec::new(), Vec::new(), 0.0f32);
                let mut best_dbs = Vec::new();
                for off in 0..4usize {
                    let dbs: Vec<u32> = grid_beats.iter().enumerate()
                        .filter(|(i, _)| i % 4 == off)
                        .map(|(_, &ms)| ms)
                        .collect();
                    let seg = segment_foote_ssm(&dbs, Some(4), &self.structural_features, self.structural_step_ms);
                    if seg.3 > best_pconf {
                        best_pconf = seg.3;
                        best_off = off;
                        best_seg = seg;
                        best_dbs = dbs;
                    }
                }
                let _ = best_off;
                if best_pconf >= 0.40 && !best_seg.0.is_empty() && best_dbs.len() >= 3 {
                    r.meter = Some(4);
                    r.meter_confidence = (0.55 * self.confidence).clamp(0.38, 0.85);
                    r.downbeat_confidence = Some((0.60 * self.confidence).clamp(0.45, 0.85));
                    r.downbeats_ms = best_dbs;
                    r.section_changes_ms = best_seg.0;
                    r.section_rises_ms = best_seg.1;
                    r.section_boundaries = best_seg.2;
                    r.phrase_confidence = Some(best_seg.3);
                    return;
                }
            }
        }
        if r.meter.is_some() && r.downbeats_ms.len() >= 3 {
            let seg = segment_foote_ssm(&r.downbeats_ms, r.meter, &self.structural_features, self.structural_step_ms);
            if !seg.0.is_empty() || seg.3 > r.phrase_confidence.unwrap_or(0.0) {
                r.section_changes_ms = seg.0;
                r.section_rises_ms = seg.1;
                r.section_boundaries = seg.2;
                r.phrase_confidence = Some(seg.3);
            }
        }
    }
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
    analyze_pcm_levels_for_edge_with_opts(levels_db, window_ms, silence_db, false, MixPlannerOpts::default())
}

pub fn analyze_pcm_levels_with_opts(
    levels_db: &[f32],
    window_ms: u32,
    silence_db: f32,
    opts: MixPlannerOpts,
) -> BeatAnalysis {
    analyze_pcm_levels_for_edge_with_opts(levels_db, window_ms, silence_db, false, opts)
}

pub fn analyze_pcm_levels_for_edge_with_opts(
    levels_db: &[f32],
    window_ms: u32,
    silence_db: f32,
    is_tail: bool,
    opts: MixPlannerOpts,
) -> BeatAnalysis {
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

    let (mut bpm, mut confidence, mut beat_phase_ms) =
        estimate_bpm_with_confidence_opts_full(&flux, window_ms, opts.octave_safe_conf, opts.harmonic_comb_tempo);

    // Measure local transition edge (<= 12s) rhythm when edge-tempo guard is enabled.
    let (edge_zone_bpm, edge_zone_conf) = if opts.overlap_edge_tempo_guard && active_end > leading_windows {
        let edge_max = (12_000 / window_ms).max(1) as usize;
        let edge_min = (8_000 / window_ms).max(1) as usize;
        let (e_start, e_stop) = if is_tail {
            (active_end.saturating_sub(edge_max).max(leading_windows), active_end)
        } else {
            (leading_windows, (leading_windows + edge_max).min(active_end))
        };
        if e_stop.saturating_sub(e_start) >= edge_min {
            let (eb, ec, _) = estimate_bpm_with_confidence_opts_full(
                &flux[e_start..e_stop],
                window_ms,
                opts.octave_safe_conf,
                false,
            );
            (eb, ec)
        } else {
            (bpm, confidence)
        }
    } else {
        (None, 0.0)
    };

    // R1 / V5_zone: Refine on active transition zone (<= 16s).
    // Conservative mode triggers ONLY when global confidence < 0.65 so already-confident tracks are never perturbed.
    let zone_eligible = if opts.conservative_zone_rescue {
        confidence < 0.65
    } else {
        opts.active_zone_rhythm
    };
    if zone_eligible && (!is_tail || natural_fade_ms < 3500) && active_end > leading_windows {
        let mut z_end = active_end;
        if is_tail && active_slice.len() >= 16 {
            let mid_end = (active_slice.len() / 2).max(1);
            let body_avg = active_slice[..mid_end].iter().copied().sum::<f32>() / mid_end as f32;
            let deep_thresh = body_avg - 14.0;
            let deep_drop = active_slice.iter().rev().take_while(|&&db| db <= deep_thresh).count();
            if active_end.saturating_sub(deep_drop).saturating_sub(leading_windows) >= (12_000 / window_ms).max(1) as usize {
                z_end = active_end - deep_drop;
            }
        }
        let zone_max = (16_000 / window_ms).max(1) as usize;
        let zone_min = (10_000 / window_ms).max(1) as usize;
        let (z_start, z_stop) = if is_tail {
            (z_end.saturating_sub(zone_max).max(leading_windows), z_end)
        } else {
            (leading_windows, (leading_windows + zone_max).min(active_end))
        };
        if z_stop.saturating_sub(z_start) >= zone_min
            && let (Some(bz), cz, phz) = estimate_bpm_with_confidence_opts_full(
                &flux[z_start..z_stop],
                window_ms,
                opts.octave_safe_conf,
                opts.harmonic_comb_tempo,
            )
        {
            let tol = if opts.conservative_zone_rescue { 0.025 } else { 0.045 };
            let tempo_agrees = bpm.is_some_and(|bg| {
                [bg, bg * 0.5, bg * 2.0]
                    .iter()
                    .any(|&t| (t / bz.max(1.0) - 1.0).abs() <= tol)
            });
            let promote = if opts.conservative_zone_rescue {
                cz >= 0.72 && cz > confidence + 0.08 && (tempo_agrees || cz >= 0.85)
            } else {
                cz > confidence + 0.03 && (tempo_agrees || cz >= 0.78)
            };
            if promote {
                bpm = Some(bz);
                confidence = cz;
                beat_phase_ms = (z_start as u32).saturating_mul(window_ms).saturating_add(phz);
            }
        }
    }

    let beat_period_ms = bpm
        .filter(|&b| b > 0.0)
        .map(|b| (60_000.0 / b).round() as u32)
        .unwrap_or(0);
    let phase_norm = if beat_period_ms > 0 { beat_phase_ms % beat_period_ms } else { 0 };
    let rhythm = if opts.extract_rhythm && beat_period_ms > 0 {
        bpm.map(|b| measure_rhythm(levels_db, &flux, window_ms, 60_000.0 / b, phase_norm))
    } else {
        None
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
        beat_phase_ms: phase_norm,
        beat_period_ms,
        leading_silence_ms,
        trailing_silence_ms,
        natural_fade_ms,
        start_rms_db: edge_power_db(leading_windows, active_end.min(leading_windows + edge_windows)),
        end_rms_db: edge_power_db(leading_windows.max(active_end.saturating_sub(edge_windows)), active_end),
        rhythm,
        waveform,
        edge_zone_bpm,
        edge_zone_conf,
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

fn local_window_vocal_and_low(
    analysis: Option<&BeatAnalysis>,
    start_ms: u32,
    span_ms: u32,
    fallback_low: f32,
) -> (f32, f32) {
    let Some(a) = analysis else { return (0.0, fallback_low); };
    let v_default = a.svd_vocal_mean.unwrap_or(a.vocal_activity_mean);
    let end_ms = start_ms.saturating_add(span_ms.max(500));
    let mut v_sum = 0.0f32;
    let mut v_cnt = 0usize;
    let prof = if !a.svd_vocal_profile.is_empty() { &a.svd_vocal_profile } else { &a.vocal_activity_profile };
    if !prof.is_empty() {
        let i0 = (start_ms / 500) as usize;
        let i1 = ((end_ms + 499) / 500) as usize;
        for idx in i0.min(prof.len())..i1.min(prof.len()) {
            v_sum += prof[idx];
            v_cnt += 1;
        }
    }
    let local_v = if v_cnt > 0 { v_sum / v_cnt as f32 } else { v_default };

    let mut l_sum = 0.0f32;
    let mut l_cnt = 0usize;
    if a.structural_step_ms > 0 && a.structural_features.len() >= 16 {
        let total_steps = a.structural_features.len() / 16;
        let s0 = (start_ms / a.structural_step_ms) as usize;
        let s1 = ((end_ms + a.structural_step_ms - 1) / a.structural_step_ms) as usize;
        for step in s0.min(total_steps)..s1.min(total_steps) {
            l_sum += a.structural_features[step * 16 + 12];
            l_cnt += 1;
        }
    }
    let local_low = if l_cnt > 0 { l_sum / l_cnt as f32 } else { a.low_energy_ratio };
    (local_v, local_low)
}

pub fn vocal_duck_db(tail_a: Option<&BeatAnalysis>, head_b: Option<&BeatAnalysis>) -> f32 {
    let out_v = tail_a.and_then(|a| a.svd_vocal_mean.or(Some(a.vocal_activity_mean))).unwrap_or(0.0);
    let in_v = head_b.and_then(|b| b.svd_vocal_mean.or(Some(b.vocal_activity_mean))).unwrap_or(0.0);
    let collision = out_v.min(in_v);
    if collision < 0.35 { 0.0 } else { -((collision - 0.35) / 0.65).clamp(0.0, 1.0) * 3.5 }
}

pub fn local_vocal_duck_db(out_v: f32, in_v: f32) -> f32 {
    let collision = out_v.min(in_v);
    let active_pair = collision >= 0.24 || (out_v.max(in_v) >= 0.45 && collision >= 0.16);
    if !active_pair {
        0.0
    } else {
        let severity = ((collision - 0.16) / 0.50).clamp(0.15, 1.0);
        -(1.2 + severity * 2.6).min(3.8)
    }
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
    profile_for_with_opts(plan, tail_a, head_b, MixPlannerOpts::default())
}

pub fn profile_for_with_opts(
    plan: &AutoMixPlan,
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    opts: MixPlannerOpts,
) -> MixTechniqueProfile {
    let ka = tail_a.and_then(|a| a.key.as_ref());
    let kb = head_b.and_then(|b| b.key.as_ref());
    let harmonic_compat = match (ka, kb) {
        (Some(a), Some(b)) if a.confidence >= 0.12 && b.confidence >= 0.12 => a.is_compatible(b),
        _ => true,
    };

    let (bass_swap, duck) = if opts.local_overlap_profile {
        let a_total_ms = tail_a
            .and_then(|a| {
                if a.structural_step_ms > 0 && a.structural_features.len() >= 16 {
                    Some((a.structural_features.len() / 16) as u32 * a.structural_step_ms)
                } else if !a.vocal_activity_profile.is_empty() {
                    Some(a.vocal_activity_profile.len() as u32 * 500)
                } else {
                    None
                }
            })
            .unwrap_or(plan.blend_ms);
        let a_active_end = a_total_ms.saturating_sub(tail_a.map(|a| a.trailing_silence_ms).unwrap_or(0));
        let out_start_ms = a_active_end.saturating_sub(plan.blend_ms);
        let (loc_va, loc_la) = local_window_vocal_and_low(tail_a, out_start_ms, plan.blend_ms, 0.33);
        let (loc_vb, loc_lb) = local_window_vocal_and_low(
            head_b,
            plan.entry_skip_ms,
            (plan.blend_ms as f32 * plan.initial_tempo_ratio.clamp(0.9, 1.1)).round() as u32,
            0.33,
        );
        let b_swap = if opts.balanced_local_bass_swap {
            (loc_la.min(loc_lb) >= 0.16
                || (loc_la.max(loc_lb) >= 0.32 && loc_la.min(loc_lb) >= 0.10)
                || (plan.matched && loc_la.max(loc_lb) >= 0.24))
                && plan.kind != MixPlanKind::Crossfade
        } else {
            (loc_la.min(loc_lb) >= 0.20 || (plan.matched && loc_la.max(loc_lb) >= 0.26))
                && plan.kind != MixPlanKind::Crossfade
        };
        let v_duck = if plan.kind == MixPlanKind::Crossfade { 0.0 } else { local_vocal_duck_db(loc_va, loc_vb) };
        (b_swap, v_duck)
    } else {
        let out_low = tail_a.map(|a| a.low_energy_ratio).unwrap_or(0.33);
        let in_low = head_b.map(|b| b.low_energy_ratio).unwrap_or(0.33);
        let b_swap = (plan.matched || out_low >= 0.30 || in_low >= 0.30) && plan.kind != MixPlanKind::Crossfade;
        (b_swap, vocal_duck_db(tail_a, head_b))
    };

    let tonal_bm_shield = !harmonic_compat && plan.kind == MixPlanKind::BeatMatch && (opts.local_overlap_profile || opts.full_tail_context);
    let bass_swap = bass_swap || tonal_bm_shield;
    let has_breakdown = tail_a.and_then(|a| a.rhythm.as_ref())
        .map(|r| r.section_boundaries.iter().any(|sb| sb.role == SectionRole::Breakdown)).unwrap_or(false)
        || tail_a.map(|a| a.natural_fade_ms >= 3500).unwrap_or(false);
    let echo_out = !plan.matched && plan.kind == MixPlanKind::AdaptiveFade && !has_breakdown
        && tail_a.and_then(|a| a.end_rms_db).unwrap_or(-60.0) >= -26.0;
    let filter_sweep = (!harmonic_compat && plan.kind != MixPlanKind::Crossfade) || tonal_bm_shield;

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
    let risk = (if !harmonic_compat { 0.35 } else { 0.0 } + (-duck / 3.8) * 0.25).clamp(0.0, 1.0);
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

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhraseCandidateDiagnostic {
    pub outgoing_cue_ms: u32,
    pub incoming_cue_ms: u32,
    pub overlap_duration_ms: i32,
    pub local_tempo_a: Option<f32>,
    pub local_tempo_b: Option<f32>,
    pub bar_duration_a: f32,
    pub bar_duration_b: f32,
    pub beat_confidence: f32,
    pub downbeat_confidence: f32,
    pub meter_a: Option<u32>,
    pub meter_b: Option<u32>,
    pub phrase_boundary_a: bool,
    pub phrase_boundary_b: bool,
    pub section_role_a: Option<String>,
    pub section_role_b: Option<String>,
    pub vocal_activity_overlap: f32,
    pub harmonic_compatibility: f32,
    pub energy_compatibility: f32,
    pub content_preservation: f32,
    pub estimated_artifacts: f32,
    pub score_components: HashMap<String, f32>,
    pub accepted: bool,
    pub rejection_reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhraseSearchDiagnostics {
    pub pair_eligible: bool,
    pub gate_rejection_reason: Option<String>,
    pub candidates: Vec<PhraseCandidateDiagnostic>,
    pub bpm_a: Option<f32>,
    pub bpm_b: Option<f32>,
    pub tempo_ratio: f32,
    pub effective_bpm_b: Option<f32>,
    pub octave_factor: f32,
    pub beat_confidence_a: f32,
    pub beat_confidence_b: f32,
    pub downbeat_confidence_a: f32,
    pub downbeat_confidence_b: f32,
    pub meter_a: Option<u32>,
    pub meter_b: Option<u32>,
    pub meter_confidence_a: f32,
    pub meter_confidence_b: f32,
    pub phrase_confidence_a: f32,
    pub phrase_confidence_b: f32,
    pub tail_end_ms: u32,
    pub effective_tail_end_ms: u32,
    pub trailing_silence_ms: u32,
    pub leading_silence_ms: u32,
    pub natural_fade_ms: u32,
    pub outgoing_downbeats_ms: Vec<u32>,
    pub incoming_downbeats_ms: Vec<u32>,
    pub outgoing_section_changes_ms: Vec<u32>,
    pub incoming_section_rises_ms: Vec<u32>,
    pub selected_plan_kind: Option<String>,
    pub selected_blend_ms: u32,
    pub selected_entry_skip_ms: u32,
    pub selected_tempo_ratio: f32,
}

struct OverlapMetrics {
    total_cost: f32,
    vocal_overlap_term: f32,
    chroma_conflict_term: f32,
    bass_conflict_term: f32,
    rms_delta_term: f32,
    vocal_activity_overlap: f32,
    harmonic_compatibility: f32,
    energy_compatibility: f32,
    bass_clash: f32,
}

pub fn diagnose_phrase_search(
    a: &BeatAnalysis,
    b: &BeatAnalysis,
    remaining_ms: u32,
    max_cue_ms: u32,
) -> PhraseSearchDiagnostics {
    diagnose_phrase_search_with_opts(a, b, remaining_ms, max_cue_ms, MixPlannerOpts::default())
}

pub fn diagnose_phrase_search_with_opts(
    a: &BeatAnalysis,
    b: &BeatAnalysis,
    remaining_ms: u32,
    max_cue_ms: u32,
    opts: MixPlannerOpts,
) -> PhraseSearchDiagnostics {
    let matched = a.bpm.zip(b.bpm).and_then(|(ba, bb)| match_bpm_ratio(ba, bb));
    let ratio = matched.map(|(r, _)| r).unwrap_or(1.0);
    let eff_bpm = matched.map(|(_, e)| e).or(a.bpm).unwrap_or(0.0);
    evaluate_phrase_search(a, b, ratio, a.bpm.unwrap_or(0.0), eff_bpm, remaining_ms, max_cue_ms, true, opts)
        .1
        .expect("diagnostics requested")
}

pub fn assess_phrase(
    a: &BeatAnalysis,
    b: &BeatAnalysis,
    ratio: f32,
    bpm: f32,
    remaining_ms: u32,
    max_cue_ms: u32,
) -> Result<AutoMixPlan, &'static str> {
    let eff_bpm = b.bpm
        .and_then(|bb| match_bpm_ratio(bpm, bb).map(|(_, e)| e))
        .unwrap_or(bpm);
    evaluate_phrase_search(a, b, ratio, bpm, eff_bpm, remaining_ms, max_cue_ms, false, MixPlannerOpts::default()).0
}

#[allow(clippy::too_many_arguments)]
fn evaluate_phrase_search(
    a: &BeatAnalysis,
    b: &BeatAnalysis,
    ratio: f32,
    bpm_a: f32,
    eff_bpm: f32,
    remaining_ms: u32,
    max_cue_ms: u32,
    collect_diagnostics: bool,
    opts: MixPlannerOpts,
) -> (Result<AutoMixPlan, &'static str>, Option<PhraseSearchDiagnostics>) {
    let raw_bpm_a = a.bpm;
    let raw_bpm_b = b.bpm;
    let octave_factor = if bpm_a > 0.0 && eff_bpm > 0.0 { eff_bpm / bpm_a } else { 1.0 };
    let tail = a.rhythm.as_ref();
    let head = b.rhythm.as_ref();
    let meter_a = tail.and_then(|t| t.meter);
    let meter_b = head.and_then(|h| h.meter);
    let db_conf_a = tail.and_then(|t| t.downbeat_confidence).unwrap_or(0.0);
    let db_conf_b = head.and_then(|h| h.downbeat_confidence).unwrap_or(0.0);
    let meter_conf_a = tail.map(|t| t.meter_confidence).unwrap_or(0.0);
    let meter_conf_b = head.map(|h| h.meter_confidence).unwrap_or(0.0);
    let phrase_conf_a = tail.and_then(|t| t.phrase_confidence).unwrap_or(0.0);
    let phrase_conf_b = head.and_then(|h| h.phrase_confidence).unwrap_or(0.0);

    let tail_len_opt = u64::from(remaining_ms).checked_sub(a.slice_start_ms).map(|v| {
        let len = v as u32;
        if !opts.full_tail_context && a.slice_start_ms == 0 { len.min(16_000) } else { len }
    });
    let tail_end = tail_len_opt.unwrap_or(0);
    let active_tail_end = tail_end.saturating_sub(a.trailing_silence_ms);

    let key_ok = a.key.as_ref().zip(b.key.as_ref()).is_none_or(|(ka, kb)| {
        ka.confidence < 0.12 || kb.confidence < 0.12 || ka.is_compatible(kb)
    });
    let beat_elig_ok = a.confidence >= 0.65
        && b.confidence >= 0.65
        && a.rhythm.as_ref().and_then(|r| r.drift_percent).is_none_or(|d| d < 6.0)
        && b.rhythm.as_ref().and_then(|r| r.drift_percent).is_none_or(|d| d < 6.0)
        && key_ok
        && raw_bpm_a.zip(raw_bpm_b).is_some_and(|(ba, bb)| match_bpm_ratio(ba, bb).is_some());

    let bar_tempo_target = if bpm_a > 0.0 { bpm_a * octave_factor } else { eff_bpm };
    let gate_reason: Option<&'static str> = if collect_diagnostics && !beat_elig_ok {
        Some("beat_prerequisite_rejected")
    } else if raw_bpm_a.is_none() || raw_bpm_b.is_none() || bpm_a <= 0.0 {
        Some("missing_tempo")
    } else if bar_tempo_target <= 0.0 || raw_bpm_b.is_some_and(|incoming| (incoming * ratio / bar_tempo_target - 1.0).abs() > 0.05) {
        Some("different_bar_tempo")
    } else if tail.is_none() {
        Some("missing_outgoing_rhythm")
    } else if head.is_none() {
        Some("missing_incoming_rhythm")
    } else if meter_a.is_none() {
        Some("missing_outgoing_meter")
    } else if meter_b.is_none() {
        Some("missing_incoming_meter")
    } else if meter_a != meter_b {
        Some("meter_mismatch")
    } else if db_conf_a.min(db_conf_b) < 0.45 {
        Some("low_downbeat_confidence")
    } else if meter_conf_a.min(meter_conf_b) < 0.35 {
        Some("low_meter_confidence")
    } else if phrase_conf_a.min(phrase_conf_b) < 0.40 {
        Some("low_phrase_confidence")
    } else if tail_len_opt.is_none() {
        Some("outgoing_end_before_analysis_slice")
    } else {
        None
    };

    if (gate_reason.is_some() && !collect_diagnostics) || tail.is_none() || head.is_none() || raw_bpm_a.is_none() || raw_bpm_b.is_none() || bpm_a <= 0.0 {
        let diag = if collect_diagnostics {
            Some(PhraseSearchDiagnostics {
                pair_eligible: false,
                gate_rejection_reason: gate_reason.map(str::to_owned),
                candidates: Vec::new(),
                bpm_a: raw_bpm_a,
                bpm_b: raw_bpm_b,
                tempo_ratio: ratio,
                effective_bpm_b: (eff_bpm > 0.0).then_some(eff_bpm),
                octave_factor,
                beat_confidence_a: a.confidence,
                beat_confidence_b: b.confidence,
                downbeat_confidence_a: db_conf_a,
                downbeat_confidence_b: db_conf_b,
                meter_a,
                meter_b,
                meter_confidence_a: meter_conf_a,
                meter_confidence_b: meter_conf_b,
                phrase_confidence_a: phrase_conf_a,
                phrase_confidence_b: phrase_conf_b,
                tail_end_ms: tail_end,
                effective_tail_end_ms: active_tail_end,
                trailing_silence_ms: a.trailing_silence_ms,
                leading_silence_ms: b.leading_silence_ms,
                natural_fade_ms: a.natural_fade_ms,
                outgoing_downbeats_ms: tail.map(|t| t.downbeats_ms.clone()).unwrap_or_default(),
                incoming_downbeats_ms: head.map(|h| h.downbeats_ms.clone()).unwrap_or_default(),
                outgoing_section_changes_ms: tail.map(|t| t.section_changes_ms.clone()).unwrap_or_default(),
                incoming_section_rises_ms: head.map(|h| h.section_rises_ms.clone()).unwrap_or_default(),
                selected_plan_kind: None,
                selected_blend_ms: 0,
                selected_entry_skip_ms: 0,
                selected_tempo_ratio: ratio,
            })
        } else {
            None
        };
        return (Err(gate_reason.unwrap_or("missing_analysis")), diag);
    }

    let tail = tail.unwrap();
    let head = head.unwrap();
    let bpm_b_val = raw_bpm_b.unwrap();
    let meter = meter_a.unwrap_or(4);
    let tolerance = (a.beat_period_ms / 4).clamp(80, 180);
    let max_cue = if opts.full_tail_context { max_cue_ms.min(16_000) } else { max_cue_ms.min(7500) };
    let bar_duration_a = meter as f32 * 60_000.0 / bpm_a;
    let bar_duration_b = meter_b.unwrap_or(meter) as f32 * 60_000.0 / bpm_b_val;

    let mut tail_bar_intervals: Vec<f32> = tail.downbeats_ms.windows(2)
        .map(|w| w[1].saturating_sub(w[0]) as f32)
        .filter(|&d| d >= bar_duration_a * 0.92 && d <= bar_duration_a * 1.08)
        .collect();
    let observed_bar_duration_a = if tail_bar_intervals.len() >= 2 {
        let start = tail_bar_intervals.len().saturating_sub(4);
        let mut recent = tail_bar_intervals.split_off(start);
        recent.sort_by(|x, y| x.total_cmp(y));
        recent[recent.len() / 2]
    } else {
        bar_duration_a
    };

    let last_audible_db = tail.downbeats_ms.iter().copied().filter(|&d| d <= active_tail_end).last();
    let mut next_bar_after_snapped = active_tail_end;
    let snapped_end = if let Some(last_db) = last_audible_db {
        let mut pos = last_db as f32;
        while ((pos + observed_bar_duration_a).round() as u32) <= active_tail_end {
            pos += observed_bar_duration_a;
        }
        next_bar_after_snapped = (pos + observed_bar_duration_a).round() as u32;
        pos.round() as u32
    } else {
        active_tail_end
    };
    let mut out_anchors: Vec<u32> = Vec::with_capacity(2);
    if active_tail_end > 0 && next_bar_after_snapped.abs_diff(active_tail_end) <= tolerance {
        out_anchors.push(active_tail_end);
    }
    if snapped_end > 0 && !out_anchors.contains(&snapped_end) {
        out_anchors.push(snapped_end);
    }
    if active_tail_end > 0
        && (active_tail_end.abs_diff(snapped_end) <= tolerance * 2
            || next_bar_after_snapped.abs_diff(active_tail_end) <= tolerance * 2)
        && !out_anchors.contains(&active_tail_end)
    {
        out_anchors.push(active_tail_end);
    }
    let primary_out_end = out_anchors.first().copied().unwrap_or(active_tail_end);

    let bar_multiples = [1u32, 2, 4, 8, 16, 32];
    let nominal_spans: Vec<u32> = bar_multiples.iter().map(|&b| (b as f32 * bar_duration_a).round() as u32).collect();
    let observed_spans: Vec<u32> = bar_multiples.iter().map(|&b| (b as f32 * observed_bar_duration_a).round() as u32).collect();

    let local_tempo_near = |ev: &RhythmEvidence, ms: u32, fallback: f32| -> f32 {
        if ev.local_tempo_bpm.is_empty() { return fallback; }
        if ev.observed_beats_ms.len() < 5 {
            return ev.local_tempo_bpm.iter().sum::<f32>() / ev.local_tempo_bpm.len() as f32;
        }
        let mut best_idx = 0usize;
        let mut best_dist = u32::MAX;
        for k in 0..ev.local_tempo_bpm.len() {
            let beat_idx = (k * 2 + 2).min(ev.observed_beats_ms.len() - 1);
            let d = ev.observed_beats_ms[beat_idx].abs_diff(ms);
            if d < best_dist { best_dist = d; best_idx = k; }
        }
        ev.local_tempo_bpm[best_idx]
    };

    let role_near = |ev: &RhythmEvidence, ms: u32| -> Option<String> {
        ev.section_boundaries.iter()
            .min_by_key(|sb| sb.time_ms.abs_diff(ms))
            .filter(|sb| sb.time_ms.abs_diff(ms) <= tolerance)
            .map(|sb| format!("{:?}", sb.role).to_uppercase())
    };

    let beat_conf = a.confidence.min(b.confidence);
    let db_conf = db_conf_a.min(db_conf_b);
    let drift_penalty = (tail.drift_percent.unwrap_or(0.0).max(head.drift_percent.unwrap_or(0.0)) / 6.0).clamp(0.0, 1.0);
    let stretch_penalty = ((ratio - 1.0).abs() / 0.04).clamp(0.0, 1.0);

    struct RawCand {
        diag: Option<PhraseCandidateDiagnostic>,
        passed: bool,
        duration: u32,
        cue: u32,
        out_end: u32,
    }
    let mut raw_cands: Vec<RawCand> = Vec::new();
    let mut best_idx: Option<usize> = None;
    let mut best_cost = f32::INFINITY;
    let mut best_tuple = (0u32, 0u32, primary_out_end);

    for &out_cue in &tail.downbeats_ms {
        let ssm_boundary_a = tail.section_changes_ms.iter().any(|&boundary| boundary.abs_diff(out_cue) <= tolerance);
        let outro_win = a.natural_fade_ms.max((bar_duration_a * 4.0).round() as u32);
        let pre_blocks = (out_cue / 500) as usize;
        let has_pre_vocal = a.vocal_activity_profile.iter().take(pre_blocks).any(|&v| v >= 0.45);
        let post_slice: Vec<f32> = a.vocal_activity_profile.iter().skip(pre_blocks).copied().collect();
        let instr_tail = !post_slice.is_empty() && (post_slice.iter().sum::<f32>() / post_slice.len() as f32) < 0.35;
        let instrumental_outro_a = out_cue >= active_tail_end.saturating_sub(outro_win)
            && (a.natural_fade_ms >= 2000 || (has_pre_vocal && instr_tail));
        let is_boundary_a = ssm_boundary_a || instrumental_outro_a;
        let role_a = role_near(tail, out_cue).or_else(|| instrumental_outro_a.then(|| "INSTRUMENTAL_TAIL".to_owned()));
        let local_temp_a = local_tempo_near(tail, out_cue, bpm_a);

        let mut chosen_out_end = primary_out_end;
        let mut best_anchor_err = u32::MAX;
        let mut best_bars_count = 4u32;
        let mut best_anchor_dur = chosen_out_end as i64 - out_cue as i64;
        for &anchor_end in &out_anchors {
            if anchor_end <= out_cue { continue; }
            let dur = anchor_end - out_cue;
            for (idx, &bars) in bar_multiples.iter().enumerate() {
                let nom_err = nominal_spans[idx].abs_diff(dur);
                let obs_err = observed_spans[idx].abs_diff(dur);
                let err = nom_err.min(obs_err);
                if err < best_anchor_err || (err == best_anchor_err && anchor_end == snapped_end) {
                    best_anchor_err = err;
                    best_bars_count = bars;
                    chosen_out_end = anchor_end;
                    best_anchor_dur = dur as i64;
                }
            }
        }
        let duration_i = best_anchor_dur;
        let duration = duration_i.max(0) as u32;
        let bar_err = best_anchor_err;
        let span_pref_term = match best_bars_count {
            4 | 8 => 0.00f32,
            2 | 16 => 0.02f32,
            _ => 0.06f32,
        };

        for &cue in &head.downbeats_ms {
            let local_temp_b = local_tempo_near(head, cue, bpm_b_val);
            let first_bar = head.downbeats_ms.first() == Some(&cue)
                && cue <= b.leading_silence_ms.saturating_add(900);
            let is_rise = head.section_rises_ms.iter().any(|&rise| rise.abs_diff(cue) <= tolerance);
            let is_breakdown = head.section_boundaries.iter()
                .any(|sb| sb.time_ms.abs_diff(cue) <= tolerance && sb.role == SectionRole::Breakdown);
            let is_boundary_b = first_bar || is_rise || is_breakdown;
            let role_b = role_near(head, cue).or_else(|| first_bar.then(|| "FIRST_BAR".to_owned()));
            let audible_skip = cue.saturating_sub(b.leading_silence_ms);

            let pre_cue_blocks = (cue / 500) as usize;
            let has_svd = !b.svd_vocal_profile.is_empty();
            let crossed_vocal = if audible_skip == 0 {
                false
            } else if has_svd {
                b.svd_vocal_profile.iter().take(pre_cue_blocks).any(|&v| v >= 0.58)
            } else if first_bar && audible_skip <= b.beat_period_ms.max(300).saturating_add(100).min(900) {
                false
            } else {
                b.vocal_activity_profile.iter().take(pre_cue_blocks).any(|&v| v >= 0.58)
            };

            let pre_cue_steps = if b.structural_step_ms > 0 { (cue / b.structural_step_ms) as usize } else { 0 };
            let crossed_music = b.structural_step_ms > 0 && b.structural_features.chunks_exact(16)
                .take(pre_cue_steps).any(|w| w[15] > if opts.full_tail_context { -26.0 } else { -35.0 });
            let content_protected_skip = audible_skip > 0 && (crossed_vocal || (audible_skip > 900 &&
                (crossed_music || b.structural_features.is_empty())));

            let err_term = 0.25 * bar_err as f32 / tolerance as f32;
            let skip_term = 0.15 * audible_skip as f32 / 7500.0;
            let local_tempo_delta = (local_temp_b * ratio / (local_temp_a * octave_factor) - 1.0).abs();
            let local_tempo_term = (local_tempo_delta * 2.0).clamp(0.0, 0.2);

            let tempo_delta = (1.0 - ratio).abs();
            let max_drift_pct = tail.drift_percent.unwrap_or(1.5).max(head.drift_percent.unwrap_or(1.5));
            let predicted_drift_ms = duration as f32
                * (0.225 * tempo_delta + 0.0010 * max_drift_pct + 0.0020 * (1.0 - beat_conf));
            let ov_rms_below_floor = if opts.guarded_phrase_mix && a.natural_fade_ms >= 3500 {
                if a.structural_step_ms == 0 || a.structural_features.len() < 16 {
                    a.end_rms_db.unwrap_or(-20.0) <= -28.0
                } else {
                    let tot = a.structural_features.len() / 16;
                    let s0 = (out_cue / a.structural_step_ms) as usize;
                    let s1 = ((chosen_out_end + a.structural_step_ms - 1) / a.structural_step_ms) as usize;
                    let mut sum = 0.0f32;
                    let mut cnt = 0usize;
                    for s in s0.min(tot)..s1.min(tot) {
                        sum += a.structural_features[s * 16 + 15];
                        cnt += 1;
                    }
                    let mean_ov_db = if cnt > 0 { sum / cnt as f32 } else { a.end_rms_db.unwrap_or(-20.0) };
                    mean_ov_db <= -26.0
                }
            } else {
                false
            };

            let cand_reject: Option<&'static str> = if let Some(gr) = gate_reason {
                Some(gr)
            } else if duration_i < 2400 {
                Some("duration_below_2400ms")
            } else if duration_i > 24000 {
                Some("duration_above_24000ms")
            } else if opts.guarded_phrase_mix
                && opts.drift_bounded_beatmatch
                && duration > 5_200
                && (tempo_delta > 0.022 || (best_bars_count > 4 && predicted_drift_ms > 55.0))
            {
                Some("guarded_phrase_drift_limit")
            } else if opts.guarded_phrase_mix
                && opts.fade_and_local_conf_guard
                && (predicted_drift_ms > 90.0 || ov_rms_below_floor)
            {
                Some("guarded_phrase_fade_guard")
            } else if !is_boundary_a {
                Some("outgoing_cue_not_section_boundary")
            } else if bar_err > tolerance {
                Some("duration_not_bar_multiple")
            } else if cue < b.leading_silence_ms {
                Some("incoming_cue_in_leading_silence")
            } else if cue > max_cue {
                Some("incoming_cue_exceeds_buffer")
            } else if !is_boundary_b {
                Some("incoming_cue_not_section_rise_or_first_bar")
            } else if content_protected_skip && crossed_vocal {
                Some("incoming_skip_crosses_vocal")
            } else if content_protected_skip {
                Some("incoming_skip_crosses_music")
            } else {
                None
            };

            let passed = cand_reject.is_none();
            if !passed && !collect_diagnostics { continue; }

            let metrics = if duration > 0 {
                phrase_overlap_metrics(a, b, out_cue, cue, duration.min(24_000), ratio, key_ok)
            } else {
                OverlapMetrics {
                    total_cost: 0.0, vocal_overlap_term: 0.0, chroma_conflict_term: 0.0,
                    bass_conflict_term: 0.0, rms_delta_term: 0.0, vocal_activity_overlap: 0.0,
                    harmonic_compatibility: if key_ok { 1.0 } else { 0.0 }, energy_compatibility: 0.5, bass_clash: 0.0,
                }
            };
            let total_cost = metrics.total_cost + err_term + skip_term + span_pref_term + local_tempo_term;

            if collect_diagnostics {
                let content_pres = if content_protected_skip { 0.0 } else { (1.0 - audible_skip as f32 / 7500.0).clamp(0.0, 1.0) };
                let artifacts = (0.45 * stretch_penalty + 0.30 * drift_penalty + 0.25 * metrics.bass_clash).clamp(0.0, 1.0);
                let mut score_map = HashMap::new();
                score_map.insert("vocalOverlapTerm".into(), metrics.vocal_overlap_term);
                score_map.insert("chromaConflictTerm".into(), metrics.chroma_conflict_term);
                score_map.insert("bassConflictTerm".into(), metrics.bass_conflict_term);
                score_map.insert("rmsDeltaTerm".into(), metrics.rms_delta_term);
                score_map.insert("barDurationErrorTerm".into(), err_term);
                score_map.insert("audibleSkipTerm".into(), skip_term);
                score_map.insert("spanPreferenceTerm".into(), span_pref_term);
                score_map.insert("localTempoTerm".into(), local_tempo_term);
                score_map.insert("totalCost".into(), total_cost);
                score_map.insert("barDurationErrorMs".into(), bar_err as f32);
                score_map.insert("audibleSkipMs".into(), audible_skip as f32);
                score_map.insert("matchedBarsA".into(), best_bars_count as f32);
                score_map.insert("outAnchorEndMs".into(), chosen_out_end as f32);

                let diag = PhraseCandidateDiagnostic {
                    outgoing_cue_ms: out_cue,
                    incoming_cue_ms: cue,
                    overlap_duration_ms: duration_i as i32,
                    local_tempo_a: Some(local_temp_a),
                    local_tempo_b: Some(local_temp_b),
                    bar_duration_a,
                    bar_duration_b,
                    beat_confidence: beat_conf,
                    downbeat_confidence: db_conf,
                    meter_a,
                    meter_b,
                    phrase_boundary_a: is_boundary_a,
                    phrase_boundary_b: is_boundary_b,
                    section_role_a: role_a.clone(),
                    section_role_b: role_b.clone(),
                    vocal_activity_overlap: metrics.vocal_activity_overlap,
                    harmonic_compatibility: metrics.harmonic_compatibility,
                    energy_compatibility: metrics.energy_compatibility,
                    content_preservation: content_pres,
                    estimated_artifacts: artifacts,
                    score_components: score_map,
                    accepted: false,
                    rejection_reason: cand_reject.map(str::to_owned),
                };
                let idx = raw_cands.len();
                raw_cands.push(RawCand { diag: Some(diag), passed, duration, cue, out_end: chosen_out_end });
                if passed && total_cost < best_cost {
                    best_cost = total_cost;
                    best_idx = Some(idx);
                    best_tuple = (duration, cue, chosen_out_end);
                }
            } else if passed && total_cost < best_cost {
                best_cost = total_cost;
                best_idx = Some(0);
                best_tuple = (duration, cue, chosen_out_end);
            }
        }
    }

    let plan = if best_idx.is_some() && gate_reason.is_none() {
        Some(AutoMixPlan {
            outgoing_cue_ms: Some(a.slice_start_ms + u64::from(best_tuple.2 - best_tuple.0)),
            kind: MixPlanKind::PhraseMix,
            blend_ms: best_tuple.0,
            entry_skip_ms: best_tuple.1,
            initial_tempo_ratio: ratio,
            effective_b_bpm: Some(if eff_bpm > 0.0 { eff_bpm } else { bpm_a }),
            matched: true,
        })
    } else {
        None
    };
    let effective_reason = gate_reason.or_else(|| if plan.is_none() { Some("no_aligned_section_within_buffer") } else { None });
    let diag = if collect_diagnostics {
        let final_cands = raw_cands.into_iter().enumerate().map(|(idx, item)| {
            let mut d = item.diag.unwrap();
            if Some(idx) == best_idx && gate_reason.is_none() {
                d.accepted = true;
                d.rejection_reason = None;
            } else if item.passed {
                d.accepted = false;
                d.rejection_reason = Some("outscored_by_better_candidate".into());
            }
            d
        }).collect();
        Some(PhraseSearchDiagnostics {
            pair_eligible: gate_reason.is_none(),
            gate_rejection_reason: effective_reason.map(str::to_owned),
            candidates: final_cands,
            bpm_a: raw_bpm_a,
            bpm_b: raw_bpm_b,
            tempo_ratio: ratio,
            effective_bpm_b: (eff_bpm > 0.0).then_some(eff_bpm),
            octave_factor,
            beat_confidence_a: a.confidence,
            beat_confidence_b: b.confidence,
            downbeat_confidence_a: db_conf_a,
            downbeat_confidence_b: db_conf_b,
            meter_a,
            meter_b,
            meter_confidence_a: meter_conf_a,
            meter_confidence_b: meter_conf_b,
            phrase_confidence_a: phrase_conf_a,
            phrase_confidence_b: phrase_conf_b,
            tail_end_ms: tail_end,
            effective_tail_end_ms: best_tuple.2,
            trailing_silence_ms: a.trailing_silence_ms,
            leading_silence_ms: b.leading_silence_ms,
            natural_fade_ms: a.natural_fade_ms,
            outgoing_downbeats_ms: tail.downbeats_ms.clone(),
            incoming_downbeats_ms: head.downbeats_ms.clone(),
            outgoing_section_changes_ms: tail.section_changes_ms.clone(),
            incoming_section_rises_ms: head.section_rises_ms.clone(),
            selected_plan_kind: plan.map(|p| format!("{:?}", p.kind)),
            selected_blend_ms: plan.map(|p| p.blend_ms).unwrap_or(0),
            selected_entry_skip_ms: plan.map(|p| p.entry_skip_ms).unwrap_or(0),
            selected_tempo_ratio: plan.map(|p| p.initial_tempo_ratio).unwrap_or(ratio),
        })
    } else {
        None
    };

    (match (plan, effective_reason) {
        (Some(p), _) => Ok(p),
        (None, Some(err)) => Err(err),
        (None, None) => Err("no_aligned_section_within_buffer"),
    }, diag)
}

// Lower is better. These are ranking heuristics over local analysis, never a
// measurement of output audio or a listener rating.
fn phrase_overlap_cost(a: &BeatAnalysis, b: &BeatAnalysis, out_cue: u32, cue: u32, duration: u32, ratio: f32) -> f32 {
    phrase_overlap_metrics(a, b, out_cue, cue, duration, ratio, true).total_cost
}

fn phrase_overlap_metrics(
    a: &BeatAnalysis,
    b: &BeatAnalysis,
    out_cue: u32,
    cue: u32,
    duration: u32,
    ratio: f32,
    key_compatible: bool,
) -> OverlapMetrics {
    fn window(analysis: &BeatAnalysis, ms: u32) -> Option<&[f32]> {
        let index = (ms.checked_div(analysis.structural_step_ms)? as usize) * 16;
        analysis.structural_features.get(index..index + 16)
    }

    let mut vocal_term = 0.0f32;
    let mut chroma_term = 0.0f32;
    let mut bass_term = 0.0f32;
    let mut rms_term = 0.0f32;
    let mut raw_vocal = 0.0f32;
    let mut raw_chroma_sum = 0.0f32;
    let mut chroma_samples = 0usize;
    let mut raw_rms_diff = 0.0f32;
    let mut rms_samples = 0usize;
    let mut raw_bass = 0.0f32;

    for sample in 0..12 {
        let t = (sample as f32 + 0.5) / 12.0;
        let elapsed = duration as f32 * t;
        let at = out_cue + elapsed as u32;
        let bt = cue + (elapsed * ratio) as u32;
        let vocal_a = a.vocal_activity_profile.get((at / 500) as usize).copied().unwrap_or(a.vocal_activity_mean);
        let vocal_b = b.vocal_activity_profile.get((bt / 500) as usize).copied().unwrap_or(b.vocal_activity_mean);
        let overlap = 4.0 * t * (1.0 - t);
        let v_min = vocal_a.min(vocal_b);
        raw_vocal += v_min;
        vocal_term += 0.65 * overlap * v_min;
        if let (Some(x), Some(y)) = (window(a, at), window(b, bt)) {
            let dot: f32 = x[..12].iter().zip(y).map(|(l, r)| l * r).sum();
            let norm = |w: &[f32]| w[..12].iter().map(|v| v * v).sum::<f32>();
            let magnitude = (norm(x) * norm(y)).sqrt();
            if magnitude > 1e-6 {
                let sim = (dot / magnitude).clamp(0.0, 1.0);
                raw_chroma_sum += sim;
                chroma_samples += 1;
                chroma_term += 0.22 * overlap * (1.0 - sim);
            }
            let b_min = x[12].min(y[12]);
            raw_bass += b_min;
            bass_term += 0.15 * overlap * b_min;
            let rms_diff = (x[15] - y[15]).abs();
            raw_rms_diff += rms_diff;
            rms_samples += 1;
            rms_term += 0.12 * overlap * (rms_diff / 18.0).min(1.0);
        }
    }
    let v_mean = vocal_term / 12.0;
    let c_mean = chroma_term / 12.0;
    let b_mean = bass_term / 12.0;
    let r_mean = rms_term / 12.0;
    let chroma_compat = if chroma_samples > 0 { raw_chroma_sum / chroma_samples as f32 } else { 0.7 };
    let harmonic_compat = if key_compatible { chroma_compat } else { chroma_compat * 0.25 };
    let energy_compat = if rms_samples > 0 {
        (1.0 - (raw_rms_diff / rms_samples as f32) / 18.0).clamp(0.0, 1.0)
    } else if let (Some(out_db), Some(in_db)) = (a.end_rms_db, b.start_rms_db) {
        (1.0 - (out_db - in_db).abs() / 18.0).clamp(0.0, 1.0)
    } else {
        0.5
    };
    OverlapMetrics {
        total_cost: v_mean + c_mean + b_mean + r_mean,
        vocal_overlap_term: v_mean,
        chroma_conflict_term: c_mean,
        bass_conflict_term: b_mean,
        rms_delta_term: r_mean,
        vocal_activity_overlap: (raw_vocal / 12.0).clamp(0.0, 1.0),
        harmonic_compatibility: harmonic_compat.clamp(0.0, 1.0),
        energy_compatibility: energy_compat,
        bass_clash: (raw_bass / 12.0).clamp(0.0, 1.0),
    }
}

fn select_best_fallback_plan(
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    silence_skip: u32,
    natural_fade: u32,
    remaining_a_ms: u32,
    opts: MixPlannerOpts,
) -> AutoMixPlan {
    let cap_blend = |ms: u32| -> u32 {
        if remaining_a_ms == 0 { ms } else if remaining_a_ms < 1500 { remaining_a_ms } else { ms.min(remaining_a_ms).max(1500) }
    };
    let (Some(a), Some(b)) = (tail_a, head_b) else {
        let fallback_ms = if natural_fade >= 3500 { 3500 } else { 4200 };
        return AutoMixPlan { outgoing_cue_ms: None, kind: MixPlanKind::ShortEqualPowerFallback, blend_ms: cap_blend(fallback_ms), entry_skip_ms: silence_skip, initial_tempo_ratio: 1.0, effective_b_bpm: tail_a.and_then(|x| x.bpm), matched: false };
    };
    let (Some(out_db), Some(in_db)) = (a.end_rms_db, b.start_rms_db) else {
        let fallback_ms = if natural_fade >= 3500 { 3500 } else { 4200 };
        return AutoMixPlan { outgoing_cue_ms: None, kind: MixPlanKind::ShortEqualPowerFallback, blend_ms: cap_blend(fallback_ms), entry_skip_ms: silence_skip, initial_tempo_ratio: 1.0, effective_b_bpm: a.bpm, matched: false };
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

    let safe_ambient_cue = if (opts.safe_ambient_cue_fallback && sparse || opts.contextual_cue_b)
        && b.structural_step_ms > 0
        && b.structural_features.len() >= 16
    {
        let mut advance = silence_skip;
        let (max_adv, floor_thresh, voc_limit) = if opts.strict_fallback_cue_gate {
            if sparse { (2_500u32, -34.0f32, 0.20f32) } else { (1_000u32, -36.0f32, 0.20f32) }
        } else if sparse {
            (3_500u32, -28.0f32, 0.35f32)
        } else {
            (2_500u32, -31.0f32, 0.30f32)
        };
        let steps = b.structural_features.len() / 16;
        for st in (silence_skip / b.structural_step_ms) as usize..steps {
            let t_ms = st as u32 * b.structural_step_ms;
            if t_ms > max_adv { break; }
            let rms_db = b.structural_features[st * 16 + 15];
            let voc = b.vocal_activity_profile.get(st).copied().unwrap_or(0.0);
            if voc >= voc_limit || rms_db > floor_thresh {
                break;
            }
            advance = advance.max(t_ms);
        }
        advance
    } else {
        silence_skip
    };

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
            let mut s = 0.85 - (ms as i32 - ideal_adaptive).abs() as f64 / 3600.0
                + 0.20 * ((-min_edge_db - 30.0) / 15.0).clamp(0.0, 1.0) as f64;
            if opts.local_overlap_profile && natural_fade >= 3500 && ms >= 4000 {
                s += 0.15;
            }
            if tonal_conflict { s -= 0.30 * (ms as f64 / 4000.0); }
            if vocal_clash > 0.45 { s -= 0.25 * (vocal_clash - 0.45) as f64 * (ms as f64 / 4000.0); }
            cands.push((MixPlanKind::AdaptiveFade, ms, safe_ambient_cue, s));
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
    AutoMixPlan { outgoing_cue_ms: None, kind: best.0, blend_ms: cap_blend(best.1), entry_skip_ms: best.2, initial_tempo_ratio: 1.0, effective_b_bpm: a.bpm, matched: false }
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
    let plan = plan_automix_with_opts(
        mode,
        crossfade_secs,
        bit_perfect,
        repeat_one,
        sequential_album,
        tail_a,
        head_b,
        remaining_a_ms,
        head_b_max_seek_ms,
        MixPlannerOpts::default(),
    );
    apple_overlap(plan, tail_a, head_b)
}

// Preserve the phase, entry cue and maximum safe window chosen by the grid search.
fn apple_overlap(mut base: AutoMixPlan, tail: Option<&BeatAnalysis>, head: Option<&BeatAnalysis>) -> AutoMixPlan {
    use crate::audio::automix_apple::{TrackAnalysis, plan};
    if !base.matched { return base; }
    let (Some(a), Some(b)) = (tail, head) else { return base };
    if [a, b].iter().any(|x| x.rhythm.as_ref().and_then(|r| r.meter).is_some_and(|m| m != 4)) {
        return base;
    }
    let (Some(ba), Some(bb)) = (a.bpm, b.bpm) else { return base };
    let analyse = |x: &BeatAnalysis, bpm, db, fallback| {
        let key = x.key.as_ref().filter(|k| k.confidence >= 0.12);
        TrackAnalysis { bpm, key: key.map_or(fallback, |k| k.root as u8),
            major: key.is_none_or(|k| !k.minor), energy_dbfs: db, duration_s: 0.0 }
    };
    let (out_db, in_db) = a.end_rms_db.zip(b.start_rms_db).unwrap_or((0.0,0.0));
    let decision = plan(&analyse(a, ba, out_db, 0), &analyse(b, bb, in_db, 1));
    let mut limit = decision.overlap_ms.max(1500);
    if a.key.as_ref().is_none_or(|k| k.confidence < 0.12) || b.key.as_ref().is_none_or(|k| k.confidence < 0.12) {
        limit = limit.min((240000.0 / ba).round() as u32);
    }
    let shortened = base.blend_ms.min(limit.max(1500));
    if let Some(cue) = base.outgoing_cue_ms {
        base.outgoing_cue_ms = Some(cue.saturating_add(u64::from(base.blend_ms - shortened)));
    }
    base.blend_ms = shortened;
    base
}

#[allow(clippy::too_many_arguments)]
pub fn plan_automix_with_opts(
    mode: TransitionMode,
    crossfade_secs: u32,
    bit_perfect: bool,
    repeat_one: bool,
    sequential_album: bool,
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    remaining_a_ms: u32,
    head_b_max_seek_ms: u32,
    opts: MixPlannerOpts,
) -> AutoMixPlan {
    if bit_perfect {
        return AutoMixPlan {
            outgoing_cue_ms: None,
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
            outgoing_cue_ms: None,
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
            outgoing_cue_ms: None,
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
                outgoing_cue_ms: None,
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
                    outgoing_cue_ms: None,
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

            let edge_tempo_ok = |x: &BeatAnalysis| -> bool {
                if !opts.overlap_edge_tempo_guard {
                    return true;
                }
                if x.edge_zone_conf < 0.25 && x.confidence < 0.75 {
                    return false;
                }
                if x.edge_zone_conf >= 0.55
                    && let (Some(gb), Some(eb)) = (x.bpm, x.edge_zone_bpm)
                {
                    let agrees = [gb, gb * 0.5, gb * 2.0]
                        .iter()
                        .any(|&t| (t / eb.max(1.0) - 1.0).abs() <= 0.06);
                    if !agrees {
                        return false;
                    }
                }
                true
            };

            if let (Some(a), Some(b)) = (tail_a, head_b)
                && a.confidence >= 0.65
                && b.confidence >= 0.65
                && edge_tempo_ok(a)
                && edge_tempo_ok(b)
                && a.rhythm.as_ref().and_then(|r| r.drift_percent).is_none_or(|d| d < 6.0)
                && b.rhythm.as_ref().and_then(|r| r.drift_percent).is_none_or(|d| d < 6.0)
                && let key_compat = a.key.as_ref().zip(b.key.as_ref()).is_none_or(|(ka, kb)| ka.confidence < 0.12 || kb.confidence < 0.12 || ka.is_compatible(kb))
                && (key_compat || opts.full_tail_context)
                && let (Some(bpm_a), Some(bpm_b)) = (a.bpm, b.bpm)
                && let Some((ratio, eff_bpm)) = match_bpm_ratio(bpm_a, bpm_b)
            {
                let ov_rms_below_floor = |cue_ms: u32, end_ms: u32| -> bool {
                    if a.structural_step_ms == 0 || a.structural_features.len() < 16 {
                        return a.end_rms_db.unwrap_or(-20.0) <= -28.0;
                    }
                    let tot = a.structural_features.len() / 16;
                    let s0 = (cue_ms / a.structural_step_ms) as usize;
                    let s1 = ((end_ms + a.structural_step_ms - 1) / a.structural_step_ms) as usize;
                    let mut sum = 0.0f32;
                    let mut cnt = 0usize;
                    for s in s0.min(tot)..s1.min(tot) {
                        sum += a.structural_features[s * 16 + 15];
                        cnt += 1;
                    }
                    let mean_ov_db = if cnt > 0 { sum / cnt as f32 } else { a.end_rms_db.unwrap_or(-20.0) };
                    mean_ov_db <= -26.0
                };
                let max_drift_pct = a.rhythm.as_ref().and_then(|r| r.drift_percent).unwrap_or(1.5)
                    .max(b.rhythm.as_ref().and_then(|r| r.drift_percent).unwrap_or(1.5));
                let tempo_delta = (1.0 - ratio).abs();
                let min_conf = a.confidence.min(b.confidence);
                let pred_drift_at = |ms: u32| -> f32 {
                    ms as f32 * (0.225 * tempo_delta + 0.0010 * max_drift_pct + 0.0020 * (1.0 - min_conf))
                };

                if key_compat
                    && let (Ok(phrase_plan), _) = evaluate_phrase_search(a, b, ratio, bpm_a, eff_bpm, remaining_a_ms, head_b_max_seek_ms, false, opts)
                {
                    return phrase_plan;
                }
                let period = b.beat_period_ms.max(1);
                let phase_nudge = (b.beat_phase_ms % period + period - silence_skip % period) % period;
                let near_start_cue = silence_skip.saturating_add(phase_nudge);
                let has_rich_profiles = !a.structural_features.is_empty() || !a.vocal_activity_profile.is_empty();
                let guard_reject_tonal_fade = opts.fade_and_local_conf_guard
                    && natural_fade >= 3500
                    && !key_compat;
                if !guard_reject_tonal_fade && b.beat_period_ms > 0 && near_start_cue <= head_b_max_seek_ms {
                    if opts.full_tail_context && has_rich_profiles {
                        // Contextual BeatMatch search across 2/4/6/8-bar blends (2/4 bars when key clashes) & safe near-start cues.
                        let bar_ms_a = 4.0 * 60_000.0 / bpm_a.max(60.0);
                        let bar_ms_b = (4 * period) as f32;
                        let a_total_ms = if a.structural_step_ms > 0 && a.structural_features.len() >= 16 {
                            ((a.structural_features.len() / 16) as u32 * a.structural_step_ms).min(remaining_a_ms)
                        } else {
                            remaining_a_ms
                        };
                        let a_active_end = a_total_ms.saturating_sub(a.trailing_silence_ms);

                        let effective_near_cue = if opts.contextual_cue_b && b.structural_step_ms > 0 && b.structural_features.len() >= 16 {
                            let steps = b.structural_features.len() / 16;
                            let start_st = (silence_skip / b.structural_step_ms) as usize;
                            let mut floor_end = start_st;
                            for st in start_st..steps {
                                let t_ms = st as u32 * b.structural_step_ms;
                                if t_ms > 3_000 { break; }
                                let rms_db = b.structural_features[st * 16 + 15];
                                let voc = b.vocal_activity_profile.get(st).copied().unwrap_or(0.0);
                                if rms_db <= -34.0 && voc < 0.25 {
                                    floor_end = st + 1;
                                } else {
                                    break;
                                }
                            }
                            let has_entry = floor_end > start_st && floor_end < steps
                                && b.structural_features[floor_end * 16 + 15] > -26.0;
                            if has_entry {
                                let floor_ms = (floor_end as u32 * b.structural_step_ms).min(head_b_max_seek_ms);
                                let pn = (b.beat_phase_ms % period + period - floor_ms % period) % period;
                                floor_ms.saturating_add(pn).min(head_b_max_seek_ms)
                            } else {
                                near_start_cue
                            }
                        } else {
                            near_start_cue
                        };

                        let mut cue_cands = vec![effective_near_cue];
                        for step_bars in [1u32, 2u32, 4u32] {
                            let c = effective_near_cue.saturating_add((step_bars as f32 * bar_ms_b).round() as u32);
                            if c <= head_b_max_seek_ms.min(12_000) {
                                let blocks = (c / 500) as usize;
                                let voc_skip = b.vocal_activity_profile.iter().take(blocks).any(|&v| v >= if opts.contextual_cue_b { 0.35 } else { 0.45 });
                                let loud_skip = b.structural_step_ms > 0 && b.structural_features.chunks_exact(16)
                                    .take((c / b.structural_step_ms) as usize).any(|w| w[15] > -24.0);
                                let structural_rise_at_cue = if opts.contextual_cue_b && c <= 10_000 && b.structural_step_ms > 0 && b.structural_features.len() >= 32 {
                                    let idx = (c / b.structural_step_ms) as usize;
                                    let step_jump = (idx >= 1 && (idx + 1) * 16 <= b.structural_features.len())
                                        .then(|| b.structural_features[idx * 16 + 15] - b.structural_features[(idx - 1) * 16 + 15])
                                        .unwrap_or(0.0);
                                    let rise_near = b.rhythm.as_ref().is_some_and(|r| r.section_rises_ms.iter().any(|&rs| rs.abs_diff(c) <= 650));
                                    step_jump >= 2.5 || rise_near
                                } else {
                                    false
                                };
                                if !voc_skip && (!loud_skip || structural_rise_at_cue) {
                                    cue_cands.push(c);
                                }
                            }
                        }

                        let mut best_plan: Option<(f32, AutoMixPlan)> = None;
                        let bar_choices: &[u32] = if key_compat { &[2, 4, 6, 8] } else { &[2, 4] };
                        let max_dur = if key_compat { 14_000 } else { 5_200 };
                        for &bars in bar_choices {
                            let raw_dur = (bars as f32 * bar_ms_a).round() as u32;
                            if !(2_000..=max_dur).contains(&raw_dur) {
                                continue;
                            }
                            let predicted_drift_ms = pred_drift_at(raw_dur);
                            if opts.drift_bounded_beatmatch
                                && raw_dur > 5_200
                                && (tempo_delta > 0.022 || (bars > 4 && predicted_drift_ms > 55.0))
                            {
                                continue;
                            }
                            if opts.fade_and_local_conf_guard
                                && ((!key_compat && min_conf < 0.72 && predicted_drift_ms > 50.0) || predicted_drift_ms > 90.0)
                            {
                                continue;
                            }
                            let drift_pen = if opts.drift_bounded_beatmatch && bars > 4 {
                                (predicted_drift_ms / 400.0).min(0.12)
                            } else {
                                0.0
                            };
                            let dur = cap_blend(raw_dur);
                            let out_cue = a_active_end.saturating_sub(dur);
                            if opts.fade_and_local_conf_guard && natural_fade >= 3500 && ov_rms_below_floor(out_cue, a_active_end) {
                                continue;
                            }
                            let span_pref = match bars { 4 | 8 => 0.0f32, 6 => 0.015, _ => 0.03 };
                            for &cue_b in &cue_cands {
                                let m = phrase_overlap_metrics(a, b, out_cue, cue_b, dur, ratio, key_compat);
                                let skip_weight = if opts.contextual_cue_b { 0.10 } else { 0.08 };
                                let skip_pen = skip_weight * (cue_b.saturating_sub(silence_skip) as f32 / 8000.0);
                                let cost = m.total_cost + span_pref + skip_pen + drift_pen;
                                if best_plan.as_ref().is_none_or(|(bc, _)| cost < *bc) {
                                    best_plan = Some((cost, AutoMixPlan {
                                        outgoing_cue_ms: None,
                                        kind: MixPlanKind::BeatMatch,
                                        blend_ms: dur,
                                        entry_skip_ms: cue_b,
                                        initial_tempo_ratio: ratio,
                                        effective_b_bpm: Some(eff_bpm),
                                        matched: true,
                                    }));
                                }
                            }
                        }
                        if let Some((_, best_bm)) = best_plan {
                            return best_bm;
                        }
                    }

                    if !opts.fade_and_local_conf_guard || (key_compat && natural_fade < 3500) {
                        let target_bm = if key_compat { 8_000 } else { 4_200 };
                        let base_ms = automix_transition_ms(target_bm, natural_fade, Some(bpm_a));
                        return AutoMixPlan {
                            outgoing_cue_ms: None,
                            kind: MixPlanKind::BeatMatch,
                            blend_ms: cap_blend(base_ms),
                            entry_skip_ms: near_start_cue,
                            initial_tempo_ratio: ratio,
                            effective_b_bpm: Some(eff_bpm),
                            matched: true,
                        };
                    }
                }
            }

            select_best_fallback_plan(tail_a, head_b, silence_skip, natural_fade, remaining_a_ms, opts)
        }
    }
}

/// First beat at or after the outgoing song clock. The small tolerance absorbs
/// decoder/resampler read-ahead when a deck is attached on the beat.
pub fn outgoing_mix_beat(tail: &BeatAnalysis, position_ms: u64) -> Option<u64> {
    let period = 60_000.0 / f64::from(tail.bpm.filter(|bpm| *bpm > 0.0)?);
    let origin = tail.slice_start_ms + u64::from(tail.beat_phase_ms);
    let elapsed = position_ms.saturating_sub(origin) as f64;
    let phase = elapsed % period;
    Some(if position_ms < origin {
        origin
    } else if phase <= 12.0 {
        position_ms
    } else {
        position_ms + (period - phase).round() as u64
    })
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
    prev_mid_ratio: Option<f32>,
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
            prev_mid_ratio: None,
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
        let mod_flux = self.prev_mid_ratio.map_or(0.0, |prev| (mid_r - prev).abs());
        self.prev_mid_ratio = Some(mid_r);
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

pub const TEMPO_RECOVERY_SECONDS: u64 = 2;

/// Return to the original tempo after the outgoing deck has faded out.
pub fn automix_recovery_tempo_at(p: f32, initial_ratio: f32) -> f32 {
    let r = initial_ratio.clamp(0.96, 1.04);
    if (r - 1.0).abs() < 0.002 {
        return 1.0;
    }
    let u = p.clamp(0.0, 1.0);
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
    fn automix_aligns_noninteger_tempo_on_the_outgoing_song_clock() {
        let bpm = 123.7;
        let period = 60_000.0_f64 / bpm;
        let mut flux = vec![0.0; 2990];
        for beat in 0..60 {
            let window = ((130.0 + f64::from(beat) * period) / 10.0).round() as usize;
            flux[window] = 1.0;
        }
        let (estimated, confidence, phase) = estimate_bpm_with_confidence(&flux, 10);
        assert!(confidence >= 0.65, "{confidence}");
        let tail = BeatAnalysis { bpm: estimated, beat_phase_ms: phase, slice_start_ms: 90_000, ..Default::default() };
        let expected = 90_130 + (55.0 * period).round() as u64;
        let actual = outgoing_mix_beat(&tail, expected - 130).unwrap();
        assert!(expected.abs_diff(actual) <= 26, "estimated {estimated:?} BPM, expected {expected}, got {actual}");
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
        let unbuffered_cue = plan_automix(TransitionMode::AutoMix, 6, false, false, false, Some(&tail_122), Some(&head_126), 16_000, 625);
        assert!(!unbuffered_cue.matched);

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

        assert!((automix_recovery_tempo_at(0.0, 1.03) - 1.03).abs() < 1e-5);
        let mid_glide = automix_recovery_tempo_at(0.5, 1.03);
        assert!(mid_glide < 1.03 && mid_glide > 1.0);
        assert!((automix_recovery_tempo_at(1.0, 1.03) - 1.0).abs() < 1e-5);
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
    fn live_apple_overlap_respects_harmony_energy_and_safety() {
        let a = BeatAnalysis { bpm: Some(120.), key: Some(LocalKey { root: 0, minor: false, confidence: 0.9 }),
            end_rms_db: Some(-16.), ..Default::default() };
        let mut b = BeatAnalysis { start_rms_db: Some(-15.), ..a.clone() };
        let base = AutoMixPlan { outgoing_cue_ms: Some(1000), kind: MixPlanKind::BeatMatch, blend_ms: 8000,
            entry_skip_ms: 40, initial_tempo_ratio: 1., effective_b_bpm: Some(120.), matched: true };
        assert_eq!(apple_overlap(base, Some(&a), Some(&b)).blend_ms, 4000);
        b.start_rms_db = Some(-12.);
        let handoff = apple_overlap(base, Some(&a), Some(&b));
        assert_eq!((handoff.blend_ms, handoff.outgoing_cue_ms), (2000, Some(7000)));
        assert_eq!(apple_overlap(base, None, Some(&b)), base);
    }

    #[test]
    fn phrase_search_prefers_a_downbeat_with_less_vocal_overlap() {
        let evidence = RhythmEvidence {
            meter: Some(4), meter_confidence: 0.9, downbeat_confidence: Some(0.9),
            phrase_confidence: Some(0.9), ..Default::default()
        };
        let a = BeatAnalysis {
            bpm: Some(120.0), beat_period_ms: 500, slice_start_ms: 100_000,
            rhythm: Some(RhythmEvidence {
                downbeats_ms: vec![0, 8_000], section_changes_ms: vec![60, 8_070],
                ..evidence.clone()
            }),
            vocal_activity_profile: (0..32).map(|i| if i < 16 { 0.9 } else { 0.0 }).collect(),
            ..Default::default()
        };
        let b = BeatAnalysis {
            bpm: Some(120.0), beat_period_ms: 500,
            rhythm: Some(RhythmEvidence { downbeats_ms: vec![0, 4_000], section_rises_ms: vec![4_000], ..evidence }),
            vocal_activity_profile: vec![0.8; 32],
            ..Default::default()
        };
        let best = assess_phrase(&a, &b, 1.0, 120.0, 116_000, 8_000).unwrap();
        assert_eq!((best.blend_ms, best.entry_skip_ms), (8_000, 0));
        assert_eq!(assess_phrase(&a, &b, 1.0, 120.0, 16_000, 8_000), Err("outgoing_end_before_analysis_slice"));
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

    #[test]
    fn octave_safe_confidence_and_measure_rhythm_work_with_parity() {
        // 120 BPM with secondary half-time / eighth-note pulse: octave lag must not crush confidence.
        let mut flux = vec![0.02f32; 1600];
        for b in 0..32 {
            let bin = b * 50;
            if bin < flux.len() {
                flux[bin] = if b % 4 == 0 { 1.0 } else { 0.30 };
            }
            let eighth = bin + 25;
            if eighth < flux.len() {
                flux[eighth] = 0.12;
            }
        }
        let (bpm, conf, _phase) = estimate_bpm_with_confidence(&flux, 10);
        assert!((bpm.unwrap() - 120.0).abs() < 2.0);
        assert!(conf >= 0.65, "octave-safe confidence should exceed 0.65, got {conf}");

        let levels = vec![-18.0f32; 1600];
        let rhythm = measure_rhythm(&levels, &flux, 10, 500.0, 0);
        assert_eq!(rhythm.meter, Some(4));
        assert!(!rhythm.downbeats_ms.is_empty());

        // Unaccented uniform pulse must stay ambiguous (meter == None) matching Kotlin CoreLogicTest.
        let mut even = vec![0.0f32; 2400];
        for beat in 0..48 {
            even[beat * 50] = 1.0;
        }
        let levels_even = vec![-20.0f32; 2400];
        assert_eq!(measure_rhythm(&levels_even, &even, 10, 500.0, 0).meter, None);
    }

    #[test]
    fn refine_rhythm_with_structural_infers_bars_and_sections_without_onnx() {
        let mut levels = vec![-18.0f32; 1600];
        let mut feats = Vec::with_capacity(32 * 16);
        for step in 0..32 {
            let second_half = step >= 16;
            let mut chroma = [0.05f32; 12];
            if second_half {
                chroma[7] = 1.0;
                chroma[11] = 0.85;
            } else {
                chroma[0] = 1.0;
                chroma[4] = 0.85;
            }
            feats.extend_from_slice(&chroma);
            feats.extend_from_slice(&[if second_half { 0.44 } else { 0.18 }, 0.42, 0.28, if second_half { -11.0 } else { -20.0 }]);
        }
        for i in 0..32 {
            let s = i * 50;
            levels[s] = -10.0;
        }
        let mut b = BeatAnalysis {
            bpm: Some(120.0),
            confidence: 0.82,
            beat_period_ms: 500,
            beat_phase_ms: 0,
            rhythm: Some(RhythmEvidence {
                observed_beats_ms: (0..32).map(|i| i * 500).collect(),
                drift_percent: Some(0.5),
                ..Default::default()
            }),
            structural_features: feats,
            structural_step_ms: 500,
            ..Default::default()
        };
        b.refine_rhythm_with_structural(&levels, 10);
        let r = b.rhythm.as_ref().unwrap();
        assert_eq!(r.meter, Some(4));
        assert!(r.phrase_confidence.unwrap_or(0.0) >= 0.40);
        assert!(!r.section_changes_ms.is_empty());
    }

    #[test]
    fn beatmatch_multi_duration_avoids_vocal_clash_and_profile_samples_local_overlap() {
        let make_rich = |voc: Vec<f32>, low: f32| -> BeatAnalysis {
            let mut feats = Vec::with_capacity(voc.len() * 16);
            for _idx in 0..voc.len() {
                feats.extend_from_slice(&[1.0, 0.1, 0.1, 0.1, 0.8, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]);
                feats.extend_from_slice(&[low, 0.45, 0.55 - low, -14.0]);
            }
            BeatAnalysis {
                bpm: Some(120.0),
                confidence: 0.82,
                beat_period_ms: 500,
                beat_phase_ms: 0,
                start_rms_db: Some(-14.0),
                end_rms_db: Some(-14.0),
                low_energy_ratio: low,
                vocal_activity_mean: 0.10,
                vocal_activity_profile: voc,
                structural_features: feats,
                structural_step_ms: 500,
                ..Default::default()
            }
        };
        // Last 2 bars (4s) of A are clean, earlier bars have heavy vocals -> 2-bar BeatMatch should win over 8-bar!
        let mut voc_a = vec![0.9f32; 52];
        for _i in 52..60 { voc_a.push(0.05); }
        let a = make_rich(voc_a, 0.15);
        let voc_b = vec![0.85f32; 60];
        let b = make_rich(voc_b, 0.36);

        let opts = MixPlannerOpts::ablation_abc();
        let plan = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&a), Some(&b), 30_000, 16_000, opts);
        assert_eq!(plan.kind, MixPlanKind::BeatMatch);
        assert!(plan.blend_ms <= 6000, "expected crisp shorter BeatMatch over heavy pre-vocal, got {} ms", plan.blend_ms);

        // Local overlap profile: instrumental overlap window should yield 0 vocal ducking even if outer mean differs.
        let prof_clean = profile_for_with_opts(&plan, Some(&a), Some(&b), opts);
        assert_eq!(prof_clean.vocal_duck_db, 0.0);

        // When overlap itself collides heavily on vocals, local ducking engages.
        let hot_a = make_rich(vec![0.75f32; 60], 0.35);
        let hot_b = make_rich(vec![0.75f32; 60], 0.35);
        let prof_hot = profile_for_with_opts(&plan, Some(&hot_a), Some(&hot_b), opts);
        assert!(prof_hot.vocal_duck_db <= -1.2, "expected local vocal ducking, got {}", prof_hot.vocal_duck_db);
        assert!(prof_hot.bass_swap);
    }

    #[test]
    fn round2_drift_bound_noise_floor_cue_and_balanced_bass_swap() {
        let mk_track = |bpm: f32, conf: f32, low: f32, floor_blocks: usize| -> BeatAnalysis {
            let mut feats = Vec::with_capacity(60 * 16);
            for idx in 0..60 {
                feats.extend_from_slice(&[1.0, 0.1, 0.1, 0.1, 0.8, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]);
                let rms = if idx < floor_blocks { -48.0 } else { -14.0 };
                feats.extend_from_slice(&[low, 0.45, 0.55 - low, rms]);
            }
            BeatAnalysis {
                bpm: Some(bpm),
                confidence: conf,
                beat_period_ms: (60_000.0 / bpm).round() as u32,
                beat_phase_ms: 0,
                start_rms_db: Some(-14.0),
                end_rms_db: Some(-14.0),
                low_energy_ratio: low,
                vocal_activity_mean: 0.1,
                vocal_activity_profile: vec![0.1; 60],
                structural_features: feats,
                structural_step_ms: 500,
                ..Default::default()
            }
        };
        // D1: high tempo delta (121 -> 125 BPM, 3.2%) rejects >5.2s overlap while 126.4 -> 125 (1.1%) keeps 4 bars.
        let mut a_hi = mk_track(121.0, 0.99, 0.3, 0);
        let b_hi = mk_track(125.0, 0.99, 0.3, 4);
        let opts_d123 = MixPlannerOpts::ablation_d123();
        let p_hi = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&a_hi), Some(&b_hi), 30_000, 16_000, opts_d123);
        assert_eq!(p_hi.kind, MixPlanKind::BeatMatch);
        assert!(p_hi.blend_ms <= 5_200, "high tempo delta must stay <=5.2s, got {}", p_hi.blend_ms);
        assert!(p_hi.entry_skip_ms >= 1_800, "D2 should skip leading -48dB noise floor, got {}", p_hi.entry_skip_ms);

        // Low tempo delta (~1.1%) with elevated earlier drift_percent stays at 4 bars (~7595ms) under D13.
        a_hi.bpm = Some(126.4);
        a_hi.beat_period_ms = (60_000.0_f32 / 126.4_f32).round() as u32;
        let opts = MixPlannerOpts::ablation_d13();
        let p_lo = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&a_hi), Some(&b_hi), 30_000, 16_000, opts);
        assert_eq!(p_lo.kind, MixPlanKind::BeatMatch);
        assert!(p_lo.blend_ms >= 7_000, "low tempo delta should preserve 4 bars, got {}", p_lo.blend_ms);

        // D3: asymmetric low energy (0.14 vs 0.36) triggers bass swap under balanced threshold.
        let a_asym = mk_track(120.0, 0.40, 0.14, 0);
        let b_asym = mk_track(92.0, 0.40, 0.36, 0);
        let fallback_plan = AutoMixPlan {
            outgoing_cue_ms: None,
            kind: MixPlanKind::AdaptiveFade,
            blend_ms: 4800,
            entry_skip_ms: 0,
            initial_tempo_ratio: 1.0,
            effective_b_bpm: Some(120.0),
            matched: false,
        };
        let prof_d3 = profile_for_with_opts(&fallback_plan, Some(&a_asym), Some(&b_asym), opts);
        assert!(prof_d3.bass_swap, "D3 should engage bass swap for asymmetric local low energy");
    }

    #[test]
    fn round4_active_zone_rhythm_harmonic_comb_and_strict_cue_gate() {
        // R1: head B with 18s steady 120 BPM followed by 17s louder competing 162/207 BPM section
        let mut db = vec![-20.0f32; 3500];
        for i in 0..1800 {
            if i % 50 == 0 { db[i] = -10.0; }
        }
        for i in 1800..3500 {
            if i % 37 == 0 { db[i] = -3.0; }
            else if i % 29 == 0 { db[i] = -4.0; }
        }
        let g = analyze_pcm_levels_for_edge_with_opts(&db, 10, -60.0, false, MixPlannerOpts::ablation_gf_comb());
        let r1 = analyze_pcm_levels_for_edge_with_opts(&db, 10, -60.0, false, MixPlannerOpts::ablation_r1_zone());
        assert!(g.confidence < 0.70, "global should be diluted by second half, got {}", g.confidence);
        assert!(r1.confidence > g.confidence + 0.10, "R1 should recover clean head confidence: {} vs {}", r1.confidence, g.confidence);
        assert!(r1.confidence >= 0.75);

        // R1 never promotes beats on a long natural fade (>3500ms).
        let mut fade_tail = vec![-10.0f32; 2500];
        for i in 0..1500 { if i % 50 == 0 { fade_tail[i] = -4.0; } }
        for i in 1500..2500 { fade_tail[i] = -10.0 - 0.02 * (i - 1500) as f32; }
        let gf_fade = analyze_pcm_levels_for_edge_with_opts(&fade_tail, 10, -60.0, true, MixPlannerOpts::ablation_gf_comb());
        let r1_fade = analyze_pcm_levels_for_edge_with_opts(&fade_tail, 10, -60.0, true, MixPlannerOpts::ablation_r1_zone());
        assert!((r1_fade.confidence - gf_fade.confidence).abs() < 1e-5, "R1 must not bypass natural_fade guard");

        // R2: 3:2 ambiguous polyrhythm gets ambiguity confidence penalty under harmonic_comb_tempo.
        let mut poly = vec![0.0f32; 1600];
        for i in (0..1600).step_by(46) { poly[i] = 0.85; }
        for i in (0..1600).step_by(69) { poly[i] = 1.0; }
        let (_, c_base, _) = estimate_bpm_with_confidence_opts_full(&poly, 10, true, false);
        let (_, c_r2, _) = estimate_bpm_with_confidence_opts_full(&poly, 10, true, true);
        assert!(c_r2 < c_base, "R2 must penalize strong 3:2 metric ambiguity ({} vs {})", c_r2, c_base);

        // R3: soft -30 dB musical intro is preserved (not skipped like -28 dB threshold).
        let mut feats = Vec::with_capacity(20 * 16);
        for st in 0..20 {
            feats.extend_from_slice(&[1.0; 12]);
            let rms = if st < 4 { -30.5 } else { -12.0 };
            feats.extend_from_slice(&[0.2, 0.5, 0.3, rms]);
        }
        let a_sp = BeatAnalysis { bpm: Some(120.0), confidence: 0.30, end_rms_db: Some(-35.0), structural_step_ms: 500, structural_features: feats.clone(), vocal_activity_profile: vec![0.1; 20], ..Default::default() };
        let b_in = BeatAnalysis { bpm: Some(120.0), confidence: 0.30, start_rms_db: Some(-14.0), structural_step_ms: 500, structural_features: feats, vocal_activity_profile: vec![0.1; 20], ..Default::default() };
        let p_gf = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&a_sp), Some(&b_in), 30_000, 16_000, MixPlannerOpts::ablation_gf_comb());
        let p_r3 = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&a_sp), Some(&b_in), 30_000, 16_000, MixPlannerOpts::ablation_r3_cue());
        assert!(p_gf.entry_skip_ms >= 1500);
        assert_eq!(p_r3.entry_skip_ms, 0);
    }

    #[test]
    fn round5_conservative_zone_rescue_phrase_guard_and_edge_tempo_guard() {
        assert_eq!(MixPlannerOpts::default(), MixPlannerOpts::baseline());

        // V5_zone: confident global grid (>= 0.65) is NEVER overwritten by active zone, whereas diluted (< 0.65) is rescued.
        let mut steady = vec![-20.0f32; 3500];
        for i in (0..3500).step_by(47) { steady[i] = -6.0; }
        let g_steady = analyze_pcm_levels_for_edge_with_opts(&steady, 10, -60.0, false, MixPlannerOpts::ablation_gf_comb());
        let v5_steady = analyze_pcm_levels_for_edge_with_opts(&steady, 10, -60.0, false, MixPlannerOpts::ablation_v5_zone());
        assert!(g_steady.confidence >= 0.65);
        assert!((v5_steady.confidence - g_steady.confidence).abs() < 1e-6);
        assert_eq!(v5_steady.bpm, g_steady.bpm);

        // V5_edge: detect 3:2 polyrhythmic intro (first 12s at ~85 BPM vs later 127 BPM) and gate out BeatMatch.
        let mut poly_head = vec![-20.0f32; 3500];
        for i in (0..1200).step_by(70) { poly_head[i] = -6.0; }
        for i in (1200..3500).step_by(47) { poly_head[i] = -4.0; }
        let edge_b = analyze_pcm_levels_for_edge_with_opts(&poly_head, 10, -60.0, false, MixPlannerOpts::ablation_v5_edge());
        let mut clean_a = BeatAnalysis {
            bpm: Some(127.6),
            confidence: 0.85,
            beat_period_ms: 470,
            beat_phase_ms: 0,
            start_rms_db: Some(-10.0),
            end_rms_db: Some(-10.0),
            edge_zone_bpm: Some(127.6),
            edge_zone_conf: 0.85,
            ..Default::default()
        };
        clean_a.vocal_activity_profile = vec![0.1; 35];
        let p_edge = plan_automix_with_opts(
            TransitionMode::AutoMix,
            4,
            false,
            false,
            false,
            Some(&clean_a),
            Some(&edge_b),
            30_000,
            16_000,
            MixPlannerOpts::ablation_v5_edge(),
        );
        assert!(!p_edge.matched, "V5_edge should guard against polyrhythmic intro mismatch, got {:?}", p_edge);

        // V5_pguard: drift-bounded PhraseMix rejects 8-bar (~11.6s) PhraseMix when tempo delta > 2.2%.
        let mk_phrase_track = |bpm: f32, is_tail: bool| -> BeatAnalysis {
            let mut feats = Vec::with_capacity(60 * 16);
            for i in 0..60 {
                feats.extend_from_slice(&[1.0; 12]);
                let rms = if is_tail && i >= 44 { -28.0 } else { -12.0 };
                feats.extend_from_slice(&[0.2, 0.5, 0.3, rms]);
            }
            let bar_ms = (4.0 * 60_000.0 / bpm).round() as u32;
            BeatAnalysis {
                bpm: Some(bpm),
                confidence: 0.85,
                beat_period_ms: (60_000.0 / bpm).round() as u32,
                beat_phase_ms: 0,
                start_rms_db: Some(-12.0),
                end_rms_db: Some(if is_tail { -28.0 } else { -12.0 }),
                natural_fade_ms: 0,
                vocal_activity_profile: vec![0.1; 60],
                structural_features: feats,
                structural_step_ms: 500,
                rhythm: Some(RhythmEvidence {
                    meter: Some(4),
                    meter_confidence: 0.8,
                    downbeat_confidence: Some(0.8),
                    phrase_confidence: Some(0.8),
                    downbeats_ms: (0..=20).map(|k| k * bar_ms).collect(),
                    section_changes_ms: vec![12 * bar_ms],
                    section_rises_ms: vec![0],
                    ..Default::default()
                }),
                ..Default::default()
            }
        };
        let pa = mk_phrase_track(166.0, true);
        let pb = mk_phrase_track(161.2, false);
        let p_gf = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&pa), Some(&pb), 30_000, 16_000, MixPlannerOpts::ablation_gf_comb());
        let p_pg = plan_automix_with_opts(TransitionMode::AutoMix, 4, false, false, false, Some(&pa), Some(&pb), 30_000, 16_000, MixPlannerOpts::ablation_v5_pguard());
        assert_eq!(p_gf.kind, MixPlanKind::PhraseMix);
        assert!(p_pg.kind != MixPlanKind::PhraseMix || p_pg.blend_ms <= 5_200, "V5_pguard must block >5.2s high-stretch PhraseMix, got {:?}", p_pg);
    }
}

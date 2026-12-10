//! Queue mix modes (AI Mix, Artist, Album, Mood, Genre, Similar/Autoplay) and
//! AutoMix transition cue math (tempo/beat onset estimation & intro/outro cue detection).

use std::collections::{HashMap, HashSet, VecDeque};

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

/// Bounded PCM analysis summary for a track tail (outgoing A) or head (incoming B).
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct BeatAnalysis {
    pub bpm: Option<f32>,
    pub confidence: f32,
    pub beat_phase_ms: u32,
    pub beat_period_ms: u32,
    pub leading_silence_ms: u32,
    pub trailing_silence_ms: u32,
    pub natural_fade_ms: u32,
}

/// Strategy resolved for transitioning from track A to track B.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MixPlanKind {
    GaplessSequentialAlbum,
    GaplessRepeatOne,
    GaplessBitPerfect,
    BeatMatch,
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

    BeatAnalysis {
        bpm,
        confidence,
        beat_phase_ms: if beat_period_ms > 0 { beat_phase_ms % beat_period_ms } else { 0 },
        beat_period_ms,
        leading_silence_ms,
        trailing_silence_ms,
        natural_fade_ms,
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

/// Chooses the best beat-matched tempo multiplier in `[0.92, 1.08]` supporting direct,
/// half-time, and double-time matches. Returns `(ratio_for_deck_b, effective_b_bpm)`.
pub fn match_bpm_ratio(bpm_a: f32, bpm_b: f32) -> Option<(f32, f32)> {
    if !(60.0..=190.0).contains(&bpm_a) || !(60.0..=190.0).contains(&bpm_b) {
        return None;
    }
    let candidates = [bpm_a, bpm_a * 0.5, bpm_a * 2.0];
    let mut best: Option<(f32, f32, f32)> = None;
    for target in candidates {
        let ratio = target / bpm_b;
        if (0.92..=1.08).contains(&ratio) {
            let delta = (ratio - 1.0).abs();
            if best.is_none_or(|(_, _, d)| delta < d) {
                best = Some((ratio, target, delta));
            }
        }
    }
    best.map(|(ratio, effective_bpm, _)| (ratio, effective_bpm))
}

/// Computes the deterministic V1 AutoMix plan for a track pair under playback constraints.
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
                && a.confidence >= 0.25
                && b.confidence >= 0.25
                && let (Some(bpm_a), Some(bpm_b)) = (a.bpm, b.bpm)
                && let Some((ratio, eff_bpm)) = match_bpm_ratio(bpm_a, bpm_b)
            {
                let base_ms = automix_transition_ms(8_000, natural_fade, Some(eff_bpm));
                // Phase-align within at most 1 beat past leading true silence so musical intros stay intact.
                // Phase is measured from sample zero, including the silent intro.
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

            // Unreliable BPM or tempo delta > 8%: short equal-power blend, keep intro intact.
            let fallback_ms = if natural_fade >= 3500 { 3500 } else { 4200 };
            AutoMixPlan {
                kind: MixPlanKind::ShortEqualPowerFallback,
                blend_ms: cap_blend(fallback_ms),
                entry_skip_ms: silence_skip,
                initial_tempo_ratio: 1.0,
                effective_b_bpm: tail_a.and_then(|a| a.bpm),
                matched: false,
            }
        }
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
    let r = initial_ratio.clamp(0.92, 1.08);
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
        };
        let head_126 = BeatAnalysis {
            bpm: Some(126.0),
            confidence: 0.68,
            beat_phase_ms: 150,
            beat_period_ms: 476,
            leading_silence_ms: 400,
            trailing_silence_ms: 0,
            natural_fade_ms: 0,
        };
        // Close BPM -> beat match + phase align + tempo stretch inside [0.92, 1.08].
        let p = plan_automix(TransitionMode::AutoMix, 6, false, false, false, Some(&tail_122), Some(&head_126), 16_000, 12_000);
        assert_eq!(p.kind, MixPlanKind::BeatMatch);
        assert!(p.matched);
        assert!((p.initial_tempo_ratio - (122.0 / 126.0)).abs() < 0.002);
        assert_eq!(p.entry_skip_ms, 626);

        // Half-time / double-time: 140 BPM tail -> 71 BPM head => 70 / 71 ≈ 0.986.
        let tail_140 = BeatAnalysis { bpm: Some(140.0), confidence: 0.7, ..tail_122 };
        let head_71 = BeatAnalysis { bpm: Some(71.0), confidence: 0.7, leading_silence_ms: 200, beat_phase_ms: 100, beat_period_ms: 845, ..head_126 };
        let p_half = plan_automix(TransitionMode::AutoMix, 6, false, false, false, Some(&tail_140), Some(&head_71), 16_000, 12_000);
        assert_eq!(p_half.kind, MixPlanKind::BeatMatch);
        assert!((p_half.initial_tempo_ratio - (70.0 / 71.0)).abs() < 0.002);

        // Too wide BPM gap or low confidence -> ShortEqualPowerFallback, keeps musical intro intact.
        let head_low_conf = BeatAnalysis { bpm: Some(124.0), confidence: 0.10, leading_silence_ms: 350, ..head_126 };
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

        assert!((automix_tempo_at(0.30, 1.05) - 1.05).abs() < 1e-5);
        let mid_glide = automix_tempo_at(0.775, 1.05);
        assert!(mid_glide < 1.05 && mid_glide > 1.0);
        assert!((automix_tempo_at(1.0, 1.05) - 1.0).abs() < 1e-5);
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
}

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

/// Estimates tempo in `[65.0..=180.0]` BPM from per-window energy onset flux values
/// (e.g. `window_ms = 50` ms = 20 Hz frame rate) via normalized autocorrelation.
pub fn estimate_bpm_from_flux(flux: &[f32], window_ms: u32) -> Option<f32> {
    if flux.len() < 32 || window_ms == 0 {
        return None;
    }
    let min_lag = (60_000.0 / (180.0 * window_ms as f32)).round() as usize;
    let max_lag = (60_000.0 / (65.0 * window_ms as f32)).round() as usize;
    let min_lag = min_lag.max(2);
    let max_lag = max_lag.min(flux.len() / 2);
    if max_lag <= min_lag {
        return None;
    }

    let mean = flux.iter().copied().sum::<f32>() / flux.len() as f32;
    let centered: Vec<f32> = flux.iter().map(|v| (*v - mean).max(0.0)).collect();
    let total_energy: f32 = centered.iter().map(|v| v * v).sum();
    if total_energy <= 1e-9 {
        return None;
    }

    let mut best_lag = 0usize;
    let mut best_score = 0.0f32;
    for lag in min_lag..=max_lag {
        let mut dot = 0.0f32;
        let count = centered.len() - lag;
        for i in 0..count {
            dot += centered[i] * centered[i + lag];
        }
        let norm = dot / total_energy;
        if norm > best_score {
            best_score = norm;
            best_lag = lag;
        }
    }

    if best_lag == 0 || best_score < 0.14 {
        return None;
    }
    let mut bpm = 60_000.0 / (best_lag as f32 * window_ms as f32);
    while bpm < 75.0 {
        bpm *= 2.0;
    }
    while bpm > 175.0 {
        bpm *= 0.5;
    }
    Some(bpm)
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
        // Verify Artist A does not appear twice consecutively when other artists exist.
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
        let bpm = estimate_bpm_from_flux(&flux, 50).unwrap();
        assert!((bpm - 120.0).abs() < 6.0, "got bpm {bpm}");
        let ms = automix_transition_ms(6000, 1200, Some(120.0));
        // 120 BPM beat = 500ms; 12 beats = 6000ms.
        assert_eq!(ms, 6000);
        // Long natural fade triggers brisk ~4.5s overlap.
        assert_eq!(automix_transition_ms(6000, 4500, Some(120.0)), 4500);
    }
}

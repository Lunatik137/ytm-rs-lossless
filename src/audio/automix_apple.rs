//! Musical overlap policy used after the production beat and phrase safety checks.
use crate::mix::LocalKey;
use serde::{Deserialize, Serialize};

fn key(root: u8, major: bool) -> LocalKey {
    LocalKey { root: usize::from(root % 12), minor: !major, confidence: 1.0 }
}

pub fn camelot(root: u8, major: bool) -> String {
    let n = key(root, major).camelot_code();
    format!("{n}{}", if major { "B" } else { "A" })
}

pub fn key_compatibility(a: u8, ma: bool, b: u8, mb: bool) -> f32 {
    let (a, b) = (key(a, ma), key(b, mb));
    if !a.is_compatible(&b) {
        0.15
    } else if ma != mb {
        0.9
    } else if a.root == b.root {
        1.0
    } else {
        0.85
    }
}

pub fn tempo_ratio(out_bpm: f32, in_bpm: f32) -> Option<f32> {
    crate::mix::match_bpm_ratio(out_bpm, in_bpm).map(|(ratio, _)| ratio)
}

/// What kind of transition the planner chose.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum AppleTransitionKind {
    /// Harmonic blend: keys compatible, tempo matched, long phrase overlap.
    HarmonicBlend,
    /// Tempo-matched beat mix: keys ok or neutral, beat-locked overlap.
    BeatMix,
    /// Energy handoff: incoming is more energetic; short punchy overlap.
    EnergyHandoff,
    /// Fallback short fade when nothing musical is possible.
    FallbackFade,
}

/// A fully-specified transition plan for one track pair.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppleAutoMixPlan {
    pub kind: AppleTransitionKind,
    /// Overlap length in milliseconds.
    pub overlap_ms: u32,
    /// Cue offset from the end of the outgoing track, in milliseconds.
    /// Unavailable in this model, which has no beat grid.
    pub cue_ms: u32,
    /// Tempo stretch ratio to apply to the incoming track (1.0 = none).
    pub tempo_ratio: f32,
    /// Confidence 0.0..=1.0 that this plan is musically safe.
    pub confidence: f32,
}

/// Analysis inputs for one track.
#[derive(Clone, Copy, Debug)]
pub struct TrackAnalysis {
    pub bpm: f32,
    /// Chromatic key index 0..=11.
    pub key: u8,
    pub major: bool,
    /// Loudness in dBFS (rough energy proxy).
    pub energy_dbfs: f32,
    /// Length in seconds.
    pub duration_s: f32,
}

/// Bar length in seconds for a track, given its BPM and a 4/4 time signature.
pub fn bar_seconds(bpm: f32) -> f32 {
    if bpm <= 0.0 {
        4.0
    } else {
        240.0 / bpm
    }
}

/// Snap a raw cue time (seconds from track start) to the nearest bar boundary.
pub fn snap_to_bar(cue_s: f32, bpm: f32) -> f32 {
    let bar = bar_seconds(bpm);
    (cue_s / bar).round() * bar
}

/// Plan the transition between an outgoing and an incoming track.
///
/// Experimental heuristic only. No measured Apple thresholds.
pub fn plan(out: &TrackAnalysis, inc: &TrackAnalysis) -> AppleAutoMixPlan {
    let compat = key_compatibility(out.key, out.major, inc.key, inc.major);
    let ratio = tempo_ratio(out.bpm, inc.bpm);

    // No usable tempo relationship: hard cut with a short fade is safest.
    let Some(ratio) = ratio else {
        return AppleAutoMixPlan {
            kind: AppleTransitionKind::FallbackFade,
            overlap_ms: 1_500,
            cue_ms: 0,
            tempo_ratio: 1.0,
            confidence: 0.4,
        };
    };

    // Energy handoff first: incoming clearly louder -> short punchy overlap on
    // the downbeat, even when keys are compatible (experimental heuristic).
    if inc.energy_dbfs - out.energy_dbfs >= 3.0 {
        let overlap_s = bar_seconds(out.bpm);
        return AppleAutoMixPlan {
            kind: AppleTransitionKind::EnergyHandoff,
            overlap_ms: (overlap_s * 1000.0) as u32,
            cue_ms: 0,
            tempo_ratio: ratio,
            confidence: 0.65,
        };
    }

    // Harmonic blend: compatible keys and near-equal tempo -> long, smooth overlap.
    if compat >= 0.8 {
        let overlap_s = (bar_seconds(out.bpm) * 2.0).clamp(2.0, 8.0);
        return AppleAutoMixPlan {
            kind: AppleTransitionKind::HarmonicBlend,
            overlap_ms: (overlap_s * 1000.0) as u32,
            cue_ms: 0,
            tempo_ratio: ratio,
            confidence: (0.7 + 0.3 * compat).min(1.0),
        };
    }

    // Beat mix: neutral keys, tempo-locked, one-bar overlap.
    let overlap_s = bar_seconds(out.bpm);
    AppleAutoMixPlan {
        kind: AppleTransitionKind::BeatMix,
        overlap_ms: (overlap_s * 1000.0) as u32,
        cue_ms: 0,
        tempo_ratio: ratio,
        confidence: 0.5 + 0.2 * compat,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn track(bpm: f32, key: u8, major: bool, db: f32) -> TrackAnalysis {
        TrackAnalysis { bpm, key, major, energy_dbfs: db, duration_s: 200.0 }
    }

    #[test]
    fn compatible_keys_blend() {
        let out = track(120.0, 0, true, -9.0); // C major
        let inc = track(121.0, 7, true, -9.0); // G major, fifth
        let p = plan(&out, &inc);
        assert_eq!(p.kind, AppleTransitionKind::HarmonicBlend);
        assert!(p.confidence > 0.8);
        assert!((p.tempo_ratio - 120.0 / 121.0).abs() < 1e-4);
    }

    #[test]
    fn far_tempo_falls_back() {
        let out = track(120.0, 0, true, -9.0);
        let inc = track(160.0, 0, true, -9.0);
        assert_eq!(plan(&out, &inc).kind, AppleTransitionKind::FallbackFade);
    }

    #[test]
    fn energy_handoff_when_incoming_louder() {
        let out = track(120.0, 9, false, -14.0); // A minor
        let inc = track(120.5, 0, true, -8.0); // C major, +6 dB
        assert_eq!(plan(&out, &inc).kind, AppleTransitionKind::EnergyHandoff);
    }

    #[test]
    fn neutral_pair_beat_mixes() {
        let out = track(120.0, 6, true, -10.0); // F#
        let inc = track(120.0, 9, false, -10.0); // A minor
        assert_eq!(plan(&out, &inc).kind, AppleTransitionKind::BeatMix);
    }

    #[test]
    fn bar_snap_is_idempotent() {
        let s = snap_to_bar(12.37, 120.0);
        assert!((s - 12.0).abs() < 1e-3);
        assert!((snap_to_bar(s, 120.0) - s).abs() < 1e-3);
    }

    #[test]
    fn camelot_matches_known_pairs() {
        assert_eq!(camelot(0, true), "8B"); // C major
        assert_eq!(camelot(0, false), "5A"); // C minor
        assert_eq!(camelot(7, true), "9B");
        assert_eq!(camelot(9, false), "8A");
        for root in 0..12 {
            for major in [true, false] {
                let k = key(root, major);
                assert!(k.is_compatible(&key((root + 7) % 12, major)));
                assert!(!k.is_compatible(&key((root + 1) % 12, major)));
            }
            assert!(key(root, true).is_compatible(&key((root + 9) % 12, false)));
        }
    }
}
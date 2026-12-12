use serde::Serialize;
use crate::mix::BeatAnalysis;

const MAX_CUE_MS: u32 = 12_000;
const MIN_CUE_SPACING_MS: u32 = 350;
const CONTENT_FLOOR_DB: f32 = -60.0;
const VOCAL_WINDOW_MS: u32 = 500;

#[derive(Debug, PartialEq, Eq, Serialize)]
pub(in crate::audio) struct Cue {
    pub ms: u32,
    pub origin: &'static str,
    pub accepted: bool,
    pub reason: &'static str,
}

/// Times are relative to the exact decoded head excerpt. A later cue must not
/// skip audible source content. The spectral voice signal can veto a skip but
/// low voice probability alone cannot certify that an intro is expendable.
pub(in crate::audio) fn discover(head: &BeatAnalysis, levels: &[f32], step_ms: u32) -> Vec<Cue> {
    let mut points = vec![(0, "track_start"), (head.leading_silence_ms, "first_audible_window")];
    if let Some(grid) = &head.rhythm {
        points.extend(grid.section_boundaries.iter().map(|mark| (mark.time_ms, "section_boundary")));
        points.extend(grid.section_rises_ms.iter().map(|&ms| (ms, "section_rise")));
        if grid.downbeat_confidence.is_some_and(|confidence| confidence >= 0.5) {
            points.extend(grid.downbeats_ms.iter().map(|&ms| (ms, "observed_downbeat")));
        }
        if head.confidence >= 0.5 {
            points.extend(grid.observed_beats_ms.iter().map(|&ms| (ms, "observed_beat")));
        }
    } else if head.confidence >= 0.5 && head.beat_period_ms > 0 {
        // An estimated phase is a proposal. It does not establish a downbeat.
        points.extend((head.beat_phase_ms..=MAX_CUE_MS)
            .step_by(head.beat_period_ms as usize).map(|ms| (ms, "estimated_beat")));
    }
    points.retain(|(ms, _)| *ms <= MAX_CUE_MS);
    points.sort_by_key(|&(ms, _)| ms);
    points.dedup_by_key(|(ms, _)| *ms);
    let mut kept = vec![0];
    points.into_iter().map(|(ms, origin)| {
        let reason = if ms == 0 {
            "baseline"
        } else if step_ms == 0 || levels.is_empty() {
            "missing_pcm_evidence"
        } else {
            let before = ms.div_ceil(step_ms) as usize;
            let vocal_windows = (ms / VOCAL_WINDOW_MS) as usize;
            if before.saturating_add(1) >= levels.len() {
                "insufficient_audio"
            } else if levels[..before].iter().any(|&db| !db.is_finite() || db > CONTENT_FLOOR_DB) {
                "prefix_contains_audible_content"
            } else if head.vocal_activity_profile.iter().take(vocal_windows).any(|&v| !v.is_finite() || v >= 0.58) {
                "prefix_contains_possible_vocal"
            } else if kept.iter().any(|at| ms.abs_diff(*at) < MIN_CUE_SPACING_MS) {
                "near_existing_cue"
            } else if kept.len() >= 4 {
                "cue_budget"
            } else {
                kept.push(ms);
                "non_audible_prefix"
            }
        };
        Cue { ms, origin, accepted: matches!(reason, "baseline" | "non_audible_prefix"), reason }
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proposes_silent_pickup_and_protects_audible_or_vocal_prefix() {
        let mut head = BeatAnalysis { leading_silence_ms: 1000, ..Default::default() };
        let mut levels = vec![-120.0; 200];
        levels[100..].fill(-18.0);
        assert!(discover(&head, &levels, 10)[1].accepted);
        levels[10] = -25.0;
        assert_eq!(discover(&head, &levels, 10)[1].reason, "prefix_contains_audible_content");
        levels[10] = -120.0;
        head.vocal_activity_profile = vec![0.8];
        assert_eq!(discover(&head, &levels, 10)[1].reason, "prefix_contains_possible_vocal");
        assert!(discover(&head, &[], 10)[0].accepted);
    }
}

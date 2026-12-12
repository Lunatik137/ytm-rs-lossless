//! Workstream C2 & C3: Multi-Stage Automation Timeline & 13 Reference-Driven DJ Strategies.
//!
//! Provides frame-accurate and beat/bar/phrase-aligned multi-stage automation across:
//! deck gain curves, dynamic tempo interpolation, 3-band EQ (low/mid/high), resonant
//! filter cutoff sweeps, bass/vocal handoffs, echo send, intelligent beat looping, and
//! optional stem lane gains. Each strategy enforces musical eligibility, generates scored
//! candidate timelines, renders authentic audio via shared DSP primitives, and falls back
//! cleanly to simpler natural blends when effects degrade quality.

use serde::{Deserialize, Serialize};
use std::f64::consts::PI;

use std::sync::{
    atomic::AtomicBool,
    Arc,
};
use crate::audio::limiter::Limiter;
use crate::audio::shared_mixer::{
    DynamicMixEq, EchoOutEffect, PolyphaseResampler, WsolaTimeStretcher,
};
use crate::mix::{BeatAnalysis, SectionRole};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum DjStrategy {
    DrumLedTransition,
    PhraseBlend,
    BassHandoff,
    VocalHandoff,
    VocalCallAndResponse,
    InstrumentalBridge,
    HarmonicBlend,
    BuildUpToDrop,
    BreakdownTransition,
    EchoOut,
    FilterSweep,
    TempoBridge,
    IntelligentLooping,
}

impl DjStrategy {
    pub const ALL: [Self; 13] = [
        Self::DrumLedTransition,
        Self::PhraseBlend,
        Self::BassHandoff,
        Self::VocalHandoff,
        Self::VocalCallAndResponse,
        Self::InstrumentalBridge,
        Self::HarmonicBlend,
        Self::BuildUpToDrop,
        Self::BreakdownTransition,
        Self::EchoOut,
        Self::FilterSweep,
        Self::TempoBridge,
        Self::IntelligentLooping,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::DrumLedTransition => "DRUM_LED_TRANSITION",
            Self::PhraseBlend => "PHRASE_BLEND",
            Self::BassHandoff => "BASS_HANDOFF",
            Self::VocalHandoff => "VOCAL_HANDOFF",
            Self::VocalCallAndResponse => "VOCAL_CALL_AND_RESPONSE",
            Self::InstrumentalBridge => "INSTRUMENTAL_BRIDGE",
            Self::HarmonicBlend => "HARMONIC_BLEND",
            Self::BuildUpToDrop => "BUILD_UP_TO_DROP",
            Self::BreakdownTransition => "BREAKDOWN_TRANSITION",
            Self::EchoOut => "ECHO_OUT",
            Self::FilterSweep => "FILTER_SWEEP",
            Self::TempoBridge => "TEMPO_BRIDGE",
            Self::IntelligentLooping => "INTELLIGENT_LOOPING",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StemLaneGains {
    pub drums: f32,
    pub bass: f32,
    pub vocals: f32,
    pub other: f32,
}

impl StemLaneGains {
    pub const UNITY: Self = Self { drums: 1.0, bass: 1.0, vocals: 1.0, other: 1.0 };
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutomationKeyframe {
    pub norm_t: f32,
    pub time_ms: f32,
    pub gain_a: f32,
    pub gain_b: f32,
    pub tempo_ratio: f32,
    pub low_eq_a: f32,
    pub mid_eq_a: f32,
    pub high_eq_a: f32,
    pub low_eq_b: f32,
    pub mid_eq_b: f32,
    pub high_eq_b: f32,
    pub filter_cutoff_hz_a: f32,
    pub filter_cutoff_hz_b: f32,
    pub bass_handoff_active: bool,
    pub vocal_handoff_active: bool,
    pub echo_send_a: f32,
    pub stem_a: StemLaneGains,
    pub stem_b: StemLaneGains,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutomationEvent {
    pub frame_offset: usize,
    pub time_ms: f32,
    pub bar_index: f32,
    pub beat_index: f32,
    pub kind: String,
    pub label: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutomationStage {
    pub name: String,
    pub start_norm: f32,
    pub end_norm: f32,
    pub duration_ms: u32,
    pub bass_swap_active: bool,
    pub filter_mode_a: String,
    pub echo_active: bool,
    pub loop_bars_a: u32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransitionTimeline {
    pub strategy: DjStrategy,
    pub eligible: bool,
    pub duration_ms: u32,
    pub entry_skip_ms: u32,
    pub initial_tempo_ratio: f32,
    pub quality_score: f32,
    pub natural_fallback_preferred: bool,
    pub fallback_strategy: DjStrategy,
    pub rationale: String,
    pub stages: Vec<AutomationStage>,
    pub events: Vec<AutomationEvent>,
    pub beat_grid_ms: Vec<f32>,
    pub downbeats_ms: Vec<f32>,
    pub sampled_curve: Vec<AutomationKeyframe>,
}

/// Resonant 2nd-order state-variable / RBJ sweeping filter for stereo transition sweeps.
pub struct FilterSweepStage {
    sample_rate: f64,
    channels: usize,
    highpass_mode: bool,
    c: [f32; 5],
    state: Vec<f32>,
    last_hz: f32,
    active: bool,
}

impl FilterSweepStage {
    pub fn new(sample_rate: u32, channels: usize, highpass_mode: bool) -> Self {
        let ch = channels.max(1);
        Self {
            sample_rate: sample_rate.max(8_000) as f64,
            channels: ch,
            highpass_mode,
            c: [1.0, 0.0, 0.0, 0.0, 0.0],
            state: vec![0.0; ch * 2],
            last_hz: if highpass_mode { 20.0 } else { 19_000.0 },
            active: false,
        }
    }

    pub fn reset(&mut self) {
        self.state.fill(0.0);
        self.active = false;
        self.last_hz = if self.highpass_mode { 20.0 } else { 19_000.0 };
    }

    pub fn update_cutoff(&mut self, cutoff_hz: f32) {
        let hz = cutoff_hz.clamp(28.0, (self.sample_rate as f32 * 0.43).min(19_000.0));
        if self.highpass_mode && hz <= 34.0 {
            self.active = false;
            return;
        }
        if !self.highpass_mode && hz >= 17_500.0 {
            self.active = false;
            return;
        }
        self.active = true;
        if (hz - self.last_hz).abs() < 6.0 {
            return;
        }
        self.last_hz = hz;
        let w0 = 2.0 * PI * (hz as f64) / self.sample_rate;
        let cw = w0.cos();
        let alpha = w0.sin() / (2.0 * 0.85);
        let a0 = 1.0 + alpha;
        self.c = if self.highpass_mode {
            let b0 = ((1.0 + cw) * 0.5 / a0) as f32;
            [b0, (-(1.0 + cw) / a0) as f32, b0, (-2.0 * cw / a0) as f32, ((1.0 - alpha) / a0) as f32]
        } else {
            let b0 = ((1.0 - cw) * 0.5 / a0) as f32;
            [b0, ((1.0 - cw) / a0) as f32, b0, (-2.0 * cw / a0) as f32, ((1.0 - alpha) / a0) as f32]
        };
    }

    #[inline]
    pub fn process_sample(&mut self, channel: usize, x: f32) -> f32 {
        if !self.active || channel >= self.channels {
            return x;
        }
        let idx = channel * 2;
        let y = self.c[0] * x + self.state[idx];
        self.state[idx] = self.c[1] * x - self.c[3] * y + self.state[idx + 1];
        self.state[idx + 1] = self.c[2] * x - self.c[4] * y;
        y.clamp(-1.5, 1.5)
    }
}

/// Evaluates frame-accurate interpolated automation parameters at normalized time `t in [0..1]`.
pub fn evaluate_keyframe_at(tl: &TransitionTimeline, norm_t: f32) -> AutomationKeyframe {
    let t = norm_t.clamp(0.0, 1.0);
    if tl.sampled_curve.is_empty() {
        return AutomationKeyframe {
            norm_t: t,
            time_ms: t * tl.duration_ms as f32,
            gain_a: (t * std::f32::consts::FRAC_PI_2).cos(),
            gain_b: (t * std::f32::consts::FRAC_PI_2).sin(),
            tempo_ratio: tl.initial_tempo_ratio,
            low_eq_a: 1.0,
            mid_eq_a: 1.0,
            high_eq_a: 1.0,
            low_eq_b: 1.0,
            mid_eq_b: 1.0,
            high_eq_b: 1.0,
            filter_cutoff_hz_a: 25.0,
            filter_cutoff_hz_b: 18_500.0,
            bass_handoff_active: false,
            vocal_handoff_active: false,
            echo_send_a: 0.0,
            stem_a: StemLaneGains::UNITY,
            stem_b: StemLaneGains::UNITY,
        };
    }
    let (i0, i1, frac) = curve_interval(tl, t);
    let a = &tl.sampled_curve[i0];
    let b = &tl.sampled_curve[i1];
    let lerp = |x: f32, y: f32| x + (y - x) * frac;
    AutomationKeyframe {
        norm_t: t,
        time_ms: lerp(a.time_ms, b.time_ms),
        gain_a: lerp(a.gain_a, b.gain_a),
        gain_b: lerp(a.gain_b, b.gain_b),
        tempo_ratio: lerp(a.tempo_ratio, b.tempo_ratio),
        low_eq_a: lerp(a.low_eq_a, b.low_eq_a),
        mid_eq_a: lerp(a.mid_eq_a, b.mid_eq_a),
        high_eq_a: lerp(a.high_eq_a, b.high_eq_a),
        low_eq_b: lerp(a.low_eq_b, b.low_eq_b),
        mid_eq_b: lerp(a.mid_eq_b, b.mid_eq_b),
        high_eq_b: lerp(a.high_eq_b, b.high_eq_b),
        filter_cutoff_hz_a: lerp(a.filter_cutoff_hz_a, b.filter_cutoff_hz_a),
        filter_cutoff_hz_b: lerp(a.filter_cutoff_hz_b, b.filter_cutoff_hz_b),
        bass_handoff_active: if frac < 0.5 { a.bass_handoff_active } else { b.bass_handoff_active },
        vocal_handoff_active: if frac < 0.5 { a.vocal_handoff_active } else { b.vocal_handoff_active },
        echo_send_a: lerp(a.echo_send_a, b.echo_send_a),
        stem_a: StemLaneGains {
            drums: lerp(a.stem_a.drums, b.stem_a.drums),
            bass: lerp(a.stem_a.bass, b.stem_a.bass),
            vocals: lerp(a.stem_a.vocals, b.stem_a.vocals),
            other: lerp(a.stem_a.other, b.stem_a.other),
        },
        stem_b: StemLaneGains {
            drums: lerp(a.stem_b.drums, b.stem_b.drums),
            bass: lerp(a.stem_b.bass, b.stem_b.bass),
            vocals: lerp(a.stem_b.vocals, b.stem_b.vocals),
            other: lerp(a.stem_b.other, b.stem_b.other),
        },
    }
}

fn curve_interval(timeline: &TransitionTimeline, t: f32) -> (usize, usize, f32) {
    let curve = &timeline.sampled_curve;
    let left = curve.partition_point(|key| key.norm_t <= t).saturating_sub(1);
    let right = (left + 1).min(curve.len() - 1);
    let width = curve[right].norm_t - curve[left].norm_t;
    let fraction = if width > 0.0 { (t - curve[left].norm_t) / width } else { 0.0 };
    (left, right, fraction)
}

/// Common gain envelope for the desktop mixer and offline timeline renderer.
/// The sum is bounded before per-deck multiplication, with unity at an
/// unattenuated endpoint. Device volume and limiting remain downstream.
fn blend_gain(gain_a: f32, gain_b: f32, level: f32) -> (f32, f32) {
    let trim = level / 1.0f32.max(gain_a + gain_b);
    (gain_a * trim, gain_b * trim)
}

pub(super) fn live_overlap_gains(timeline: &TransitionTimeline, frame: u32, frames: u32) -> (f32, f32) {
    let progress = (frame as f32 / frames.saturating_sub(1).max(1) as f32).clamp(0.0, 1.0);
    let (left, right, fraction) = curve_interval(timeline, progress);
    let current = &timeline.sampled_curve[left];
    let next = &timeline.sampled_curve[right];
    blend_gain(
        current.gain_a + (next.gain_a - current.gain_a) * fraction,
        current.gain_b + (next.gain_b - current.gain_b) * fraction,
        1.0,
    )
}

/// Only the gain lane is admitted to the current live experimental path.
/// The timeline is prepared on the engine control thread.
pub(super) fn live_gain_timeline(duration_ms: u32, sample_rate: u32) -> TransitionTimeline {
    build_strategy_timeline(DjStrategy::HarmonicBlend, None, None, duration_ms, 0, 1.0, sample_rate)
}

/// Carry the deterministic planner's exact cue, overlap and tempo into the live
/// and wire representation. Strategy heuristics must not retime a selected plan.
pub(super) fn selected_phrase_timeline(
    plan: &crate::mix::AutoMixPlan, a: Option<&BeatAnalysis>, b: Option<&BeatAnalysis>, rate: u32,
) -> Option<TransitionTimeline> {
    if plan.kind != crate::mix::MixPlanKind::PhraseMix || !plan.matched
        || !(0.92..=1.08).contains(&plan.initial_tempo_ratio) || plan.blend_ms == 0 {
        return None;
    }
    let mut timeline = build_strategy_timeline(
        DjStrategy::PhraseBlend, a, b, plan.blend_ms, plan.entry_skip_ms, plan.initial_tempo_ratio, rate,
    );
    if !timeline.eligible { return None; }
    let scale = plan.blend_ms as f32 / timeline.duration_ms as f32;
    timeline.duration_ms = plan.blend_ms;
    for key in &mut timeline.sampled_curve {
        key.time_ms = key.norm_t * plan.blend_ms as f32;
        // The selected bar ratio maps both endpoints. Recover only after the handoff,
        // when changing the incoming deck's tempo cannot pull its beats off the other deck.
        key.tempo_ratio = plan.initial_tempo_ratio;
    }
    for stage in &mut timeline.stages {
        stage.duration_ms = ((stage.end_norm - stage.start_norm) * plan.blend_ms as f32).round() as u32;
    }
    for event in &mut timeline.events {
        event.time_ms *= scale;
        event.frame_offset = (event.time_ms as f64 * f64::from(rate) / 1000.0).round() as usize;
        event.bar_index *= scale;
        event.beat_index *= scale;
    }
    timeline.beat_grid_ms.retain(|ms| *ms <= plan.blend_ms as f32);
    timeline.downbeats_ms.retain(|ms| *ms <= plan.blend_ms as f32);
    Some(timeline)
}

fn smoothstep(v: f32) -> f32 {
    let t = v.clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

pub fn build_strategy_timeline(
    strategy: DjStrategy,
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    blend_ms_hint: u32,
    entry_skip_ms: u32,
    tempo_ratio: f32,
    sample_rate: u32,
) -> TransitionTimeline {
    let bpm_a = tail_a.and_then(|a| a.bpm).unwrap_or(122.0).clamp(60.0, 190.0);
    let bpm_b = head_b.and_then(|b| b.bpm).unwrap_or(bpm_a).clamp(60.0, 190.0);
    let beat_ms = (60_000.0 / bpm_a).clamp(280.0, 1100.0);
    let bar_ms = beat_ms * 4.0;

    let vocal_a = tail_a.map(|a| a.vocal_activity_mean).unwrap_or(0.25);
    let vocal_b = head_b.map(|b| b.vocal_activity_mean).unwrap_or(0.25);
    let low_a = tail_a.map(|a| a.low_energy_ratio).unwrap_or(0.32);
    let low_b = head_b.map(|b| b.low_energy_ratio).unwrap_or(0.32);
    let harm_compat = tail_a
        .and_then(|a| a.key.as_ref())
        .zip(head_b.and_then(|b| b.key.as_ref()))
        .map(|(ka, kb)| ka.is_compatible(kb))
        .unwrap_or(true);
    let drift_pct = (bpm_b - bpm_a).abs() / bpm_a.max(1.0);
    let has_breakdown = tail_a
        .and_then(|a| a.rhythm.as_ref())
        .map(|r| r.section_boundaries.iter().any(|s| s.role == SectionRole::Breakdown))
        .unwrap_or(false)
        || tail_a.map(|a| a.natural_fade_ms >= 2800).unwrap_or(false);

    // Determine structural variable stage duration + eligibility per strategy
    let (stages, duration_ms, eligible, rationale): (Vec<AutomationStage>, u32, bool, &str) = match strategy {
        DjStrategy::DrumLedTransition => {
            let dur = (bar_ms * 3.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "drum_tease".into(), start_norm: 0.0, end_norm: 0.35, duration_ms: (dur as f32 * 0.35) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "bass_lock".into(), start_norm: 0.35, end_norm: 0.72, duration_ms: (dur as f32 * 0.37) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "full_drive".into(), start_norm: 0.72, end_norm: 1.0, duration_ms: (dur as f32 * 0.28) as u32, bass_swap_active: false, filter_mode_a: "hpf".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(3200, 9600),
                drift_pct <= 0.08 && (low_b >= 0.24 || low_a >= 0.24),
                "Incoming kick/percussion enters early while outgoing highs clear the pocket",
            )
        }
        DjStrategy::PhraseBlend => {
            let dur = blend_ms_hint.max((bar_ms * 4.0).round() as u32).clamp(4000, 12000);
            (
                vec![
                    AutomationStage { name: "phrase_entry".into(), start_norm: 0.0, end_norm: 0.30, duration_ms: (dur as f32 * 0.30) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "phrase_swap".into(), start_norm: 0.30, end_norm: 0.75, duration_ms: (dur as f32 * 0.45) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "phrase_resolve".into(), start_norm: 0.75, end_norm: 1.0, duration_ms: (dur as f32 * 0.25) as u32, bass_swap_active: false, filter_mode_a: "hpf".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur,
                tail_a.and_then(|a| a.rhythm.as_ref()).is_some() && head_b.and_then(|b| b.rhythm.as_ref()).is_some(),
                "Phrase-aligned 3-stage overlap preserving full 4/8-bar harmonic structure",
            )
        }
        DjStrategy::BassHandoff => {
            let dur = (bar_ms * 2.5).round() as u32;
            (
                vec![
                    AutomationStage { name: "pre_swap_bed".into(), start_norm: 0.0, end_norm: 0.42, duration_ms: (dur as f32 * 0.42) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "downbeat_bass_swap".into(), start_norm: 0.42, end_norm: 0.62, duration_ms: (dur as f32 * 0.20) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "outgoing_low_clear".into(), start_norm: 0.62, end_norm: 1.0, duration_ms: (dur as f32 * 0.38) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(3000, 8000),
                low_a >= 0.22 && low_b >= 0.22 && drift_pct <= 0.08,
                "Downbeat sub-bass handoff avoiding simultaneous low-end masking",
            )
        }
        DjStrategy::VocalHandoff => {
            let dur = (bar_ms * 3.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "hold_vocal_a".into(), start_norm: 0.0, end_norm: 0.50, duration_ms: (dur as f32 * 0.50) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "pocket_handoff".into(), start_norm: 0.50, end_norm: 0.78, duration_ms: (dur as f32 * 0.28) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "lead_vocal_b".into(), start_norm: 0.78, end_norm: 1.0, duration_ms: (dur as f32 * 0.22) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(3200, 8500),
                vocal_a.max(vocal_b) >= 0.20,
                "Preserves outgoing lyric completion before lifting incoming vocal pocket",
            )
        }
        DjStrategy::VocalCallAndResponse => {
            let dur = (bar_ms * 3.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "call_a".into(), start_norm: 0.0, end_norm: 0.38, duration_ms: (dur as f32 * 0.38) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "response_b".into(), start_norm: 0.38, end_norm: 0.72, duration_ms: (dur as f32 * 0.34) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "resolve_b".into(), start_norm: 0.72, end_norm: 1.0, duration_ms: (dur as f32 * 0.28) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: true, loop_bars_a: 0 },
                ],
                dur.clamp(3500, 9000),
                vocal_a >= 0.25 && vocal_b >= 0.25 && harm_compat,
                "Alternates outgoing/incoming mid vocal windows over unified groove",
            )
        }
        DjStrategy::InstrumentalBridge => {
            let dur = (bar_ms * 3.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "exit_vocal_a".into(), start_norm: 0.0, end_norm: 0.25, duration_ms: (dur as f32 * 0.25) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "instrumental_bed".into(), start_norm: 0.25, end_norm: 0.75, duration_ms: (dur as f32 * 0.50) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "enter_lead_b".into(), start_norm: 0.75, end_norm: 1.0, duration_ms: (dur as f32 * 0.25) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(3200, 8800),
                true,
                "Carves vocal band during overlap midpoint so instrumental grooves carry the seam",
            )
        }
        DjStrategy::HarmonicBlend => {
            let dur = (bar_ms * 4.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "tonal_pad_in".into(), start_norm: 0.0, end_norm: 0.45, duration_ms: (dur as f32 * 0.45) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "harmonic_bloom".into(), start_norm: 0.45, end_norm: 1.0, duration_ms: (dur as f32 * 0.55) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(4000, 11000),
                harm_compat && drift_pct <= 0.06,
                "Extended key-locked blend leveraging Camelot harmonic compatibility",
            )
        }
        DjStrategy::BuildUpToDrop => {
            let dur = (bar_ms * 2.5).round() as u32;
            (
                vec![
                    AutomationStage { name: "tension_riser".into(), start_norm: 0.0, end_norm: 0.72, duration_ms: (dur as f32 * 0.72) as u32, bass_swap_active: false, filter_mode_a: "hpf".into(), echo_active: true, loop_bars_a: 0 },
                    AutomationStage { name: "downbeat_drop".into(), start_norm: 0.72, end_norm: 1.0, duration_ms: (dur as f32 * 0.28) as u32, bass_swap_active: true, filter_mode_a: "hpf".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(2800, 7500),
                true,
                "High-pass tension sweep on outgoing deck releasing into full incoming drop",
            )
        }
        DjStrategy::BreakdownTransition => {
            let dur = (bar_ms * 2.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "breakdown_float".into(), start_norm: 0.0, end_norm: 0.60, duration_ms: (dur as f32 * 0.60) as u32, bass_swap_active: false, filter_mode_a: "lpf".into(), echo_active: true, loop_bars_a: 0 },
                    AutomationStage { name: "re_entry".into(), start_norm: 0.60, end_norm: 1.0, duration_ms: (dur as f32 * 0.40) as u32, bass_swap_active: true, filter_mode_a: "lpf".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(2400, 7000),
                has_breakdown || (tail_a.and_then(|a| a.end_rms_db).unwrap_or(-18.0) < -20.0),
                "Airy breakdown handoff preserving reverb tail without low-end clash",
            )
        }
        DjStrategy::EchoOut => {
            let dur = (beat_ms * 6.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "dry_blend".into(), start_norm: 0.0, end_norm: 0.35, duration_ms: (dur as f32 * 0.35) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "echo_throw".into(), start_norm: 0.35, end_norm: 0.72, duration_ms: (dur as f32 * 0.37) as u32, bass_swap_active: true, filter_mode_a: "hpf".into(), echo_active: true, loop_bars_a: 0 },
                    AutomationStage { name: "wet_tail_fade".into(), start_norm: 0.72, end_norm: 1.0, duration_ms: (dur as f32 * 0.28) as u32, bass_swap_active: false, filter_mode_a: "hpf".into(), echo_active: true, loop_bars_a: 0 },
                ],
                dur.clamp(2000, 5200),
                true,
                "Tempo-synced 3/4-beat damped echo tail clearing large tempo or key gaps",
            )
        }
        DjStrategy::FilterSweep => {
            let dur = (bar_ms * 2.5).round() as u32;
            (
                vec![
                    AutomationStage { name: "warmup_mix".into(), start_norm: 0.0, end_norm: 0.25, duration_ms: (dur as f32 * 0.25) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "sweeping_cross".into(), start_norm: 0.25, end_norm: 0.85, duration_ms: (dur as f32 * 0.60) as u32, bass_swap_active: true, filter_mode_a: "hpf".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "clean_land".into(), start_norm: 0.85, end_norm: 1.0, duration_ms: (dur as f32 * 0.15) as u32, bass_swap_active: false, filter_mode_a: "hpf".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(2800, 7500),
                true,
                "Resonant outgoing HPF + incoming LPF sweep isolating dominant harmonics",
            )
        }
        DjStrategy::TempoBridge => {
            let dur = (bar_ms * 3.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "tempo_ramp".into(), start_norm: 0.0, end_norm: 0.70, duration_ms: (dur as f32 * 0.70) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                    AutomationStage { name: "tempo_settle".into(), start_norm: 0.70, end_norm: 1.0, duration_ms: (dur as f32 * 0.30) as u32, bass_swap_active: false, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 0 },
                ],
                dur.clamp(3200, 8000),
                drift_pct > 0.015 && drift_pct <= 0.10,
                "Gradual WSOLA tempo ramp bridging adjacent BPMs without pitch jump",
            )
        }
        DjStrategy::IntelligentLooping => {
            let dur = (bar_ms * 3.0).round() as u32;
            (
                vec![
                    AutomationStage { name: "loop_extend_outro".into(), start_norm: 0.0, end_norm: 0.65, duration_ms: (dur as f32 * 0.65) as u32, bass_swap_active: true, filter_mode_a: "flat".into(), echo_active: false, loop_bars_a: 1 },
                    AutomationStage { name: "loop_release".into(), start_norm: 0.65, end_norm: 1.0, duration_ms: (dur as f32 * 0.35) as u32, bass_swap_active: true, filter_mode_a: "hpf".into(), echo_active: true, loop_bars_a: 0 },
                ],
                dur.clamp(3000, 8000),
                drift_pct <= 0.07,
                "1-bar outgoing tail loop extends runway when natural outro is short",
            )
        }
    };

    // Generate 65 frame/beat-aligned envelope points
    let steps = 65usize;
    let mut curve = Vec::with_capacity(steps);
    let safe_ratio = tempo_ratio.clamp(0.92, 1.08);
    for idx in 0..steps {
        let p = idx as f32 / (steps - 1) as f32;
        let angle = p * std::f32::consts::FRAC_PI_2;
        let (gain_a, gain_b) = match strategy {
            DjStrategy::DrumLedTransition => {
                let ga = if p < 0.30 { 1.0 } else { (1.0 - smoothstep((p - 0.30) / 0.70)).sqrt() };
                let gb = smoothstep(p / 0.55).sqrt() * 0.94;
                (ga, gb)
            }
            DjStrategy::BuildUpToDrop => {
                let ga = (1.0 - smoothstep((p - 0.30) / 0.50)).max(if p < 0.72 { 0.35 } else { 0.0 });
                let gb = if p < 0.72 { smoothstep(p / 0.72) * 0.55 } else { 0.55 + smoothstep((p - 0.72) / 0.28) * 0.45 };
                (ga, gb)
            }
            _ => {
                let headroom = 1.0 - 0.14 * (p * std::f32::consts::PI).sin();
                let ga = if p >= 1.0 { 0.0 } else { angle.cos() * headroom };
                let gb = angle.sin() * headroom;
                (ga, gb)
            }
        };

        let bass_t = smoothstep((p - 0.32) / 0.32);
        let (low_eq_a, low_eq_b) = match strategy {
            DjStrategy::BassHandoff => {
                let snap = smoothstep((p - 0.42) / 0.14);
                (1.0 - snap * 0.90, 0.10 + snap * 0.90)
            }
            DjStrategy::DrumLedTransition => (1.0 - bass_t * 0.85, 0.15 + bass_t * 0.85),
            _ => (1.0 - bass_t * 0.80, 0.20 + bass_t * 0.80),
        };

        let (mid_eq_a, mid_eq_b) = match strategy {
            DjStrategy::VocalHandoff => {
                let ga_m = if p < 0.55 { 1.0 } else { 1.0 - smoothstep((p - 0.55) / 0.30) * 0.45 };
                let gb_m = if p < 0.45 { 0.60 } else { 0.60 + smoothstep((p - 0.45) / 0.35) * 0.40 };
                (ga_m, gb_m)
            }
            DjStrategy::VocalCallAndResponse => {
                let wave = 0.5 + 0.5 * (p * 4.0 * std::f32::consts::PI).cos();
                (0.65 + 0.35 * wave, 1.0 - 0.35 * wave)
            }
            DjStrategy::InstrumentalBridge => {
                let dip = 1.0 - 0.38 * (p * std::f32::consts::PI).sin();
                (dip, dip)
            }
            _ => (1.0, 1.0),
        };

        let filter_cutoff_hz_a = match strategy {
            DjStrategy::FilterSweep | DjStrategy::BuildUpToDrop => {
                let u = smoothstep((p - 0.18) / 0.72);
                30.0 * (2200.0f32 / 30.0).powf(u)
            }
            DjStrategy::EchoOut | DjStrategy::IntelligentLooping => {
                let u = smoothstep((p - 0.45) / 0.50);
                28.0 * (950.0f32 / 28.0).powf(u)
            }
            DjStrategy::BreakdownTransition => 18_500.0 - smoothstep(p / 0.75) * 14_500.0,
            _ => 25.0,
        };
        let filter_cutoff_hz_b = match strategy {
            DjStrategy::FilterSweep => 600.0 + smoothstep(p / 0.55) * 17_900.0,
            _ => 18_500.0,
        };

        let tempo_at = match strategy {
            DjStrategy::TempoBridge => {
                let u = smoothstep((p - 0.15) / 0.75);
                safe_ratio + (1.0 - safe_ratio) * u
            }
            _ => {
                if p <= 0.55 { safe_ratio } else { safe_ratio + (1.0 - safe_ratio) * smoothstep((p - 0.55) / 0.45) }
            }
        };

        let echo_send_a = match strategy {
            DjStrategy::EchoOut => if p < 0.35 { 0.0 } else { smoothstep((p - 0.35) / 0.37) * (1.0 - smoothstep((p - 0.72) / 0.28) * 0.55) },
            DjStrategy::BuildUpToDrop | DjStrategy::BreakdownTransition | DjStrategy::IntelligentLooping => smoothstep((p - 0.50) / 0.40) * 0.5,
            _ => 0.0,
        };

        let (stem_a, stem_b) = match strategy {
            DjStrategy::DrumLedTransition => (
                StemLaneGains { drums: 1.0 - smoothstep(p), bass: low_eq_a, vocals: mid_eq_a, other: 1.0 - 0.4 * p },
                StemLaneGains { drums: smoothstep(p / 0.35), bass: low_eq_b, vocals: smoothstep((p - 0.45) / 0.45), other: smoothstep(p) },
            ),
            DjStrategy::VocalHandoff => (
                StemLaneGains { drums: 1.0 - p, bass: low_eq_a, vocals: mid_eq_a, other: 1.0 - p },
                StemLaneGains { drums: smoothstep(p), bass: low_eq_b, vocals: mid_eq_b, other: p },
            ),
            _ => (StemLaneGains::UNITY, StemLaneGains::UNITY),
        };

        curve.push(AutomationKeyframe {
            norm_t: p,
            time_ms: p * duration_ms as f32,
            gain_a,
            gain_b,
            tempo_ratio: tempo_at,
            low_eq_a,
            mid_eq_a,
            high_eq_a: if matches!(strategy, DjStrategy::BreakdownTransition) { 0.75 } else { 1.0 },
            low_eq_b,
            mid_eq_b,
            high_eq_b: 1.0,
            filter_cutoff_hz_a,
            filter_cutoff_hz_b,
            bass_handoff_active: p >= 0.35 && p <= 0.68,
            vocal_handoff_active: p >= 0.45 && p <= 0.80,
            echo_send_a,
            stem_a,
            stem_b,
        });
    }

    let total_frames = (duration_ms as u64 * sample_rate as u64 / 1000) as usize;
    let events: Vec<AutomationEvent> = stages
        .iter()
        .map(|st| AutomationEvent {
            frame_offset: ((st.start_norm * total_frames as f32).round() as usize).min(total_frames),
            time_ms: st.start_norm * duration_ms as f32,
            bar_index: (st.start_norm * duration_ms as f32) / bar_ms,
            beat_index: (st.start_norm * duration_ms as f32) / beat_ms,
            kind: if st.bass_swap_active { "bass_swap".into() } else if st.echo_active { "echo_send".into() } else { "stage_transition".into() },
            label: st.name.clone(),
        })
        .collect();

    let mut beat_grid_ms = Vec::new();
    let mut downbeats_ms = Vec::new();
    let mut t_ms = 0.0f32;
    let mut b_i = 0usize;
    while t_ms <= duration_ms as f32 + 1.0 {
        beat_grid_ms.push(t_ms);
        if b_i % 4 == 0 {
            downbeats_ms.push(t_ms);
        }
        b_i += 1;
        t_ms += beat_ms;
    }

    let q_score = (0.72f32
        + if harm_compat { 0.14 } else { -0.06 }
        + if eligible { 0.10 } else { -0.35 }
        - if matches!(strategy, DjStrategy::EchoOut | DjStrategy::FilterSweep) && harm_compat && drift_pct < 0.02 { 0.08 } else { 0.0 })
    .clamp(0.0, 1.0);
    let natural_fallback_preferred = matches!(strategy, DjStrategy::EchoOut | DjStrategy::FilterSweep)
        && harm_compat
        && drift_pct < 0.02
        && vocal_a < 0.35;

    TransitionTimeline {
        strategy,
        eligible,
        duration_ms,
        entry_skip_ms,
        initial_tempo_ratio: safe_ratio,
        quality_score: q_score,
        natural_fallback_preferred,
        fallback_strategy: if eligible { DjStrategy::PhraseBlend } else { DjStrategy::EchoOut },
        rationale: rationale.to_string(),
        stages,
        events,
        beat_grid_ms,
        downbeats_ms,
        sampled_curve: curve,
    }
}

pub fn select_strategy_and_timelines(
    tail_a: Option<&BeatAnalysis>,
    head_b: Option<&BeatAnalysis>,
    blend_ms_hint: u32,
    entry_skip_ms: u32,
    tempo_ratio: f32,
    sample_rate: u32,
) -> Vec<TransitionTimeline> {
    let mut list: Vec<TransitionTimeline> = DjStrategy::ALL
        .iter()
        .map(|&s| build_strategy_timeline(s, tail_a, head_b, blend_ms_hint, entry_skip_ms, tempo_ratio, sample_rate))
        .collect();
    list.sort_by(|a, b| b.quality_score.total_cmp(&a.quality_score));
    list
}

pub(super) fn resample_all(src: &[f32], in_rate: u32, out_rate: u32, channels: usize) -> Vec<f32> {
    if in_rate == out_rate {
        return src.to_vec();
    }
    let mut res = PolyphaseResampler::new(in_rate, out_rate, channels);
    let total_in = src.len() / channels;
    let est_out = ((total_in as u64 * out_rate as u64) / in_rate.max(1) as u64) as usize + 128;
    let mut out = vec![0.0f32; est_out * channels];
    let mut in_pos = 0usize;
    let mut out_pos = 0usize;
    let chunk = 2048usize;
    while in_pos < total_in {
        let n = (total_in - in_pos).min(chunk);
        res.push_input(src, in_pos, n);
        in_pos += n;
        while res.available_output_frames() > 0 && out_pos < est_out {
            let avail = res.available_output_frames().min(est_out - out_pos);
            if avail == 0 {
                break;
            }
            out_pos += res.pull_output(&mut out, out_pos, avail);
        }
    }
    let pad = vec![0.0f32; 32 * channels];
    res.push_input(&pad, 0, 32);
    while res.available_output_frames() > 0 && out_pos < est_out {
        let avail = res.available_output_frames().min(est_out - out_pos);
        out_pos += res.pull_output(&mut out, out_pos, avail);
    }
    out.truncate(out_pos * channels);
    out
}

/// Renders an entire multi-stage `TransitionTimeline` using the production DSP chain
/// (PolyphaseResampler -> WsolaTimeStretcher -> DynamicMixEq -> Resonant FilterSweep -> EchoOut -> TruePeakLimiter).
pub fn render_timeline_offline(
    pcm_a: &[f32],
    rate_a: u32,
    pcm_b: &[f32],
    rate_b: u32,
    timeline: &TransitionTimeline,
    output_rate: u32,
    context_frames: usize,
) -> Vec<f32> {
    render_timeline(pcm_a, rate_a, pcm_b, rate_b, timeline, output_rate, context_frames, false)
}

pub(super) fn render_timeline(
    pcm_a: &[f32],
    rate_a: u32,
    pcm_b: &[f32],
    rate_b: u32,
    timeline: &TransitionTimeline,
    output_rate: u32,
    context_frames: usize,
    fixed_crossfade: bool,
) -> Vec<f32> {
    let ch = 2usize;
    let audio_a_raw = resample_all(pcm_a, rate_a, output_rate, ch);
    let audio_b = resample_all(pcm_b, rate_b, output_rate, ch);

    let blend_frames = ((timeline.duration_ms as u64 * output_rate as u64) / 1000).max(2) as usize;
    let cue_frames = ((timeline.entry_skip_ms as u64 * output_rate as u64) / 1000) as usize;

    // Optional clean 1-bar beat-aligned loop extension on Deck A for IntelligentLooping
    let audio_a: Vec<f32> = if timeline.strategy == DjStrategy::IntelligentLooping {
        let loop_frames = ((timeline.beat_grid_ms.get(4).copied().unwrap_or(1800.0) * output_rate as f32 / 1000.0).round() as usize).clamp(output_rate as usize / 2, output_rate as usize * 3);
        let avail_frames = audio_a_raw.len() / ch;
        if avail_frames > loop_frames * 2 {
            let mut looped = audio_a_raw.clone();
            let tail_start = (avail_frames - loop_frames) * ch;
            looped.extend_from_slice(&audio_a_raw[tail_start..]);
            looped
        } else {
            audio_a_raw
        }
    } else {
        audio_a_raw
    };

    let b_start = (cue_frames * ch).min(audio_b.len());
    let b_slice = &audio_b[b_start..];
    let b_source_frames = b_slice.len() / ch;
    let stretched_b: Vec<f32> = if (timeline.initial_tempo_ratio - 1.0).abs() >= 0.002 && b_source_frames > 1024 {
        let mut ws = WsolaTimeStretcher::new(output_rate, ch);
        let post_frames = context_frames;
        let target_total = blend_frames + post_frames + 2048;
        let mut out = vec![0.0f32; target_total * ch];
        let mut in_pos = 0usize;
        let mut out_pos = 0usize;
        let step = 512usize;
        while out_pos < target_total && in_pos < b_source_frames {
            let kf = if out_pos < blend_frames {
                evaluate_keyframe_at(timeline, out_pos as f32 / blend_frames as f32)
            } else {
                let mut k = evaluate_keyframe_at(timeline, 1.0);
                k.tempo_ratio = 1.0;
                k
            };
            ws.set_tempo_ratio(kf.tempo_ratio.clamp(0.92, 1.08));
            let push_n = step.min(ws.available_input_space()).min(b_source_frames - in_pos);
            if push_n > 0 {
                ws.push_input(b_slice, in_pos, push_n);
                in_pos += push_n;
            }
            let pulled = ws.pull_output(&mut out, out_pos, step.min(target_total - out_pos));
            out_pos += pulled;
            if push_n == 0 && pulled == 0 {
                break;
            }
        }
        out.truncate(out_pos * ch);
        out
    } else {
        b_slice.to_vec()
    };

    let a_frames = audio_a.len() / ch;
    let pre_frames = context_frames.min(a_frames.saturating_sub(blend_frames));
    let a_mix_start = a_frames.saturating_sub(blend_frames + pre_frames);
    let post_frames = context_frames.min((stretched_b.len() / ch).saturating_sub(blend_frames));
    let total_frames = pre_frames + blend_frames + post_frames;

    let mut eq_a = DynamicMixEq::new(output_rate, ch);
    let mut eq_b = DynamicMixEq::new(output_rate, ch);
    let mut flt_a = FilterSweepStage::new(output_rate, ch, timeline.strategy != DjStrategy::BreakdownTransition);
    let mut flt_b = FilterSweepStage::new(output_rate, ch, false);
    let mut echo_a = EchoOutEffect::new(output_rate, ch);
    let mut limiter = Limiter::new(Arc::new(AtomicBool::new(true)), output_rate, ch as u16);
    let level = crate::mix::playback_level(true);
    let mut output = vec![0.0f32; total_frames * ch];

    for f in 0..total_frames {
        let out_idx = f * ch;
        if f < pre_frames {
            let idx_a = (a_mix_start + f) * ch;
            for c in 0..ch {
                let s = if idx_a + c < audio_a.len() { audio_a[idx_a + c] * level } else { 0.0 };
                output[out_idx + c] = limiter.process(s, c);
            }
        } else if f < pre_frames + blend_frames {
            let rel = f - pre_frames;
            let p = (rel as f32 / (blend_frames.saturating_sub(1)).max(1) as f32).clamp(0.0, 1.0);
            let kf = evaluate_keyframe_at(timeline, p);
            if !fixed_crossfade && rel % 64 == 0 {
                eq_a.update(p, true, true, matches!(timeline.strategy, DjStrategy::FilterSweep | DjStrategy::EchoOut | DjStrategy::BuildUpToDrop), (kf.mid_eq_a - 1.0) * 6.0, 1.0);
                eq_b.update(p, false, true, matches!(timeline.strategy, DjStrategy::FilterSweep), 0.0, 1.0);
                flt_a.update_cutoff(kf.filter_cutoff_hz_a);
                flt_b.update_cutoff(kf.filter_cutoff_hz_b);
                echo_a.update(p, kf.echo_send_a > 0.01);
            }
            let (g_a, g_b) = blend_gain(kf.gain_a, kf.gain_b, level);
            let idx_a = (a_mix_start + f) * ch;
            let idx_b = rel * ch;
            for c in 0..ch {
                let raw_a = if idx_a + c < audio_a.len() { audio_a[idx_a + c] } else { 0.0 };
                let raw_b = if idx_b + c < stretched_b.len() { stretched_b[idx_b + c] } else { 0.0 };
                if fixed_crossfade {
                    output[out_idx + c] = limiter.process(raw_a * g_a + raw_b * g_b, c);
                    continue;
                }
                let eq_out_a = flt_a.process_sample(c, eq_a.process_sample(c, raw_a));
                let mixed_a = if kf.echo_send_a > 0.01 { echo_a.process_sample(c, eq_out_a, g_a) } else { eq_out_a * g_a };
                let mixed_b = flt_b.process_sample(c, eq_b.process_sample(c, raw_b)) * g_b;
                output[out_idx + c] = limiter.process(mixed_a + mixed_b, c);
            }
        } else {
            let rel_b = f - pre_frames;
            let idx_b = rel_b * ch;
            for c in 0..ch {
                let s = if idx_b + c < stretched_b.len() { stretched_b[idx_b + c] * level } else { 0.0 };
                output[out_idx + c] = limiter.process(s, c);
            }
        }
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn selected_phrase_keeps_matched_tempo_through_handoff() {
        let analysis = BeatAnalysis { rhythm: Some(Default::default()), ..Default::default() };
        let plan = crate::mix::AutoMixPlan {
            kind: crate::mix::MixPlanKind::PhraseMix,
            blend_ms: 3_000,
            entry_skip_ms: 0,
            outgoing_cue_ms: Some(12_000),
            initial_tempo_ratio: 1.025,
            effective_b_bpm: None,
            matched: true,
        };
        let timeline = selected_phrase_timeline(&plan, Some(&analysis), Some(&analysis), 48_000).unwrap();
        for progress in [0.0, 0.25, 0.55, 0.8, 1.0] {
            assert_eq!(evaluate_keyframe_at(&timeline, progress).tempo_ratio, plan.initial_tempo_ratio);
        }
        assert_eq!(crate::mix::automix_recovery_tempo_at(0.0, plan.initial_tempo_ratio), plan.initial_tempo_ratio);
        assert_eq!(crate::mix::automix_recovery_tempo_at(1.0, plan.initial_tempo_ratio), 1.0);
    }

    #[test]
    fn live_gain_uses_offline_envelope_at_the_same_render_frame() {
        let timeline = live_gain_timeline(4200, 48_000);
        let frames = 201_600;
        for frame in [0, 1, 12_345, 100_800, frames - 1] {
            let key = evaluate_keyframe_at(&timeline, frame as f32 / (frames - 1) as f32);
            let expected = blend_gain(key.gain_a, key.gain_b, 1.0);
            let actual = live_overlap_gains(&timeline, frame, frames);
            assert!((actual.0 - expected.0).abs() < 1e-6);
            assert!((actual.1 - expected.1).abs() < 1e-6);
            assert!(actual.0 + actual.1 <= 1.0 + f32::EPSILON);
        }
        assert_eq!(live_overlap_gains(&timeline, 0, frames), (1.0, 0.0));
        assert_eq!(live_overlap_gains(&timeline, frames - 1, frames), (0.0, 1.0));
    }

    fn sine_track(frames: usize, sr: u32, hz: f64) -> Vec<f32> {
        let mut out = vec![0.0f32; frames * 2];
        for f in 0..frames {
            let t = f as f64 / sr as f64;
            let s = (0.35 * (2.0 * PI * hz * t).sin() + 0.15 * (2.0 * PI * 65.0 * t).sin()) as f32;
            out[f * 2] = s;
            out[f * 2 + 1] = s * 0.95;
        }
        out
    }

    #[test]
    fn all_13_strategies_render_clean_distinct_audio() {
        let sr = 48_000u32;
        let a = sine_track(sr as usize * 12, sr, 220.0);
        let b = sine_track(sr as usize * 12, sr, 261.63);
        let timelines = select_strategy_and_timelines(None, None, 4000, 0, 1.02, sr);
        assert_eq!(timelines.len(), 13);
        let mut total_peaks = Vec::new();
        for tl in &timelines {
            let out = render_timeline_offline(&a, sr, &b, sr, tl, sr, sr as usize);
            assert!(out.len() / 2 > sr as usize * 3);
            let peak = out.iter().copied().map(f32::abs).fold(0.0f32, f32::max);
            assert!(peak > 0.05 && peak <= 0.98, "strategy {:?} peak={peak}", tl.strategy);
            total_peaks.push((tl.strategy.as_str(), peak));
        }
        assert_eq!(total_peaks.len(), 13);
    }

    #[test]
    fn render_13_strategies_from_real_lossless_and_dump_timelines() {
        let fma_dir = PathBuf::from(r"C:\Users\Admin\AppData\Local\Temp\hybrid-mix-fma");
        if !fma_dir.is_dir() {
            return;
        }
        let mut flacs: Vec<PathBuf> = std::fs::read_dir(&fma_dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|e| e == "flac"))
            .collect();
        flacs.sort();
        if flacs.len() < 2 {
            return;
        }
        let out_dir = PathBuf::from("target/automix-v2-research/strategy-renders");
        let _ = std::fs::create_dir_all(&out_dir);

        let load_seg = |p: &PathBuf, tail: bool| -> (Vec<f32>, u32) {
            let bytes = std::fs::read(p).unwrap();
            let shared = crate::stream::Shared::ext_bytes(bytes, 0, true);
            let mut dec = crate::stream::decoder(shared.clone(), true).unwrap();
            let sr = rodio::Source::sample_rate(&dec).get();
            let ch = rodio::Source::channels(&dec).get() as usize;
            let dur = rodio::Source::total_duration(&dec).unwrap_or(std::time::Duration::from_secs(20));
            if tail && dur > std::time::Duration::from_secs(12) {
                let _ = crate::audio::seek_decoder(&mut dec, dur - std::time::Duration::from_secs(12));
            }
            let max_frames = sr as usize * 12;
            let mut pcm = Vec::with_capacity(max_frames * 2);
            let mut buf = [0.0f32; 2];
            while pcm.len() < max_frames * 2 {
                if let Some(s) = dec.next() {
                    buf[0] = s;
                    buf[1] = if ch > 1 { dec.next().unwrap_or(s) } else { s };
                    for _ in 2..ch {
                        let _ = dec.next();
                    }
                    pcm.extend_from_slice(&buf);
                } else {
                    break;
                }
            }
            (pcm, sr)
        };

        let (a_pcm, sr_a) = load_seg(&flacs[0], true);
        let (b_pcm, sr_b) = load_seg(&flacs[1], false);
        let timelines = select_strategy_and_timelines(None, None, 4000, 0, 1.02, 48_000);
        let mut dump_entries = Vec::new();
        for (idx, tl) in timelines.iter().enumerate() {
            let out = render_timeline_offline(&a_pcm, sr_a, &b_pcm, sr_b, tl, 48_000, 48_000);
            let peak = out.iter().copied().map(f32::abs).fold(0.0f32, f32::max);
            assert!(peak <= 0.99, "Strategy {:?} clipped at {peak}", tl.strategy);
            let wav_name = format!("{:02}_{}.wav", idx, tl.strategy.as_str().to_lowercase());
            let wav_path = out_dir.join(&wav_name);
            let data_bytes: Vec<u8> = out.iter().flat_map(|s| s.to_le_bytes()).collect();
            let mut wav = Vec::with_capacity(44 + data_bytes.len());
            wav.extend_from_slice(b"RIFF");
            wav.extend_from_slice(&((36 + data_bytes.len()) as u32).to_le_bytes());
            wav.extend_from_slice(b"WAVEfmt ");
            wav.extend_from_slice(&16u32.to_le_bytes());
            wav.extend_from_slice(&3u16.to_le_bytes()); // IEEE float32
            wav.extend_from_slice(&2u16.to_le_bytes());
            wav.extend_from_slice(&48_000u32.to_le_bytes());
            wav.extend_from_slice(&(48_000u32 * 8).to_le_bytes());
            wav.extend_from_slice(&8u16.to_le_bytes());
            wav.extend_from_slice(&32u16.to_le_bytes());
            wav.extend_from_slice(b"data");
            wav.extend_from_slice(&(data_bytes.len() as u32).to_le_bytes());
            wav.extend_from_slice(&data_bytes);
            std::fs::write(&wav_path, wav).unwrap();

            let mut v = serde_json::to_value(tl).unwrap();
            v["renderedWav"] = serde_json::Value::String(wav_path.to_string_lossy().replace('\\', "/"));
            v["peakLinear"] = serde_json::json!(peak);
            dump_entries.push(v);
        }
        let tl_json = out_dir.join("timelines.json");
        std::fs::write(&tl_json, serde_json::to_string_pretty(&dump_entries).unwrap()).unwrap();
    }
}

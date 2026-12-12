//! Shared PCM Mixer production DSP components with cross-platform parity against
//! Android `AudioDspPipeline.kt` & `SharedPcmMixerEngine.kt`.
//!
//! Includes:
//! - `PcmRingBuffer`: lock-free single-deck interleaved PCM ring buffer
//! - `PolyphaseResampler`: 16-tap Blackman-windowed sinc polyphase resampler
//! - `WsolaTimeStretcher`: pitch-preserving WSOLA time-stretcher (40ms Hann, 20ms hop, +-6ms search)
//! - `DynamicMixEq`: 180 Hz bass swap + 3400 Hz HPF sweep + 1400 Hz vocal pocket bell EQ
//! - `EchoOutEffect`: beat-synced damped stereo delay tail
//! - `SharedPcmMixer`: single-timeline sample-accurate offline/realtime mixer + BS.1770-5 limiter

use std::f32::consts::PI;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use crate::audio::limiter::Limiter;
use crate::mix::{AutoMixPlan, MixPlanKind, playback_level};

/// Fixed-capacity interleaved PCM ring buffer for a single playback deck.
pub struct PcmRingBuffer {
    pub capacity_frames: usize,
    pub channels: usize,
    data: Vec<f32>,
    read_pos: usize,
    write_pos: usize,
    available: usize,
    eos: bool,
}

impl PcmRingBuffer {
    pub fn new(capacity_frames: usize, channels: usize) -> Self {
        let ch = channels.max(1);
        let cap = capacity_frames.max(64);
        Self {
            capacity_frames: cap,
            channels: ch,
            data: vec![0.0; cap * ch],
            read_pos: 0,
            write_pos: 0,
            available: 0,
            eos: false,
        }
    }

    pub fn available_to_read(&self) -> usize {
        self.available
    }

    pub fn available_to_write(&self) -> usize {
        self.capacity_frames - self.available
    }

    pub fn is_eos(&self) -> bool {
        self.eos
    }

    pub fn mark_eos(&mut self) {
        self.eos = true;
    }

    pub fn reset(&mut self) {
        self.read_pos = 0;
        self.write_pos = 0;
        self.available = 0;
        self.eos = false;
    }

    pub fn push(&mut self, src: &[f32], frames: usize) -> usize {
        let writable = frames.min(self.available_to_write()).min(src.len() / self.channels);
        if writable == 0 {
            return 0;
        }
        let first = writable.min(self.capacity_frames - self.write_pos);
        let second = writable - first;
        let w0 = self.write_pos * self.channels;
        self.data[w0..w0 + first * self.channels].copy_from_slice(&src[..first * self.channels]);
        if second > 0 {
            self.data[..second * self.channels]
                .copy_from_slice(&src[first * self.channels..writable * self.channels]);
        }
        self.write_pos = (self.write_pos + writable) % self.capacity_frames;
        self.available += writable;
        writable
    }

    pub fn pop(&mut self, dst: &mut [f32], frames: usize) -> usize {
        let readable = frames.min(self.available).min(dst.len() / self.channels);
        if readable == 0 {
            return 0;
        }
        let first = readable.min(self.capacity_frames - self.read_pos);
        let second = readable - first;
        let r0 = self.read_pos * self.channels;
        dst[..first * self.channels].copy_from_slice(&self.data[r0..r0 + first * self.channels]);
        if second > 0 {
            dst[first * self.channels..readable * self.channels]
                .copy_from_slice(&self.data[..second * self.channels]);
        }
        self.read_pos = (self.read_pos + readable) % self.capacity_frames;
        self.available -= readable;
        readable
    }
}

/// Band-limited Blackman-windowed-sinc polyphase resampler matching Kotlin `PolyphaseResampler`.
pub struct PolyphaseResampler {
    pub in_rate: u32,
    pub out_rate: u32,
    pub channels: usize,
    pub is_bypass: bool,
    radius: usize,
    phases: usize,
    taps: usize,
    step: f64,
    kernel: Vec<Vec<f32>>,
    history: Vec<f32>,
    hist_cap_frames: usize,
    hist_frames: usize,
    frac_pos: f64,
    primed: bool,
}

impl PolyphaseResampler {
    pub fn new(in_rate: u32, out_rate: u32, channels: usize) -> Self {
        let ch = channels.max(1);
        let radius = 16usize;
        let phases = 256usize;
        let taps = radius * 2;
        let is_bypass = in_rate == out_rate;
        let step = in_rate as f64 / out_rate.max(1) as f64;
        let kernel = if is_bypass {
            Vec::new()
        } else {
            Self::build_kernel(in_rate, out_rate, radius, phases)
        };
        let hist_cap_frames = 16384;
        Self {
            in_rate,
            out_rate,
            channels: ch,
            is_bypass,
            radius,
            phases,
            taps,
            step,
            kernel,
            history: vec![0.0; hist_cap_frames * ch],
            hist_cap_frames,
            hist_frames: 0,
            frac_pos: 0.0,
            primed: false,
        }
    }

    fn build_kernel(in_rate: u32, out_rate: u32, radius: usize, phases: usize) -> Vec<Vec<f32>> {
        let step = in_rate as f64 / out_rate as f64;
        let cutoff = (1.0f64 / step).min(1.0) * 0.94;
        let taps = radius * 2;
        (0..phases)
            .map(|phase| {
                let mut weights = vec![0.0f32; taps];
                let mut sum = 0.0f32;
                for (tap, w_slot) in weights.iter_mut().enumerate() {
                    let x = tap as f64 - radius as f64 + 1.0 - phase as f64 / phases as f64;
                    let angle = std::f64::consts::PI * cutoff * x;
                    let sinc = if angle.abs() < 1e-9 { cutoff } else { cutoff * angle.sin() / angle };
                    let window = 0.42
                        + 0.5 * (std::f64::consts::PI * x / radius as f64).cos()
                        + 0.08 * (2.0 * std::f64::consts::PI * x / radius as f64).cos();
                    let w = (window * sinc) as f32;
                    *w_slot = w;
                    sum += w;
                }
                if sum != 0.0 {
                    for w in &mut weights {
                        *w /= sum;
                    }
                }
                weights
            })
            .collect()
    }

    pub fn push_input(&mut self, src: &[f32], src_frame_offset: usize, frames: usize) -> usize {
        if frames == 0 {
            return 0;
        }
        if !self.primed && !self.is_bypass {
            self.history[..self.radius * self.channels].fill(0.0);
            self.hist_frames = self.radius;
            self.frac_pos = self.radius as f64;
            self.primed = true;
        }
        let avail_in = (src.len() / self.channels).saturating_sub(src_frame_offset);
        let to_copy = frames.min(avail_in).min(self.hist_cap_frames - self.hist_frames);
        if to_copy > 0 {
            let s0 = src_frame_offset * self.channels;
            let d0 = self.hist_frames * self.channels;
            self.history[d0..d0 + to_copy * self.channels]
                .copy_from_slice(&src[s0..s0 + to_copy * self.channels]);
            self.hist_frames += to_copy;
        }
        to_copy
    }

    pub fn available_output_frames(&self) -> usize {
        if self.is_bypass {
            return self.hist_frames;
        }
        if self.hist_frames <= self.radius + 1 {
            return 0;
        }
        let max_center = (self.hist_frames - self.radius - 1) as f64;
        if self.frac_pos > max_center {
            0
        } else {
            ((max_center - self.frac_pos) / self.step) as usize + 1
        }
    }

    pub fn pull_output(&mut self, dst: &mut [f32], dst_frame_offset: usize, max_frames: usize) -> usize {
        if max_frames == 0 {
            return 0;
        }
        let dst_cap = (dst.len() / self.channels).saturating_sub(dst_frame_offset);
        let cap_frames = max_frames.min(dst_cap);
        if self.is_bypass {
            let out = cap_frames.min(self.hist_frames);
            if out == 0 {
                return 0;
            }
            let d0 = dst_frame_offset * self.channels;
            dst[d0..d0 + out * self.channels].copy_from_slice(&self.history[..out * self.channels]);
            let rem = self.hist_frames - out;
            if rem > 0 {
                self.history.copy_within(out * self.channels..self.hist_frames * self.channels, 0);
            }
            self.hist_frames = rem;
            return out;
        }

        if self.hist_frames <= self.radius + 1 {
            return 0;
        }
        let max_center = (self.hist_frames - self.radius - 1) as f64;
        let mut produced = 0usize;
        while produced < cap_frames && self.frac_pos <= max_center {
            let center = self.frac_pos as usize;
            let phase_idx = (((self.frac_pos - center as f64) * self.phases as f64) as usize).min(self.phases - 1);
            let weights = &self.kernel[phase_idx];
            let out_base = (dst_frame_offset + produced) * self.channels;
            let base_in = center as isize - self.radius as isize + 1;
            for ch in 0..self.channels {
                let mut acc = 0.0f32;
                for (tap_idx, &w) in weights.iter().enumerate().take(self.taps) {
                    let idx = base_in + tap_idx as isize;
                    if idx >= 0 {
                        acc += self.history[idx as usize * self.channels + ch] * w;
                    }
                }
                dst[out_base + ch] = acc;
            }
            self.frac_pos += self.step;
            produced += 1;
        }

        let keep_from = (self.frac_pos as isize - self.radius as isize).max(0) as usize;
        if keep_from > 0 {
            let rem = self.hist_frames.saturating_sub(keep_from);
            if rem > 0 {
                self.history.copy_within(keep_from * self.channels..self.hist_frames * self.channels, 0);
            }
            self.hist_frames = rem;
            self.frac_pos -= keep_from as f64;
        }
        produced
    }
}

pub fn resample_all(src: &[f32], in_rate: u32, out_rate: u32, channels: usize) -> Vec<f32> {
    if in_rate == out_rate || src.is_empty() {
        return src.to_vec();
    }
    let ch = channels.max(1);
    let mut res = PolyphaseResampler::new(in_rate, out_rate, ch);
    let total_in = src.len() / ch;
    let est_out = ((total_in as u64 * out_rate as u64) / in_rate.max(1) as u64 + 64) as usize;
    let mut out = vec![0.0f32; est_out * ch];
    let mut in_pos = 0usize;
    let mut out_pos = 0usize;
    let chunk = 2048usize;
    while in_pos < total_in {
        let n = chunk.min(total_in - in_pos);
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
    let zeros = vec![0.0f32; 32 * ch];
    res.push_input(&zeros, 0, 32);
    while res.available_output_frames() > 0 && out_pos < est_out {
        let avail = res.available_output_frames().min(est_out - out_pos);
        if avail == 0 {
            break;
        }
        out_pos += res.pull_output(&mut out, out_pos, avail);
    }
    out.truncate(out_pos * ch);
    out
}

/// Pitch-preserving WSOLA time-stretcher matching Kotlin `WsolaTimeStretcher`.
pub struct WsolaTimeStretcher {
    channels: usize,
    half_win: usize,
    window_size: usize,
    search_radius: usize,
    hann: Vec<f32>,
    in_cap: usize,
    in_buf: Vec<f32>,
    in_frames: usize,
    in_base_frame: i64,
    out_cap: usize,
    out_buf: Vec<f32>,
    out_frames: usize,
    prev_tail: Vec<f32>,
    nominal_read_pos: f64,
    last_chosen_start: f64,
    initialized: bool,
    current_ratio: f32,
}

impl WsolaTimeStretcher {
    pub fn new(sample_rate: u32, channels: usize) -> Self {
        let ch = channels.max(1);
        let half_win = ((sample_rate as f64 * 0.020).round() as usize).clamp(256, 2048);
        let window_size = half_win * 2;
        let search_radius = ((sample_rate as f64 * 0.011).round() as usize).clamp(128, 1024);
        let hann = (0..window_size)
            .map(|i| (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / window_size as f64).cos()) as f32)
            .collect();
        let in_cap = 32768;
        let out_cap = 16384;
        Self {
            channels: ch,
            half_win,
            window_size,
            search_radius,
            hann,
            in_cap,
            in_buf: vec![0.0; in_cap * ch],
            in_frames: 0,
            in_base_frame: 0,
            out_cap,
            out_buf: vec![0.0; out_cap * ch],
            out_frames: 0,
            prev_tail: vec![0.0; half_win * ch],
            nominal_read_pos: 0.0,
            last_chosen_start: 0.0,
            initialized: false,
            current_ratio: 1.0,
        }
    }

    pub fn set_tempo_ratio(&mut self, ratio: f32) {
        self.current_ratio = ratio.clamp(0.90, 1.10);
    }

    pub fn available_input_space(&self) -> usize {
        self.in_cap - self.in_frames
    }

    pub fn push_input(&mut self, src: &[f32], src_frame_offset: usize, frames: usize) -> usize {
        let avail = (src.len() / self.channels).saturating_sub(src_frame_offset);
        let to_copy = frames.min(avail).min(self.in_cap - self.in_frames);
        if to_copy == 0 {
            return 0;
        }
        let s0 = src_frame_offset * self.channels;
        let d0 = self.in_frames * self.channels;
        self.in_buf[d0..d0 + to_copy * self.channels]
            .copy_from_slice(&src[s0..s0 + to_copy * self.channels]);
        self.in_frames += to_copy;
        to_copy
    }

    pub fn pull_output(&mut self, dst: &mut [f32], dst_frame_offset: usize, max_frames: usize) -> usize {
        if max_frames == 0 {
            return 0;
        }
        self.synthesize_if_needed(max_frames);
        let cap = (dst.len() / self.channels).saturating_sub(dst_frame_offset);
        let count = max_frames.min(cap).min(self.out_frames);
        if count == 0 {
            return 0;
        }
        let d0 = dst_frame_offset * self.channels;
        dst[d0..d0 + count * self.channels].copy_from_slice(&self.out_buf[..count * self.channels]);
        let rem = self.out_frames - count;
        if rem > 0 {
            self.out_buf.copy_within(count * self.channels..self.out_frames * self.channels, 0);
        }
        self.out_frames = rem;
        count
    }

    fn synthesize_if_needed(&mut self, target_frames: usize) {
        while self.out_frames < target_frames && self.out_frames + self.half_win <= self.out_cap {
            if !self.initialized {
                if self.in_frames < self.window_size {
                    break;
                }
                for i in 0..self.half_win {
                    let w = self.hann[self.half_win + i];
                    for ch in 0..self.channels {
                        self.prev_tail[i * self.channels + ch] =
                            self.in_buf[(self.half_win + i) * self.channels + ch] * w;
                    }
                }
                let o0 = self.out_frames * self.channels;
                self.out_buf[o0..o0 + self.half_win * self.channels]
                    .copy_from_slice(&self.in_buf[..self.half_win * self.channels]);
                self.out_frames += self.half_win;
                self.last_chosen_start = 0.0;
                self.nominal_read_pos = self.half_win as f64 * self.current_ratio as f64;
                self.initialized = true;
                continue;
            }

            let local_ideal = (self.nominal_read_pos - self.in_base_frame as f64).round() as isize;
            let max_needed = local_ideal + self.search_radius as isize + self.window_size as isize;
            if max_needed > self.in_frames as isize {
                break;
            }
            let ideal_ref_local = (self.last_chosen_start + self.half_win as f64 - self.in_base_frame as f64).round() as isize;
            let min_start = (local_ideal - self.search_radius as isize).max(0) as usize;
            let max_start = (local_ideal + self.search_radius as isize)
                .min(self.in_frames as isize - self.window_size as isize)
                .max(min_start as isize) as usize;
            let mut best_start = (local_ideal.max(min_start as isize) as usize).min(max_start);

            if (self.current_ratio - 1.0).abs() >= 0.001
                && ideal_ref_local >= 0
                && (ideal_ref_local as usize + self.half_win) <= self.in_frames
            {
                let ref_u = ideal_ref_local as usize;
                let mut best_corr = f64::NEG_INFINITY;
                for cand in min_start..=max_start {
                    let mut dot = 0.0f64;
                    let mut norm_a = 0.0f64;
                    let mut norm_b = 0.0f64;
                    let mut k = 0usize;
                    while k < self.half_win {
                        let a = self.in_buf[(ref_u + k) * self.channels] as f64;
                        let b = self.in_buf[(cand + k) * self.channels] as f64;
                        dot += a * b;
                        norm_a += a * a;
                        norm_b += b * b;
                        k += 4;
                    }
                    let corr = dot / ((norm_a * norm_b).sqrt() + 1e-9);
                    if corr > best_corr {
                        best_corr = corr;
                        best_start = cand;
                    }
                }
            }

            for i in 0..self.half_win {
                let w_in = self.hann[i];
                let out_idx = (self.out_frames + i) * self.channels;
                let in_idx = (best_start + i) * self.channels;
                let tail_idx = i * self.channels;
                for ch in 0..self.channels {
                    self.out_buf[out_idx + ch] = self.prev_tail[tail_idx + ch] + self.in_buf[in_idx + ch] * w_in;
                }
            }
            for i in 0..self.half_win {
                let w_out = self.hann[self.half_win + i];
                let in_idx = (best_start + self.half_win + i) * self.channels;
                let tail_idx = i * self.channels;
                for ch in 0..self.channels {
                    self.prev_tail[tail_idx + ch] = self.in_buf[in_idx + ch] * w_out;
                }
            }
            self.out_frames += self.half_win;
            self.last_chosen_start = self.in_base_frame as f64 + best_start as f64;
            self.nominal_read_pos += self.half_win as f64 * self.current_ratio as f64;

            let safe_keep = (self.nominal_read_pos.min(self.last_chosen_start)
                - self.in_base_frame as f64
                - self.search_radius as f64
                - self.half_win as f64) as isize;
            if safe_keep > 1024 {
                let sk = safe_keep as usize;
                let rem = self.in_frames.saturating_sub(sk);
                self.in_buf.copy_within(sk * self.channels..self.in_frames * self.channels, 0);
                self.in_frames = rem;
                self.in_base_frame += sk as i64;
            }
        }
    }
}

/// 3-band complementary dynamic mix EQ matching Kotlin `AudioDspPipeline.kt` (`DynamicMixEq`).
pub struct DynamicMixEq {
    sample_rate: f64,
    channels: usize,
    low_lp_c: [f32; 5],
    high_hp_c: [f32; 5],
    bell_c: [f32; 5],
    low_lp: Vec<f32>,
    high_hp: Vec<f32>,
    vocal_bell: Vec<f32>,
    last_bell_db: f32,
    low_gain: f32,
    mid_gain: f32,
    high_gain: f32,
    active: bool,
}

impl DynamicMixEq {
    pub(super) fn set_band_gains(&mut self, low: f32, mid: f32, high: f32) {
        self.low_gain = low;
        self.mid_gain = mid;
        self.high_gain = high;
        self.active = low != 1.0 || mid != 1.0 || high != 1.0;
        self.update_vocal_bell(0.0);
    }

    pub fn new(sample_rate: u32, channels: usize) -> Self {
        let sr = sample_rate.max(8_000) as f64;
        let ch = channels.max(1);
        let s = Self {
            sample_rate: sr,
            channels: ch,
            low_lp_c: Self::rbj_lowpass(sr, 180.0, 0.70710678),
            high_hp_c: Self::rbj_highpass(sr, 3400.0, 0.70710678),
            bell_c: [1.0, 0.0, 0.0, 0.0, 0.0],
            low_lp: vec![0.0; ch * 2],
            high_hp: vec![0.0; ch * 2],
            vocal_bell: vec![0.0; ch * 2],
            last_bell_db: 0.0,
            low_gain: 1.0,
            mid_gain: 1.0,
            high_gain: 1.0,
            active: false,
        };
        s
    }

    pub fn reset(&mut self) {
        self.low_lp.fill(0.0);
        self.high_hp.fill(0.0);
        self.vocal_bell.fill(0.0);
        self.low_gain = 1.0;
        self.mid_gain = 1.0;
        self.high_gain = 1.0;
        self.active = false;
        self.update_vocal_bell(0.0);
    }

    fn update_vocal_bell(&mut self, gain_db: f32) {
        if (gain_db - self.last_bell_db).abs() < 0.05 {
            return;
        }
        self.last_bell_db = gain_db;
        if gain_db.abs() < 0.05 {
            self.bell_c = [1.0, 0.0, 0.0, 0.0, 0.0];
            return;
        }
        self.bell_c = Self::rbj_peaking(self.sample_rate, 1400.0, 1.1, gain_db as f64);
    }

    pub fn update(
        &mut self,
        progress: f32,
        outgoing: bool,
        bass_swap: bool,
        filter_sweep: bool,
        vocal_duck_db: f32,
        trim_gain: f32,
    ) {
        let p = progress.clamp(0.0, 1.0) as f64;
        let has_eq = bass_swap
            || filter_sweep
            || vocal_duck_db.abs() >= 0.05
            || (trim_gain - 1.0).abs() >= 0.001;
        self.active = has_eq;
        if !has_eq {
            self.low_gain = 1.0;
            self.mid_gain = 1.0;
            self.high_gain = 1.0;
            self.update_vocal_bell(0.0);
            return;
        }
        let bass_factor = if bass_swap {
            if outgoing {
                1.0 - Self::smooth((p - 0.10) / 0.42) * 0.85
            } else {
                0.15 + Self::smooth((p - 0.10) / 0.42) * 0.85
            }
        } else {
            1.0
        };
        let high_factor = if filter_sweep {
            if outgoing {
                1.0 - Self::smooth((p - 0.35) / 0.60) * 0.55
            } else {
                0.55 + Self::smooth(p / 0.45) * 0.45
            }
        } else {
            1.0
        };
        self.low_gain = bass_factor * trim_gain;
        self.mid_gain = trim_gain;
        self.high_gain = high_factor * trim_gain;
        self.update_vocal_bell(if outgoing { vocal_duck_db.clamp(-4.5, 0.0) } else { 0.0 });
    }

    #[inline]
    pub fn process_sample(&mut self, channel: usize, x: f32) -> f32 {
        if !self.active || channel >= self.channels {
            return x;
        }
        let lp = Self::biquad(&self.low_lp_c, &mut self.low_lp, channel, x);
        let hp = Self::biquad(&self.high_hp_c, &mut self.high_hp, channel, x);
        let mut mid = x - lp - hp;
        if self.last_bell_db.abs() >= 0.05 {
            mid = Self::biquad(&self.bell_c, &mut self.vocal_bell, channel, mid);
        }
        lp * self.low_gain + mid * self.mid_gain + hp * self.high_gain
    }

    #[inline]
    fn biquad(c: &[f32; 5], s: &mut [f32], ch: usize, x: f32) -> f32 {
        let idx = ch * 2;
        let y = c[0] * x + s[idx];
        s[idx] = c[1] * x - c[3] * y + s[idx + 1];
        s[idx + 1] = c[2] * x - c[4] * y;
        y
    }

    #[inline]
    fn smooth(v: f64) -> f32 {
        let t = v.clamp(0.0, 1.0);
        (t * t * (3.0 - 2.0 * t)) as f32
    }

    fn rbj_lowpass(sr: f64, fc: f64, q: f64) -> [f32; 5] {
        let w0 = 2.0 * std::f64::consts::PI * fc / sr;
        let cw = w0.cos();
        let alpha = w0.sin() / (2.0 * q);
        let a0 = 1.0 + alpha;
        let b0 = ((1.0 - cw) * 0.5 / a0) as f32;
        [b0, ((1.0 - cw) / a0) as f32, b0, (-2.0 * cw / a0) as f32, ((1.0 - alpha) / a0) as f32]
    }

    fn rbj_highpass(sr: f64, fc: f64, q: f64) -> [f32; 5] {
        let w0 = 2.0 * std::f64::consts::PI * fc / sr;
        let cw = w0.cos();
        let alpha = w0.sin() / (2.0 * q);
        let a0 = 1.0 + alpha;
        let b0 = ((1.0 + cw) * 0.5 / a0) as f32;
        [b0, (-(1.0 + cw) / a0) as f32, b0, (-2.0 * cw / a0) as f32, ((1.0 - alpha) / a0) as f32]
    }

    fn rbj_peaking(sr: f64, fc: f64, q: f64, gain_db: f64) -> [f32; 5] {
        let a = 10.0f64.powf(gain_db / 40.0);
        let w0 = 2.0 * std::f64::consts::PI * fc / sr;
        let cw = w0.cos();
        let alpha = w0.sin() / (2.0 * q);
        let a0 = 1.0 + alpha / a;
        [
            ((1.0 + alpha * a) / a0) as f32,
            (-2.0 * cw / a0) as f32,
            ((1.0 - alpha * a) / a0) as f32,
            (-2.0 * cw / a0) as f32,
            ((1.0 - alpha / a) / a0) as f32,
        ]
    }
}

/// Beat-synchronized damped stereo Echo Out processor matching Kotlin `EchoOutEffect`.
pub struct EchoOutEffect {
    channels: usize,
    max_delay_frames: usize,
    buf: Vec<f32>,
    write_pos: usize,
    delay_frames: usize,
    feedback: f32,
    wet_gain: f32,
    lp_state: Vec<f32>,
    hp_state: Vec<f32>,
    prev_in: Vec<f32>,
    hp_alpha: f32,
}

impl EchoOutEffect {
    pub fn new(sample_rate: u32, channels: usize) -> Self {
        let sr = sample_rate.max(8_000) as usize;
        let ch = channels.max(1);
        let max_delay_frames = (sr * 2).max(1024);
        Self {
            channels: ch,
            max_delay_frames,
            buf: vec![0.0; max_delay_frames * ch],
            write_pos: 0,
            delay_frames: ((sr as f32 * 0.375).round() as usize).clamp(64, max_delay_frames - 1),
            feedback: 0.42,
            wet_gain: 0.0,
            lp_state: vec![0.0; ch],
            hp_state: vec![0.0; ch],
            prev_in: vec![0.0; ch],
            hp_alpha: (1.0 / (1.0 + 2.0 * std::f64::consts::PI * 260.0 / sr as f64)) as f32,
        }
    }

    pub fn configure(&mut self, bpm: Option<f32>, sample_rate: u32) {
        let beat_sec = bpm.filter(|&b| b > 40.0).map(|b| 60.0 / b).unwrap_or(0.5);
        self.delay_frames = ((beat_sec * 0.75 * sample_rate as f32).round() as usize)
            .clamp(256, self.max_delay_frames - 1);
    }

    pub fn update(&mut self, progress: f32, enabled: bool) {
        if !enabled {
            self.wet_gain = 0.0;
            return;
        }
        let t = progress.clamp(0.0, 1.0);
        let env = if t < 0.35 {
            0.0
        } else if t < 0.72 {
            (t - 0.35) / 0.37
        } else {
            1.0 - ((t - 0.72) / 0.28) * 0.65
        };
        self.wet_gain = (0.34 * env * (1.0 - t * 0.25)).clamp(0.0, 0.36);
        self.feedback = (0.44 * (1.0 - t * 0.35)).clamp(0.15, 0.45);
    }

    pub fn process_sample(&mut self, channel: usize, sample: f32, dry_weight: f32) -> f32 {
        if channel >= self.channels {
            return sample * dry_weight;
        }
        let read_pos = (self.write_pos + self.max_delay_frames - self.delay_frames) % self.max_delay_frames;
        let delayed = self.buf[read_pos * self.channels + channel];
        let hp = self.hp_alpha * (self.hp_state[channel] + sample - self.prev_in[channel]);
        self.prev_in[channel] = sample;
        self.hp_state[channel] = hp;
        let lp = self.lp_state[channel] + 0.38 * (delayed - self.lp_state[channel]);
        self.lp_state[channel] = lp;
        let feed = hp * (if dry_weight > 0.05 { 1.0 } else { 0.0 }) + lp * self.feedback;
        self.buf[self.write_pos * self.channels + channel] = feed.clamp(-1.0, 1.0);
        if channel + 1 == self.channels {
            self.write_pos = (self.write_pos + 1) % self.max_delay_frames;
        }
        (sample * dry_weight + lp * self.wet_gain).clamp(-1.5, 1.5)
    }
}

/// Configuration for Shared PCM Mixer rendering.
#[derive(Clone, Debug)]
pub struct MixRenderConfig {
    pub output_rate: u32,
    pub context_frames: usize,
    pub protect_headroom: bool,
    pub bass_swap: bool,
    pub filter_sweep: bool,
    pub echo_out: bool,
    pub vocal_duck_db: f32,
    pub outgoing_trim_gain: f32,
    pub incoming_trim_gain: f32,
}

impl Default for MixRenderConfig {
    fn default() -> Self {
        Self {
            output_rate: 48_000,
            context_frames: 96_000,
            protect_headroom: true,
            bass_swap: true,
            filter_sweep: false,
            echo_out: false,
            vocal_duck_db: 0.0,
            outgoing_trim_gain: 1.0,
            incoming_trim_gain: 1.0,
        }
    }
}

/// Offline & deterministic Shared PCM Mixer matching Android `SharedPcmMixerEngine.renderOffline`.
pub fn render_offline(
    pcm_a: &[f32],
    rate_a: u32,
    pcm_b: &[f32],
    rate_b: u32,
    plan: &AutoMixPlan,
    cfg: &MixRenderConfig,
) -> Vec<f32> {
    let ch = 2usize;
    let out_rate = cfg.output_rate.max(8_000);
    let audio_a = resample_all(pcm_a, rate_a, out_rate, ch);
    let audio_b = resample_all(pcm_b, rate_b, out_rate, ch);
    let blend_frames = ((plan.blend_ms as u64 * out_rate as u64) / 1000).max(2) as usize;
    let cue_frames = ((plan.entry_skip_ms as u64 * out_rate as u64) / 1000) as usize;

    let b_start = (cue_frames * ch).min(audio_b.len());
    let b_src = &audio_b[b_start..];
    let stretched_b = if plan.matched && (plan.initial_tempo_ratio - 1.0).abs() >= 0.002 {
        let mut ws = WsolaTimeStretcher::new(out_rate, ch);
        let b_src_frames = b_src.len() / ch;
        let post_frames = cfg.context_frames;
        let total_target = blend_frames + post_frames + 4096;
        let mut out = vec![0.0f32; total_target * ch];
        let mut in_pos = 0usize;
        let mut out_pos = 0usize;
        let step_frames = 512usize;
        while out_pos < total_target && in_pos < b_src_frames {
            let ratio = if out_pos < blend_frames {
                plan.initial_tempo_ratio.clamp(0.96, 1.04)
            } else {
                let u = ((out_pos - blend_frames) as f32 / post_frames.max(1) as f32).clamp(0.0, 1.0);
                let smooth = u * u * (3.0 - 2.0 * u);
                let r0 = plan.initial_tempo_ratio.clamp(0.96, 1.04);
                r0 + (1.0 - r0) * smooth
            };
            ws.set_tempo_ratio(ratio);
            let push_n = step_frames.min(ws.available_input_space()).min(b_src_frames - in_pos);
            if push_n > 0 {
                ws.push_input(b_src, in_pos, push_n);
                in_pos += push_n;
            }
            let pulled = ws.pull_output(&mut out, out_pos, step_frames.min(total_target - out_pos));
            out_pos += pulled;
            if push_n == 0 && pulled == 0 {
                break;
            }
        }
        out.truncate(out_pos * ch);
        out
    } else {
        b_src.to_vec()
    };

    let a_frames = audio_a.len() / ch;
    let pre_frames = cfg.context_frames.min(a_frames.saturating_sub(blend_frames));
    let a_mix_start = a_frames.saturating_sub(blend_frames + pre_frames);
    let post_frames = cfg.context_frames.min((stretched_b.len() / ch).saturating_sub(blend_frames));
    let total_frames = pre_frames + blend_frames + post_frames;

    let mut eq_a = DynamicMixEq::new(out_rate, ch);
    let mut eq_b = DynamicMixEq::new(out_rate, ch);
    let mut echo_a = EchoOutEffect::new(out_rate, ch);
    if cfg.echo_out {
        echo_a.configure(plan.effective_b_bpm, out_rate);
    }
    let mut limiter = Limiter::new(Arc::new(AtomicBool::new(true)), out_rate, ch as u16);
    let mut output = vec![0.0f32; total_frames * ch];
    let level = playback_level(cfg.protect_headroom);
    let is_crossfade = plan.kind == MixPlanKind::Crossfade;

    for f in 0..total_frames {
        let idx_out = f * ch;
        if f < pre_frames {
            let idx_a = (a_mix_start + f) * ch;
            for c in 0..ch {
                let s = if idx_a + c < audio_a.len() { audio_a[idx_a + c] * level } else { 0.0 };
                output[idx_out + c] = limiter.process(s, c);
            }
        } else if f < pre_frames + blend_frames {
            let rel = f - pre_frames;
            let p = (rel as f64 / (blend_frames - 1).max(1) as f64).clamp(0.0, 1.0);
            if rel % 64 == 0 {
                eq_a.update(p as f32, true, cfg.bass_swap, cfg.filter_sweep, cfg.vocal_duck_db, cfg.outgoing_trim_gain);
                echo_a.update(p as f32, cfg.echo_out);
                eq_b.update(p as f32, false, cfg.bass_swap, cfg.filter_sweep, 0.0, cfg.incoming_trim_gain);
            }
            let angle = p * std::f64::consts::FRAC_PI_2;
            let headroom = if is_crossfade { 1.0 } else { 1.0 - 0.14 * (p * std::f64::consts::PI).sin() };
            let raw_a = if p >= 1.0 { 0.0 } else { (angle.cos() * headroom) as f32 };
            let raw_b = (angle.sin() * headroom) as f32;
            let (g_a, g_b) = if cfg.protect_headroom {
                let trim = level / (raw_a + raw_b).max(1.0);
                (raw_a * trim, raw_b * trim)
            } else {
                (raw_a, raw_b)
            };
            let idx_a = (a_mix_start + f) * ch;
            let idx_b = rel * ch;
            for c in 0..ch {
                let a_raw = if idx_a + c < audio_a.len() { audio_a[idx_a + c] } else { 0.0 };
                let b_raw = if idx_b + c < stretched_b.len() { stretched_b[idx_b + c] } else { 0.0 };
                let eq_out_a = eq_a.process_sample(c, a_raw);
                let mixed_a = if cfg.echo_out { echo_a.process_sample(c, eq_out_a, g_a) } else { g_a * eq_out_a };
                let mixed = mixed_a + g_b * eq_b.process_sample(c, b_raw);
                output[idx_out + c] = limiter.process(mixed, c);
            }
        } else {
            let rel_b = f - pre_frames;
            let idx_b = rel_b * ch;
            for c in 0..ch {
                let s = if idx_b + c < stretched_b.len() { stretched_b[idx_b + c] * level } else { 0.0 };
                output[idx_out + c] = limiter.process(s, c);
            }
        }
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn polyphase_resampler_preserves_ratio_and_continuity() {
        let in_rate = 44_100u32;
        let out_rate = 48_000u32;
        let frames = in_rate as usize * 2;
        let mut src = vec![0.0f32; frames * 2];
        for f in 0..frames {
            let v = 0.4 * (2.0 * PI * 440.0 * f as f32 / in_rate as f32).sin();
            src[f * 2] = v;
            src[f * 2 + 1] = v;
        }
        let out = resample_all(&src, in_rate, out_rate, 2);
        let out_frames = out.len() / 2;
        assert!((out_frames as isize - (out_rate as isize * 2)).abs() < 256);
        for f in (out_rate as usize / 4)..(out_rate as usize) {
            let jump = (out[f * 2] - out[(f - 1) * 2]).abs();
            assert!(jump < 0.08, "discontinuity at {f}: {jump}");
        }
    }

    #[test]
    fn shared_mixer_protects_correlated_peaks_and_avoids_clipping() {
        let rate = 48_000u32;
        let frames = rate as usize * 6;
        let mut pcm = vec![0.0f32; frames * 2];
        for f in 0..frames {
            let s = 0.9 * (2.0 * PI * 440.0 * f as f32 / rate as f32).sin();
            pcm[f * 2] = s;
            pcm[f * 2 + 1] = s;
        }
        let plan = AutoMixPlan {
            kind: MixPlanKind::BeatMatch,
            blend_ms: 3000,
            entry_skip_ms: 0,
            outgoing_cue_ms: None,
            initial_tempo_ratio: 1.02,
            effective_b_bpm: Some(120.0),
            matched: true,
        };
        let mut cfg = MixRenderConfig::default();
        cfg.echo_out = true;
        let rendered = render_offline(&pcm, rate, &pcm, rate, &plan, &cfg);
        let max_abs = rendered.iter().copied().map(f32::abs).fold(0.0f32, f32::max);
        assert!(max_abs <= 0.896, "true peak ceiling exceeded: {max_abs}");
        assert!(rendered.iter().all(|v| v.is_finite()));
    }

    fn read_f32_le_pcm(path: &str) -> Vec<f32> {
        let bytes = std::fs::read(path).expect("read parity pcm");
        bytes.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect()
    }

    fn write_f32_le_pcm(path: &str, data: &[f32]) {
        let mut out = Vec::with_capacity(data.len() * 4);
        for &s in data {
            out.extend_from_slice(&s.to_le_bytes());
        }
        std::fs::write(path, out).expect("write parity pcm");
    }

    #[test]
    fn cross_platform_parity_dump() {
        let Ok(cfg_path) = std::env::var("YTM_PARITY_CFG") else { return; };
        let raw = std::fs::read_to_string(&cfg_path).unwrap();
        let req: serde_json::Value = serde_json::from_str(&raw).unwrap();
        let mut results = Vec::new();
        for case in req["cases"].as_array().unwrap() {
            let pcm_a = read_f32_le_pcm(case["pcm_a"].as_str().unwrap());
            let pcm_b = read_f32_le_pcm(case["pcm_b"].as_str().unwrap());
            let rate_a = case["rate_a"].as_u64().unwrap() as u32;
            let rate_b = case["rate_b"].as_u64().unwrap() as u32;
            let out_rate = case["out_rate"].as_u64().unwrap() as u32;
            let kind: MixPlanKind = serde_json::from_value(case["kind"].clone()).unwrap();
            let plan = AutoMixPlan {
                kind,
                blend_ms: case["blend_ms"].as_u64().unwrap() as u32,
                entry_skip_ms: case["cue_ms"].as_u64().unwrap() as u32,
                outgoing_cue_ms: None,
                initial_tempo_ratio: case["ratio"].as_f64().unwrap() as f32,
                effective_b_bpm: case["bpm"].as_f64().map(|v| v as f32),
                matched: matches!(kind, MixPlanKind::BeatMatch | MixPlanKind::PhraseMix),
            };
            let cfg = MixRenderConfig {
                output_rate: out_rate,
                context_frames: out_rate as usize * 2,
                protect_headroom: true,
                bass_swap: case["bass_swap"].as_bool().unwrap_or(true),
                filter_sweep: case["filter_sweep"].as_bool().unwrap_or(false),
                echo_out: case["echo_out"].as_bool().unwrap_or(false),
                vocal_duck_db: case["vocal_duck_db"].as_f64().unwrap_or(0.0) as f32,
                outgoing_trim_gain: 1.0,
                incoming_trim_gain: 1.0,
            };
            let rendered = render_offline(&pcm_a, rate_a, &pcm_b, rate_b, &plan, &cfg);
            write_f32_le_pcm(case["out_pcm"].as_str().unwrap(), &rendered);
            let max_abs = rendered.iter().copied().map(f32::abs).fold(0.0f32, f32::max);
            results.push(serde_json::json!({
                "id": case["id"],
                "frames": rendered.len() / 2,
                "max_abs": max_abs,
                "dbtp": if max_abs > 1e-9 { 20.0 * max_abs.log10() } else { -120.0 },
                "strategy": format!("{:?}", plan.kind)
            }));
        }
        std::fs::write(req["report_out"].as_str().unwrap(), serde_json::to_string_pretty(&results).unwrap()).unwrap();
    }

    #[test]
    fn dsp_quality_dump() {
        let Ok(cfg_path) = std::env::var("YTM_DSP_AUDIT_CFG") else { return; };
        let req: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&cfg_path).unwrap()).unwrap();
        for job in req["jobs"].as_array().unwrap() {
            let op = job["op"].as_str().unwrap();
            let pcm = read_f32_le_pcm(job["in_pcm"].as_str().unwrap());
            let in_rate = job["in_rate"].as_u64().unwrap() as u32;
            let out_rate = job["out_rate"].as_u64().unwrap() as u32;
            let out = if op == "resample" {
                resample_all(&pcm, in_rate, out_rate, 2)
            } else {
                let ratio = job["ratio"].as_f64().unwrap() as f32;
                let mut ws = WsolaTimeStretcher::new(in_rate, 2);
                ws.set_tempo_ratio(ratio);
                let in_frames = pcm.len() / 2;
                let target_out = (in_frames as f32 / ratio).ceil() as usize + 2048;
                let mut dst = vec![0.0f32; target_out * 2];
                let mut in_p = 0usize;
                let mut out_p = 0usize;
                while out_p < target_out && in_p < in_frames {
                    let pn = 512.min(ws.available_input_space()).min(in_frames - in_p);
                    if pn > 0 { ws.push_input(&pcm, in_p, pn); in_p += pn; }
                    let pulled = ws.pull_output(&mut dst, out_p, 512.min(target_out - out_p));
                    out_p += pulled;
                    if pn == 0 && pulled == 0 { break; }
                }
                dst.truncate(out_p * 2);
                dst
            };
            write_f32_le_pcm(job["out_pcm"].as_str().unwrap(), &out);
        }
    }
}

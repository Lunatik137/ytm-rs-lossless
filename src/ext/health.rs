//! Implicit adaptive priority scoring, cooldown tracking, and pre-buffer preferences
//! for audio extensions.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, RwLock};

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub enum BufferMode {
    /// Fetch minimal lead blocks (~192 KiB) so playback begins as quickly as possible.
    FastStart,
    /// Balanced pre-buffer (~576 KiB) for fast start plus resilience to short spikes.
    #[default]
    Balanced,
    /// Deeper pre-buffer (~1.6 MiB) for flaky networks and lossless hi-res streams.
    DeepBuffer,
}

impl BufferMode {
    pub fn head_blocks(self) -> usize {
        match self {
            Self::FastStart => 2,
            Self::Balanced => 4,
            Self::DeepBuffer => 8,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::FastStart => crate::tr!("ext-buffer-fast"),
            Self::Balanced => crate::tr!("ext-buffer-balanced"),
            Self::DeepBuffer => crate::tr!("ext-buffer-deep"),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct SmartRoutingPrefs {
    pub smart_priority: bool,
    pub hedged_lookup: bool,
    pub buffer_mode: BufferMode,
    pub preload_queue: bool,
    pub allow_lossy_fallback: bool,
}

impl Default for SmartRoutingPrefs {
    fn default() -> Self {
        Self {
            smart_priority: true,
            hedged_lookup: true,
            buffer_mode: BufferMode::Balanced,
            preload_queue: true,
            allow_lossy_fallback: true,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct ExtTelemetry {
    pub ema_ms: f64,
    pub ok_count: u64,
    pub flac_count: u64,
    pub miss_count: u64,
    pub fail_count: u64,
    pub consecutive_fails: u32,
    pub cooldown_until: u64,
    pub last_outcome: String,
}

impl ExtTelemetry {
    pub fn total_calls(&self) -> u64 {
        self.flac_count + self.miss_count + self.fail_count
    }

    pub fn success_rate(&self) -> Option<f32> {
        let tot = self.total_calls();
        if tot == 0 {
            return None;
        }
        Some((self.flac_count as f32 / tot as f32).clamp(0.0, 1.0))
    }

    pub fn in_cooldown(&self, now_unix: u64) -> Option<u64> {
        (self.cooldown_until > now_unix).then(|| self.cooldown_until - now_unix)
    }
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct StoredHealth {
    prefs: SmartRoutingPrefs,
    metrics: HashMap<String, ExtTelemetry>,
}

pub struct SourceHealthTracker {
    path: PathBuf,
    prefs: RwLock<SmartRoutingPrefs>,
    metrics: RwLock<HashMap<String, ExtTelemetry>>,
    save_lock: Mutex<()>,
}

impl SourceHealthTracker {
    pub fn load(path: impl AsRef<Path>) -> Self {
        let path = path.as_ref().to_path_buf();
        let stored = std::fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<StoredHealth>(&s).ok())
            .unwrap_or_default();
        crate::stream::set_head_blocks(stored.prefs.buffer_mode.head_blocks());
        Self {
            path,
            prefs: RwLock::new(stored.prefs),
            metrics: RwLock::new(stored.metrics),
            save_lock: Mutex::new(()),
        }
    }

    pub fn prefs(&self) -> SmartRoutingPrefs {
        self.prefs.read().unwrap().clone()
    }

    pub fn set_prefs(&self, prefs: SmartRoutingPrefs) {
        crate::stream::set_head_blocks(prefs.buffer_mode.head_blocks());
        *self.prefs.write().unwrap() = prefs;
        self.persist();
    }

    pub fn record_flac_hit(&self, ext_id: &str, elapsed_ms: u64, summary: &str) {
        self.update_metric(ext_id, |m| {
            m.ok_count += 1;
            m.flac_count += 1;
            m.consecutive_fails = 0;
            m.cooldown_until = 0;
            update_ema(&mut m.ema_ms, elapsed_ms as f64);
            m.last_outcome = summary.to_owned();
        });
    }

    /// Records a valid non-lossless HQ extension fallback hit without inflating FLAC metrics.
    pub fn record_hq_hit(&self, ext_id: &str, elapsed_ms: u64, summary: &str) {
        self.update_metric(ext_id, |m| {
            m.ok_count += 1;
            m.consecutive_fails = 0;
            m.cooldown_until = 0;
            update_ema(&mut m.ema_ms, elapsed_ms as f64);
            m.last_outcome = summary.to_owned();
        });
    }

    pub fn record_miss(&self, ext_id: &str, elapsed_ms: u64, detail: &str) {
        self.update_metric(ext_id, |m| {
            m.ok_count += 1;
            m.miss_count += 1;
            m.consecutive_fails = 0;
            update_ema(&mut m.ema_ms, elapsed_ms as f64);
            m.last_outcome = detail.to_owned();
        });
    }

    pub fn record_failure(&self, ext_id: &str, elapsed_ms: u64, reason: &str, now_unix: u64) {
        self.update_metric(ext_id, |m| {
            m.fail_count += 1;
            m.consecutive_fails = m.consecutive_fails.saturating_add(1);
            update_ema(&mut m.ema_ms, elapsed_ms.max(2500) as f64);
            m.last_outcome = reason.to_owned();
            if m.consecutive_fails >= 3 {
                let shift = (m.consecutive_fails - 3).min(2);
                let secs = 20u64 << shift; // 20s -> 40s -> 80s
                m.cooldown_until = now_unix.saturating_add(secs);
            }
        });
    }

    pub fn clear_cooldown(&self, ext_id: &str) {
        self.update_metric(ext_id, |m| {
            m.consecutive_fails = 0;
            m.cooldown_until = 0;
        });
    }

    pub fn all_telemetry(&self) -> HashMap<String, ExtTelemetry> {
        self.metrics.read().unwrap().clone()
    }

    /// Higher score sorts earlier. When `smart_priority` is off, strictly preserves manual rank.
    pub fn rank_candidates<T>(&self, candidates: Vec<(String, usize, T)>, now_unix: u64) -> Vec<(String, T)> {
        let smart = self.prefs.read().unwrap().smart_priority;
        if !smart {
            let mut plain = candidates;
            plain.sort_by_key(|(_, manual_rank, _)| *manual_rank);
            return plain.into_iter().map(|(id, _, item)| (id, item)).collect();
        }
        let guard = self.metrics.read().unwrap();
        let mut scored: Vec<(f64, usize, String, T)> = candidates
            .into_iter()
            .map(|(id, manual_rank, item)| {
                let s = compute_score(guard.get(&id), manual_rank, now_unix);
                (s, manual_rank, id, item)
            })
            .collect();
        scored.sort_by(|a, b| {
            b.0.total_cmp(&a.0)
                .then_with(|| a.1.cmp(&b.1))
        });
        scored.into_iter().map(|(_, _, id, item)| (id, item)).collect()
    }

    fn update_metric(&self, ext_id: &str, f: impl FnOnce(&mut ExtTelemetry)) {
        {
            let mut guard = self.metrics.write().unwrap();
            let entry = guard.entry(ext_id.to_owned()).or_default();
            f(entry);
        }
        self.persist();
    }

    fn persist(&self) {
        let _guard = self.save_lock.lock().unwrap();
        let snapshot = StoredHealth {
            prefs: self.prefs.read().unwrap().clone(),
            metrics: self.metrics.read().unwrap().clone(),
        };
        if let Ok(json) = serde_json::to_string_pretty(&snapshot) {
            let tmp = self.path.with_extension("json.tmp");
            if std::fs::write(&tmp, &json).is_ok() {
                if std::fs::rename(&tmp, &self.path).is_err() {
                    let _ = std::fs::write(&self.path, json);
                }
            } else {
                let _ = std::fs::write(&self.path, json);
            }
        }
    }
}

fn update_ema(ema: &mut f64, sample_ms: f64) {
    let clamped = sample_ms.clamp(20.0, 20_000.0);
    if *ema <= 1.0 {
        *ema = clamped;
    } else {
        *ema = *ema * 0.65 + clamped * 0.35;
    }
}

fn compute_score(metric: Option<&ExtTelemetry>, manual_rank: usize, now_unix: u64) -> f64 {
    // Manual priority keeps gentle sway for untouched / closely tied extensions.
    let manual_bias = -(manual_rank as f64) * 8.0;
    let Some(m) = metric else {
        return 60.0 + manual_bias;
    };
    let total = m.total_calls();
    if total == 0 {
        return 60.0 + manual_bias;
    }
    if m.cooldown_until > now_unix {
        return -500.0 + manual_bias - (m.consecutive_fails as f64 * 25.0);
    }
    let reliability = (m.ok_count as f64 / (m.ok_count + m.fail_count).max(1) as f64) * 75.0;
    let flac_bonus = (m.flac_count as f64 / total as f64) * 65.0;
    let latency_penalty = if m.ema_ms > 0.0 {
        (m.ema_ms / 140.0).min(55.0)
    } else {
        10.0
    };
    let streak_penalty = (m.consecutive_fails as f64) * 28.0;
    reliability + flac_bonus + manual_bias - latency_penalty - streak_penalty
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adaptive_ranking_promotes_fast_reliable_source_and_cooldowns_broken_one() {
        let p = std::env::temp_dir().join(format!("ytm-ext-health-test-{}.json", std::process::id()));
        let _ = std::fs::remove_file(&p);
        let tracker = SourceHealthTracker::load(&p);
        let now = 1_700_000_000u64;

        // First ext is slow and failing 3 times -> cooldown; second ext is fast FLAC hit.
        for _ in 0..3 {
            tracker.record_failure("slow.broken", 7000, "timeout", now);
        }
        tracker.record_flac_hit("fast.flac", 320, "FLAC 24/96");
        tracker.record_miss("mid.miss", 900, "no match");

        let ranked = tracker.rank_candidates(
            vec![
                ("slow.broken".into(), 0, ()),
                ("mid.miss".into(), 1, ()),
                ("fast.flac".into(), 2, ()),
            ],
            now + 5,
        );
        let ids: Vec<String> = ranked.into_iter().map(|(id, _)| id).collect();
        assert_eq!(ids, vec!["fast.flac", "mid.miss", "slow.broken"]);

        // Disabling smart_priority restores exact manual ranking.
        let mut prefs = tracker.prefs();
        prefs.smart_priority = false;
        tracker.set_prefs(prefs);
        let manual = tracker.rank_candidates(
            vec![
                ("slow.broken".into(), 0, ()),
                ("mid.miss".into(), 1, ()),
                ("fast.flac".into(), 2, ()),
            ],
            now + 5,
        );
        let manual_ids: Vec<String> = manual.into_iter().map(|(id, _)| id).collect();
        assert_eq!(manual_ids, vec!["slow.broken", "mid.miss", "fast.flac"]);

        let _ = std::fs::remove_file(&p);
        let _ = std::fs::remove_file(p.with_extension("json.tmp"));
    }
}

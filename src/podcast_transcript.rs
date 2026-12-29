//! Multi-source Spotify Podcast transcript waterfall (Spotify read-along + Pathfinder CDN,
//! Spotify CDN `.srt` + iTunes/RSS `<podcast:transcript>`, Whipscribe, PodScripts, YouTube Captions),
//! disk cache (20 MB / 30 days), quality gap-bridging, DAI alignment (bigram-seeded banded DP),
//! and sanitized 17-column PodcastAudit CSV export.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use unicode_normalization::UnicodeNormalization;

use crate::podcast::{SpotifyPodcastEpisode, fetch_rss_feed_url, spotify_entity_id};

const DISK_LIMIT_BYTES: u64 = 20_000_000;
const DISK_EXPIRY_SECS: u64 = 30 * 86_400;
const OFFSETS_FILE: &str = "podcast_transcript_offsets.json";

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptWord {
    pub start_ms: i64,
    pub dur_ms: i64,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PodcastPreviewCue {
    pub start: f64,
    pub end: f64,
    pub text: String,
    #[serde(default)]
    pub timed_words: Vec<TranscriptWord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_is_estimated: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_is_estimated: Option<bool>,
}

impl PodcastPreviewCue {
    pub fn spoken_count(&self, time: f64, word_count: usize) -> usize {
        if word_count == 0 || !time.is_finite() || time < self.start || self.end <= self.start {
            return 0;
        }
        if self.timed_words.len() == word_count {
            return self.timed_words.iter().take_while(|w| (w.start_ms as f64) <= time * 1000.0).count();
        }
        let progress = ((time - self.start) / (self.end - self.start)).clamp(0.0, 1.0);
        (1 + (progress * word_count as f64) as usize).min(word_count)
    }

    pub fn preview_at(time: f64, cues: &[Self]) -> Option<&Self> {
        if let Some(first) = cues.first()
            && time >= 0.0
            && time < first.start
            && first.start <= 0.5
        {
            return Some(first);
        }
        Self::active_at(time, cues)
    }

    pub fn active_at(time: f64, cues: &[Self]) -> Option<&Self> {
        cues.iter().rev().find(|c| c.start <= time && time < c.end)
    }

    /// Sliding 6-word karaoke caption window for feed auto-preview & Shorts overlays.
    pub fn sliding_window(&self, time: f64) -> (String, String) {
        let words: Vec<&str> = self.text.split_whitespace().collect();
        if words.is_empty() {
            return (String::new(), String::new());
        }
        let spoken = self.spoken_count(time, words.len());
        let window_start = spoken.saturating_sub(3).min(words.len().saturating_sub(6));
        let window_end = (window_start + 6).min(words.len());
        let done_end = spoken.clamp(window_start, window_end);
        (words[window_start..done_end].join(" "), words[done_end..window_end].join(" "))
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptBundle {
    pub source: String,
    pub cues: Vec<PodcastPreviewCue>,
    pub paragraphs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_url: Option<String>,
    #[serde(default)]
    pub has_unverified_sources: bool,
}

// ------------------------------------------------------------------ Parsers (JSON / VTT / SRT)

fn parse_timestamp_sec(raw: &str) -> Option<f64> {
    let clean = raw.trim().replace(',', ".");
    let parts: Vec<&str> = clean.split(':').collect();
    match parts.as_slice() {
        [s] => s.parse::<f64>().ok(),
        [m, s] => Some(m.parse::<f64>().ok()? * 60.0 + s.parse::<f64>().ok()?),
        [h, m, s] => Some(h.parse::<f64>().ok()? * 3600.0 + m.parse::<f64>().ok()? * 60.0 + s.parse::<f64>().ok()?),
        _ => None,
    }
    .filter(|v| v.is_finite() && *v >= 0.0)
}

pub fn parse_vtt_or_srt(raw: &str, duration_ms: i64, mark_estimated: bool) -> Vec<PodcastPreviewCue> {
    let mut cues: Vec<PodcastPreviewCue> = Vec::new();
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    for block in normalized.split("\n\n") {
        let lines: Vec<&str> = block.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
        let Some(time_idx) = lines.iter().position(|l| l.contains("-->")) else { continue };
        let Some((lhs, rhs)) = lines[time_idx].split_once("-->") else { continue };
        let Some(start) = parse_timestamp_sec(lhs) else { continue };
        let end_tok = rhs.split_whitespace().next().unwrap_or_default();
        let Some(end) = parse_timestamp_sec(end_tok) else { continue };
        if end <= start {
            continue;
        }
        let text = strip_html_tags(&lines[time_idx + 1..].join(" ")).trim().to_owned();
        if text.is_empty() {
            continue;
        }
        cues.push(PodcastPreviewCue {
            start,
            end,
            text,
            timed_words: Vec::new(),
            start_is_estimated: mark_estimated.then_some(false),
            end_is_estimated: mark_estimated.then_some(false),
        });
    }
    if duration_ms > 0
        && let Some(last) = cues.last_mut()
    {
        let dur_s = duration_ms as f64 / 1000.0;
        if last.end > dur_s + 30.0 {
            last.end = dur_s;
        }
    }
    cues
}

pub fn parse_spotify_transcript_bytes(data: &[u8], duration_ms: i64, mark_estimated: bool) -> Vec<PodcastPreviewCue> {
    let text = String::from_utf8_lossy(data);
    if let Ok(root) = serde_json::from_str::<Value>(&text) {
        let payload = root.get("data").filter(|d| d.is_object()).unwrap_or(&root);
        let obj = payload.get("transcript").filter(|d| d.is_object()).unwrap_or(payload);
        let mut cues: Vec<PodcastPreviewCue> = Vec::new();
        if let Some(segs) = obj.get("segments").and_then(Value::as_array) {
            for seg in segs {
                let start = seg
                    .get("startMs")
                    .or_else(|| seg.get("startTimeMs"))
                    .or_else(|| seg.get("start_ms"))
                    .and_then(|v| v.as_f64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
                    .map(|ms| ms / 1000.0)
                    .or_else(|| seg.get("startTime").or_else(|| seg.get("start")).and_then(Value::as_f64));
                let end = seg
                    .get("endMs")
                    .or_else(|| seg.get("endTimeMs"))
                    .or_else(|| seg.get("end_ms"))
                    .and_then(|v| v.as_f64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
                    .map(|ms| ms / 1000.0)
                    .or_else(|| seg.get("endTime").or_else(|| seg.get("end")).and_then(Value::as_f64));
                let body = seg.get("body").or_else(|| seg.get("text")).and_then(Value::as_str).unwrap_or_default().trim();
                if let Some(s) = start
                    && s.is_finite()
                    && s >= 0.0
                    && !body.is_empty()
                {
                    let e = end.filter(|e| e.is_finite() && *e > s).unwrap_or(s + 3.0);
                    cues.push(PodcastPreviewCue {
                        start: s,
                        end: e,
                        text: body.to_owned(),
                        timed_words: Vec::new(),
                        start_is_estimated: mark_estimated.then_some(false),
                        end_is_estimated: mark_estimated.then_some(end.is_none()),
                    });
                }
            }
        }
        if cues.is_empty() {
            let sections = obj
                .get("section")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .chain(obj.get("sections").and_then(Value::as_array).into_iter().flatten());
            let mut raw = Vec::new();
            for sec in sections {
                let text_obj = sec.get("text");
                let sentence = text_obj.and_then(|t| t.get("sentence")).or_else(|| sec.get("sentence"));
                let section_start = sec.get("startMs").or_else(|| sec.get("startTimeMs")).or_else(|| sec.get("start_ms"))
                    .and_then(|v| v.as_i64().or_else(|| v.as_str()?.parse().ok()));
                let start_ms = sentence
                    .and_then(|s| s.get("startMs").or_else(|| s.get("startTimeMs")).or_else(|| s.get("start_ms")))
                    .and_then(|v| v.as_i64().or_else(|| v.as_str()?.parse().ok()))
                    .filter(|ms| *ms != 0 || section_start.is_none()).or(section_start);
                let end_ms = sentence
                    .and_then(|s| s.get("endMs").or_else(|| s.get("endTimeMs")).or_else(|| s.get("end_ms")))
                    .or_else(|| sec.get("endMs").or_else(|| sec.get("endTimeMs")).or_else(|| sec.get("end_ms")))
                    .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));
                let line_txt = sentence
                    .and_then(|s| s.get("text"))
                    .or_else(|| text_obj.and_then(|t| t.get("text")))
                    .or_else(|| sec.get("text"))
                    .or_else(|| sec.pointer("/title/text"))
                    .or_else(|| sec.pointer("/fallback/text"))
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .trim();
                if let Some(sm) = start_ms
                    && sm >= 0
                    && !line_txt.is_empty()
                {
                    raw.push((sm as f64 / 1000.0, end_ms.map(|e| e as f64 / 1000.0), line_txt.to_owned()));
                }
            }
            for i in 0..raw.len() {
                let (s, e_opt, ref txt) = raw[i];
                let next_s = raw.get(i + 1).map(|r| r.0);
                let dur_s = if duration_ms > 0 { duration_ms as f64 / 1000.0 } else { s + 3.5 };
                let e = e_opt.filter(|e| *e > s).or_else(|| next_s.filter(|ns| *ns > s)).unwrap_or(dur_s.max(s + 0.5));
                cues.push(PodcastPreviewCue {
                    start: s,
                    end: e,
                    text: txt.clone(),
                    timed_words: Vec::new(),
                    start_is_estimated: mark_estimated.then_some(false),
                    end_is_estimated: mark_estimated.then_some(e_opt.is_none()),
                });
            }
        }
        if !cues.is_empty() {
            return cues;
        }
    }
    if text.contains("-->") {
        return parse_vtt_or_srt(&text, duration_ms, mark_estimated);
    }
    Vec::new()
}

fn collect_transcript_urls(value: &Value, out: &mut Vec<String>) {
    match value {
        Value::String(s) => {
            if s.starts_with("https://")
                && (s.contains("transcript") || s.ends_with(".vtt") || s.ends_with(".srt") || s.contains("spotifycdn.com"))
                && !out.contains(s)
            {
                out.push(s.clone());
            }
        }
        Value::Array(arr) => {
            for v in arr {
                collect_transcript_urls(v, out);
            }
        }
        Value::Object(map) => {
            for (k, v) in map {
                if k.to_ascii_lowercase().contains("transcript") || k.to_ascii_lowercase().contains("cdnurl") {
                    collect_transcript_urls(v, out);
                } else {
                    collect_transcript_urls(v, out);
                }
            }
        }
        _ => {}
    }
}

fn slug(name: &str, limit: usize) -> String {
    let folded: String = name
        .to_lowercase()
        .replace('đ', "d")
        .nfd()
        .filter(|c| !('\u{0300}'..='\u{036f}').contains(c))
        .collect();
    let mut result = String::new();
    for word in folded.split(|c: char| !c.is_ascii_alphanumeric()).filter(|w| !w.is_empty()) {
        let next_len = if result.is_empty() { word.len() } else { result.len() + 1 + word.len() };
        if next_len > limit {
            break;
        }
        if !result.is_empty() {
            result.push('-');
        }
        result.push_str(word);
    }
    result
}

fn strip_html_tags(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut in_tag = false;
    for ch in input.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    out.replace("&#39;", "'")
        .replace("&quot;", "\"")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

// ------------------------------------------------------------------ Quality & Gap Bridging

pub fn transcript_coverage(cues: &[PodcastPreviewCue], duration_ms: i64) -> f64 {
    if cues.is_empty() || duration_ms <= 0 {
        return 0.0;
    }
    let dur = duration_ms as f64 / 1000.0;
    let covered: f64 = cues
        .iter()
        .map(|c| {
            let words = c.text.split_whitespace().count().max(1) as f64;
            let cap = (words * 1.3).max(5.0);
            (c.end - c.start).clamp(0.0, cap)
        })
        .sum();
    (covered / dur).clamp(0.0, 1.0)
}

pub fn needs_recovery(cues: &[PodcastPreviewCue], duration_ms: i64) -> bool {
    if cues.is_empty() {
        return true;
    }
    if duration_ms <= 0 {
        return false;
    }
    let dur = duration_ms as f64 / 1000.0;
    if cues.first().is_some_and(|c| c.start >= 15.0) || cues.last().is_some_and(|c| dur - c.end >= 15.0) {
        return true;
    }
    if cues.windows(2).any(|w| w[1].start - w[0].end >= 8.0) {
        return true;
    }
    transcript_coverage(cues, duration_ms) < 0.80
}

pub fn choose_better_transcript(orig: &[PodcastPreviewCue], alt: &[PodcastPreviewCue], duration_ms: i64) -> bool {
    if alt.is_empty() {
        return false;
    }
    if orig.is_empty() {
        return true;
    }
    let cov_o = transcript_coverage(orig, duration_ms);
    let cov_a = transcript_coverage(alt, duration_ms);
    cov_a > cov_o + 0.15 || (alt.len() > orig.len() && cov_a >= cov_o)
}

// ------------------------------------------------------------------ DAI Alignment (exact iOS algorithm)

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct AlignmentPoint {
    pub position: f64,
    pub offset: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ramp: Option<f64>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptAlignment {
    #[serde(default)]
    pub points: Vec<AlignmentPoint>,
    #[serde(default)]
    pub manual_ms: i64,
}

impl TranscriptAlignment {
    pub fn record(&mut self, position: f64, offset: f64) {
        if !position.is_finite() || position < 0.0 || !offset.is_finite() {
            return;
        }
        self.points.retain(|p| (p.position - position).abs() >= 4.0);
        self.points.push(AlignmentPoint { position, offset, previous: None, ramp: None });
        self.points.sort_by(|a, b| a.position.total_cmp(&b.position));
        if self.points.len() > 512 {
            self.points.remove(0);
        }
    }

    pub fn transition(&mut self, position: f64, to_offset: f64) {
        let previous = self.offset_at(position);
        if (previous - to_offset).abs() < 0.3 {
            return;
        }
        self.points.retain(|p| (p.position - position).abs() > 1e-6);
        self.points.push(AlignmentPoint {
            position,
            offset: to_offset,
            previous: Some(previous),
            ramp: Some(((to_offset - previous).abs() * 2.0).max(2.0)),
        });
        self.points.sort_by(|a, b| a.position.total_cmp(&b.position));
        if self.points.len() > 512 {
            self.points.remove(0);
        }
    }

    pub fn compensate(&mut self, gap_start: f64, gap_end: f64, confirmed_shift: f64) -> bool {
        let len = gap_end - gap_start;
        let before = self.offset_at(gap_start);
        if len <= 3.0 || (before - len - confirmed_shift).abs() >= 1.0 {
            return false;
        }
        if self.points.iter().any(|p| p.position >= gap_start && p.position < gap_end) {
            return false;
        }
        self.points.push(AlignmentPoint { position: gap_start, offset: before - len, previous: Some(before), ramp: Some(len) });
        self.points.sort_by(|a, b| a.position.total_cmp(&b.position));
        true
    }

    pub fn offset_at(&self, position: f64) -> f64 {
        let Some(p) = self.points.iter().rev().find(|p| p.position <= position) else {
            return 0.0;
        };
        match (p.previous, p.ramp) {
            (Some(from), Some(ramp)) if ramp > 0.0 => {
                from + (p.offset - from) * ((position - p.position) / ramp).clamp(0.0, 1.0)
            }
            _ => p.offset,
        }
    }

    pub fn corrected_time(&self, position: f64) -> f64 {
        (position + self.offset_at(position) + self.manual_ms as f64 / 1000.0).max(0.0)
    }

    pub fn seek_time(&self, target_time: f64, from_pos: f64) -> f64 {
        let target = target_time - self.manual_ms as f64 / 1000.0;
        let mut best = (target - self.offset_at(from_pos)).max(0.0);
        let mut best_err = (best + self.offset_at(best) - target).abs();
        let mut candidates = Vec::new();
        for i in 0..=self.points.len() {
            let p = if i == 0 {
                AlignmentPoint { position: 0.0, offset: 0.0, previous: None, ramp: None }
            } else {
                self.points[i - 1].clone()
            };
            let limit = self.points.get(i).map_or(f64::INFINITY, |n| n.position);
            if let (Some(from), Some(ramp)) = (p.previous, p.ramp)
                && p.offset - from > -ramp
            {
                let elapsed = (target - p.position - from) / (1.0 + (p.offset - from) / ramp);
                if elapsed >= 0.0 && elapsed < ramp && p.position + elapsed < limit {
                    candidates.push(p.position + elapsed);
                }
            }
            let t = target - p.offset;
            if t >= p.position + p.ramp.unwrap_or(0.0) && t < limit {
                candidates.push(t);
            }
            let boundary = (p.position + p.previous.unwrap_or(p.offset) - target).abs();
            if boundary < best_err {
                best_err = boundary;
                best = p.position;
            }
        }
        candidates
            .into_iter()
            .min_by(|a, b| (a - from_pos).abs().total_cmp(&(b - from_pos).abs()))
            .unwrap_or(best)
    }

    /// Bigram-seeded banded DP alignment returning the median shift (in seconds) if unambiguous.
    pub fn match_sample(cues: &[PodcastPreviewCue], sample: &[PodcastPreviewCue], sample_start: f64) -> Option<f64> {
        let flatten = |src: &[PodcastPreviewCue]| -> Vec<(String, f64)> {
            let mut out = Vec::new();
            for c in src {
                let words: Vec<String> = c
                    .text
                    .to_lowercase()
                    .split(|ch: char| !ch.is_alphanumeric())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect();
                let n = words.len().max(1) as f64;
                for (i, w) in words.into_iter().enumerate() {
                    out.push((w, c.start + (c.end - c.start) * (i as f64 / n)));
                }
            }
            out
        };
        let heard: Vec<_> = flatten(sample).into_iter().take(48).collect();
        let unique_heard: HashSet<&str> = heard.iter().map(|(w, _)| w.as_str()).collect();
        if heard.len() < 6 || unique_heard.len() < 4 {
            return None;
        }
        let full = flatten(cues);
        if full.len() < 6 {
            return None;
        }
        let mut pairs: HashMap<String, Vec<usize>> = HashMap::new();
        for j in 1..heard.len() {
            pairs.entry(format!("{} {}", heard[j - 1].0, heard[j].0)).or_default().push(j);
        }
        let mut votes: HashMap<isize, usize> = HashMap::new();
        for i in 1..full.len() {
            let key = format!("{} {}", full[i - 1].0, full[i].0);
            if let Some(js) = pairs.get(&key) {
                for &j in js {
                    *votes.entry(i as isize - j as isize).or_insert(0) += 1;
                }
            }
        }
        let min_votes = (heard.len() / 6).max(2);
        let seeds: Vec<isize> = votes.into_iter().filter(|&(_, v)| v >= min_votes).map(|(k, _)| k).collect();
        if seeds.is_empty() || seeds.len() > 256 {
            return None;
        }
        let band: isize = 3;
        let width = (band * 2 + 1) as usize;
        let n = heard.len();
        let min_matches = 6.max((n * 7).div_ceil(10));
        let mut scores: Vec<(usize, f64, isize)> = Vec::new();
        for base in seeds {
            let mut dp = vec![vec![0usize; width]; n];
            let mut shifts = Vec::new();
            for j in 0..n {
                for k in 0..width {
                    let i = base + j as isize + (k as isize - band);
                    if i < 0 || i as usize >= full.len() {
                        continue;
                    }
                    let eq = full[i as usize].0 == heard[j].0;
                    let mut best_v = if eq { 1 } else { 0 };
                    if j > 0 {
                        let prev = dp[j - 1][k];
                        best_v = best_v.max(prev + usize::from(eq));
                        if k + 1 < width {
                            best_v = best_v.max(dp[j - 1][k + 1]);
                        }
                    }
                    if k > 0 {
                        best_v = best_v.max(dp[j][k - 1]);
                    }
                    dp[j][k] = best_v;
                    if eq {
                        shifts.push(full[i as usize].1 - heard[j].1 - sample_start);
                    }
                }
            }
            let best = dp[n - 1].iter().copied().max().unwrap_or(0);
            if best >= min_matches && !shifts.is_empty() {
                shifts.sort_by(f64::total_cmp);
                let median = shifts[shifts.len() / 2];
                let agree = shifts.iter().filter(|&&s| (s - median).abs() <= 1.8).count();
                if agree * 4 >= shifts.len() * 3 {
                    scores.push((best, median, base));
                }
            }
        }
        scores.sort_by(|a, b| b.0.cmp(&a.0));
        let &(top_score, top_shift, top_base) = scores.first()?;
        if scores.iter().skip(1).any(|&(s, sh, b)| s + 1 >= top_score && ((sh - top_shift).abs() > 2.0 || (b - top_base).abs() > 4)) {
            return None;
        }
        Some(if top_shift.abs() < 0.3 { 0.0 } else { top_shift })
    }

    pub fn load_map(data_dir: &Path) -> HashMap<String, Self> {
        std::fs::read(data_dir.join(OFFSETS_FILE))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    pub fn save_map(data_dir: &Path, map: &HashMap<String, Self>) {
        let path = data_dir.join(OFFSETS_FILE);
        let tmp = path.with_extension("json.tmp");
        if let Ok(bytes) = serde_json::to_vec(map) {
            let _ = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, &path));
        }
    }
}

// ------------------------------------------------------------------ Disk Cache (20 MB / 30d)

pub struct PodcastTranscriptDisk {
    dir: PathBuf,
}

impl PodcastTranscriptDisk {
    pub fn new(data_dir: &Path) -> Self {
        Self { dir: data_dir.join("podcast_transcripts") }
    }

    fn key_path(&self, episode_id: &str, duration_ms: i64) -> PathBuf {
        let mut h = Sha256::new();
        h.update(format!("full|{episode_id}|{duration_ms}").as_bytes());
        let hex = format!("{:x}", h.finalize());
        self.dir.join(format!("{}.json", &hex[..32]))
    }

    pub fn read(&self, episode_id: &str, duration_ms: i64) -> Option<TranscriptBundle> {
        let path = self.key_path(episode_id, duration_ms);
        let meta = std::fs::metadata(&path).ok()?;
        let age = meta.modified().ok().and_then(|t| t.elapsed().ok()).map_or(u64::MAX, |d| d.as_secs());
        if age > DISK_EXPIRY_SECS || meta.len() > DISK_LIMIT_BYTES {
            let _ = std::fs::remove_file(&path);
            return None;
        }
        let bundle: TranscriptBundle = serde_json::from_slice(&std::fs::read(&path).ok()?).ok()?;
        (!bundle.cues.is_empty() || !bundle.paragraphs.is_empty()).then_some(bundle)
    }

    pub fn save(&self, episode_id: &str, duration_ms: i64, bundle: &TranscriptBundle) {
        if bundle.cues.is_empty() && bundle.paragraphs.is_empty() {
            return;
        }
        let _ = std::fs::create_dir_all(&self.dir);
        let path = self.key_path(episode_id, duration_ms);
        let tmp = path.with_extension("json.tmp");
        if let Ok(bytes) = serde_json::to_vec(bundle)
            && (bytes.len() as u64) <= DISK_LIMIT_BYTES
        {
            let _ = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, &path));
            self.prune();
        }
    }

    fn prune(&self) {
        let Ok(entries) = std::fs::read_dir(&self.dir) else { return };
        let mut files: Vec<_> = entries
            .flatten()
            .filter_map(|e| {
                let m = e.metadata().ok()?;
                Some((m.modified().ok()?, m.len(), e.path()))
            })
            .collect();
        files.sort_by(|a, b| b.0.cmp(&a.0));
        let mut total = 0u64;
        for (mod_time, size, path) in files {
            let expired = mod_time.elapsed().ok().is_some_and(|d| d.as_secs() > DISK_EXPIRY_SECS);
            if expired || total + size > DISK_LIMIT_BYTES {
                let _ = std::fs::remove_file(path);
            } else {
                total += size;
            }
        }
    }
}

// ------------------------------------------------------------------ 5-Source Waterfall

pub async fn fetch_whipscribe(http: &reqwest::Client, episode: &SpotifyPodcastEpisode) -> Option<TranscriptBundle> {
    let show = episode.show.as_ref()?;
    if episode.release_date.len() < 10 {
        return None;
    }
    let s = slug(&show.title, 80);
    let t = slug(&episode.title, 80);
    if s.is_empty() || t.is_empty() {
        return None;
    }
    let url = format!("https://podcasts.whipscribe.com/{s}/{t}");
    let resp = http.get(&url).timeout(Duration::from_secs(10)).send().await.ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let html = resp.text().await.ok()?;
    if !html.contains(&episode.release_date[..10]) {
        return None;
    }
    let mut rows = Vec::new();
    let mut rest = html.as_str();
    while let Some(pos) = rest.find("data-sec=\"") {
        let after = &rest[pos + 10..];
        let Some(q) = after.find('"') else { break };
        let sec = after[..q].parse::<f64>().ok();
        let Some(p_end) = after[q..].find("</p>") else { break };
        let body = &after[q..q + p_end];
        if let Some(s) = sec
            && let Some(a_end) = body.find("</a>")
        {
            let txt = strip_html_tags(&body[a_end + 4..]).trim().to_owned();
            if !txt.is_empty() {
                rows.push((s, txt));
            }
        }
        rest = &after[q + p_end + 4..];
    }
    if rows.is_empty() {
        return None;
    }
    let dur_s = if episode.duration_ms > 0 { episode.duration_ms as f64 / 1000.0 } else { rows.last().unwrap().0 + 5.0 };
    let mut cues = Vec::with_capacity(rows.len());
    for i in 0..rows.len() {
        let (start, ref text) = rows[i];
        let end = rows.get(i + 1).map(|r| r.0).filter(|&e| e > start).unwrap_or(dur_s.max(start + 1.0));
        cues.push(PodcastPreviewCue { start, end, text: text.clone(), timed_words: Vec::new(), start_is_estimated: Some(false), end_is_estimated: Some(true) });
    }
    Some(TranscriptBundle { source: "Whipscribe".to_owned(), cues, paragraphs: Vec::new(), audio_url: None, has_unverified_sources: false })
}

pub async fn fetch_podscripts(http: &reqwest::Client, episode: &SpotifyPodcastEpisode) -> Option<TranscriptBundle> {
    let show = episode.show.as_ref()?;
    if episode.release_date.len() < 10 {
        return None;
    }
    let s = slug(&show.title, 200);
    let t = slug(&episode.title, 300);
    if s.is_empty() || t.is_empty() {
        return None;
    }
    let url = format!("https://podscripts.co/podcasts/{s}/{t}");
    let resp = http.get(&url).timeout(Duration::from_secs(10)).send().await.ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let html = resp.text().await.ok()?;
    let marker = "window.__EPISODE__ = ";
    let start = html.find(marker)? + marker.len();
    let end = html[start..].find("</script>")? + start;
    let raw_json = html[start..end].trim().trim_end_matches(';');
    let root: Value = serde_json::from_str(raw_json).ok()?;
    let rel = root.pointer("/episode/release_date").and_then(Value::as_str).unwrap_or_default();
    if !rel.starts_with(&episode.release_date[..10]) {
        return None;
    }
    let mut cues = Vec::new();
    for seg in root.get("segments").and_then(Value::as_array).into_iter().flatten() {
        let (Some(s), Some(e)) = (seg.get("currTime").and_then(Value::as_f64), seg.get("endTime").and_then(Value::as_f64)) else { continue };
        let txt = seg.get("text").and_then(Value::as_str).unwrap_or_default().trim();
        if e > s && !txt.is_empty() {
            cues.push(PodcastPreviewCue { start: s, end: e, text: txt.to_owned(), timed_words: Vec::new(), start_is_estimated: Some(false), end_is_estimated: Some(false) });
        }
    }
    if cues.is_empty() {
        return None;
    }
    let dur_s = episode.duration_ms as f64 / 1000.0;
    let exact = dur_s > 0.0 && cues.last().is_some_and(|l| (l.end - dur_s).abs() <= (dur_s * 0.015).max(2.0));
    if exact {
        Some(TranscriptBundle { source: "PodScripts".to_owned(), cues, paragraphs: Vec::new(), audio_url: None, has_unverified_sources: false })
    } else {
        Some(TranscriptBundle { source: "PodScripts".to_owned(), cues: Vec::new(), paragraphs: cues.into_iter().map(|c| c.text).collect(), audio_url: None, has_unverified_sources: false })
    }
}

pub async fn fetch_publisher_or_cdn(http: &reqwest::Client, episode: &SpotifyPodcastEpisode) -> Option<TranscriptBundle> {
    if let Some(show) = &episode.show
        && let (Some(sid), Some(eid)) = (spotify_entity_id(&show.id, "show"), spotify_entity_id(&episode.id, "episode"))
    {
        let cdn = format!("https://transcript-files.spotifycdn.com/{sid}/{eid}/transcript.srt");
        if let Ok(resp) = http.get(&cdn).timeout(Duration::from_secs(8)).send().await
            && resp.status().is_success()
            && let Ok(bytes) = resp.bytes().await
        {
            let cues = parse_spotify_transcript_bytes(&bytes, episode.duration_ms, false);
            if !cues.is_empty() {
                return Some(TranscriptBundle { source: "Spotify CDN".to_owned(), cues, paragraphs: Vec::new(), audio_url: None, has_unverified_sources: false });
            }
        }
    }
    let show = episode.show.as_ref()?;
    let feed_url = fetch_rss_feed_url(http, show).await?;
    let xml = http.get(&feed_url).timeout(Duration::from_secs(8)).send().await.ok()?.text().await.ok()?;
    let doc = roxmltree::Document::parse(&xml).ok()?;
    let norm = |s: &str| s.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect::<String>();
    let want_title = norm(&episode.title);
    let mut audio_url = None;
    let mut transcript_links = Vec::new();
    for item in doc.descendants().filter(|n| n.has_tag_name("item")) {
        let title = item.children().find(|c| c.has_tag_name("title")).and_then(|c| c.text()).unwrap_or_default();
        if norm(title) != want_title {
            continue;
        }
        audio_url = item
            .children()
            .find(|c| c.has_tag_name("enclosure") && c.attribute("type").is_some_and(|t| t.starts_with("audio/")))
            .and_then(|c| c.attribute("url"))
            .filter(|u| u.starts_with("https://"))
            .map(str::to_owned);
        for tr in item.children().filter(|c| c.tag_name().name() == "transcript") {
            if let Some(u) = tr.attribute("url").filter(|u| u.starts_with("https://")) {
                transcript_links.push(u.to_owned());
            }
        }
        break;
    }
    for link in transcript_links.into_iter().take(3) {
        if let Ok(resp) = http.get(&link).timeout(Duration::from_secs(8)).send().await
            && resp.status().is_success()
            && let Ok(bytes) = resp.bytes().await
        {
            let cues = parse_spotify_transcript_bytes(&bytes, episode.duration_ms, false);
            if !cues.is_empty() {
                return Some(TranscriptBundle { source: "Publisher RSS".to_owned(), cues, paragraphs: Vec::new(), audio_url, has_unverified_sources: false });
            }
        }
    }
    audio_url.map(|audio| TranscriptBundle { source: "RSS Audio".to_owned(), cues: Vec::new(), paragraphs: Vec::new(), audio_url: Some(audio), has_unverified_sources: true })
}

pub async fn fetch_spotify_official_transcript(
    http: &reqwest::Client,
    spotify: &crate::spotify::SpotifyService,
    episode: &SpotifyPodcastEpisode,
) -> Option<TranscriptBundle> {
    let id = spotify_entity_id(&episode.id, "episode")?;
    let urls = [
        format!("https://spclient.wg.spotify.com/transcript-read-along/v2/episode/{id}?format=json"),
        format!("https://spclient.wg.spotify.com/transcript-read-along/v2/episode/{id}"),
    ];
    for url in urls {
        if let Ok(Some(data)) = spotify.raw_spclient_get(&url).await {
            let cues = parse_spotify_transcript_bytes(&data, episode.duration_ms, false);
            if !cues.is_empty() {
                return Some(TranscriptBundle { source: "Spotify".to_owned(), cues, paragraphs: Vec::new(), audio_url: None, has_unverified_sources: false });
            }
            if let Ok(val) = serde_json::from_slice::<Value>(&data) {
                let mut nested = Vec::new();
                collect_transcript_urls(&val, &mut nested);
                for nu in nested.into_iter().take(4) {
                    if let Ok(resp) = http.get(&nu).timeout(Duration::from_secs(8)).send().await
                        && resp.status().is_success()
                        && let Ok(nb) = resp.bytes().await
                    {
                        let cues = parse_spotify_transcript_bytes(&nb, episode.duration_ms, false);
                        if !cues.is_empty() {
                            return Some(TranscriptBundle { source: "Spotify".to_owned(), cues, paragraphs: Vec::new(), audio_url: None, has_unverified_sources: false });
                        }
                    }
                }
            }
        }
    }
    if let Ok(Some(pf)) = spotify.pathfinder_call("getEpisodeOrChapter", serde_json::json!({ "uri": format!("spotify:episode:{id}") })).await {
        let mut nested = Vec::new();
        collect_transcript_urls(&pf, &mut nested);
        for nu in nested.into_iter().take(4) {
            if let Ok(resp) = http.get(&nu).timeout(Duration::from_secs(8)).send().await
                && resp.status().is_success()
                && let Ok(nb) = resp.bytes().await
            {
                let cues = parse_spotify_transcript_bytes(&nb, episode.duration_ms, false);
                if !cues.is_empty() {
                    return Some(TranscriptBundle { source: "Spotify CDN".to_owned(), cues, paragraphs: Vec::new(), audio_url: None, has_unverified_sources: false });
                }
            }
        }
    }
    None
}

pub async fn search_youtube_episode_ids(
    http: &reqwest::Client,
    episode: &SpotifyPodcastEpisode,
) -> Vec<String> {
    let title = episode.title.trim();
    let show_title = episode.show.as_ref().map(|s| s.title.trim()).unwrap_or("");
    let query = if show_title.is_empty() || title.to_lowercase().contains(&show_title.to_lowercase()) {
        title.to_owned()
    } else {
        format!("{title} {show_title}")
    };
    if query.is_empty() {
        return Vec::new();
    }
    let body = serde_json::json!({
        "context": {
            "client": {
                "clientName": "WEB",
                "clientVersion": "2.20250301.00.00",
                "hl": "vi",
                "gl": "VN"
            }
        },
        "query": query
    });
    let Ok(resp) = http
        .post("https://www.youtube.com/youtubei/v1/search?prettyPrint=false")
        .header("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36")
        .timeout(Duration::from_secs(8))
        .json(&body)
        .send()
        .await
    else {
        return Vec::new();
    };
    if !resp.status().is_success() {
        return Vec::new();
    }
    let Ok(root) = resp.json::<Value>().await else {
        return Vec::new();
    };
    let mut video_ids: Vec<String> = Vec::new();
    fn collect_vids(v: &Value, out: &mut Vec<String>) {
        if out.len() >= 4 {
            return;
        }
        if let Some(obj) = v.as_object() {
            if let Some(vr) = obj.get("videoRenderer")
                && let Some(id) = vr.get("videoId").and_then(Value::as_str)
                && id.len() == 11
                && !out.iter().any(|x| x == id)
            {
                out.push(id.to_owned());
            }
            for val in obj.values() {
                collect_vids(val, out);
            }
        } else if let Some(arr) = v.as_array() {
            for val in arr {
                collect_vids(val, out);
            }
        }
    }
    collect_vids(&root, &mut video_ids);
    video_ids
}

pub async fn fetch_youtube_podcast_captions(
    http: &reqwest::Client,
    episode: &SpotifyPodcastEpisode,
) -> Option<TranscriptBundle> {
    let video_ids = search_youtube_episode_ids(http, episode).await;

    let dur_ms = episode.duration_ms.max(0) as u64;
    for vid in video_ids {
        if let Some((lines, is_manual)) = crate::ytm::video_captions(http, &vid, dur_ms).await {
            let cues: Vec<PodcastPreviewCue> = lines
                .into_iter()
                .filter(|l| !l.instrumental && !l.text.trim().is_empty())
                .map(|l| {
                    let start = (l.start as f64) / 1000.0;
                    let end = ((l.start + l.dur.max(250)) as f64) / 1000.0;
                    let timed_words: Vec<TranscriptWord> = l
                        .parts
                        .into_iter()
                        .filter_map(|p| {
                            let t = p.text.trim().to_owned();
                            if t.is_empty() {
                                return None;
                            }
                            Some(TranscriptWord {
                                start_ms: p.start.max(0) as i64,
                                dur_ms: p.dur.max(1) as i64,
                                text: t,
                            })
                        })
                        .collect();
                    PodcastPreviewCue {
                        start,
                        end,
                        text: l.text,
                        timed_words,
                        start_is_estimated: None,
                        end_is_estimated: None,
                    }
                })
                .collect();
            if !cues.is_empty() {
                return Some(TranscriptBundle {
                    source: if is_manual { "YouTube Captions".to_owned() } else { "YouTube ASR".to_owned() },
                    cues,
                    paragraphs: Vec::new(),
                    audio_url: None,
                    has_unverified_sources: false,
                });
            }
        }
    }
    None
}

pub async fn fetch_best_transcript(
    http: &reqwest::Client,
    spotify: &crate::spotify::SpotifyService,
    data_dir: &Path,
    episode: &SpotifyPodcastEpisode,
    refresh: bool,
) -> TranscriptBundle {
    let disk = PodcastTranscriptDisk::new(data_dir);
    if !refresh
        && let Some(cached) = disk.read(&episode.id, episode.duration_ms)
        && !needs_recovery(&cached.cues, episode.duration_ms)
    {
        return cached;
    }

    let official = fetch_spotify_official_transcript(http, spotify, episode);
    let sp = tokio::time::timeout(Duration::from_secs(8), official).await.ok().flatten();
    let sp = match sp {
        Some(bundle) if !needs_recovery(&bundle.cues, episode.duration_ms) => {
            disk.save(&episode.id, episode.duration_ms, &bundle);
            return bundle;
        }
        other => other,
    };
    let (pub_cdn, whip, podscripts) = tokio::join!(
        fetch_publisher_or_cdn(http, episode),
        fetch_whipscribe(http, episode),
        fetch_podscripts(http, episode),
    );
    let mut best = TranscriptBundle::default();
    let mut fallback_audio = None;
    for cand in [sp, pub_cdn, whip, podscripts].into_iter().flatten() {
        if fallback_audio.is_none() {
            fallback_audio = cand.audio_url.clone();
        }
        if choose_better_transcript(&best.cues, &cand.cues, episode.duration_ms) {
            best = cand;
        } else if best.paragraphs.is_empty() && !cand.paragraphs.is_empty() {
            best.paragraphs = cand.paragraphs;
            if best.source.is_empty() {
                best.source = cand.source;
            }
        }
    }
    if best.cues.is_empty()
        && let Some(yt_cap) = fetch_youtube_podcast_captions(http, episode).await
        && !yt_cap.cues.is_empty()
    {
        best = yt_cap;
    }
    if best.cues.is_empty() && crate::lyrics::AUDIO_TRANSCRIPTION.load(std::sync::atomic::Ordering::Relaxed)
        && let Some(path) = crate::podcast::local_podcast_file(data_dir, &episode.id)
        && let Some(root) = crate::lyrics::transcribe_download(http, path, None).await
        && let Some(cues) = root["cues"].as_array()
    {
        best.cues = cues.iter().filter_map(|v| serde_json::from_value::<PodcastPreviewCue>(v.clone()).ok())
            .filter(|c| c.start >= 0.0 && c.end > c.start && !c.text.trim().is_empty()).collect();
        best.source = "Cloud ASR".into();
    }
    if best.audio_url.is_none() {
        best.audio_url = fallback_audio;
    }
    if !best.cues.is_empty() || !best.paragraphs.is_empty() {
        disk.save(&episode.id, episode.duration_ms, &best);
    }
    best
}

// ------------------------------------------------------------------ PodcastAudit & sanitized CSV

#[derive(Clone, Debug, Default)]
pub struct AuditObservation {
    pub kind: String,
    pub source: String,
    pub first_ms: Option<i64>,
    pub last_ms: Option<i64>,
    pub duration_ms: Option<i64>,
    pub gap_count: usize,
    pub detail: String,
}

#[derive(Clone, Debug)]
pub struct AuditRow {
    pub episode_id: String,
    pub title: String,
    pub status: String,
    pub full: AuditObservation,
}

fn sanitize_csv_cell(raw: &str) -> String {
    let trimmed = raw.replace(['\r', '\n'], " ");
    let safe = if trimmed.starts_with(['=', '+', '-', '@', '\t']) {
        format!("'{trimmed}")
    } else {
        trimmed
    };
    let escaped = safe.replace('"', "\"\"");
    format!("\"{escaped}\"")
}

pub fn audit_episode_observation(bundle: &TranscriptBundle, duration_ms: i64) -> AuditObservation {
    if bundle.cues.is_empty() {
        if !bundle.paragraphs.is_empty() {
            return AuditObservation {
                kind: "present".into(),
                source: bundle.source.clone(),
                duration_ms: (duration_ms > 0).then_some(duration_ms),
                detail: "Nguồn có văn bản, không có mốc thời gian".into(),
                ..Default::default()
            };
        }
        return AuditObservation {
            kind: if bundle.has_unverified_sources { "unavailable".into() } else { "absent".into() },
            duration_ms: (duration_ms > 0).then_some(duration_ms),
            detail: "Không có lời ở nguồn đã kiểm".into(),
            ..Default::default()
        };
    }
    let first_ms = bundle.cues.first().map(|c| (c.start * 1000.0) as i64);
    let last_ms = bundle.cues.last().map(|c| (c.end * 1000.0) as i64);
    let mut gaps = 0usize;
    let mut end = 0.0f64;
    for c in &bundle.cues {
        if c.start > end + 8.0 {
            gaps += 1;
        }
        end = end.max(c.end);
    }
    let dur_s = duration_ms as f64 / 1000.0;
    let suspect = duration_ms > 0 && transcript_coverage(&bundle.cues, duration_ms) < 0.70;
    if duration_ms > 0 && dur_s - end > 15.0 {
        gaps += 1;
    }
    AuditObservation {
        kind: if suspect { "suspect".into() } else { "present".into() },
        source: bundle.source.clone(),
        first_ms,
        last_ms,
        duration_ms: (duration_ms > 0).then_some(duration_ms),
        gap_count: gaps,
        detail: if suspect { "Nghi thiếu đoạn".into() } else { "Có lời đầy đủ".into() },
    }
}

pub fn export_audit_csv(rows: &[AuditRow]) -> String {
    let mut out = String::from("episode_id,title,status,full_kind,full_source,full_first_ms,full_last_ms,duration_ms,gap_count,detail\n");
    for r in rows {
        let cells = [
            sanitize_csv_cell(&r.episode_id),
            sanitize_csv_cell(&r.title),
            sanitize_csv_cell(&r.status),
            sanitize_csv_cell(&r.full.kind),
            sanitize_csv_cell(&r.full.source),
            sanitize_csv_cell(&r.full.first_ms.map(|v| v.to_string()).unwrap_or_default()),
            sanitize_csv_cell(&r.full.last_ms.map(|v| v.to_string()).unwrap_or_default()),
            sanitize_csv_cell(&r.full.duration_ms.map(|v| v.to_string()).unwrap_or_default()),
            sanitize_csv_cell(&r.full.gap_count.to_string()),
            sanitize_csv_cell(&r.full.detail),
        ];
        out.push_str(&cells.join(","));
        out.push('\n');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spotify_section_prefers_outer_time_over_zero() {
        let data = br#"{"section":[{"startMs":"1000","text":{"sentence":{"startMs":0,"text":"one"}}},{"startMs":4200,"text":{"sentence":{"text":"two"}}}]}"#;
        let cues = parse_spotify_transcript_bytes(data, 8000, false);
        assert_eq!(cues.len(), 2);
        assert_eq!((cues[0].start, cues[0].end, cues[1].end), (1., 4.2, 8.));
    }

    #[test]
    fn parses_spotify_json_vtt_and_srt_transcripts() {
        let json = br#"{"lyrics":null,"transcript":{"segments":[{"startMs":1000,"endMs":4000,"body":"Xin chao"},{"startMs":5000,"endMs":8000,"body":"Podcast"}]}}"#;
        let cues = parse_spotify_transcript_bytes(json, 10_000, false);
        assert_eq!(cues.len(), 2);
        assert_eq!(cues[0].text, "Xin chao");
        assert!((cues[0].start - 1.0).abs() < 1e-6);

        let srt = "1\n00:00:02,500 --> 00:00:05,000\nLine one\n\n2\n00:00:06,000 --> 00:00:09,000\nLine two\n";
        let srt_cues = parse_vtt_or_srt(srt, 12_000, false);
        assert_eq!(srt_cues.len(), 2);
        assert!((srt_cues[0].start - 2.5).abs() < 1e-6);
    }

    #[test]
    fn dai_alignment_matches_shifted_sample_and_inverts_seek() {
        let cues = vec![
            PodcastPreviewCue { start: 30.0, end: 35.0, text: "welcome back everyone to the daily show today".into(), timed_words: vec![], start_is_estimated: None, end_is_estimated: None },
            PodcastPreviewCue { start: 35.0, end: 40.0, text: "we are talking about lossless audio streaming".into(), timed_words: vec![], start_is_estimated: None, end_is_estimated: None },
        ];
        let sample = vec![
            PodcastPreviewCue { start: 0.0, end: 5.0, text: "welcome back everyone to the daily show today".into(), timed_words: vec![], start_is_estimated: None, end_is_estimated: None },
        ];
        // Sample at playback t=45s matches transcript at t=30s -> shift is -15s.
        let shift = TranscriptAlignment::match_sample(&cues, &sample, 45.0).expect("aligned shift");
        assert!((shift + 15.0).abs() < 0.5, "got shift={shift}");

        let mut align = TranscriptAlignment::default();
        align.record(45.0, shift);
        assert!((align.corrected_time(45.0) - 30.0).abs() < 0.5);
        assert!((align.seek_time(32.0, 45.0) - 47.0).abs() < 0.5);
    }

    #[test]
    fn audit_csv_neutralizes_formula_injection() {
        let csv = export_audit_csv(&[AuditRow {
            episode_id: "ep1".into(),
            title: "=CMD|'/c calc'!A0".into(),
            status: "ok".into(),
            full: AuditObservation::default(),
        }]);
        assert!(csv.contains("\"'=CMD|'/c calc'!A0\""));
    }
}

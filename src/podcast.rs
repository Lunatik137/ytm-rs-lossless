//! Spotify Podcast data models, persistence (history, bookmark, clips), queues
//! (podcast + mixed music+podcast), HLS VOD manifest synthesizer, video manifest
//! validator, and public Spotify / RSS discovery client.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::model::{Link, Thumb, Track};

pub const FEED_PREVIEW_LIMIT_MS: u64 = 30_000;
const MAX_HISTORY_ENTRIES: usize = 24;
const HISTORY_THROTTLE_MS: u64 = 5_000;
const HISTORY_FILE: &str = "podcast_history.json";
const BOOKMARK_FILE: &str = "podcast_bookmark.json";
const CLIPS_FILE: &str = "podcast_clips.json";

/// Validate a bare 22-character Spotify base62 ID (optionally stripping `spotify:<kind>:` or `sp:`).
pub fn spotify_entity_id(raw: &str, kind: &str) -> Option<String> {
    let trimmed = raw.trim();
    let prefix = format!("spotify:{kind}:");
    let bare = trimmed
        .strip_prefix(&prefix)
        .or_else(|| if kind == "track" { trimmed.strip_prefix("sp:") } else { None })
        .unwrap_or(trimmed);
    let clean = bare.split(['?', '#']).next().unwrap_or(bare);
    (clean.len() == 22 && clean.bytes().all(|b| b.is_ascii_alphanumeric())).then(|| clean.to_owned())
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpotifyPodcastShow {
    pub id: String,
    pub title: String,
    pub publisher: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artwork: Option<String>,
    #[serde(default)]
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_episodes: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rating: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rating_count: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub follower_count: Option<i64>,
}

impl SpotifyPodcastShow {
    pub fn url(&self) -> String {
        format!("https://open.spotify.com/show/{}", self.id)
    }

    pub fn library_subtitle(&self) -> String {
        let author = self.publisher.trim();
        if author.is_empty() { "Podcast".to_owned() } else { format!("Podcast · {author}") }
    }

    pub fn thumbs(&self) -> Vec<Thumb> {
        self.artwork.as_deref().map(crate::spotify::spotify_thumbs).unwrap_or_default()
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpotifyPodcastEpisode {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artwork: Option<String>,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default)]
    pub release_date: String,
    #[serde(default)]
    pub explicit: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub show: Option<SpotifyPodcastShow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "previewURL")]
    pub preview_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_artwork: Option<String>,
    #[serde(default)]
    pub video_preview: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_available: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "audioPreviewURL")]
    pub audio_preview_url: Option<String>,
}

impl SpotifyPodcastEpisode {
    pub fn has_video(&self) -> bool {
        self.video_preview || self.video_available == Some(true)
    }

    pub fn short_video_url(&self) -> Option<&str> {
        if self.video_preview { self.preview_url.as_deref() } else { None }
    }

    pub fn url(&self) -> String {
        format!("https://open.spotify.com/episode/{}", self.id)
    }

    pub fn embed_url(&self) -> String {
        format!("https://open.spotify.com/embed/episode/{}", self.id)
    }

    pub fn video_embed_url(&self) -> String {
        format!("https://open.spotify.com/embed/episode/{}/video", self.id)
    }

    pub fn portable_copy(&self) -> Option<Self> {
        let id = spotify_entity_id(&self.id, "episode")?;
        if id != self.id {
            return None;
        }
        if let Some(show) = &self.show
            && spotify_entity_id(&show.id, "show").as_deref() != Some(show.id.as_str())
        {
            return None;
        }
        let mut copy = self.clone();
        copy.preview_url = None;
        copy.audio_preview_url = None;
        copy.video_preview = false;
        Some(copy)
    }

    pub fn to_track(&self) -> Track {
        let artist = self.show.as_ref().map(|s| s.title.clone()).unwrap_or_else(|| "Podcast".to_owned());
        let art = self.artwork.as_deref().or_else(|| self.show.as_ref().and_then(|s| s.artwork.as_deref()));
        Track {
            id: format!("sp_ep:{}", self.id),
            title: self.title.clone(),
            artists: vec![Link { name: artist, id: self.show.as_ref().map(|s| format!("sp_show:{}", s.id)) }],
            album: self.show.as_ref().map(|s| Link { name: s.title.clone(), id: Some(format!("sp_show:{}", s.id)) }),
            duration: (self.duration_ms > 0).then_some((self.duration_ms / 1000) as u32),
            thumbs: art.map(crate::spotify::spotify_thumbs).unwrap_or_default(),
            video: self.has_video(),
            explicit: self.explicit,
            ..Default::default()
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpotifyPodcastSection {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub episode_ids: Vec<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpotifyPodcastFeed {
    #[serde(default)]
    pub shows: Vec<SpotifyPodcastShow>,
    #[serde(default)]
    pub episodes: Vec<SpotifyPodcastEpisode>,
    #[serde(default)]
    pub from_home: bool,
    #[serde(default)]
    pub recent_episodes: Vec<SpotifyPodcastEpisode>,
    #[serde(default)]
    pub sections: Vec<SpotifyPodcastSection>,
}

impl SpotifyPodcastFeed {
    pub fn account_history(&self) -> Vec<SpotifyPodcastEpisode> {
        let mut seen = HashSet::new();
        self.sections.iter().filter(|section| matches!(section.title.trim().to_lowercase().as_str(),
            "recently played" | "nghe gần đây" | "đã nghe gần đây" | "đã phát gần đây"))
            .flat_map(|section| &section.episode_ids)
            .filter(|id| seen.insert(id.as_str()))
            .filter_map(|id| self.episodes.iter().find(|ep| ep.id == *id)).take(8).cloned().collect()
    }

    pub fn videos(&self) -> Vec<SpotifyPodcastEpisode> {
        self.episodes.iter().filter(|e| e.has_video()).cloned().collect()
    }

    pub fn recommended_shorts(&self) -> Vec<SpotifyPodcastEpisode> {
        let videos = self.videos();
        let mut seen = HashSet::new();
        if self.from_home {
            let by_id: HashMap<&str, &SpotifyPodcastEpisode> = videos.iter().map(|e| (e.id.as_str(), e)).collect();
            let home: Vec<SpotifyPodcastEpisode> = self
                .sections
                .iter()
                .flat_map(|s| s.episode_ids.iter())
                .filter_map(|id| by_id.get(id.as_str()).copied())
                .filter(|e| seen.insert(e.id.clone()))
                .cloned()
                .collect();
            if !home.is_empty() {
                return home;
            }
        }
        videos.into_iter().filter(|e| seen.insert(e.id.clone())).collect()
    }

    pub fn interleave(episodes: &[SpotifyPodcastEpisode]) -> Vec<SpotifyPodcastEpisode> {
        let mut seen = HashSet::new();
        let unique: Vec<&SpotifyPodcastEpisode> = episodes.iter().filter(|e| seen.insert(e.id.as_str())).collect();
        let video: Vec<&SpotifyPodcastEpisode> = unique.iter().copied().filter(|e| e.has_video()).collect();
        let audio: Vec<&SpotifyPodcastEpisode> = unique.iter().copied().filter(|e| !e.has_video()).collect();
        let mut out = Vec::with_capacity(unique.len());
        for i in 0..video.len().max(audio.len()) {
            if let Some(v) = video.get(i) {
                out.push((*v).clone());
            }
            if let Some(a) = audio.get(i) {
                out.push((*a).clone());
            }
        }
        out
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpotifyPodcastPage<T> {
    pub items: Vec<T>,
    pub next_offset: Option<usize>,
}

// ------------------------------------------------------------------ Clip editor

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PodcastClipRange {
    pub start: i32,
    pub end: i32,
}

impl PodcastClipRange {
    pub fn new(position: i32, duration: i32) -> Self {
        let dur = duration.max(1);
        let start = position.max(0).min((dur - 15).max(0));
        let end = (start + 15).min(dur);
        Self { start, end }
    }

    pub fn trim_start(&mut self, time: i32) {
        self.start = time.max(0).min((self.end - 1).max(0));
    }

    pub fn trim_end(&mut self, time: i32, duration: i32) {
        self.end = time.min(duration.max(self.start + 1)).max(self.start + 1);
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedPodcastClip {
    pub id: String,
    pub episode_id: String,
    #[serde(default)]
    pub is_preview: bool,
    pub range: PodcastClipRange,
}

impl SavedPodcastClip {
    pub fn load_all(data_dir: &Path) -> Vec<Self> {
        std::fs::read(data_dir.join(CLIPS_FILE))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    pub fn save_all(data_dir: &Path, clips: &[Self]) {
        let path = data_dir.join(CLIPS_FILE);
        let tmp = path.with_extension("json.tmp");
        if let Ok(bytes) = serde_json::to_vec_pretty(clips) {
            let _ = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, &path));
        }
    }
}

// ------------------------------------------------------------------ History & bookmark

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpotifyPodcastListeningEntry {
    pub played_at_unix: i64,
    pub episode: SpotifyPodcastEpisode,
    pub position_ms: i64,
    pub duration_ms: i64,
}

impl SpotifyPodcastListeningEntry {
    pub fn resume_position_ms(&self) -> i64 {
        if self.duration_ms > 0 && self.duration_ms - self.position_ms > 1_500 {
            self.position_ms.max(0)
        } else {
            0
        }
    }

    pub fn load_all(data_dir: &Path) -> Vec<Self> {
        std::fs::read(data_dir.join(HISTORY_FILE))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    pub fn record(data_dir: &Path, episode: &SpotifyPodcastEpisode, position_ms: i64, duration_ms: i64, force: bool) -> Vec<Self> {
        let mut entries = Self::load_all(data_dir);
        if !force
            && let Some(prev) = entries.iter().find(|e| e.episode.id == episode.id)
            && (prev.position_ms - position_ms).unsigned_abs() < HISTORY_THROTTLE_MS
        {
            return entries;
        }
        let mut snap = episode.clone();
        snap.video_available = Some(episode.has_video());
        snap.preview_url = None;
        snap.audio_preview_url = None;
        snap.video_preview = false;
        entries.retain(|e| e.episode.id != episode.id);
        entries.insert(0, Self {
            played_at_unix: crate::unix_secs() as i64,
            episode: snap,
            position_ms: position_ms.max(0),
            duration_ms: if duration_ms > 0 { duration_ms } else { episode.duration_ms.max(0) },
        });
        entries.truncate(MAX_HISTORY_ENTRIES);
        let path = data_dir.join(HISTORY_FILE);
        let tmp = path.with_extension("json.tmp");
        if let Ok(bytes) = serde_json::to_vec(&entries) {
            let _ = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, &path));
        }
        entries
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PodcastPlaybackBookmark {
    pub episode_id: String,
    pub audio_only: bool,
}

impl PodcastPlaybackBookmark {
    pub fn load(data_dir: &Path) -> Option<Self> {
        std::fs::read(data_dir.join(BOOKMARK_FILE))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
    }

    pub fn save(data_dir: &Path, bookmark: Option<&Self>) {
        let path = data_dir.join(BOOKMARK_FILE);
        match bookmark {
            Some(bm) => {
                let tmp = path.with_extension("json.tmp");
                if let Ok(bytes) = serde_json::to_vec(bm) {
                    let _ = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, &path));
                }
            }
            None => {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
}

// ------------------------------------------------------------------ Queues

#[derive(Clone, Debug, Default)]
pub struct PodcastPlaybackQueue {
    pub starts_in_audio_mode: bool,
    pub upcoming: Vec<SpotifyPodcastEpisode>,
    current: Option<SpotifyPodcastEpisode>,
    previous: Vec<SpotifyPodcastEpisode>,
    excluded: HashSet<String>,
}

impl PodcastPlaybackQueue {
    pub fn new(current: Option<SpotifyPodcastEpisode>, playlist: Option<Vec<SpotifyPodcastEpisode>>) -> Self {
        let starts_in_audio_mode = playlist.is_some();
        let mut q = Self { starts_in_audio_mode, ..Default::default() };
        if let Some(ep) = current {
            q.excluded.insert(ep.id.clone());
            if let Some(list) = playlist {
                let start = list.iter().position(|x| x.id == ep.id).map_or(0, |i| i + 1);
                let ordered: Vec<_> = list[start..].iter().chain(list[..start].iter()).cloned().collect();
                q.append(ordered, false);
            }
            q.current = Some(ep);
        }
        q
    }

    pub fn current(&self) -> Option<&SpotifyPodcastEpisode> {
        self.current.as_ref()
    }

    pub fn append(&mut self, episodes: Vec<SpotifyPodcastEpisode>, video_session: bool) {
        for ep in episodes {
            if video_session && !ep.has_video() && ep.video_available.is_some() {
                continue;
            }
            if self.excluded.insert(ep.id.clone()) {
                self.upcoming.push(ep);
            }
        }
    }

    pub fn enqueue(&mut self, episode: SpotifyPodcastEpisode) {
        if self.current.as_ref().is_some_and(|ep| ep.id == episode.id) || self.upcoming.iter().any(|ep| ep.id == episode.id) { return; }
        self.excluded.insert(episode.id.clone());
        self.upcoming.push(episode);
    }

    pub fn move_item(&mut self, from: usize, to: usize) {
        if from == to || from >= self.upcoming.len() || to >= self.upcoming.len() {
            return;
        }
        let item = self.upcoming.remove(from);
        self.upcoming.insert(to, item);
    }

    pub fn take_id(&mut self, id: &str) -> Option<SpotifyPodcastEpisode> {
        let idx = self.upcoming.iter().position(|e| e.id == id)?;
        if let Some(cur) = self.current.take() {
            self.previous.push(cur);
        }
        let next = self.upcoming.remove(idx);
        self.current = Some(next.clone());
        Some(next)
    }

    pub fn go_back(&mut self) -> Option<SpotifyPodcastEpisode> {
        let prior = self.previous.pop()?;
        if let Some(cur) = self.current.take() {
            self.upcoming.insert(0, cur);
        }
        self.current = Some(prior.clone());
        Some(prior)
    }

    pub fn related_shorts(&self, current_id: &str, recommendations: &[SpotifyPodcastEpisode]) -> Vec<SpotifyPodcastEpisode> {
        let videos: Vec<_> = self.upcoming.iter().filter(|e| e.has_video()).cloned().collect();
        let mut seen = HashSet::new();
        seen.insert(current_id.to_owned());
        videos
            .iter()
            .take(3)
            .chain(recommendations.iter())
            .chain(videos.iter().skip(3))
            .filter(|e| e.has_video() && seen.insert(e.id.clone()))
            .take(8)
            .cloned()
            .collect()
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum MixedPlaylistItem {
    Track(Track),
    Episode(SpotifyPodcastEpisode),
}

impl MixedPlaylistItem {
    pub fn title(&self) -> &str {
        match self {
            Self::Track(t) => &t.title,
            Self::Episode(e) => &e.title,
        }
    }

    pub fn subtitle(&self) -> String {
        match self {
            Self::Track(t) => t.artist_line(),
            Self::Episode(e) => e.show.as_ref().map(|s| s.title.clone()).unwrap_or_else(|| "Podcast".to_owned()),
        }
    }

    pub fn key(&self) -> String {
        match self {
            Self::Track(t) => format!("tr:{}", t.id),
            Self::Episode(e) => format!("ep:{}", e.id),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct MixedPlaylistQueue {
    pub playlist_id: String,
    pub playlist_title: String,
    pub original: Vec<MixedPlaylistItem>,
    pub rows: Vec<MixedPlaylistItem>,
    pub index: usize,
    pub shuffled: bool,
}

impl MixedPlaylistQueue {
    pub fn new(playlist_id: String, playlist_title: String, items: Vec<MixedPlaylistItem>, start_index: usize) -> Self {
        let index = start_index.min(items.len().saturating_sub(1));
        Self {
            playlist_id,
            playlist_title,
            original: items.clone(),
            rows: items,
            index,
            shuffled: false,
        }
    }

    pub fn current(&self) -> Option<&MixedPlaylistItem> {
        self.rows.get(self.index)
    }

    pub fn set_shuffle(&mut self, shuffle: bool) {
        if self.shuffled == shuffle || self.rows.len() <= 1 {
            self.shuffled = shuffle;
            return;
        }
        let cur_key = self.current().map(MixedPlaylistItem::key);
        if shuffle {
            // Simple deterministic LCG shuffle seeded by wall clock for tail items after current index.
            let mut seed = crate::unix_secs() ^ 0x9E37_79B9_7F4A_7C15;
            let tail = self.index + 1;
            for i in (tail..self.rows.len()).rev() {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let span = (i - tail + 1) as u64;
                let j = tail + ((seed >> 32) % span) as usize;
                self.rows.swap(i, j);
            }
        } else {
            self.rows = self.original.clone();
            if let Some(k) = cur_key
                && let Some(pos) = self.rows.iter().position(|it| it.key() == k)
            {
                self.index = pos;
            }
        }
        self.shuffled = shuffle;
    }

    pub fn move_item(&mut self, from: usize, to: usize) {
        if from == to || from >= self.rows.len() || to >= self.rows.len() {
            return;
        }
        let item = self.rows.remove(from);
        self.rows.insert(to, item);
        if self.index == from {
            self.index = to;
        } else if from < self.index && to >= self.index {
            self.index -= 1;
        } else if from > self.index && to <= self.index {
            self.index += 1;
        }
    }
}

// ------------------------------------------------------------------ Video & HLS manifests

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PodcastVideoManifest {
    pub heights: Vec<u32>,
    pub subtitles: HashMap<String, String>,
}

impl PodcastVideoManifest {
    pub fn quality_label(height: u32) -> String {
        match height {
            0 => "Tự động".to_owned(),
            1440 => "1440p · 2K".to_owned(),
            2160 => "2160p · 4K".to_owned(),
            h => format!("{h}p"),
        }
    }

    pub fn new(heights: Vec<u32>, subtitles: HashMap<String, String>) -> Self {
        let mut hs: Vec<u32> = heights.into_iter().filter(|h| (96..=8640).contains(h)).collect();
        hs.sort_unstable_by(|a, b| b.cmp(a));
        hs.dedup();
        let valid_subs = subtitles
            .into_iter()
            .filter(|(code, raw)| {
                let code_ok = !code.is_empty() && code.len() <= 16 && code.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
                let url_ok = url::Url::parse(raw).ok().is_some_and(|u| {
                    u.scheme() == "https"
                        && u.host_str() == Some("subtitles.spotifycdn.com")
                        && u.port().is_none()
                        && u.path().starts_with("/subtitles/")
                        && (u.path().ends_with(".vtt") || u.path().ends_with(".webvtt"))
                });
                code_ok && url_ok
            })
            .collect();
        Self { heights: hs, subtitles: valid_subs }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PodcastHlsRendition {
    pub id: i64,
    pub codec: String,
    pub bandwidth: i64,
    pub width: i64,
    pub height: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PodcastHls {
    pub audio: PodcastHlsRendition,
    pub video: Vec<PodcastHlsRendition>,
    pub duration_ms: i64,
    segment_seconds: i64,
    initialization: String,
    segment: String,
}

impl PodcastHls {
    pub fn from_manifest(manifest: &Value, height: i64, expected_ms: i64) -> Option<Self> {
        let periods = manifest.get("contents")?.as_array()?;
        if periods.len() != 1 {
            return None;
        }
        let period = &periods[0];
        if !period.get("encryption_infos")?.as_array()?.is_empty() {
            return None;
        }
        if period.get("start_time_millis")?.as_i64()? != 0 {
            return None;
        }
        let end = period.get("end_time_millis")?.as_i64()?;
        if !(1000..=86_400_000).contains(&end) || (expected_ms > 0 && (expected_ms - end).abs() > 5000) {
            return None;
        }
        let seg_len = period.get("segment_length")?.as_i64()?;
        if !(1..=30).contains(&seg_len) || end / (seg_len * 1000) > 24_000 {
            return None;
        }
        let base = manifest
            .get("base_urls")?
            .as_array()?
            .iter()
            .filter_map(Value::as_str)
            .find(|u| u.starts_with("https://video-") && u.ends_with(".scdn.co/segments/"))?;
        let init_path = manifest.get("initialization_template")?.as_str()?;
        let seg_path = manifest.get("segment_template")?.as_str()?;
        if !seg_path.contains("{{segment_timestamp}}") {
            return None;
        }
        for p in [init_path, seg_path] {
            if p.len() >= 4096 || !p.starts_with("v1/") || !p.contains("{{profile_id}}") || p.contains("..") || p.contains('"') {
                return None;
            }
        }
        let mut audio = None;
        let mut video = Vec::new();
        for profile in period.get("profiles")?.as_array()? {
            if profile.get("file_type").and_then(Value::as_str) != Some("mp4") {
                continue;
            }
            let (Some(id), Some(rate)) = (profile.get("id").and_then(Value::as_i64), profile.get("max_bitrate").and_then(Value::as_i64)) else {
                continue;
            };
            if id < 0 || !(1..=500_000_000).contains(&rate) {
                continue;
            }
            if profile.get("audio_codec").and_then(Value::as_str) == Some("mp4a.40.2") {
                audio = Some(PodcastHlsRendition { id, codec: "mp4a.40.2".to_owned(), bandwidth: rate, width: 0, height: 0 });
            } else if let Some(codec) = profile.get("video_codec").and_then(Value::as_str)
                && codec.starts_with("avc1.")
                && codec.len() == 11
                && let (Some(w), Some(h)) = (profile.get("video_width").and_then(Value::as_i64), profile.get("video_height").and_then(Value::as_i64))
                && (96..=16384).contains(&w)
                && (96..=8640).contains(&h)
                && (height == 0 || height == h)
            {
                video.push(PodcastHlsRendition { id, codec: codec.to_owned(), bandwidth: rate, width: w, height: h });
            }
        }
        let audio = audio?;
        if video.is_empty() {
            return None;
        }
        video.sort_by_key(|v| v.bandwidth);
        Some(Self {
            audio,
            video,
            duration_ms: end,
            segment_seconds: seg_len,
            initialization: format!("{base}{}", init_path.replace("{{file_type}}", "mp4")),
            segment: format!("{base}{}", seg_path.replace("{{file_type}}", "mp4")),
        })
    }

    pub fn playlist(&self, name: &str) -> Option<String> {
        let mut list = String::from("#EXTM3U\n#EXT-X-VERSION:7\n");
        if name == "master.m3u8" {
            list.push_str("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"main\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"\n");
            for v in &self.video {
                list.push_str(&format!(
                    "#EXT-X-STREAM-INF:BANDWIDTH={},RESOLUTION={}x{},CODECS=\"{},{}\",AUDIO=\"main\"\nvideo-{}.m3u8\n",
                    v.bandwidth + self.audio.bandwidth, v.width, v.height, v.codec, self.audio.codec, v.id
                ));
            }
            return Some(list);
        }
        let track = if name == "audio.m3u8" {
            &self.audio
        } else {
            self.video.iter().find(|v| name == format!("video-{}.m3u8", v.id))?
        };
        let init_url = self.initialization.replace("{{profile_id}}", &track.id.to_string());
        let tmpl = self.segment.replace("{{profile_id}}", &track.id.to_string());
        list.push_str(&format!(
            "#EXT-X-TARGETDURATION:{}\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"{init_url}\"\n",
            self.segment_seconds
        ));
        let interval = self.segment_seconds * 1000;
        let mut ms = 0i64;
        while ms < self.duration_ms {
            let url = tmpl.replace("{{segment_timestamp}}", &(ms / 1000).to_string());
            let dur = (interval.min(self.duration_ms - ms) as f64) / 1000.0;
            list.push_str(&format!("#EXTINF:{dur:.3},\n{url}\n"));
            ms += interval;
        }
        list.push_str("#EXT-X-ENDLIST\n");
        Some(list)
    }
}

// ------------------------------------------------------------------ Payload parsers

fn pick_largest_image(val: &Value) -> Option<String> {
    let mut best: Option<(i64, String)> = None;
    let check = |arr: Option<&Vec<Value>>, best: &mut Option<(i64, String)>| {
        for item in arr.into_iter().flatten() {
            let Some(url) = item.get("url").and_then(Value::as_str).filter(|u| !u.is_empty()) else { continue };
            let w = item.get("width").and_then(Value::as_i64).unwrap_or(0);
            if best.as_ref().is_none_or(|(bw, _)| w >= *bw) {
                *best = Some((w, url.to_owned()));
            }
        }
    };
    check(val.get("images").and_then(Value::as_array), &mut best);
    check(val.get("coverArt").and_then(|c| c.get("sources")).and_then(Value::as_array), &mut best);
    best.map(|(_, u)| u)
}

pub fn parse_show(raw: &Value, uri_override: Option<&str>) -> Option<SpotifyPodcastShow> {
    let data = raw.get("data").filter(|d| d.is_object()).unwrap_or(raw);
    if let Some(tn) = data.get("type").or_else(|| data.get("__typename")).and_then(Value::as_str) {
        let low = tn.to_ascii_lowercase();
        if !low.contains("show") && !low.contains("podcast") {
            return None;
        }
    }
    let id_src = uri_override
        .or_else(|| raw.get("_uri").and_then(Value::as_str))
        .or_else(|| raw.get("uri").and_then(Value::as_str))
        .or_else(|| data.get("uri").and_then(Value::as_str))
        .or_else(|| data.get("id").and_then(Value::as_str))?;
    let id = spotify_entity_id(id_src, "show")?;
    let title = data.get("name").and_then(Value::as_str)?.trim().to_owned();
    if title.is_empty() {
        return None;
    }
    let publisher = data
        .get("publisher")
        .and_then(|p| p.get("name").and_then(Value::as_str).or_else(|| p.as_str()))
        .unwrap_or_default()
        .trim()
        .to_owned();
    let description = data
        .get("description")
        .or_else(|| data.get("htmlDescriptionPlain"))
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_owned();
    let total_episodes = data
        .get("total_episodes")
        .and_then(Value::as_i64)
        .or_else(|| data.pointer("/episodesV2/totalCount").and_then(Value::as_i64))
        .or_else(|| data.pointer("/pages/totalCount").and_then(Value::as_i64));
    let rating = data.pointer("/rating/averageRating/average").and_then(Value::as_f64);
    let rating_count = data.pointer("/rating/averageRating/totalRatings").and_then(Value::as_i64);
    let category = data.pointer("/topics/items/0/title").and_then(Value::as_str).map(str::to_owned);
    let follower_count = data
        .get("followerCount")
        .and_then(Value::as_i64)
        .or_else(|| data.pointer("/followers/total").and_then(Value::as_i64))
        .filter(|n| *n >= 0);

    Some(SpotifyPodcastShow {
        id,
        title,
        publisher,
        artwork: pick_largest_image(data),
        description,
        total_episodes,
        rating,
        rating_count,
        category,
        follower_count,
    })
}

fn preview_url_from(val: Option<&Value>) -> Option<String> {
    let v = val?;
    let s = v.as_str().or_else(|| v.get("url").and_then(Value::as_str))?.trim();
    if s.starts_with("https://") { Some(s.to_owned()) } else { None }
}

pub fn parse_episode(raw: &Value, uri_override: Option<&str>, fallback_show: Option<&SpotifyPodcastShow>) -> Option<SpotifyPodcastEpisode> {
    let data = raw.get("data").filter(|d| d.is_object()).unwrap_or(raw);
    if let Some(tn) = data.get("type").or_else(|| data.get("__typename")).and_then(Value::as_str) {
        let low = tn.to_ascii_lowercase();
        if !low.contains("episode") {
            return None;
        }
    }
    let id_src = uri_override
        .or_else(|| raw.get("_uri").and_then(Value::as_str))
        .or_else(|| raw.get("uri").and_then(Value::as_str))
        .or_else(|| data.get("uri").and_then(Value::as_str))
        .or_else(|| data.get("id").and_then(Value::as_str))?;
    let id = spotify_entity_id(id_src, "episode")?;
    let title = data.get("name").and_then(Value::as_str)?.trim().to_owned();
    if title.is_empty() {
        return None;
    }
    let show = data
        .get("showOrAudiobook")
        .or_else(|| data.get("show"))
        .or_else(|| data.get("podcastV2"))
        .and_then(|s| parse_show(s, None))
        .or_else(|| fallback_show.cloned());
    let release_date = data
        .get("release_date")
        .and_then(Value::as_str)
        .or_else(|| data.pointer("/releaseDate/isoString").and_then(Value::as_str))
        .map(|s| s.chars().take(10).collect::<String>())
        .unwrap_or_default();
    let duration_ms = data
        .get("duration_ms")
        .and_then(Value::as_i64)
        .or_else(|| data.pointer("/duration/totalMilliseconds").and_then(Value::as_i64))
        .unwrap_or(0);
    let explicit = data.get("explicit").and_then(Value::as_bool).unwrap_or_else(|| {
        data.pointer("/contentRating/label").and_then(Value::as_str) == Some("EXPLICIT")
            || data
                .pointer("/contentRatingsV2/labels")
                .and_then(Value::as_array)
                .is_some_and(|arr| arr.iter().any(|x| x.as_str() == Some("EXPLICIT")))
    });
    let video_preview_url = preview_url_from(data.pointer("/preview/video"))
        .or_else(|| preview_url_from(data.get("videoPreview")))
        .or_else(|| preview_url_from(data.pointer("/mediaPreview/video")))
        .or_else(|| preview_url_from(data.get("video_preview_url")));
    let audio_preview_url = preview_url_from(data.pointer("/preview/audio"))
        .or_else(|| preview_url_from(data.get("audio_preview_url")))
        .or_else(|| preview_url_from(data.get("audioPreview")))
        .or_else(|| preview_url_from(data.pointer("/mediaPreview/audio")));
    let video_artwork = data
        .pointer("/videoPreviewThumbnail/imagePreview/data/sources")
        .and_then(Value::as_array)
        .and_then(|arr| arr.last())
        .and_then(|s| s.get("url").and_then(Value::as_str))
        .map(str::to_owned);
    let video_available = data
        .get("mediaTypes")
        .and_then(Value::as_array)
        .map(|arr| arr.iter().any(|v| v.as_str() == Some("VIDEO")));

    let has_video_preview = video_preview_url.is_some();
    let preview_url = video_preview_url.or_else(|| audio_preview_url.clone());

    Some(SpotifyPodcastEpisode {
        id,
        title,
        description: data
            .get("description")
            .or_else(|| data.get("htmlDescriptionPlain"))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_owned(),
        artwork: pick_largest_image(data).or_else(|| show.as_ref().and_then(|s| s.artwork.clone())),
        duration_ms,
        release_date,
        explicit,
        show,
        preview_url,
        video_artwork,
        video_preview: has_video_preview,
        video_available,
        audio_preview_url: if has_video_preview { audio_preview_url } else { None },
    })
}

pub fn parse_home_feed(response: &Value) -> SpotifyPodcastFeed {
    let mut shows = Vec::new();
    let mut episodes = Vec::new();
    let mut sections = Vec::new();
    let mut show_ids = HashSet::new();
    let mut ep_ids = HashSet::new();

    if let Some(secs) = response.pointer("/data/home/sectionContainer/sections/items").and_then(Value::as_array) {
        for (idx, sec) in secs.iter().enumerate() {
            let sec_title = sec
                .pointer("/data/title/transformedLabel")
                .or_else(|| sec.pointer("/data/title/text"))
                .and_then(Value::as_str)
                .unwrap_or("Podcast")
                .trim()
                .to_owned();
            let mut sec_eps = Vec::new();
            if let Some(items) = sec.pointer("/sectionItems/items").and_then(Value::as_array) {
                for item in items {
                    let content = item.get("content").unwrap_or(item);
                    let uri = item.get("uri").and_then(Value::as_str).or_else(|| content.get("uri").and_then(Value::as_str));
                    if let Some(ep) = parse_episode(content, uri, None) {
                        sec_eps.push(ep.id.clone());
                        if let Some(sh) = &ep.show
                            && show_ids.insert(sh.id.clone())
                        {
                            shows.push(sh.clone());
                        }
                        if ep_ids.insert(ep.id.clone()) {
                            episodes.push(ep);
                        }
                    } else if let Some(sh) = parse_show(content, uri)
                        && show_ids.insert(sh.id.clone())
                    {
                        shows.push(sh);
                    }
                }
            }
            if !sec_eps.is_empty() {
                let id = sec.get("uri").and_then(Value::as_str).map(str::to_owned).unwrap_or_else(|| format!("sec-{idx}"));
                sections.push(SpotifyPodcastSection { id, title: sec_title, episode_ids: sec_eps });
            }
        }
    }

    SpotifyPodcastFeed { shows, episodes, from_home: !sections.is_empty(), recent_episodes: Vec::new(), sections }
}

// ------------------------------------------------------------------ Public charts, HTML scrape & iTunes RSS

const VN_CURATED_SHOWS: &[(&str, &str, &str)] = &[
    ("39GCuBVNprJymsZifdwmjg", "Have A Sip", "Vietcetera"),
    ("3vhBp6pPJEYgGfOXGU8ogu", "Tri Kỷ Cảm Xúc", "Tri Kỷ Cảm Xúc"),
    ("6vcyNclFEFyS2pVSKFEWJo", "Vì sao thế nhỉ!", "Vì sao thế nhỉ!"),
    ("5J2nTzOEHjr5lQd48cEr34", "Hêu Podcast", "Hêu Podcast"),
];

pub fn extract_initial_state_entity(html: &str, uri: &str) -> Option<Value> {
    use base64::Engine;
    let marker = r#"<script id="initialState""#;
    let start = html.find(marker)?;
    let gt = html[start..].find('>')? + start + 1;
    let end = html[gt..].find("</script>")? + gt;
    let encoded = html[gt..end].trim();
    let decoded = base64::engine::general_purpose::STANDARD.decode(encoded).ok()?;
    let root: Value = serde_json::from_slice(&decoded).ok()?;
    root.pointer("/entities/items")?.get(uri).cloned()
}

pub fn extract_episode_ids_from_html(html: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let marker = "/episode/";
    let mut rest = html;
    while let Some(pos) = rest.find(marker) {
        let after = &rest[pos + marker.len()..];
        if after.len() >= 22 {
            let cand = &after[..22];
            if cand.bytes().all(|b| b.is_ascii_alphanumeric()) && seen.insert(cand.to_owned()) {
                out.push(cand.to_owned());
            }
        }
        rest = after;
    }
    out
}

pub fn parse_rss_episodes(xml: &str, show: &SpotifyPodcastShow) -> Vec<SpotifyPodcastEpisode> {
    let Ok(doc) = roxmltree::Document::parse(xml) else { return Vec::new() };
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for item in doc.descendants().filter(|n| n.has_tag_name("item")) {
        let child = |name: &str| item.children().find(|c| c.has_tag_name(name)).and_then(|c| c.text()).unwrap_or_default().trim();
        let link = child("link");
        let ep_id = link
            .split("/episode/")
            .nth(1)
            .and_then(|s| s.get(..22))
            .filter(|id| id.bytes().all(|b| b.is_ascii_alphanumeric()));
        let fallback;
        let id = if let Some(id) = ep_id { id } else {
            let guid = child("guid");
            let key = if guid.is_empty() { link } else { guid };
            if key.is_empty() { continue; }
            use std::hash::{Hash, Hasher};
            let mut h = std::collections::hash_map::DefaultHasher::new();
            (&show.id, key).hash(&mut h);
            fallback = format!("rss-{:016x}", h.finish());
            &fallback
        };
        if !seen.insert(id.to_owned()) {
            continue;
        }
        let title = child("title").to_owned();
        if title.is_empty() {
            continue;
        }
        let dur_raw = item
            .children()
            .find(|c| c.tag_name().name() == "duration")
            .and_then(|c| c.text())
            .unwrap_or_default()
            .trim();
        let duration_ms = parse_itunes_duration_ms(dur_raw);
        let pub_date = child("pubDate").chars().take(10).collect::<String>();
        let audio_url = item
            .children()
            .find(|c| c.has_tag_name("enclosure"))
            .filter(|c| c.attribute("type").is_some_and(|t| t.starts_with("audio/")))
            .and_then(|c| c.attribute("url"))
            .filter(|u| u.starts_with("https://"))
            .map(str::to_owned);
        out.push(SpotifyPodcastEpisode {
            id: id.to_owned(),
            title,
            description: child("description").to_owned(),
            artwork: show.artwork.clone(),
            duration_ms,
            release_date: pub_date,
            explicit: false,
            show: Some(show.clone()),
            preview_url: audio_url.clone(),
            video_artwork: None,
            video_preview: false,
            video_available: None,
            audio_preview_url: audio_url,
        });
        if out.len() >= 20 {
            break;
        }
    }
    out
}

pub fn parse_itunes_duration_ms(raw: &str) -> i64 {
    let t = raw.trim();
    if t.is_empty() {
        return 0;
    }
    if !t.contains(':') {
        return t.parse::<f64>().ok().map_or(0, |s| (s * 1000.0).round() as i64);
    }
    let parts: Vec<i64> = t.split(':').filter_map(|p| p.trim().parse::<i64>().ok()).collect();
    match parts.as_slice() {
        [m, s] => (m * 60 + s) * 1000,
        [h, m, s] => (h * 3600 + m * 60 + s) * 1000,
        _ => 0,
    }
}

pub async fn fetch_public_discovery(http: &reqwest::Client) -> anyhow::Result<SpotifyPodcastFeed> {
    async fn chart(http: &reqwest::Client, name: &str) -> Vec<Value> {
        for region in ["vn", "us"] {
            let url = format!("https://podcastcharts.byspotify.com/api/charts/{name}?region={region}");
            if let Ok(resp) = http.get(url).timeout(Duration::from_secs(5)).send().await
                && resp.status().is_success()
                && let Ok(rows) = resp.json::<Vec<Value>>().await
                && !rows.is_empty()
            {
                return rows;
            }
        }
        Vec::new()
    }
    let local = futures_util::future::join_all(VN_CURATED_SHOWS.iter().map(|&(id, title, publisher)| async move {
        match fetch_public_show_page(http, id).await {
            Ok((show, episodes, _)) => (show, episodes),
            Err(_) => (SpotifyPodcastShow {
                id: id.to_owned(),
                title: title.to_owned(),
                publisher: publisher.to_owned(),
                ..Default::default()
            }, Vec::new()),
        }
    }));
    let (shows_res, eps_res, pages) = tokio::join!(chart(http, "top-podcasts"), chart(http, "top-episodes"), local);
    let mut shows = Vec::new();
    let mut episodes = Vec::new();
    let mut show_ids = HashSet::new();
    let mut ep_ids = HashSet::new();
    for (show, rows) in pages {
        if show_ids.insert(show.id.clone()) {
            shows.push(show);
        }
        episodes.extend(rows.into_iter().take(3).filter(|e| ep_ids.insert(e.id.clone())));
    }

    {
        for item in shows_res.iter().take(20) {
            let Some(uri) = item.get("showUri").and_then(Value::as_str) else { continue };
            let Some(id) = spotify_entity_id(uri, "show") else { continue };
            let title = item.get("showName").and_then(Value::as_str).unwrap_or_default().trim().to_owned();
            if title.is_empty() || !show_ids.insert(id.clone()) {
                continue;
            }
            shows.push(SpotifyPodcastShow {
                id,
                title,
                publisher: item.get("showPublisher").and_then(Value::as_str).unwrap_or_default().to_owned(),
                artwork: item.get("showImageUrl").and_then(Value::as_str).map(str::to_owned),
                description: item.get("showDescription").and_then(Value::as_str).unwrap_or_default().to_owned(),
                ..Default::default()
            });
        }
    }

    {
        for item in eps_res.iter().take(20) {
            let Some(uri) = item.get("episodeUri").and_then(Value::as_str) else { continue };
            let Some(id) = spotify_entity_id(uri, "episode") else { continue };
            let title = item.get("episodeName").and_then(Value::as_str).unwrap_or_default().trim().to_owned();
            if title.is_empty() || !ep_ids.insert(id.clone()) {
                continue;
            }
            let show = item.get("showUri").and_then(Value::as_str).and_then(|u| spotify_entity_id(u, "show")).map(|sid| {
                SpotifyPodcastShow {
                    id: sid,
                    title: item.get("showName").and_then(Value::as_str).unwrap_or_default().to_owned(),
                    publisher: item.get("showPublisher").and_then(Value::as_str).unwrap_or_default().to_owned(),
                    artwork: item.get("showImageUrl").and_then(Value::as_str).map(str::to_owned),
                    ..Default::default()
                }
            });
            episodes.push(SpotifyPodcastEpisode {
                id,
                title,
                description: item.get("episodeDescription").and_then(Value::as_str).unwrap_or_default().to_owned(),
                artwork: item.get("episodeImageUrl").or_else(|| item.get("showImageUrl")).and_then(Value::as_str).map(str::to_owned),
                duration_ms: item.get("durationMs").and_then(Value::as_i64).unwrap_or(0),
                release_date: item.get("releaseDate").and_then(Value::as_str).map(|s| s.chars().take(10).collect()).unwrap_or_default(),
                show,
                ..Default::default()
            });
        }
    }

    anyhow::ensure!(!shows.is_empty() || !episodes.is_empty(), "Spotify public podcast charts unavailable");
    Ok(SpotifyPodcastFeed { shows, episodes, from_home: false, recent_episodes: Vec::new(), sections: Vec::new() })
}

pub async fn fetch_public_show_page(http: &reqwest::Client, show_id: &str) -> anyhow::Result<(SpotifyPodcastShow, Vec<SpotifyPodcastEpisode>, Vec<String>)> {
    let url = format!("https://open.spotify.com/show/{show_id}");
    let html = http
        .get(&url)
        .header(reqwest::header::USER_AGENT, "Mozilla/5.0")
        .timeout(Duration::from_secs(10))
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let uri = format!("spotify:show:{show_id}");
    let entity = extract_initial_state_entity(&html, &uri);
    let show = entity
        .as_ref()
        .and_then(|e| parse_show(e, Some(&uri)))
        .ok_or_else(|| anyhow::anyhow!("Could not parse public Spotify show page"))?;
    let mut episodes = Vec::new();
    if let Some(items) = entity.as_ref().and_then(|e| e.pointer("/pages/items")).and_then(Value::as_array) {
        for row in items {
            let obj = row.get("entity").unwrap_or(row);
            if let Some(ep) = parse_episode(obj, None, Some(&show)) {
                episodes.push(ep);
            }
        }
    }
    let ids = extract_episode_ids_from_html(&html);
    Ok((show, episodes, ids))
}

pub async fn fetch_rss_feed_url(http: &reqwest::Client, show: &SpotifyPodcastShow) -> Option<String> {
    let query = url::form_urlencoded::byte_serialize(show.title.as_bytes()).collect::<String>();
    let url = format!("https://itunes.apple.com/search?term={query}&entity=podcast&limit=8");
    let json: Value = http.get(&url).timeout(Duration::from_secs(8)).send().await.ok()?.json().await.ok()?;
    let norm = |s: &str| s.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect::<String>();
    let want_title = norm(&show.title);
    let want_pub = norm(&show.publisher);
    for row in json.get("results")?.as_array()? {
        let name = norm(row.get("collectionName").and_then(Value::as_str).unwrap_or_default());
        let artist = norm(row.get("artistName").and_then(Value::as_str).unwrap_or_default());
        if name == want_title && (want_pub.is_empty() || artist.contains(&want_pub) || want_pub.contains(&artist))
            && let Some(feed) = row.get("feedUrl").and_then(Value::as_str)
            && feed.starts_with("https://")
        {
            return Some(feed.to_owned());
        }
    }
    None
}

pub fn podcast_cache_path(data_dir: &Path, name: &str) -> PathBuf {
    data_dir.join("podcast_cache").join(format!("{name}.json"))
}

// ---- Offline Podcast Downloads & Shared Cloudflare KV Offset Sync ----

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DownloadedPodcastEntry {
    pub episode: SpotifyPodcastEpisode,
    pub file_name: String,
    pub size_bytes: u64,
    pub downloaded_at_ms: i64,
}

pub fn podcast_downloads_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("podcast_downloads")
}

pub fn list_downloaded_podcasts(data_dir: &Path) -> Vec<DownloadedPodcastEntry> {
    let dir = podcast_downloads_dir(data_dir);
    let idx = dir.join("index.json");
    let Ok(raw) = std::fs::read_to_string(idx) else { return Vec::new() };
    let Ok(mut entries) = serde_json::from_str::<Vec<DownloadedPodcastEntry>>(&raw) else { return Vec::new() };
    entries.retain(|e| Path::new(&e.file_name).file_name().is_some_and(|n| n == e.file_name.as_str()) && dir.join(&e.file_name).is_file());
    entries.sort_by(|a, b| b.downloaded_at_ms.cmp(&a.downloaded_at_ms));
    entries
}

pub fn local_podcast_file(data_dir: &Path, episode_id: &str) -> Option<PathBuf> {
    let dir = podcast_downloads_dir(data_dir);
    let entry = list_downloaded_podcasts(data_dir).into_iter().find(|e| e.episode.id == episode_id)?;
    let path = dir.join(entry.file_name);
    path.is_file().then_some(path)
}

pub async fn show_episodes(http: &reqwest::Client, show: &SpotifyPodcastShow) -> (SpotifyPodcastShow, Vec<SpotifyPodcastEpisode>) {
    let rss = async {
        let url = fetch_rss_feed_url(http, show).await?;
        let xml = http.get(url).timeout(Duration::from_secs(12)).send().await.ok()?.error_for_status().ok()?.text().await.ok()?;
        Some(parse_rss_episodes(&xml, show))
    };
    let (page, feed) = tokio::join!(fetch_public_show_page(http, &show.id), rss);
    let (show, mut episodes, _) = page.unwrap_or_else(|_| (show.clone(), vec![], vec![]));
    for item in feed.unwrap_or_default() {
        if let Some(existing) = episodes.iter_mut().find(|e| e.id == item.id || e.title.trim().eq_ignore_ascii_case(item.title.trim())) {
            if item.audio_preview_url.is_some() { existing.audio_preview_url = item.audio_preview_url; }
        } else if item.audio_preview_url.is_some() {
            episodes.push(item);
        }
    }
    (show, episodes)
}

pub async fn audio_url(http: &reqwest::Client, ep: &SpotifyPodcastEpisode) -> anyhow::Result<String> {
    fn direct(ep: &SpotifyPodcastEpisode) -> Option<String> {
        ep.audio_preview_url.iter().chain(ep.preview_url.iter().filter(|_| !ep.video_preview))
            .find(|url| url.starts_with("https://")).cloned()
    }
    if let Some(url) = direct(ep) { return Ok(url); }
    if let Some(show) = &ep.show {
        let (_, episodes) = show_episodes(http, show).await;
        if let Some(url) = episodes.iter().find(|x| x.id == ep.id || x.title.trim().eq_ignore_ascii_case(ep.title.trim())).and_then(direct) {
            return Ok(url);
        }
    }
    if spotify_entity_id(&ep.id, "episode").is_some() {
        let html = http.get(ep.url()).timeout(Duration::from_secs(10)).send().await?.error_for_status()?.text().await?;
        let uri = format!("spotify:episode:{}", ep.id);
        if let Some(url) = extract_initial_state_entity(&html, &uri)
            .and_then(|v| parse_episode(&v, Some(&uri), ep.show.as_ref())).as_ref().and_then(direct) {
            return Ok(url);
        }
    }
    anyhow::bail!("Tập này chưa có nguồn âm thanh trực tiếp")
}

static INDEX_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn write_index(dir: &Path, entries: &[DownloadedPodcastEntry]) -> std::io::Result<()> {
    let tmp = dir.join("index.tmp");
    std::fs::write(&tmp, serde_json::to_vec(entries)?)?;
    std::fs::rename(tmp, dir.join("index.json"))
}

pub async fn download_podcast_episode(
    http: &reqwest::Client,
    data_dir: &Path,
    episode: &SpotifyPodcastEpisode,
    stream_url: &str,
) -> anyhow::Result<DownloadedPodcastEntry> {
    let dir = podcast_downloads_dir(data_dir);
    std::fs::create_dir_all(&dir)?;
    let ext = if stream_url.to_ascii_lowercase().contains(".mp3") {
        "mp3"
    } else if stream_url.to_ascii_lowercase().contains(".aac") {
        "aac"
    } else {
        "m4a"
    };
    let safe: String = episode.id.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' }).collect();
    let tmp_path = dir.join(format!("{safe}.part"));
    let mut response = http.get(stream_url).header("User-Agent", "Mozilla/5.0")
        .timeout(Duration::from_secs(1800)).send().await?.error_for_status()?;
    anyhow::ensure!(!response.headers().get("content-type").and_then(|s| s.to_str().ok()).is_some_and(|s| s.starts_with("text/") || s.contains("json") || s.contains("mpegurl")), "Invalid audio");
    let mut out = std::io::BufWriter::new(std::fs::File::create(&tmp_path)?);
    use std::io::Write;
    while let Some(chunk) = response.chunk().await? { out.write_all(&chunk)?; }
    out.flush()?;
    drop(out);
    let raw_size = tmp_path.metadata()?.len();
    anyhow::ensure!(raw_size > 1024, "Podcast audio payload too small");
    let encoded = dir.join(format!("{safe}.part.m4a"));
    let (src, dest) = (tmp_path.clone(), encoded.clone());
    let compressed = tokio::task::spawn_blocking(move || {
        let mut cmd = std::process::Command::new("ffmpeg");
        #[cfg(windows)]
        { use std::os::windows::process::CommandExt; cmd.creation_flags(0x08000000); }
        cmd.args(["-nostdin", "-v", "error", "-y", "-protocol_whitelist", "file", "-i"]).arg(src)
            .args(["-vn", "-ac", "1", "-c:a", "aac", "-b:a", "48k"]).arg(&dest)
            .status().is_ok_and(|s| s.success()) && dest.metadata().is_ok_and(|m| m.len() > 1024 && m.len() < raw_size)
    }).await?;
    let file_name = format!("{safe}.{}", if compressed { "m4a" } else { ext });
    let out_path = dir.join(&file_name);
    let _lock = INDEX_LOCK.lock().unwrap();
    std::fs::rename(if compressed { &encoded } else { &tmp_path }, &out_path)?;
    let _ = std::fs::remove_file(if compressed { &tmp_path } else { &encoded });
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let entry = DownloadedPodcastEntry {
        episode: episode.clone(),
        file_name,
        size_bytes: out_path.metadata()?.len(),
        downloaded_at_ms: now_ms,
    };
    let mut entries = list_downloaded_podcasts(data_dir);
    entries.retain(|e| e.episode.id != episode.id);
    entries.insert(0, entry.clone());
    write_index(&dir, &entries)?;
    Ok(entry)
}

pub fn delete_podcast_download(data_dir: &Path, episode_id: &str) -> bool {
    let _lock = INDEX_LOCK.lock().unwrap();
    let dir = podcast_downloads_dir(data_dir);
    let mut entries = list_downloaded_podcasts(data_dir);
    let before = entries.len();
    if let Some(pos) = entries.iter().position(|e| e.episode.id == episode_id) {
        let removed = entries.remove(pos);
        if std::fs::remove_file(dir.join(removed.file_name)).is_err() { return false; }
    }
    if entries.len() != before {
        write_index(&dir, &entries).is_ok()
    } else {
        false
    }
}

fn pct_encode(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

pub async fn fetch_cloud_podcast_offset(http: &reqwest::Client, episode_id: &str) -> Option<(f64, f64)> {
    if episode_id.is_empty() { return None; }
    let url = format!("{}/podcast/offset/{}", crate::lyrics::SPOTUBE_LYRICS_WORKER, pct_encode(episode_id));
    let v: Value = http.get(url).header("User-Agent", "Spotube/Windows").send().await.ok()?.error_for_status().ok()?.json().await.ok()?;
    let off = v["offsetSec"].as_f64().filter(|x| x.is_finite())?;
    let pos = v["positionSec"].as_f64().unwrap_or(0.0);
    Some((off, pos))
}

pub async fn save_cloud_podcast_offset(http: &reqwest::Client, episode_id: &str, offset_sec: f64, position_sec: f64) -> bool {
    if episode_id.is_empty() || !offset_sec.is_finite() || offset_sec.abs() > 1800.0 { return false; }
    let url = format!("{}/podcast/offset/{}", crate::lyrics::SPOTUBE_LYRICS_WORKER, pct_encode(episode_id));
    http.post(url)
        .header("User-Agent", "Spotube/Windows")
        .json(&serde_json::json!({ "offsetSec": offset_sec, "positionSec": position_sec }))
        .send()
        .await
        .is_ok_and(|r| r.status().is_success())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rss_without_spotify_links_keeps_audio_and_deduplicates_guids() {
        let item = r#"<item><guid>episode-1</guid><title>Example</title><enclosure type="audio/mpeg" url="https://example.org/ep.mp3"/></item>"#;
        let feed = parse_rss_episodes(&format!("<rss>{item}{item}</rss>"), &SpotifyPodcastShow::default());
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].audio_preview_url.as_deref(), Some("https://example.org/ep.mp3"));
    }

    #[test]
    fn podcast_hls_builds_vod_master_and_media_playlists() {
        let manifest = serde_json::json!({
            "base_urls": ["https://video-fa.scdn.co/segments/"],
            "initialization_template": "v1/{{profile_id}}/init.{{file_type}}",
            "segment_template": "v1/{{profile_id}}/{{segment_timestamp}}.{{file_type}}",
            "contents": [{
                "encryption_infos": [],
                "start_time_millis": 0,
                "end_time_millis": 12000,
                "segment_length": 4,
                "profiles": [
                    { "id": 1, "file_type": "mp4", "max_bitrate": 128000, "audio_codec": "mp4a.40.2" },
                    { "id": 2, "file_type": "mp4", "max_bitrate": 800000, "video_codec": "avc1.64001f", "video_width": 1280, "video_height": 720 }
                ]
            }]
        });
        let hls = PodcastHls::from_manifest(&manifest, 720, 12000).expect("valid manifest");
        let master = hls.playlist("master.m3u8").unwrap();
        assert!(master.contains("RESOLUTION=1280x720"));
        assert!(master.contains("video-2.m3u8"));
        let video = hls.playlist("video-2.m3u8").unwrap();
        assert!(video.contains("#EXT-X-MAP:URI=\"https://video-fa.scdn.co/segments/v1/2/init.mp4\""));
        assert!(video.contains("/2/8.mp4"));
        assert!(video.contains("#EXT-X-ENDLIST"));
    }

    #[test]
    fn podcast_history_uses_account_order_not_recommendations() {
        let feed = SpotifyPodcastFeed {
            episodes: ["a","b","c"].into_iter().map(|id| SpotifyPodcastEpisode { id: id.into(), ..Default::default() }).collect(),
            sections: vec![SpotifyPodcastSection { title: "Recently played".into(),
                episode_ids: ["b","a","b"].map(String::from).to_vec(), ..Default::default() }],
            ..Default::default()
        };
        assert_eq!(feed.account_history().into_iter().map(|ep| ep.id).collect::<Vec<_>>(), ["b","a"]);
    }

    #[test]
    fn podcast_queue_and_mixed_queue_preserve_order_and_shuffle() {
        let make_ep = |id: &str| SpotifyPodcastEpisode {
            id: id.to_owned(),
            title: format!("Ep {id}"),
            ..Default::default()
        };
        let mut pq = PodcastPlaybackQueue::new(Some(make_ep("a")), Some(vec![make_ep("a"), make_ep("b"), make_ep("c")]));
        pq.enqueue(make_ep("a"));
        pq.enqueue(make_ep("b"));
        assert!(pq.starts_in_audio_mode);
        assert_eq!(pq.upcoming.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), vec!["b", "c"]);
        pq.move_item(0, 1);
        assert_eq!(pq.upcoming.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), vec!["c", "b"]);
        assert_eq!(pq.take_id("c").unwrap().id, "c");
        assert_eq!(pq.go_back().unwrap().id, "a");

        let mut mq = MixedPlaylistQueue::new(
            "pl1".to_owned(),
            "Mix".to_owned(),
            vec![
                MixedPlaylistItem::Track(Track { id: "t1".into(), title: "Song".into(), ..Default::default() }),
                MixedPlaylistItem::Episode(make_ep("e1")),
            ],
            0,
        );
        assert_eq!(mq.rows.len(), 2);
        mq.set_shuffle(true);
        mq.set_shuffle(false);
        assert_eq!(mq.rows[0].key(), "tr:t1");
        assert_eq!(mq.rows[1].key(), "ep:e1");
    }

    #[test]
    fn clip_range_clamps_bounds() {
        let mut r = PodcastClipRange::new(100, 110);
        assert_eq!((r.start, r.end), (95, 110));
        r.trim_start(120);
        assert_eq!(r.start, 109);
        r.trim_end(50, 110);
        assert_eq!(r.end, 110);
    }
}

//! Personal mixed library (Music + Podcast episodes) & iOS wire-compatible `.spotubeplaylist`
//! import/export. Stores per-platform `Library-SPOTIFY.json` / `Library-YOUTUBE.json`.

use std::collections::{HashMap, HashSet};
use std::io::Cursor;
use std::path::{Path, PathBuf};

use base64::Engine;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::model::{Link, Thumb, Track};

pub const MAX_IMPORT_BYTES: usize = 10 * 1024 * 1024;
pub const MAX_COVER_BASE64_BYTES: usize = 256 * 1024;
pub const MAX_COVER_IMPORT_BYTES: usize = 512 * 1024;

fn spotify_entity_id(raw: &str, kind: &str) -> Option<String> {
    let trimmed = raw.trim();
    let prefix = format!("spotify:{kind}:");
    let bare = trimmed
        .strip_prefix(&prefix)
        .or_else(|| if kind == "track" { trimmed.strip_prefix("sp:") } else { None })
        .unwrap_or(trimmed);
    let clean = bare.split(['?', '#']).next().unwrap_or(bare);
    (clean.len() == 22 && clean.bytes().all(|b| b.is_ascii_alphanumeric())).then(|| clean.to_owned())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum LibraryPlatform {
    Youtube,
    Spotify,
}

impl LibraryPlatform {
    pub fn file_name(self) -> &'static str {
        match self {
            Self::Youtube => "Library-YOUTUBE.json",
            Self::Spotify => "Library-SPOTIFY.json",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LibrarySortOrder {
    #[default]
    Recent,
    RecentlyAdded,
    Alphabetical,
}

/// Wire-compatible representation of iOS `TrackItem` inside `.spotubeplaylist`.
/// Required non-optional keys on iOS: `id`, `title`, `artist`, `explicit`, `spotify`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PortableTrackItem {
    pub id: String,
    pub title: String,
    pub artist: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub album: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumb: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_sec: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration: Option<i64>,
    #[serde(default)]
    pub explicit: bool,
    #[serde(default)]
    pub spotify: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub isrc: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub youtube_video_only: Option<bool>,
}

impl PortableTrackItem {
    pub fn is_spotify(&self) -> bool {
        self.spotify || self.id.starts_with("sp:")
    }

    pub fn spotify_track_id(&self) -> &str {
        self.id.strip_prefix("sp:").unwrap_or(&self.id)
    }

    pub fn youtube_video_id(&self) -> Option<&str> {
        let raw = self.id.strip_prefix("yt:").unwrap_or(&self.id);
        (raw.len() == 11 && raw.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')).then_some(raw)
    }

    pub fn library_key(&self) -> String {
        if self.is_spotify() {
            format!("sp:{}", self.spotify_track_id())
        } else {
            format!("yt:{}", self.youtube_video_id().unwrap_or(&self.id))
        }
    }

    pub fn from_track(t: &Track) -> Self {
        let is_sp = t.id.starts_with("sp:");
        let thumb = t.thumbs.iter().max_by_key(|x| x.width).map(|x| x.url.clone()).and_then(sanitize_remote_thumb);
        Self {
            id: t.id.clone(),
            title: t.title.clone(),
            artist: t.artist_line(),
            album: t.album.as_ref().map(|a| a.name.clone()),
            thumb,
            duration_sec: t.duration.map(i64::from),
            duration: t.duration.map(i64::from),
            explicit: t.explicit,
            spotify: is_sp,
            isrc: None,
            local_path: None,
            youtube_video_only: t.video.then_some(true),
        }
    }

    pub fn to_track(&self) -> Track {
        let id = if self.is_spotify() && !self.id.starts_with("sp:") {
            format!("sp:{}", self.id)
        } else {
            self.id.strip_prefix("yt:").unwrap_or(&self.id).to_owned()
        };
        let dur = self.duration_sec.or(self.duration).filter(|&d| d > 0).map(|d| d as u32);
        let thumbs = self
            .thumb
            .as_deref()
            .map(|u| {
                if self.is_spotify() {
                    crate::spotify::spotify_thumbs(u)
                } else {
                    vec![Thumb { url: u.to_owned(), width: 544, height: 544 }]
                }
            })
            .unwrap_or_default();
        Track {
            id,
            title: self.title.clone(),
            artists: self.artist.split(',').map(str::trim).filter(|s| !s.is_empty()).map(|n| Link { name: n.to_owned(), id: None }).collect(),
            album: self.album.as_ref().map(|n| Link { name: n.clone(), id: None }),
            duration: dur,
            thumbs,
            explicit: self.explicit,
            video: self.youtube_video_only.unwrap_or(false),
            ..Default::default()
        }
    }

    pub fn portable_copy(&self) -> Option<Self> {
        let valid = if self.is_spotify() {
            spotify_entity_id(self.spotify_track_id(), "track").is_some()
        } else {
            self.youtube_video_id().is_some()
        };
        if !valid {
            return None;
        }
        let mut copy = self.clone();
        copy.local_path = None;
        copy.thumb = copy.thumb.and_then(sanitize_remote_thumb);
        Some(copy)
    }
}

fn sanitize_remote_thumb(raw: String) -> Option<String> {
    let t = raw.trim();
    if t.is_empty() {
        return None;
    }
    if let Some(id) = t.strip_prefix("spotify:image:") {
        return Some(format!("https://i.scdn.co/image/{id}"));
    }
    let normalized = if t.starts_with("//") {
        format!("https:{t}")
    } else if let Some(rest) = t.strip_prefix("http://") {
        let host = rest.split('/').next().unwrap_or_default();
        if matches!(host, "i.ytimg.com" | "i.scdn.co" | "lh3.googleusercontent.com" | "yt3.ggpht.com" | "img.youtube.com") {
            format!("https://{rest}")
        } else {
            return None;
        }
    } else {
        t.to_owned()
    };
    normalized.starts_with("https://").then_some(normalized)
}

/// Wire-compatible root object of `.spotubeplaylist` matching iOS `PersonalPlaylist`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalPlaylist {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    #[serde(default)]
    pub tracks: Vec<PortableTrackItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub podcast_episodes: Option<Vec<serde_json::Value>>,
}

impl PersonalPlaylist {
    pub fn new(title: String) -> Self {
        Self {
            id: Uuid::new_v4().to_string().to_uppercase(),
            title: title.trim().to_owned(),
            description: String::new(),
            cover: None,
            tracks: Vec::new(),
            podcast_episodes: None,
        }
    }

    pub fn episodes(&self) -> &[serde_json::Value] {
        self.podcast_episodes.as_deref().unwrap_or(&[])
    }

    pub fn item_summary(&self) -> String {
        let tc = self.tracks.len();
        let ec = self.episodes().len();
        match (tc, ec) {
            (0, 0) => "Trống".to_owned(),
            (t, 0) => format!("{t} bài hát"),
            (0, e) => format!("{e} tập"),
            (t, e) => format!("{t} bài hát · {e} tập"),
        }
    }

    pub fn portable_copy(&self) -> Self {
        let mut seen_t = HashSet::new();
        let tracks: Vec<PortableTrackItem> = self
            .tracks
            .iter()
            .filter_map(PortableTrackItem::portable_copy)
            .filter(|t| seen_t.insert(t.library_key()))
            .collect();
        let mut seen_e = HashSet::new();
        let eps: Vec<serde_json::Value> = self
            .episodes()
            .iter()
            .filter_map(|v| {
                let mut obj = v.as_object()?.clone();
                let id = obj.get("id")?.as_str()?;
                if spotify_entity_id(id, "episode").as_deref() != Some(id) || !seen_e.insert(id.to_owned()) {
                    return None;
                }
                obj.remove("previewURL");
                obj.remove("audioPreviewURL");
                obj.insert("videoPreview".to_owned(), serde_json::Value::Bool(false));
                Some(serde_json::Value::Object(obj))
            })
            .collect();
        Self {
            id: self.id.clone(),
            title: self.title.clone(),
            description: self.description.clone(),
            cover: self.cover.clone(),
            tracks,
            podcast_episodes: (!eps.is_empty()).then_some(eps),
        }
    }

    pub fn export_bytes(&self) -> anyhow::Result<Vec<u8>> {
        Ok(serde_json::to_vec(&self.portable_copy())?)
    }

    pub fn import_bytes(data: &[u8], platform: Option<LibraryPlatform>) -> anyhow::Result<Self> {
        anyhow::ensure!(data.len() <= MAX_IMPORT_BYTES, "Tệp playlist vượt quá 10 MB");
        let parsed: Self = serde_json::from_slice(data)?;
        let had_items = !parsed.tracks.is_empty() || !parsed.episodes().is_empty();
        let mut playlist = parsed.portable_copy();
        playlist.title = playlist.title.trim().to_owned();
        anyhow::ensure!(!playlist.title.is_empty(), "Tên playlist trống");
        if let Some(p) = platform {
            playlist.tracks.retain(|t| match p {
                LibraryPlatform::Spotify => t.is_spotify(),
                LibraryPlatform::Youtube => !t.is_spotify(),
            });
            if p == LibraryPlatform::Youtube {
                playlist.podcast_episodes = None;
            }
            anyhow::ensure!(
                !had_items || !playlist.tracks.is_empty() || !playlist.episodes().is_empty(),
                "Playlist không có nội dung cho thư viện đang mở."
            );
        }
        playlist.id = Uuid::new_v4().to_string().to_uppercase();
        if let Some(ref b64) = playlist.cover
            && base64::engine::general_purpose::STANDARD.decode(b64).map_or(true, |bytes| bytes.len() > MAX_COVER_IMPORT_BYTES)
        {
            playlist.cover = None;
        }
        Ok(playlist)
    }

    pub fn export_filename(&self) -> String {
        let mut clean: String = self
            .title
            .chars()
            .take(48)
            .map(|c| if c.is_alphanumeric() || c == ' ' { c } else { '-' })
            .collect();
        clean = clean.trim().to_owned();
        if clean.is_empty() {
            clean = "Playlist".to_owned();
        }
        format!("{clean}.spotubeplaylist")
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EntryActivity {
    #[serde(default)]
    pub added_at: f64,
    #[serde(default)]
    pub opened_at: f64,
    #[serde(default)]
    pub played_at: f64,
    #[serde(default)]
    pub play_count: u64,
}

impl EntryActivity {
    pub fn recent_at(&self) -> f64 {
        self.added_at.max(self.opened_at)
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalLibraryData {
    #[serde(default)]
    pub playlists: Vec<PersonalPlaylist>,
    #[serde(default)]
    pub pinned_ids: HashSet<String>,
    #[serde(default)]
    pub activity: HashMap<String, EntryActivity>,
}

pub struct PersonalLibraryStore {
    dir: PathBuf,
    platform: LibraryPlatform,
    pub data: PersonalLibraryData,
}

impl PersonalLibraryStore {
    pub fn load(data_dir: &Path, platform: LibraryPlatform) -> Self {
        let dir = data_dir.join("personal_library");
        let path = dir.join(platform.file_name());
        let data = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        Self { dir, platform, data }
    }

    pub fn save(&self) {
        let _ = std::fs::create_dir_all(&self.dir);
        let path = self.dir.join(self.platform.file_name());
        let tmp = path.with_extension("json.tmp");
        if let Ok(bytes) = serde_json::to_vec(&self.data) {
            let _ = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, &path));
        }
    }

    pub fn next_title(&self) -> String {
        let base = "Danh sách phát của tôi";
        let lower: HashSet<String> = self.data.playlists.iter().map(|p| p.title.to_lowercase()).collect();
        if !lower.contains(&base.to_lowercase()) {
            return base.to_owned();
        }
        let mut n = 2;
        while lower.contains(&format!("{base} {n}").to_lowercase()) {
            n += 1;
        }
        format!("{base} {n}")
    }

    pub fn create_playlist(&mut self, title: String, description: String, cover: Option<String>) -> PersonalPlaylist {
        let mut p = PersonalPlaylist::new(if title.trim().is_empty() { self.next_title() } else { title });
        p.description = description;
        p.cover = cover;
        let now = crate::unix_secs() as f64;
        self.data.activity.insert(p.id.clone(), EntryActivity { added_at: now, ..Default::default() });
        self.data.playlists.insert(0, p.clone());
        self.save();
        p
    }

    pub fn update_metadata(&mut self, id: &str, title: String, description: String, cover: Option<String>) -> bool {
        let Some(p) = self.data.playlists.iter_mut().find(|p| p.id == id) else { return false };
        let t = title.trim();
        if t.is_empty() {
            return false;
        }
        p.title = t.to_owned();
        p.description = description;
        p.cover = cover;
        self.save();
        true
    }

    pub fn delete_playlist(&mut self, id: &str) {
        self.data.playlists.retain(|p| p.id != id);
        self.data.pinned_ids.remove(id);
        self.data.activity.remove(id);
        self.save();
    }

    pub fn toggle_pin(&mut self, id: &str) {
        if !self.data.pinned_ids.remove(id) {
            self.data.pinned_ids.insert(id.to_owned());
        }
        self.save();
    }

    pub fn add_track(&mut self, playlist_id: &str, track: &Track) -> bool {
        let portable = PortableTrackItem::from_track(track);
        let key = portable.library_key();
        let Some(p) = self.data.playlists.iter_mut().find(|p| p.id == playlist_id) else { return false };
        if p.tracks.iter().any(|t| t.library_key() == key) {
            return false;
        }
        p.tracks.push(portable);
        self.save();
        true
    }

    pub fn sorted_playlists(&self, sort: LibrarySortOrder) -> Vec<&PersonalPlaylist> {
        let mut list: Vec<&PersonalPlaylist> = self.data.playlists.iter().collect();
        list.sort_by(|a, b| {
            let pa = self.data.pinned_ids.contains(&a.id);
            let pb = self.data.pinned_ids.contains(&b.id);
            if pa != pb {
                return pb.cmp(&pa);
            }
            match sort {
                LibrarySortOrder::Recent => {
                    let ra = self.data.activity.get(&a.id).map_or(0.0, EntryActivity::recent_at);
                    let rb = self.data.activity.get(&b.id).map_or(0.0, EntryActivity::recent_at);
                    rb.total_cmp(&ra)
                }
                LibrarySortOrder::RecentlyAdded => {
                    let ra = self.data.activity.get(&a.id).map_or(0.0, |x| x.added_at);
                    let rb = self.data.activity.get(&b.id).map_or(0.0, |x| x.added_at);
                    rb.total_cmp(&ra)
                }
                LibrarySortOrder::Alphabetical => a.title.to_lowercase().cmp(&b.title.to_lowercase()),
            }
        });
        list
    }

    pub fn import_file(&mut self, path: &Path) -> anyhow::Result<PersonalPlaylist> {
        let bytes = std::fs::read(path)?;
        let imported = PersonalPlaylist::import_bytes(&bytes, Some(self.platform))?;
        let now = crate::unix_secs() as f64;
        self.data.activity.insert(imported.id.clone(), EntryActivity { added_at: now, ..Default::default() });
        self.data.playlists.insert(0, imported.clone());
        self.save();
        Ok(imported)
    }
}

/// Center-crop and encode an image file to a 512×512 JPEG base64 string <= 256 KiB.
pub fn encode_cover_image(path: &Path) -> anyhow::Result<String> {
    let img = image::open(path)?;
    let (w, h) = (img.width(), img.height());
    let side = w.min(h);
    let cropped = img.crop_imm((w - side) / 2, (h - side) / 2, side, side);
    let resized = cropped.resize_exact(512, 512, image::imageops::FilterType::Lanczos3);
    for quality in [88u8, 72, 55, 35] {
        let mut buf = Vec::new();
        let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(Cursor::new(&mut buf), quality);
        encoder.encode_image(&resized)?;
        let b64 = base64::engine::general_purpose::STANDARD.encode(&buf);
        if b64.len() <= MAX_COVER_BASE64_BYTES {
            return Ok(b64);
        }
    }
    anyhow::bail!("Ảnh quá lớn. Hãy chọn ảnh khác.")
}

/// Rotating 5-track suggestion slicer matching iOS `PlaylistSuggestions`.
pub fn suggest_page(sources: &[Track], existing_ids: &HashSet<String>, offset: usize) -> Vec<Track> {
    let mut seen = HashSet::new();
    let pool: Vec<Track> = sources
        .iter()
        .filter(|t| !t.id.is_empty() && !t.title.is_empty() && !existing_ids.contains(&t.id) && seen.insert(t.id.clone()))
        .cloned()
        .collect();
    if pool.is_empty() {
        return Vec::new();
    }
    let count = pool.len().min(5);
    (0..count).map(|i| pool[(offset + i) % pool.len()].clone()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spotubeplaylist_matches_ios_wire_schema_and_sanitizes() {
        let ios_json = r#"{
            "id": "11111111-2222-3333-4444-555555555555",
            "title": "  My Mixed List  ",
            "description": "Demo",
            "tracks": [{
                "id": "sp:1234567890123456789012",
                "title": "Song A",
                "artist": "Artist A",
                "duration_sec": 210,
                "explicit": false,
                "spotify": true,
                "local_path": "/tmp/should_strip.flac",
                "thumb": "http://i.scdn.co/image/ab67616d0000b273abc"
            }],
            "podcastEpisodes": [{
                "id": "ABCDEFGHIJKLMNOPQRSTUV",
                "title": "Ep 1",
                "description": "Desc",
                "durationMs": 600000,
                "releaseDate": "2026-01-01",
                "explicit": false,
                "videoPreview": true,
                "previewURL": "https://p.scdn.co/preview.mp4"
            }]
        }"#;
        let imported = PersonalPlaylist::import_bytes(ios_json.as_bytes(), Some(LibraryPlatform::Spotify)).expect("valid iOS JSON");
        assert_eq!(imported.title, "My Mixed List");
        assert_ne!(imported.id, "11111111-2222-3333-4444-555555555555");
        assert_eq!(imported.tracks.len(), 1);
        assert!(imported.tracks[0].local_path.is_none());
        assert_eq!(imported.tracks[0].thumb.as_deref(), Some("https://i.scdn.co/image/ab67616d0000b273abc"));
        assert_eq!(imported.episodes().len(), 1);
        assert_eq!(imported.episodes()[0].get("videoPreview").and_then(|v| v.as_bool()), Some(false));
        assert!(imported.episodes()[0].get("previewURL").is_none());

        // Re-export must keep iOS required keys.
        let out: serde_json::Value = serde_json::from_slice(&imported.export_bytes().unwrap()).unwrap();
        for key in ["id", "title", "description", "tracks"] {
            assert!(out.get(key).is_some(), "missing required root key {key}");
        }
        assert!(out["tracks"][0].get("explicit").is_some());
        assert!(out["tracks"][0].get("spotify").is_some());
        assert!(out["tracks"][0].get("duration_sec").is_some());
        assert!(out["tracks"][0].get("local_path").is_none());
    }
}

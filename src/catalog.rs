//! Cross-catalog metadata and ISRC lookup (`myspoti.catalog.lookup`).
//!
//! Resolves YouTube Music track queries into canonical ISRC / Deezer metadata via
//! public Songlink (Odesli) and Deezer track endpoints, caching matches on disk at
//! `<data_dir>/catalog.json` so lossless extensions share instant hits.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

use serde::{Deserialize, Serialize};

const MAX_CACHE_ENTRIES: usize = 2000;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(6);

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrackQuery {
    #[serde(default)]
    pub video_id: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub artists: Vec<String>,
    #[serde(default)]
    pub artist: Option<String>,
    #[serde(default)]
    pub album: Option<String>,
    #[serde(default)]
    pub duration_ms: Option<u64>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogMeta {
    pub isrc: Option<String>,
    pub deezer_id: Option<u64>,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
    pub track_number: Option<u32>,
    pub total_tracks: Option<u32>,
    pub explicit: Option<bool>,
}

pub struct Client {
    http: reqwest::Client,
    cache_path: PathBuf,
    cache: Mutex<HashMap<String, Option<CatalogMeta>>>,
}

impl Client {
    pub fn new(http: reqwest::Client, data_dir: &std::path::Path) -> Self {
        let cache_path = data_dir.join("catalog.json");
        let cache = std::fs::read_to_string(&cache_path)
            .ok()
            .and_then(|s| serde_json::from_str::<HashMap<String, Option<CatalogMeta>>>(&s).ok())
            .unwrap_or_default();
        Self {
            http,
            cache_path,
            cache: Mutex::new(cache),
        }
    }

    pub async fn lookup(&self, query: &TrackQuery) -> anyhow::Result<Option<CatalogMeta>> {
        let key = cache_key(query);
        if let Some(hit) = self.cache.lock().unwrap().get(&key).cloned()
            && hit.as_ref().is_some_and(|m| m.isrc.is_some())
        {
            return Ok(hit);
        }

        let mut meta = None;
        if let Some(vid) = query.video_id.as_deref().filter(|id| is_youtube_id(id)) {
            meta = self.lookup_via_songlink(vid).await.ok().flatten();
        }
        if meta.as_ref().is_none_or(|m| m.isrc.is_none()) {
            let search_meta = self.lookup_via_deezer_search(query).await.ok().flatten();
            if search_meta.is_some() {
                meta = search_meta;
            }
        }

        {
            let mut guard = self.cache.lock().unwrap();
            if guard.len() >= MAX_CACHE_ENTRIES {
                guard.clear();
            }
            guard.insert(key, meta.clone());
            if let Ok(json) = serde_json::to_string(&*guard) {
                let tmp = self.cache_path.with_extension("json.tmp");
                if std::fs::write(&tmp, json).is_ok() {
                    let _ = std::fs::rename(&tmp, &self.cache_path);
                }
            }
        }
        Ok(meta)
    }

    async fn lookup_via_songlink(&self, video_id: &str) -> anyhow::Result<Option<CatalogMeta>> {
        let yt_url = format!("https://music.youtube.com/watch?v={video_id}");
        let resp = self
            .http
            .get("https://api.song.link/v1-alpha.1/links")
            .query(&[("url", yt_url.as_str()), ("userCountry", "US")])
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await?
            .error_for_status()?
            .json::<serde_json::Value>()
            .await?;

        let entities = match resp["entitiesByUniqueId"].as_object() {
            Some(map) => map,
            None => return Ok(None),
        };
        let deezer_id = entities
            .iter()
            .find_map(|(k, v)| {
                k.starts_with("DEEZER_SONG::")
                    .then(|| v["id"].as_str().and_then(|s| s.parse::<u64>().ok()).or_else(|| v["id"].as_u64()))
                    .flatten()
            });
        let Some(id) = deezer_id else {
            return Ok(None);
        };
        self.fetch_deezer_track(id).await
    }

    async fn lookup_via_deezer_search(&self, query: &TrackQuery) -> anyhow::Result<Option<CatalogMeta>> {
        let title_clean = clean_title(&query.title);
        let artist_primary = primary_artist(query);
        if title_clean.is_empty() {
            return Ok(None);
        }

        let candidates = if !artist_primary.is_empty() {
            let strict = format!(r#"artist:"{artist_primary}" track:"{title_clean}""#);
            let res = self.search_deezer(&strict).await.unwrap_or_default();
            if res.is_empty() {
                self.search_deezer(&format!("{artist_primary} {title_clean}")).await.unwrap_or_default()
            } else {
                res
            }
        } else {
            self.search_deezer(&title_clean).await.unwrap_or_default()
        };

        let Some(best_id) = pick_best_deezer_candidate(&candidates, query, &title_clean, &artist_primary) else {
            return Ok(None);
        };
        self.fetch_deezer_track(best_id).await
    }

    async fn search_deezer(&self, q: &str) -> anyhow::Result<Vec<serde_json::Value>> {
        let resp = self
            .http
            .get("https://api.deezer.com/search/track")
            .query(&[("q", q), ("limit", "10")])
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await?
            .error_for_status()?
            .json::<serde_json::Value>()
            .await?;
        Ok(resp["data"].as_array().cloned().unwrap_or_default())
    }

    async fn fetch_deezer_track(&self, id: u64) -> anyhow::Result<Option<CatalogMeta>> {
        let resp = self
            .http
            .get(format!("https://api.deezer.com/track/{id}"))
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await?
            .error_for_status()?
            .json::<serde_json::Value>()
            .await?;
        if resp.get("error").is_some() {
            return Ok(None);
        }
        let Some(title) = resp["title"].as_str().filter(|s| !s.is_empty()) else {
            return Ok(None);
        };
        let artist = resp["artist"]["name"].as_str().unwrap_or_default().to_owned();
        let isrc = resp["isrc"].as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
        let album = resp["album"]["title"].as_str().filter(|s| !s.is_empty()).map(str::to_owned);
        let duration_ms = resp["duration"].as_u64().filter(|&d| d > 0).map(|d| d * 1000);
        let track_number = resp["track_position"].as_u64().and_then(|v| u32::try_from(v).ok());
        let total_tracks = resp["album"]["nb_tracks"].as_u64().and_then(|v| u32::try_from(v).ok());
        let explicit = resp["explicit_lyrics"].as_bool();
        Ok(Some(CatalogMeta {
            isrc,
            deezer_id: Some(id),
            title: title.to_owned(),
            artist,
            album,
            duration_ms,
            track_number,
            total_tracks,
            explicit,
        }))
    }
}

fn cache_key(query: &TrackQuery) -> String {
    if let Some(vid) = query.video_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        return format!("vid:{vid}");
    }
    let artist = primary_artist(query);
    format!("q:{}:{}", normalize(&query.title), normalize(&artist))
}

fn is_youtube_id(id: &str) -> bool {
    id.len() == 11 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn primary_artist(query: &TrackQuery) -> String {
    let raw = query
        .artists
        .first()
        .map(String::as_str)
        .or(query.artist.as_deref())
        .unwrap_or_default();
    raw.split(&[',', '&', '×'][..]).next().unwrap_or_default().trim().to_owned()
}

fn clean_title(raw: &str) -> String {
    let mut s = raw.trim().to_owned();
    for marker in [
        "(Official Video)",
        "(Official Music Video)",
        "(Official Audio)",
        "(Official Lyric Video)",
        "[Official Video]",
        "[Official Audio]",
        "(Lyrics)",
        "(Audio)",
    ] {
        if let Some(idx) = s.to_ascii_lowercase().find(&marker.to_ascii_lowercase()) {
            s.replace_range(idx..idx + marker.len(), "");
        }
    }
    s.trim().to_owned()
}

fn normalize(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_alphanumeric() || c.is_whitespace())
        .flat_map(char::to_lowercase)
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn pick_best_deezer_candidate(
    candidates: &[serde_json::Value],
    query: &TrackQuery,
    title_clean: &str,
    artist_primary: &str,
) -> Option<u64> {
    let want_title = normalize(title_clean);
    let want_artist = normalize(artist_primary);
    let want_secs = query.duration_ms.map(|d| d / 1000);

    let mut best: Option<(i32, u64)> = None;
    for item in candidates {
        let Some(id) = item["id"].as_u64() else { continue };
        let title = normalize(item["title"].as_str().unwrap_or_default());
        let artist = normalize(item["artist"]["name"].as_str().unwrap_or_default());
        let secs = item["duration"].as_u64().unwrap_or(0);

        let mut score: i32 = 0;
        if title == want_title {
            score += 50;
        } else if !want_title.is_empty() && (title.contains(&want_title) || want_title.contains(&title)) {
            score += 25;
        }
        if !want_artist.is_empty() {
            if artist == want_artist {
                score += 40;
            } else if artist.contains(&want_artist) || want_artist.contains(&artist) {
                score += 20;
            }
        }
        if let Some(ws) = want_secs.filter(|&w| w > 0 && secs > 0) {
            let diff = ws.abs_diff(secs);
            if diff <= 2 {
                score += 30;
            } else if diff <= 6 {
                score += 15;
            } else if diff > 25 {
                score -= 40;
            }
        }
        if score >= 45 && best.is_none_or(|(b, _)| score > b) {
            best = Some((score, id));
        }
    }
    best.map(|(_, id)| id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cleans_youtube_suffixes_and_picks_matching_duration() {
        assert_eq!(clean_title("Thành Đô (Official Audio)"), "Thành Đô");
        let q = TrackQuery {
            title: "Song A (Official Video)".into(),
            artists: vec!["Artist X, Artist Y".into()],
            duration_ms: Some(210_000),
            ..Default::default()
        };
        let candidates = vec![
            serde_json::json!({"id": 1, "title": "Song A", "artist": {"name": "Artist X"}, "duration": 90}),
            serde_json::json!({"id": 2, "title": "Song A", "artist": {"name": "Artist X"}, "duration": 211}),
        ];
        assert_eq!(pick_best_deezer_candidate(&candidates, &q, "Song A", "Artist X"), Some(2));
    }
}

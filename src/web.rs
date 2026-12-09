//! Built-in local HTTP/1.1 server & Web Player (`ytm-rs --web`).
//!
//! Serves a standalone desktop-matched SPA (`web_ui.html`) alongside `/api/*` endpoints
//! backed directly by [`Backend`], [`ExtManager`], [`SpotifyService`], and [`StreamReader`].

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::backend::{ArtistPage, Backend, Collection, Library, SearchResults};
use crate::ext::health::{BufferMode, SmartRoutingPrefs};
use crate::ext::store::StoreEntry;
use crate::ext::{ExtTrackInput, ResolveTraceStep, SourceMode};
use crate::lyrics::{self, LyricsSet};
use crate::mix::QueueMixMode;
use crate::model::{Card, Link, ShelfKind, Target, Thumb, Track};
use crate::spotify::{
    SpotifyArtistPage, SpotifyCard, SpotifyCollection, SpotifyHome, SpotifyLibrary, SpotifyTrack,
    clean_spotify_html,
};
use crate::stream::{KeepAliveGuard, Shared, StreamReader, StreamSourceInfo};

pub const DEFAULT_PORT: u16 = 26541;
const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_CACHED_STREAMS: usize = 6;
const WEB_HTML: &str = include_str!("web_ui.html");

struct CachedStream {
    shared: Arc<Shared>,
    _keep: KeepAliveGuard,
    touched: Instant,
}

#[derive(Default)]
struct StreamCache {
    map: HashMap<String, CachedStream>,
}

impl StreamCache {
    fn get(&mut self, id: &str) -> Option<Arc<Shared>> {
        if let Some(entry) = self.map.get_mut(id) {
            if entry.shared.error().is_none() && entry.shared.is_alive() {
                entry.touched = Instant::now();
                return Some(entry.shared.clone());
            }
            self.map.remove(id);
        }
        None
    }

    fn insert(&mut self, id: String, shared: Arc<Shared>) {
        let keep = shared.keep_alive();
        self.map.insert(
            id,
            CachedStream {
                shared,
                _keep: keep,
                touched: Instant::now(),
            },
        );
        while self.map.len() > MAX_CACHED_STREAMS {
            if let Some(oldest) = self
                .map
                .iter()
                .min_by_key(|(_, v)| v.touched)
                .map(|(k, _)| k.clone())
            {
                self.map.remove(&oldest);
            } else {
                break;
            }
        }
    }

    fn clear(&mut self) {
        self.map.clear();
    }
}

#[derive(Clone)]
pub struct WebState {
    backend: Arc<Backend>,
    streams: Arc<Mutex<StreamCache>>,
}

impl WebState {
    pub fn new(backend: Arc<Backend>) -> Self {
        Self {
            backend,
            streams: Arc::new(Mutex::new(StreamCache::default())),
        }
    }
}

/// Runs the local HTTP/1.1 Web Player server until shutdown or error.
pub async fn serve(backend: Arc<Backend>, addr: SocketAddr, open_browser: bool) -> anyhow::Result<()> {
    let listener = TcpListener::bind(addr).await?;
    let bound = listener.local_addr()?;
    let url = format!("http://127.0.0.1:{}/", bound.port());
    log::info!("web local player listening at {url}");
    eprintln!("ytm-rs Web Local Player listening at {url}");
    eprintln!("Press Ctrl+C to stop.");

    if open_browser {
        open_in_default_browser(&url);
    }

    let state = WebState::new(backend);
    loop {
        let (socket, _) = listener.accept().await?;
        let st = state.clone();
        tokio::spawn(async move {
            if let Err(e) = handle_connection(socket, st).await {
                log::debug!("web connection ended: {e}");
            }
        });
    }
}

fn open_in_default_browser(url: &str) {
    #[cfg(windows)]
    {
        let _ = std::process::Command::new("cmd").args(["/C", "start", "", url]).spawn();
    }
    #[cfg(target_os = "macos")]
    {
        let _ = std::process::Command::new("open").arg(url).spawn();
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let _ = std::process::Command::new("xdg-open").arg(url).spawn();
    }
}

struct ParsedRequest {
    method: String,
    path: String,
    query: HashMap<String, String>,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

async fn read_request(socket: &mut TcpStream) -> anyhow::Result<Option<ParsedRequest>> {
    let mut buf = Vec::with_capacity(4096);
    let mut header_end = None;
    let mut tmp = [0u8; 4096];

    while header_end.is_none() {
        let n = socket.read(&mut tmp).await?;
        if n == 0 {
            return Ok(None);
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_header_end(&buf) {
            header_end = Some(pos);
            break;
        }
        anyhow::ensure!(buf.len() <= 64 * 1024, "request headers too large");
    }

    let hdr_end = header_end.unwrap();
    let head_str = String::from_utf8_lossy(&buf[..hdr_end]);
    let mut lines = head_str.split("\r\n");
    let req_line = lines.next().ok_or_else(|| anyhow::anyhow!("missing request line"))?;
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_ascii_uppercase();
    let raw_target = parts.next().unwrap_or("/");

    let (raw_path, raw_query) = raw_target.split_once('?').unwrap_or((raw_target, ""));
    let path = url_decode(raw_path);
    let query = parse_query_string(raw_query);

    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
        }
    }

    let content_len: usize = headers
        .get("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    anyhow::ensure!(content_len <= MAX_BODY_BYTES, "request body exceeds limit");

    let body_start = hdr_end + 4;
    let mut body = Vec::with_capacity(content_len);
    if buf.len() > body_start {
        let take = (buf.len() - body_start).min(content_len);
        body.extend_from_slice(&buf[body_start..body_start + take]);
    }
    while body.len() < content_len {
        let n = socket.read(&mut tmp).await?;
        if n == 0 {
            break;
        }
        let need = (content_len - body.len()).min(n);
        body.extend_from_slice(&tmp[..need]);
    }

    Ok(Some(ParsedRequest {
        method,
        path,
        query,
        headers,
        body,
    }))
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn parse_query_string(raw: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for pair in raw.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        out.insert(url_decode(k), url_decode(v));
    }
    out
}

fn url_decode(s: &str) -> String {
    let mut bytes = Vec::with_capacity(s.len());
    let raw = s.as_bytes();
    let mut i = 0;
    while i < raw.len() {
        match raw[i] {
            b'+' => {
                bytes.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < raw.len() => {
                if let (Some(h), Some(l)) = (from_hex(raw[i + 1]), from_hex(raw[i + 2])) {
                    bytes.push((h << 4) | l);
                    i += 3;
                    continue;
                }
                bytes.push(raw[i]);
                i += 1;
            }
            b => {
                bytes.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

fn from_hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

async fn write_bytes_response(
    socket: &mut TcpStream,
    status: &str,
    content_type: &str,
    body: &[u8],
    head_only: bool,
) -> anyhow::Result<()> {
    let hdr = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        body.len()
    );
    socket.write_all(hdr.as_bytes()).await?;
    if !head_only && !body.is_empty() {
        socket.write_all(body).await?;
    }
    socket.flush().await?;
    Ok(())
}

async fn write_json(socket: &mut TcpStream, status: &str, value: Value) -> anyhow::Result<()> {
    let bytes = serde_json::to_vec(&value)?;
    write_bytes_response(socket, status, "application/json; charset=utf-8", &bytes, false).await
}

async fn write_error(socket: &mut TcpStream, status: &str, msg: &str) -> anyhow::Result<()> {
    write_json(socket, status, json!({ "error": msg })).await
}

async fn handle_connection(mut socket: TcpStream, state: WebState) -> anyhow::Result<()> {
    let Some(req) = read_request(&mut socket).await? else {
        return Ok(());
    };

    let head_only = req.method == "HEAD";
    if req.path == "/" || req.path == "/index.html" {
        return write_bytes_response(
            &mut socket,
            "200 OK",
            "text/html; charset=utf-8",
            WEB_HTML.as_bytes(),
            head_only,
        )
        .await;
    }

    if req.path == "/api/audio" && (req.method == "GET" || head_only) {
        return handle_audio_stream(&mut socket, &state, &req, head_only).await;
    }

    match dispatch_api(&state, &req).await {
        Ok(val) => write_json(&mut socket, "200 OK", val).await,
        Err(e) => write_error(&mut socket, "400 Bad Request", &e.to_string()).await,
    }
}

async fn dispatch_api(state: &WebState, req: &ParsedRequest) -> anyhow::Result<Value> {
    let b = &state.backend;
    let body_json: Value = if req.body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&req.body).unwrap_or(Value::Null)
    };
    let qparam = |k: &str| req.query.get(k).map(String::as_str).unwrap_or("").trim().to_owned();

    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/api/status") => {
            let ytm_signed = b.is_ytm_signed_in();
            let (ytm_name, ytm_avatar) = if ytm_signed {
                b.web_ytm_account().await.unwrap_or((None, None))
            } else {
                (None, None)
            };
            let sp = b.spotify();
            let sp_signed = sp.has_cookie();
            let (sp_name, sp_avatar) = sp.profile_badge();
            Ok(json!({
                "ytm": { "signed_in": ytm_signed, "name": ytm_name, "avatar": ytm_avatar },
                "spotify": { "signed_in": sp_signed, "name": sp_name, "avatar": sp_avatar },
                "downloads_dir": crate::downloads::folder().to_string_lossy(),
            }))
        }

        // YouTube Music API
        ("GET", "/api/ytm/home") => {
            let params = qparam("params");
            let home = b.web_ytm_home((!params.is_empty()).then_some(params.as_str())).await?;
            Ok(ytm_home_to_json(&home))
        }
        ("GET", "/api/ytm/home_more") => {
            let token = qparam("token");
            anyhow::ensure!(!token.is_empty(), "missing continuation token");
            let home = b.web_ytm_home_more(&token).await?;
            Ok(ytm_home_to_json(&home))
        }
        ("GET", "/api/ytm/suggest") => {
            let q = qparam("q");
            let (suggestions, hits) = b.web_ytm_suggest(&q).await?;
            let sugs: Vec<Value> = suggestions
                .into_iter()
                .map(|s| json!({ "text": s.text, "forget": s.forget }))
                .collect();
            let cards: Vec<Value> = hits.iter().map(card_to_json).collect();
            Ok(json!({ "suggestions": sugs, "hits": cards }))
        }
        ("GET", "/api/ytm/search") => {
            let q = qparam("q");
            anyhow::ensure!(!q.is_empty(), "query is empty");
            let res = b.web_ytm_search(&q).await?;
            Ok(ytm_search_to_json(&res))
        }
        ("GET", "/api/ytm/library") => {
            let lib = b.web_ytm_library().await?;
            Ok(ytm_library_to_json(&lib))
        }
        ("GET", "/api/ytm/album") => {
            let id = qparam("id");
            let col = b.web_ytm_album(&id).await?;
            Ok(ytm_collection_to_json(&col))
        }
        ("GET", "/api/ytm/playlist") => {
            let id = qparam("id");
            let col = b.web_ytm_playlist(&id).await?;
            Ok(ytm_collection_to_json(&col))
        }
        ("GET", "/api/ytm/artist") => {
            let id = qparam("id");
            let art = b.web_ytm_artist(&id).await?;
            Ok(ytm_artist_to_json(&art))
        }
        ("POST", "/api/ytm/create_playlist") => {
            let title = body_json["title"].as_str().unwrap_or("").trim();
            anyhow::ensure!(!title.is_empty(), "playlist title is required");
            let tracks: Vec<String> = body_json["tracks"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect();
            let id = b.web_ytm_create_playlist(title, &tracks).await?;
            Ok(json!({ "id": id }))
        }
        ("POST", "/api/ytm/add_to_playlist") => {
            let pid = body_json["playlist_id"].as_str().unwrap_or("");
            let tid = body_json["track_id"].as_str().unwrap_or("");
            let ok = b.web_ytm_add_to_playlist(pid, &[tid.to_owned()]).await?;
            Ok(json!({ "ok": ok }))
        }

        // Spotify API
        ("GET", "/api/spotify/home") => {
            let home = b.spotify().home().await?;
            Ok(sp_home_to_json(&home))
        }
        ("GET", "/api/spotify/library") => {
            let lib = b.spotify().library().await?;
            Ok(sp_library_to_json(&lib))
        }
        ("GET", "/api/spotify/suggest") => {
            let q = qparam("q");
            let (terms, hits) = b.spotify().suggest(&q).await?;
            let sugs: Vec<Value> = terms
                .into_iter()
                .map(|text| json!({ "text": text, "forget": Value::Null }))
                .collect();
            let cards: Vec<Value> = hits.iter().map(card_to_json).collect();
            Ok(json!({ "suggestions": sugs, "hits": cards }))
        }
        ("GET", "/api/spotify/search") => {
            let q = qparam("q");
            let res = b.spotify().search(&q).await?;
            Ok(json!({
                "query": res.query,
                "tracks": res.tracks.iter().map(sp_track_to_json).collect::<Vec<_>>(),
                "albums": res.albums.iter().map(sp_card_to_json).collect::<Vec<_>>(),
                "artists": res.artists.iter().map(sp_card_to_json).collect::<Vec<_>>(),
                "playlists": res.playlists.iter().map(sp_card_to_json).collect::<Vec<_>>(),
            }))
        }
        ("GET", "/api/spotify/playlist") => {
            let id = qparam("id");
            let col = b.spotify().playlist(&id).await?;
            Ok(sp_collection_to_json(&col))
        }
        ("GET", "/api/spotify/album") => {
            let id = qparam("id");
            let col = b.spotify().album(&id).await?;
            Ok(sp_collection_to_json(&col))
        }
        ("GET", "/api/spotify/artist") => {
            let id = qparam("id");
            let art = b.spotify().artist(&id).await?;
            Ok(sp_artist_to_json(&art))
        }
        ("POST", "/api/spotify/create_playlist") => {
            let title = body_json["title"].as_str().unwrap_or("").trim();
            anyhow::ensure!(!title.is_empty(), "playlist title is required");
            let tracks: Vec<String> = body_json["tracks"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect();
            let card = b.spotify().create_playlist(title, "", false, &tracks).await?;
            Ok(sp_card_to_json(&card))
        }
        ("POST", "/api/spotify/add_to_playlist") => {
            let pid = body_json["playlist_id"].as_str().unwrap_or("");
            let tid = body_json["track_id"].as_str().unwrap_or("");
            b.spotify().add_to_playlist(pid, &[tid.to_owned()]).await?;
            Ok(json!({ "ok": true }))
        }

        // Platform-aware Likes & Ratings
        ("GET", "/api/rating") => {
            let id = qparam("id");
            let liked = if id.starts_with("sp:") {
                b.spotify().is_liked(&id)
            } else {
                matches!(b.web_ytm_song_rating(&id).await, Some(crate::ytm::SongRating::Like))
            };
            Ok(json!({ "liked": liked }))
        }
        ("POST", "/api/like") => {
            let id = body_json["id"].as_str().unwrap_or("");
            let like = body_json["like"].as_bool().unwrap_or(true);
            anyhow::ensure!(!id.is_empty(), "track id required");
            if id.starts_with("sp:") {
                b.spotify().set_liked(id, like).await?;
            } else {
                b.web_ytm_like(id, like).await?;
            }
            Ok(json!({ "ok": true, "liked": like }))
        }

        // Audio Preparation, Info, Mix, Lyrics & Downloads
        ("POST", "/api/track/prepare") => {
            let track = parse_track_value(&body_json["track"])?;
            let id = track.id.clone();
            b.remember_track(&track);
            let shared = b.web_open_stream(&id).await?;
            let warm = shared.clone();
            let _ = tokio::task::spawn_blocking(move || warm.warm_head(Duration::from_millis(650))).await;
            state.streams.lock().unwrap().insert(id.clone(), shared.clone());
            Ok(json!({
                "stream_id": id,
                "total": shared.total,
                "duration_ms": shared.duration_ms,
                "lossless": shared.ext_lossless,
                "info": shared.get_info().as_ref().map(stream_info_to_json),
            }))
        }
        ("GET", "/api/stream_info") => {
            let id = qparam("id");
            let shared = state.streams.lock().unwrap().get(&id);
            Ok(json!({
                "info": shared.and_then(|s| s.get_info()).as_ref().map(stream_info_to_json)
            }))
        }
        ("POST", "/api/mix") => {
            let track = parse_track_value(&body_json["track"])?;
            let mode_str = body_json["mode"].as_str().unwrap_or("similar");
            let param = body_json["param"].as_str().unwrap_or("").trim();
            let key = if param.is_empty() {
                mode_str.to_owned()
            } else {
                format!("{mode_str}:{param}")
            };
            let mode = QueueMixMode::from_key(&key);
            let tracks = b.web_radio_mix(&track, &mode).await?;
            Ok(json!({
                "mode": mode.key(),
                "tracks": tracks.iter().map(track_to_json).collect::<Vec<_>>(),
            }))
        }
        ("POST", "/api/lyrics") => {
            let track = parse_track_value(&body_json["track"])?;
            let set = b.web_fetch_lyrics(&track).await;
            Ok(lyrics_set_to_json(&set))
        }
        ("POST", "/api/lyrics/extras") => {
            let video_id = body_json["video_id"].as_str().unwrap_or("");
            let source = body_json["source"].as_str().unwrap_or("");
            let target = body_json["target"].as_str().unwrap_or("en");
            let lang = body_json["lang"].as_str();
            let lines: Vec<String> = body_json["lines"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect();
            let extras = b.web_lyrics_extras(video_id, source, &lines, lang, target).await;
            Ok(serde_json::to_value(extras)?)
        }
        ("GET", "/api/downloads") => {
            let folder = crate::downloads::folder();
            let tracks = tokio::task::spawn_blocking(crate::downloads::all).await?;
            Ok(json!({
                "folder": folder.to_string_lossy(),
                "tracks": tracks.iter().map(track_to_json).collect::<Vec<_>>(),
            }))
        }
        ("POST", "/api/download") => {
            let track = parse_track_value(&body_json["track"])?;
            let path = b.web_download_track(&track).await?;
            Ok(json!({ "ok": true, "path": path.to_string_lossy() }))
        }

        // Extensions & Smart Routing
        ("GET", "/api/ext/state") => Ok(ext_state_json(b)),
        ("POST", "/api/ext/source_mode") => {
            let mode = match body_json["mode"].as_str().unwrap_or("auto") {
                "pinned" => SourceMode::Pinned {
                    id: body_json["id"].as_str().unwrap_or("").to_owned(),
                },
                "native-only" => SourceMode::NativeOnly,
                _ => SourceMode::Auto,
            };
            b.ext().set_source_mode(mode);
            state.streams.lock().unwrap().clear();
            Ok(ext_state_json(b))
        }
        ("POST", "/api/ext/prefs") => {
            let prefs: SmartRoutingPrefs = serde_json::from_value(body_json)?;
            b.ext().health().set_prefs(prefs);
            Ok(ext_state_json(b))
        }
        ("POST", "/api/ext/enable") => {
            let id = body_json["id"].as_str().unwrap_or("");
            let en = body_json["enabled"].as_bool().unwrap_or(true);
            b.ext().set_enabled(id, en);
            Ok(ext_state_json(b))
        }
        ("POST", "/api/ext/move") => {
            let id = body_json["id"].as_str().unwrap_or("");
            let delta = body_json["delta"].as_i64().unwrap_or(0) as isize;
            b.ext().move_priority(id, delta);
            Ok(ext_state_json(b))
        }
        ("POST", "/api/ext/setting") => {
            let id = body_json["id"].as_str().unwrap_or("");
            let key = body_json["key"].as_str().unwrap_or("");
            let val = body_json["value"].clone();
            b.ext().set_setting(id, key, val);
            Ok(json!({ "ok": true }))
        }
        ("POST", "/api/ext/button") => {
            let id = body_json["id"].as_str().unwrap_or("");
            let key = body_json["key"].as_str().unwrap_or("");
            b.ext().click_button(id, key);
            Ok(json!({ "ok": true }))
        }
        ("POST", "/api/ext/test") => {
            let title = body_json["title"].as_str().unwrap_or("").to_owned();
            let artist = body_json["artist"].as_str().unwrap_or("").to_owned();
            let isrc = body_json["isrc"].as_str().map(str::to_owned).filter(|s| !s.is_empty());
            let rep = b
                .ext()
                .test_track(ExtTrackInput {
                    id: String::new(),
                    title,
                    artists: if artist.is_empty() { vec![] } else { vec![artist.clone()] },
                    artist,
                    album: None,
                    duration_ms: None,
                    isrc,
                    explicit: None,
                    ahead: false,
                    again: false,
                    test: true,
                    quality: None,
                })
                .await;
            Ok(json!({
                "track_label": rep.track_label,
                "isrc": rep.isrc,
                "elapsed_ms": rep.elapsed_ms,
                "resolved": rep.resolved.map(|r| json!({
                    "ext_id": r.ext_id,
                    "ext_name": r.ext_name,
                    "provider": r.provider,
                    "codec": r.codec,
                    "bit_depth": r.bit_depth,
                    "sample_rate": r.sample_rate,
                    "bitrate_kbps": r.bitrate_kbps,
                    "lossless": r.lossless,
                })),
                "trace": rep.trace.iter().map(trace_step_to_json).collect::<Vec<_>>(),
            }))
        }
        ("GET", "/api/ext/store") => {
            let (repos, entries) = b.ext().store_snapshot();
            Ok(json!({ "repos": repos, "entries": entries }))
        }
        ("POST", "/api/ext/store/add") => {
            let url = body_json["url"].as_str().unwrap_or("");
            let count = b.ext().add_store_repo(url).await?;
            Ok(json!({ "count": count }))
        }
        ("POST", "/api/ext/store/refresh") => {
            b.ext().refresh_all_stores().await?;
            let (repos, entries) = b.ext().store_snapshot();
            Ok(json!({ "repos": repos, "entries": entries }))
        }
        ("POST", "/api/ext/store/remove") => {
            let url = body_json["url"].as_str().unwrap_or("");
            b.ext().remove_store_repo(url);
            Ok(json!({ "ok": true }))
        }
        ("POST", "/api/ext/store/install") => {
            let entry: StoreEntry = serde_json::from_value(body_json["entry"].clone())?;
            let id = b.ext().install_store_entry(&entry).await?;
            Ok(json!({ "id": id }))
        }

        _ => anyhow::bail!("not found: {} {}", req.method, req.path),
    }
}

async fn handle_audio_stream(
    socket: &mut TcpStream,
    state: &WebState,
    req: &ParsedRequest,
    head_only: bool,
) -> anyhow::Result<()> {
    let id = req.query.get("id").map(String::as_str).unwrap_or("").trim();
    if id.is_empty() {
        return write_error(socket, "400 Bad Request", "missing track id").await;
    }

    let cached = state.streams.lock().unwrap().get(id);
    let shared = match cached {
        Some(s) => s,
        None => {
            let s = state.backend.web_open_stream(id).await?;
            let warm = s.clone();
            let _ = tokio::task::spawn_blocking(move || warm.warm_head(Duration::from_millis(650))).await;
            state.streams.lock().unwrap().insert(id.to_owned(), s.clone());
            s
        }
    };

    if let Some(err) = shared.error() {
        return write_error(socket, "502 Bad Gateway", &err).await;
    }

    let head = shared.peek_head_bytes(64).unwrap_or_default();
    let mime = sniff_mime(&head, &shared);

    // Segmented DASH / YouTube chunked audio stream
    if let Some(segs) = &shared.segments
        && (shared.total == 0 || shared.dash_flac)
    {
        let n_segs = segs.len();
        let hdr = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: {mime}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        );
        socket.write_all(hdr.as_bytes()).await?;
        if head_only {
            socket.flush().await?;
            return Ok(());
        }
        let (tx, mut rx) = tokio::sync::mpsc::channel::<std::io::Result<Vec<u8>>>(4);
        let sh = shared.clone();
        tokio::task::spawn_blocking(move || {
            let mut reader = StreamReader::new(sh);
            for i in 0..n_segs {
                match reader.block_at(i) {
                    Ok(bytes) => {
                        if tx.blocking_send(Ok(bytes.to_vec())).is_err() {
                            break;
                        }
                    }
                    Err(e) => {
                        let _ = tx.blocking_send(Err(e));
                        break;
                    }
                }
            }
        });
        while let Some(res) = rx.recv().await {
            let chunk = res?;
            socket.write_all(&chunk).await?;
        }
        socket.flush().await?;
        return Ok(());
    }

    // Single-file progressive HTTP 200 / 206 Partial Content stream
    let total = shared.total;
    if total == 0 {
        return write_error(socket, "502 Bad Gateway", "empty stream").await;
    }

    let range_hdr = req.headers.get("range").map(String::as_str);
    let (start, end, is_partial) = match range_hdr {
        Some(raw) => match parse_range_header(raw, total) {
            Some(r) => (r.0, r.1, true),
            None => {
                let hdr = format!(
                    "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                );
                socket.write_all(hdr.as_bytes()).await?;
                socket.flush().await?;
                return Ok(());
            }
        },
        None => (0, total - 1, false),
    };

    let len = end - start + 1;
    let status = if is_partial { "206 Partial Content" } else { "200 OK" };
    let extra = if is_partial {
        format!("Content-Range: bytes {start}-{end}/{total}\r\n")
    } else {
        String::new()
    };
    let hdr = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {mime}\r\nAccept-Ranges: bytes\r\n{extra}Content-Length: {len}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
    );
    socket.write_all(hdr.as_bytes()).await?;
    if head_only {
        socket.flush().await?;
        return Ok(());
    }

    let (tx, mut rx) = tokio::sync::mpsc::channel::<std::io::Result<Vec<u8>>>(4);
    let sh = shared.clone();
    tokio::task::spawn_blocking(move || {
        let mut reader = StreamReader::new(sh);
        if start > 0
            && let Err(e) = reader.seek(SeekFrom::Start(start))
        {
            let _ = tx.blocking_send(Err(e));
            return;
        }
        let mut remaining = len;
        let mut buf = vec![0u8; 64 * 1024];
        while remaining > 0 {
            let want = (remaining as usize).min(buf.len());
            match reader.read(&mut buf[..want]) {
                Ok(0) => break,
                Ok(n) => {
                    remaining -= n as u64;
                    if tx.blocking_send(Ok(buf[..n].to_vec())).is_err() {
                        break;
                    }
                }
                Err(e) => {
                    let _ = tx.blocking_send(Err(e));
                    break;
                }
            }
        }
    });

    while let Some(res) = rx.recv().await {
        let chunk = res?;
        socket.write_all(&chunk).await?;
    }
    socket.flush().await?;
    Ok(())
}

/// Parses HTTP `Range: bytes=start-end` into an inclusive `(start, end)` pair.
pub fn parse_range_header(header: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 {
        return None;
    }
    let spec = header.trim().strip_prefix("bytes=")?;
    let first = spec.split(',').next()?.trim();
    let (s_str, e_str) = first.split_once('-')?;
    if s_str.is_empty() {
        let suffix: u64 = e_str.trim().parse().ok()?;
        if suffix == 0 {
            return None;
        }
        let start = total.saturating_sub(suffix);
        return Some((start, total - 1));
    }
    let start: u64 = s_str.trim().parse().ok()?;
    if start >= total {
        return None;
    }
    let end = if e_str.trim().is_empty() {
        total - 1
    } else {
        e_str.trim().parse::<u64>().ok()?.min(total - 1)
    };
    (start <= end).then_some((start, end))
}

/// Sniffs browser-playable audio Content-Type from magic header bytes + stream flags.
pub fn sniff_mime(head: &[u8], shared: &Shared) -> &'static str {
    if head.starts_with(b"fLaC") {
        return "audio/flac";
    }
    if head.starts_with(b"ID3") || (head.len() >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0) {
        return "audio/mpeg";
    }
    if head.starts_with(b"OggS") {
        return "audio/ogg";
    }
    if head.starts_with(&[0x1A, 0x45, 0xDF, 0xA3]) {
        return "audio/webm";
    }
    if head.len() >= 8 && &head[4..8] == b"ftyp" {
        return "audio/mp4";
    }
    if shared.dash_flac {
        "audio/mp4"
    } else if shared.ext_lossless {
        "audio/flac"
    } else if shared.opus {
        "audio/webm"
    } else {
        "audio/mp4"
    }
}

// ---------- JSON Converters ----------

fn parse_track_value(v: &Value) -> anyhow::Result<Track> {
    let id = v["id"].as_str().unwrap_or("").trim().to_owned();
    anyhow::ensure!(!id.is_empty(), "track.id is missing");
    let title = v["title"].as_str().unwrap_or("Untitled").to_owned();
    let artists: Vec<Link> = if let Some(arr) = v["artists"].as_array() {
        arr.iter()
            .filter_map(|item| {
                if let Some(name) = item.as_str() {
                    Some(Link { name: name.to_owned(), id: None })
                } else {
                    item["name"].as_str().map(|name| Link {
                        name: name.to_owned(),
                        id: item["id"].as_str().map(str::to_owned),
                    })
                }
            })
            .collect()
    } else if let Some(artist) = v["artist"].as_str()
        && !artist.is_empty()
    {
        vec![Link { name: artist.to_owned(), id: None }]
    } else {
        Vec::new()
    };

    let album = if v["album"].is_object() {
        v["album"]["name"].as_str().map(|name| Link {
            name: name.to_owned(),
            id: v["album"]["id"].as_str().map(str::to_owned),
        })
    } else {
        v["album"].as_str().map(|name| Link { name: name.to_owned(), id: None })
    };

    let thumbs: Vec<Thumb> = serde_json::from_value(v["thumbs"].clone()).unwrap_or_default();
    let duration = v["duration_sec"]
        .as_u64()
        .or_else(|| v["duration"].as_u64())
        .map(|d| d as u32);
    Ok(Track {
        id,
        title,
        artists,
        album,
        duration,
        thumbs,
        track_nr: None,
        plays: None,
        music_video: v["music_video"].as_bool().unwrap_or(false),
        video: false,
        explicit: v["explicit"].as_bool().unwrap_or(false),
        stands_for: None,
    })
}

fn track_to_json(t: &Track) -> Value {
    json!({
        "id": t.id,
        "title": t.title,
        "artist": t.artist_line(),
        "artists": t.artists,
        "album": t.album,
        "thumbs": t.thumbs,
        "duration_sec": t.duration,
        "explicit": t.explicit,
        "music_video": t.music_video,
    })
}

fn card_to_json(c: &Card) -> Value {
    let target = match &c.target {
        Target::Song(t) => json!({ "Song": track_to_json(t) }),
        Target::Album(id) => json!({ "Album": id }),
        Target::Playlist(id) => json!({ "Playlist": id }),
        Target::Artist(id) => json!({ "Artist": id }),
    };
    json!({
        "title": c.title,
        "subtitle": c.subtitle,
        "thumbs": c.thumbs,
        "round": c.round,
        "links": c.links,
        "target": target,
    })
}

fn ytm_home_to_json(h: &crate::ytm::HomePage) -> Value {
    let chips: Vec<Value> = h
        .chips
        .iter()
        .map(|c| {
            json!({
                "label": c.title,
                "params": c.params.as_deref().unwrap_or(""),
                "active": c.selected,
            })
        })
        .collect();
    let shelves: Vec<Value> = h
        .shelves
        .iter()
        .map(|s| match &s.kind {
            ShelfKind::Cards(cards) => json!({
                "title": s.title,
                "cards": cards.iter().map(card_to_json).collect::<Vec<_>>(),
            }),
            ShelfKind::Songs { tracks, .. } => json!({
                "title": s.title,
                "songs": tracks.iter().map(track_to_json).collect::<Vec<_>>(),
            }),
        })
        .collect();
    json!({
        "chips": chips,
        "shelves": shelves,
        "continuation": h.continuation,
    })
}

fn ytm_search_to_json(s: &SearchResults) -> Value {
    json!({
        "query": s.query,
        "tracks": s.tracks.iter().map(track_to_json).collect::<Vec<_>>(),
        "videos": s.videos.iter().map(track_to_json).collect::<Vec<_>>(),
        "albums": s.albums.iter().map(card_to_json).collect::<Vec<_>>(),
        "artists": s.artists.iter().map(card_to_json).collect::<Vec<_>>(),
        "playlists": s.playlists.iter().map(card_to_json).collect::<Vec<_>>(),
    })
}

fn ytm_library_to_json(lib: &Library) -> Value {
    json!({
        "playlists": lib.playlists.iter().map(card_to_json).collect::<Vec<_>>(),
        "albums": lib.albums.iter().map(card_to_json).collect::<Vec<_>>(),
        "artists": lib.artists.iter().map(card_to_json).collect::<Vec<_>>(),
        "podcasts": lib.podcasts.iter().map(card_to_json).collect::<Vec<_>>(),
    })
}

fn ytm_collection_to_json(c: &Collection) -> Value {
    json!({
        "id": c.id,
        "is_album": c.is_album,
        "title": c.title,
        "subtitle": c.subtitle,
        "artists": c.artists,
        "description": c.description,
        "thumbs": c.thumbs,
        "tracks": c.tracks.iter().map(track_to_json).collect::<Vec<_>>(),
        "owned": c.owned,
    })
}

fn ytm_artist_to_json(a: &ArtistPage) -> Value {
    let releases: Vec<Value> = a
        .releases
        .iter()
        .map(|r| {
            json!({
                "title": r.title,
                "cards": r.cards.iter().map(card_to_json).collect::<Vec<_>>(),
            })
        })
        .collect();
    json!({
        "id": a.id,
        "name": a.name,
        "banner": a.banner,
        "subscribers": a.subscribers,
        "subscribed": a.subscribed,
        "description": a.description,
        "top": a.top.iter().map(track_to_json).collect::<Vec<_>>(),
        "releases": releases,
        "playlists": a.playlists.iter().map(card_to_json).collect::<Vec<_>>(),
        "similar": a.similar.iter().map(card_to_json).collect::<Vec<_>>(),
    })
}

fn sp_track_to_json(t: &SpotifyTrack) -> Value {
    let tr = t.to_track();
    json!({
        "id": tr.id,
        "title": tr.title,
        "artist": tr.artist_line(),
        "artists": tr.artists,
        "album": tr.album,
        "thumbs": tr.thumbs,
        "duration_sec": tr.duration,
        "explicit": tr.explicit,
        "music_video": tr.music_video,
        "isrc": t.isrc,
        "spotify": true,
    })
}

fn sp_home_to_json(h: &SpotifyHome) -> Value {
    let shelves: Vec<Value> = h
        .shelves
        .iter()
        .map(|s| {
            json!({
                "title": s.title,
                "cards": s.cards.iter().map(sp_card_to_json).collect::<Vec<_>>(),
            })
        })
        .collect();
    json!({
        "signed_in": h.signed_in,
        "display_name": h.display_name,
        "avatar_url": h.avatar_url,
        "greeting": h.greeting,
        "recommended_tracks": h.recommended_tracks.iter().map(sp_track_to_json).collect::<Vec<_>>(),
        "recently_played": h.recently_played.iter().map(sp_track_to_json).collect::<Vec<_>>(),
        "shelves": shelves,
    })
}

fn sp_library_to_json(lib: &SpotifyLibrary) -> Value {
    json!({
        "signed_in": lib.signed_in,
        "user_id": lib.user_id,
        "display_name": lib.display_name,
        "avatar_url": lib.avatar_url,
        "liked_total": lib.liked_total,
        "liked_tracks": lib.liked_tracks.iter().map(sp_track_to_json).collect::<Vec<_>>(),
        "playlists": lib.playlists.iter().map(sp_card_to_json).collect::<Vec<_>>(),
    })
}

fn sp_card_to_json(c: &SpotifyCard) -> Value {
    json!({
        "title": c.title,
        "subtitle": clean_spotify_html(&c.subtitle),
        "art": c.art,
        "kind": c.kind,
        "tracks_count": c.tracks_count,
    })
}

fn sp_collection_to_json(c: &SpotifyCollection) -> Value {
    json!({
        "id": c.id,
        "is_playlist": c.is_playlist,
        "title": c.title,
        "subtitle": clean_spotify_html(&c.subtitle),
        "description": clean_spotify_html(&c.description),
        "art": c.art,
        "tracks": c.tracks.iter().map(sp_track_to_json).collect::<Vec<_>>(),
    })
}

fn sp_artist_to_json(a: &SpotifyArtistPage) -> Value {
    json!({
        "id": a.id,
        "name": a.name,
        "followers": a.followers,
        "art": a.art,
        "top_tracks": a.top_tracks.iter().map(sp_track_to_json).collect::<Vec<_>>(),
        "albums": a.albums.iter().map(sp_card_to_json).collect::<Vec<_>>(),
        "related_artists": a.related_artists.iter().map(sp_card_to_json).collect::<Vec<_>>(),
    })
}

fn stream_info_to_json(i: &StreamSourceInfo) -> Value {
    json!({
        "source_label": i.source_label,
        "provider": i.provider,
        "ext_id": i.ext_id,
        "mode_label": i.mode_label,
        "codec": i.codec,
        "bit_depth": i.bit_depth,
        "sample_rate": i.sample_rate,
        "bitrate_kbps": i.bitrate_kbps,
        "channels": i.channels,
        "size_bytes": i.size_bytes,
        "resolve_ms": i.resolve_ms,
        "stream_host": i.stream_host,
        "lossless": i.lossless,
        "trace": i.trace.iter().map(trace_step_to_json).collect::<Vec<_>>(),
    })
}

fn trace_step_to_json(t: &ResolveTraceStep) -> Value {
    json!({
        "ext_id": t.ext_id,
        "ext_name": t.ext_name,
        "elapsed_ms": t.elapsed_ms,
        "outcome": t.outcome,
        "matched": t.matched,
    })
}

fn lyrics_set_to_json(set: &LyricsSet) -> Value {
    let sources: Vec<Value> = set
        .sources
        .iter()
        .map(|l| {
            let sync = match l.sync {
                lyrics::Sync::Word => "Word",
                lyrics::Sync::Line => "Line",
                lyrics::Sync::None => "None",
            };
            let lines: Vec<Value> = l
                .lines
                .iter()
                .map(|ln| {
                    let parts: Vec<Value> = ln
                        .parts
                        .iter()
                        .map(|p| {
                            json!({
                                "text": p.text,
                                "start_ms": p.start,
                                "end_ms": p.start + p.dur,
                                "bg": p.bg,
                            })
                        })
                        .collect();
                    json!({
                        "text": ln.text,
                        "start_ms": ln.start,
                        "end_ms": ln.start + ln.dur,
                        "parts": parts,
                    })
                })
                .collect();
            json!({
                "key": l.provider.key(),
                "provider_name": l.provider.name(),
                "sync": sync,
                "lang": l.language,
                "lines": lines,
            })
        })
        .collect();
    json!({ "sources": sources })
}

fn ext_state_json(b: &Backend) -> Value {
    let mgr = b.ext();
    let prefs = mgr.health().prefs();
    let snaps = mgr.snapshots();
    let extensions: Vec<Value> = snaps
        .into_iter()
        .map(|s| {
            let defs: Vec<Value> = s
                .settings_defs
                .iter()
                .map(|d| {
                    json!({
                        "key": d.key,
                        "kind": d.kind,
                        "label": d.label,
                        "description": d.description,
                        "default": d.default,
                        "options": d.options,
                    })
                })
                .collect();
            json!({
                "id": s.id,
                "name": s.name,
                "version": s.version,
                "author": s.author,
                "description": s.description,
                "enabled": s.enabled,
                "rank": s.rank,
                "status_text": s.status_text,
                "needs_auth": s.auth_state.needs_auth,
                "settings_defs": defs,
                "settings_vals": s.settings_vals,
                "ema_ms": s.ema_ms,
                "success_rate": s.success_rate,
                "in_cooldown": s.in_cooldown,
            })
        })
        .collect();
    let buf_key = match prefs.buffer_mode {
        BufferMode::FastStart => "fast-start",
        BufferMode::Balanced => "balanced",
        BufferMode::DeepBuffer => "deep-buffer",
    };
    json!({
        "source_mode": mgr.source_mode(),
        "prefs": {
            "smart_priority": prefs.smart_priority,
            "hedged_lookup": prefs.hedged_lookup,
            "buffer_mode": buf_key,
            "preload_queue": prefs.preload_queue,
            "allow_lossy_fallback": prefs.allow_lossy_fallback,
        },
        "extensions": extensions,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_range_header_handles_open_closed_suffix_and_invalid() {
        assert_eq!(parse_range_header("bytes=0-1", 100), Some((0, 1)));
        assert_eq!(parse_range_header("bytes=10-", 100), Some((10, 99)));
        assert_eq!(parse_range_header("bytes=-20", 100), Some((80, 99)));
        assert_eq!(parse_range_header("bytes=50-500", 100), Some((50, 99)));
        assert_eq!(parse_range_header("bytes=100-120", 100), None);
        assert_eq!(parse_range_header("bytes=40-20", 100), None);
    }

    #[test]
    fn sniff_mime_identifies_magic_headers() {
        let flac = Shared::ext_bytes(b"fLaC\x00\x00\x00\x22".to_vec(), 1000, true);
        assert_eq!(sniff_mime(b"fLaC\x00\x00\x00\x22", &flac), "audio/flac");
        let aac = Shared::from_bytes(b"\x00\x00\x00\x18ftypM4A ".to_vec(), 1000, None);
        assert_eq!(sniff_mime(b"\x00\x00\x00\x18ftypM4A ", &aac), "audio/mp4");
        assert_eq!(sniff_mime(b"OggS\x00\x02", &aac), "audio/ogg");
        assert_eq!(sniff_mime(b"ID3\x04\x00", &aac), "audio/mpeg");
    }

    #[tokio::test]
    async fn web_server_serves_index_and_partial_audio_ranges() {
        let dir = std::env::temp_dir().join(format!("ytm_rs_web_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let (tx, _rx) = crossbeam_channel::unbounded();
        let backend = Arc::new(
            Backend::new(dir.clone(), tx, crate::audio::AudioHandle::headless(), Arc::new(|| {}))
                .expect("backend init"),
        );

        let payload = b"fLaC\x00\x00\x00\x22TESTPAYLOAD_0123456789_LOSSLESS".to_vec();
        let state = WebState::new(backend);
        let shared = Shared::ext_bytes(payload.clone(), 42_000, true);
        state.streams.lock().unwrap().insert("test-flac".to_owned(), shared);

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let srv_state = state.clone();
        let srv = tokio::spawn(async move {
            for _ in 0..2 {
                let (sock, _) = listener.accept().await.unwrap();
                let st = srv_state.clone();
                tokio::spawn(async move {
                    let _ = handle_connection(sock, st).await;
                });
            }
        });

        // 1. Verify GET / returns embedded HTML UI
        let mut s1 = TcpStream::connect(addr).await.unwrap();
        s1.write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n").await.unwrap();
        let mut out1 = Vec::new();
        s1.read_to_end(&mut out1).await.unwrap();
        let s1_txt = String::from_utf8_lossy(&out1);
        assert!(s1_txt.starts_with("HTTP/1.1 200 OK"));
        assert!(s1_txt.contains("ytm-rs Lossless"));

        // 2. Verify GET /api/audio with byte range returns 206 Partial Content + audio/flac
        let mut s2 = TcpStream::connect(addr).await.unwrap();
        s2.write_all(b"GET /api/audio?id=test-flac HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-18\r\n\r\n")
            .await
            .unwrap();
        let mut out2 = Vec::new();
        s2.read_to_end(&mut out2).await.unwrap();
        let hdr_end = find_header_end(&out2).unwrap();
        let hdr = String::from_utf8_lossy(&out2[..hdr_end]);
        assert!(hdr.starts_with("HTTP/1.1 206 Partial Content"));
        assert!(hdr.contains("Content-Type: audio/flac"));
        assert!(hdr.contains(&format!("Content-Range: bytes 0-18/{}", payload.len())));
        assert_eq!(&out2[hdr_end + 4..], &payload[0..19]);

        srv.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }
}

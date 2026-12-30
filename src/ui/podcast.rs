//! Ground-up Desktop Spotify Podcast UI inspired by iOS v0.6.5:
//! - Glass episode cards (72px art, inline circular Play, download badge, crisp progress bar, zero hover jump)
//! - 16:9 video podcast shelf
//! - Integrated full-view 3-tab Podcast Player (Player / Transcript w/ 1-tap KV snap / Queue) synced to `app.audio`
//! - Dynamic gradient Show detail view (Episodes / About / Similar)
//! - Keyboard Up/Down interactive Shorts view
//! - Offline Podcast Downloads priority (no disconnected floating `egui::Window`!).

use std::collections::HashSet;

use egui::{Color32, Rect, RichText, Sense, Ui, pos2, vec2};

use super::pages::{page_title, section_label, settings_card};
use super::widgets::{self, named, paint_cover, pill, text_at};
use super::{Action, App, Page};
use crate::model::Thumb;
use crate::podcast::{
    DownloadedPodcastEntry, SpotifyPodcastEpisode, SpotifyPodcastFeed, SpotifyPodcastShow,
};
use crate::podcast_transcript::PodcastPreviewCue;
use crate::theme::{self, icon};

const SPOTIFY_GREEN: Color32 = super::transfer::SPOTIFY;

struct AudioPreview {
    id: String,
    cancel: std::sync::Arc<std::sync::atomic::AtomicBool>,
    status: std::sync::Arc<crate::audio::AudioStatus>,
    started_at: std::time::Instant,
}

impl Drop for AudioPreview {
    fn drop(&mut self) {
        self.cancel.store(true, std::sync::atomic::Ordering::Relaxed);
        self.status.playing.store(false, std::sync::atomic::Ordering::Relaxed);
    }
}

#[derive(Default)]
pub struct PodcastUiState {
    pub feed: SpotifyPodcastFeed,
    pub feed_tab: u8, // 0 = Khám phá, 1 = Đang theo dõi, 2 = Đã tải
    pub loading: bool,
    pub active_show: Option<SpotifyPodcastShow>,
    pub show_episodes: Vec<SpotifyPodcastEpisode>,
    pub show_tab: u8, // 0 = Tập, 1 = Giới thiệu, 2 = Tương tự
    pub active_episode: Option<SpotifyPodcastEpisode>,
    pub player_tab: u8, // 0 = Phát, 1 = Lời thoại, 2 = Hàng đợi
    pub transcript: Vec<PodcastPreviewCue>,
    inbox: std::sync::Arc<std::sync::Mutex<Vec<Update>>>,
    following: Vec<SpotifyPodcastShow>,
    following_busy: bool,
    follow_error: bool,
    latest: Vec<SpotifyPodcastEpisode>,
    latest_requested: bool,
    picker: bool,
    picker_query: String,
    picker_results: Vec<SpotifyPodcastShow>,
    picker_loading: bool,
    transcript_source: String,
    transcript_loading: bool,
    signed_in: bool,
    feed_checked: Option<std::time::Instant>,
    show_cache: std::collections::VecDeque<(SpotifyPodcastShow, Vec<SpotifyPodcastEpisode>, std::time::Instant)>,
    requested: bool,
    history: Vec<crate::podcast::SpotifyPodcastListeningEntry>,
    last_note: u64,
    saved_clips: Vec<crate::podcast::SavedPodcastClip>,
    remote_shows: Vec<SpotifyPodcastShow>,
    session: u64,
    pub(super) on_air: bool,
    show_loading: bool,
    alignment: crate::podcast_transcript::TranscriptAlignment,
    clip: Option<crate::podcast::PodcastClipRange>,
    clip_stop: Option<(f64, f64, bool)>,
    preview: Option<(String, crate::video::Loop, Option<egui::TextureHandle>)>,
    video_preview_player: Option<(String, crate::video::Player, Option<egui::TextureHandle>)>,
    video_preview_requested: Option<String>,
    preview_cues: std::collections::HashMap<String, Vec<PodcastPreviewCue>>,
    preview_cues_loading: HashSet<String>,
    audio_preview: Option<AudioPreview>,
    hover_candidate: Option<(String, f64)>,
    hover_seen: bool,
    pub speed: f32,
    pub queue: Vec<SpotifyPodcastEpisode>,
    pub shorts_index: usize,
    pub downloaded: Vec<DownloadedPodcastEntry>,
    pub downloaded_ids: HashSet<String>,
    pub download_busy: HashSet<String>,
}

impl PodcastUiState {
    pub fn new() -> Self {
        let mut s = Self {
            following: cached("following"),
            history: crate::podcast::SpotifyPodcastListeningEntry::load_all(&crate::data_dir()),
            saved_clips: crate::podcast::SavedPodcastClip::load_all(&crate::data_dir()),
            speed: 1.0,
            ..Default::default()
        };
        s.refresh_downloads();
        s
    }

    pub(super) fn reset_account(&mut self) {
        self.requested = false;
        self.feed_checked = None;
        self.feed = SpotifyPodcastFeed::default();
        self.remote_shows.clear();
        self.following_busy = false;
        self.follow_error = false;
        self.latest_requested = false;
        self.latest.clear();
        self.loading = false;
        self.picker = false;
        self.signed_in = false;
    }

    pub fn refresh_downloads(&mut self) {
        let dir = crate::data_dir();
        let list = crate::podcast::list_downloaded_podcasts(&dir);
        self.downloaded_ids = list.iter().map(|e| e.episode.id.clone()).collect();
        self.downloaded = list;
    }

    pub fn ensure_feed(&mut self) {
        if self.loading || !self.feed.episodes.is_empty() || !self.feed.shows.is_empty() {
            return;
        }
        self.loading = true;
        let data_dir = crate::data_dir();
        let cache_file = crate::podcast::podcast_cache_path(&data_dir, "home");
        if let Ok(raw) = std::fs::read_to_string(&cache_file)
            && let Ok(cached) = serde_json::from_str::<SpotifyPodcastFeed>(&raw)
            && (!cached.episodes.is_empty() || !cached.shows.is_empty())
        {
            self.feed = cached;
        }
        self.loading = false;
    }
}

fn pod_thumbs(url: &Option<String>) -> Vec<Thumb> {
    url.as_deref()
        .filter(|u| !u.is_empty())
        .map(|u| vec![Thumb { url: crate::model::sized(u, 544), width: 544, height: 544 }])
        .unwrap_or_default()
}

fn fmt_dur(ms: i64) -> String {
    let total = (ms / 1000).max(0);
    let h = total / 3600;
    let m = (total % 3600) / 60;
    let s = total % 60;
    if h > 0 { format!("{h}:{m:02}:{s:02}") } else { format!("{m}:{s:02}") }
}

enum Update {
    Feed(SpotifyPodcastFeed),
    Following(Option<Vec<SpotifyPodcastShow>>),
    Followed(SpotifyPodcastShow, bool, bool),
    Latest(Vec<String>, Vec<SpotifyPodcastEpisode>),
    Suggestions(String, Vec<SpotifyPodcastShow>),
    Show(SpotifyPodcastShow, Vec<SpotifyPodcastEpisode>),
    Download(String, bool),
    Transcript(u64, String, Vec<PodcastPreviewCue>),
    Offset(u64, f64, f64),
    Anchor(u64, String, f64, f64),
    Notice(String),
    PreviewVideo(String, crate::innertube::VideoStream),
    PreviewCues(String, Vec<PodcastPreviewCue>),
}

fn run(app: &App, task: impl std::future::Future<Output=Update> + Send + 'static) {
    let inbox = app.podcast_ui.inbox.clone();
    let backend = app.backend.clone();
    app.backend.spawn(async move {
        let result = task.await;
        inbox.lock().unwrap().push(result);
        backend.wake();
    });
}

fn cache<T: serde::Serialize>(name: &str, value: &T) {
    let path = crate::podcast::podcast_cache_path(&crate::data_dir(), name);
    if let Ok(bytes) = serde_json::to_vec(value) {
        let _ = std::fs::create_dir_all(path.parent().unwrap());
        let _ = std::fs::write(path, bytes);
    }
}

fn cached<T: serde::de::DeserializeOwned + Default>(name: &str) -> T {
    std::fs::read(crate::podcast::podcast_cache_path(&crate::data_dir(), name)).ok()
        .and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn alignment_name(id: &str) -> String {
    format!("align_{}", id.chars().filter(char::is_ascii_alphanumeric).collect::<String>())
}

pub(super) fn poll(app: &mut App, ctx: &egui::Context) {
    let updates = std::mem::take(&mut *app.podcast_ui.inbox.lock().unwrap());
    for u in updates {
        let state = &mut app.podcast_ui;
        match u {
            Update::Following(shows) => {
                state.following_busy = false;
                state.follow_error = shows.is_none();
                if let Some(shows) = shows {
                    state.remote_shows = shows;
                    state.latest_requested = false;
                }
            }
            Update::Followed(show, follow, ok) => {
                state.following_busy = false;
                if ok {
                    state.remote_shows.retain(|s| s.id != show.id);
                    if follow { state.remote_shows.insert(0, show); }
                    state.latest_requested = false;
                    state.latest.clear();
                } else { app.toast("Không thể cập nhật theo dõi Spotify. Vui lòng thử lại."); }
            }
            Update::Latest(ids, rows) => {
                let shows = if state.signed_in { &state.remote_shows } else { &state.following };
                if shows.iter().map(|s| &s.id).eq(ids.iter()) { state.latest = rows; }
            }
            Update::Suggestions(q, rows) if q == state.picker_query => {
                state.picker_loading = false;
                state.picker_results = rows;
            }
            Update::Feed(mut f) => {
                if f.episodes.is_empty() { f.episodes.clone_from(&state.feed.episodes); }
                if f.shows.is_empty() { f.shows.clone_from(&state.feed.shows); }
                state.feed = f;
                state.loading = false;
                let mut public = state.feed.clone();
                public.sections.clear();
                public.recent_episodes.clear();
                cache("home", &public);
            }
            Update::Show(show, eps) if state.active_show.as_ref().is_some_and(|s| s.id == show.id) => {
                for ep in eps.iter().filter(|ep| ep.has_video()) {
                    if !state.feed.episodes.iter().any(|e| e.id == ep.id) { state.feed.episodes.push(ep.clone()); }
                }
                if !eps.is_empty() {
                    state.show_cache.retain(|(entry, _, _)| entry.id != show.id);
                    state.show_cache.push_front((show.clone(), eps.clone(), std::time::Instant::now()));
                    state.show_cache.truncate(8);
                    state.show_episodes = eps;
                }
                state.active_show = Some(show);
                state.show_loading = false;
            }
            Update::Transcript(n, source, cues) if n == state.session => {
                state.transcript_loading = false;
                state.transcript_source = source;
                if !cues.is_empty() || state.transcript.is_empty() { state.transcript = cues; }
            }
            Update::Offset(n, off, at) if n == state.session && state.alignment.points.is_empty() => {
                state.alignment.record(at, off);
            }
            Update::Anchor(n, id, at, offset) if n == state.session => {
                if !state.alignment.points.iter().any(|p| (p.position - at).abs() < 4.) {
                    state.alignment.transition(at, offset);
                    cache(&alignment_name(&id), &state.alignment);
                }
            }
            Update::Download(id, ok) => {
                state.download_busy.remove(&id);
                state.refresh_downloads();
                app.toast(if ok { "Đã tải podcast" } else { "Không tải được tập. Kiểm tra nguồn audio và kết nối." });
            }
            Update::Notice(msg) => app.toast(msg),
            Update::PreviewVideo(ep_id, stream) => {
                if state.hover_candidate.as_ref().is_some_and(|(id, _)| id == &ep_id) {
                    let status = state
                        .audio_preview
                        .as_ref()
                        .filter(|p| p.id == ep_id)
                        .map(|p| p.status.clone())
                        .unwrap_or_else(|| {
                            let s = std::sync::Arc::new(crate::audio::AudioStatus::default());
                            s.playing.store(true, std::sync::atomic::Ordering::Relaxed);
                            s
                        });
                    let player = crate::video::Player::start(stream, app.backend.http(), status);
                    state.video_preview_player = Some((ep_id, player, None));
                }
            }
            Update::PreviewCues(ep_id, cues) => {
                state.preview_cues_loading.remove(&ep_id);
                if !cues.is_empty() {
                    if state.preview_cues.len() >= 24 {
                        state.preview_cues.clear();
                    }
                    state.preview_cues.insert(ep_id, cues);
                }
            }
            _ => {}
        }
    }
    if !matches!(app.page, Page::SpotifyPodcasts | Page::SpotifyPodcastShow(_) | Page::SpotifyPodcastShorts) {
        app.podcast_ui.preview = None;
        app.podcast_ui.video_preview_player = None;
        app.podcast_ui.video_preview_requested = None;
        app.podcast_ui.audio_preview = None;
        app.podcast_ui.hover_candidate = None;
    } else if !app.podcast_ui.hover_seen {
        app.podcast_ui.hover_candidate = None;
        app.podcast_ui.audio_preview = None;
        app.podcast_ui.video_preview_player = None;
        app.podcast_ui.video_preview_requested = None;
        if !matches!(app.page, Page::SpotifyPodcastShorts) {
            app.podcast_ui.preview = None;
        }
    }
    app.podcast_ui.hover_seen = false;
    let active = app.current_id().is_some_and(|id| id.starts_with("sp_ep:"));
    if active != app.podcast_ui.on_air {
        app.podcast_ui.on_air = active;
        app.sync_tempo();
    }
    if !active { app.podcast_ui.clip_stop = None; }
    // Sync active_episode & transcript whenever the shared music/podcast queue advances to a podcast episode.
    if let Some(ep_id) = app.current_id().and_then(|id| id.strip_prefix("sp_ep:")).map(str::to_owned)
        && app.podcast_ui.active_episode.as_ref().map(|e| e.id.as_str()) != Some(ep_id.as_str())
        && let Some(ep) = app.backend.find_episode(&ep_id)
            .or_else(|| app.podcast_ui.feed.episodes.iter().find(|e| e.id == ep_id).cloned())
            .or_else(|| app.podcast_ui.history.iter().find(|h| h.episode.id == ep_id).map(|h| h.episode.clone()))
    {
        let state = &mut app.podcast_ui;
        state.active_episode = Some(ep.clone());
        state.transcript.clear();
        state.transcript_source.clear();
        state.alignment = cached(&alignment_name(&ep.id));
        state.session += 1;
        state.clip_stop = None;
        state.last_note = 0;
        state.clip = state.saved_clips.iter().find(|c| c.episode_id == ep.id).map(|c| c.range.clone());
        let session = state.session;
        request_transcript(app, &ep, false);
        let (http, id) = (app.backend.http(), ep.id.clone());
        run(app, async move {
            let (off, pos) = crate::podcast::fetch_cloud_podcast_offset(&http, &id).await.unwrap_or_default();
            Update::Offset(session, off, pos)
        });
    }
    if active && app.audio.status.playing.load(std::sync::atomic::Ordering::Relaxed)
        && let Some(ep) = app.podcast_ui.active_episode.as_ref()
        && app.current_id().and_then(|id| id.strip_prefix("sp_ep:")) == Some(ep.id.as_str())
    {
        let pos = app.audio.status.position().as_millis() as u64;
        if pos.abs_diff(app.podcast_ui.last_note) >= 5000 {
            app.podcast_ui.last_note = pos;
            let duration = app.audio.status.duration_ms.load(std::sync::atomic::Ordering::Relaxed);
            app.podcast_ui.history = crate::podcast::SpotifyPodcastListeningEntry::record(&crate::data_dir(), ep, pos as i64, duration as i64, false);
        }
    }
    if let Some((start, end, armed)) = app.podcast_ui.clip_stop {
        let t = app.audio.status.position().as_secs_f64();
        if armed && t >= end {
            app.audio.send(crate::audio::AudioCmd::Pause);
            app.podcast_ui.clip_stop = None;
        } else {
            if t >= start - 0.25 && t < end { app.podcast_ui.clip_stop = Some((start, end, true)); }
            ctx.request_repaint_after(std::time::Duration::from_millis(40));
        }
    }
}

fn download(app: &mut App, ep: &SpotifyPodcastEpisode) {
    if !app.podcast_ui.download_busy.insert(ep.id.clone()) { return; }
    let ep = ep.clone();
    let http = app.backend.http();
    run(app, async move {
        let result = async {
            let url = crate::podcast::audio_url(&http, &ep).await?;
            crate::podcast::download_podcast_episode(&http, &crate::data_dir(), &ep, &url).await
        }.await;
        Update::Download(ep.id, result.is_ok())
    });
    app.toast("Đang tải podcast…");
}

fn snap(app: &mut App, id: &str, start: f64) {
    let pos = app.audio.status.position().as_secs_f64();
    let off = (start - pos).clamp(-1800.0, 1800.0);
    app.podcast_ui.alignment.record(pos, off);
    cache(&alignment_name(id), &app.podcast_ui.alignment);
    let http = app.backend.http();
    let id = id.to_owned();
    run(app, async move {
        let saved = crate::podcast::save_cloud_podcast_offset(&http, &id, off, pos).await;
        Update::Notice(if saved { "Đã đồng bộ lời thoại" } else { "Đã lưu độ lệch trên máy" }.into())
    });
}

fn enqueue(app: &mut App, ep: &SpotifyPodcastEpisode) {
    let target_id = format!("sp_ep:{}", ep.id);
    if app.current_id() == Some(target_id.as_str()) {
        app.toast("Tập này đang phát");
        return;
    }
    let track = ep.to_track();
    app.backend.remember_episode(ep);
    app.backend.remember_track(&track);
    // Share the main music queue and its exact insertion behavior (insert right after the playing item).
    app.actions.push(Action::Enqueue(track));
}

pub(super) fn queue_rows(app: &mut App, ui: &mut Ui) {
    let queue = &app.podcast_ui.queue;
    if queue.is_empty() {
        ui.label("Hàng đợi podcast trống");
        return;
    }
    ui.label(RichText::new(format!("Tiếp theo · {}", queue.len())).strong());
    let mut play = None;
    let mut remove = None;
    let mut swap = None;
    for (i, ep) in queue.iter().enumerate() {
        ui.push_id(&ep.id, |ui| {
            ui.horizontal(|ui| {
                let (art, click) = ui.allocate_exact_size(vec2(38.,38.), Sense::click());
                paint_cover(ui, art, &pod_thumbs(&ep.artwork), 6., 1.);
                if click.clicked() { play = Some(ep.clone()); }
                let width = (ui.available_width() - 158.).max(36.);
                if ui.add_sized([width,40.], egui::Label::new(&ep.title).truncate().sense(Sense::click()))
                    .on_hover_text(&ep.title).clicked() { play = Some(ep.clone()); }
                if ui.add_enabled(i > 0, egui::Button::new("↑")).on_hover_text("Đưa lên").clicked() { swap = Some((i,i-1)); }
                if ui.add_enabled(i+1 < queue.len(), egui::Button::new("↓")).on_hover_text("Đưa xuống").clicked() { swap = Some((i,i+1)); }
                if ui.button("×").on_hover_text("Xóa khỏi hàng đợi").clicked() { remove = Some(i); }
            });
        });
    }
    if let Some((a,b)) = swap { app.podcast_ui.queue.swap(a,b); }
    if let Some(i) = remove { app.podcast_ui.queue.remove(i); }
    if let Some(ep) = play { play_episode(app, &ep); }
}

pub(super) fn queue_panel(_app: &mut App, _ui: &mut Ui, _drawer: bool) -> bool {
    // Podcast items now share the unified music queue drawer/panel.
    false
}

pub(super) fn advance(app: &mut App) -> bool {
    if !app.current_id().is_some_and(|id| id.starts_with("sp_ep:")) { return false; }
    if app.podcast_ui.clip_stop.take().is_some() {
        app.ended = true;
        return true;
    }
    // Delegate normal track/episode advancement to the shared queue.
    false
}

pub(super) fn play_episode(app: &mut App, ep: &SpotifyPodcastEpisode) {
    app.podcast_ui.audio_preview = None;
    app.podcast_ui.preview = None;
    app.podcast_ui.video_preview_player = None;
    app.podcast_ui.video_preview_requested = None;
    app.podcast_ui.hover_candidate = None;
    let target_id = format!("sp_ep:{}", ep.id);
    if app.current_id() == Some(target_id.as_str()) {
        app.podcast_ui.active_episode = Some(ep.clone());
        if !app.audio.status.playing.load(std::sync::atomic::Ordering::Relaxed) {
            app.toggle();
        }
        if !matches!(app.page, Page::SpotifyPodcastPlayer) {
            app.actions.push(Action::Go(Page::SpotifyPodcastPlayer));
        }
        return;
    }
    let track = ep.to_track();
    app.backend.remember_episode(ep);
    app.backend.remember_track(&track);
    let state = &mut app.podcast_ui;
    state.queue.retain(|x| x.id != ep.id);
    state.active_episode = Some(ep.clone());
    state.player_tab = 0;
    state.transcript.clear();
    state.alignment = cached(&alignment_name(&ep.id));
    state.session += 1;
    state.clip_stop = None;
    state.last_note = 0;
    state.clip = state.saved_clips.iter().find(|c| c.episode_id == ep.id).map(|c| c.range.clone());
    let session = state.session;
    state.transcript_source.clear();
    request_transcript(app, ep, false);
    let (http, id) = (app.backend.http(), ep.id.clone());
    run(app, async move {
        let (off, pos) = crate::podcast::fetch_cloud_podcast_offset(&http, &id).await.unwrap_or_default();
        Update::Offset(session, off, pos)
    });
    app.actions.push(Action::PlayFound(vec![track], 0));
    if !matches!(app.page, Page::SpotifyPodcastPlayer) { app.actions.push(Action::Go(Page::SpotifyPodcastPlayer)); }

}

fn request_transcript(app: &mut App, ep: &SpotifyPodcastEpisode, refresh: bool) {
    let session = app.podcast_ui.session;
    app.podcast_ui.transcript_loading = true;
    let worker = app.backend.clone();
    let inbox = app.podcast_ui.inbox.clone();
    let (http, sp, episode) = (app.backend.http(), app.backend.spotify().clone(), ep.clone());
    run(app, async move {
        let bundle = crate::podcast_transcript::fetch_best_transcript(&http, &sp, &crate::data_dir(), &episode, refresh).await;
        if bundle.source != "Cloud ASR" && !bundle.cues.is_empty() && crate::lyrics::AUDIO_TRANSCRIPTION.load(std::sync::atomic::Ordering::Relaxed)
            && let Some(path) = crate::podcast::local_podcast_file(&crate::data_dir(), &episode.id)
        {
            let cues = bundle.cues.clone();
            let id = episode.id.clone();
            let duration = episode.duration_ms / 1000;
            let backend = worker.clone();
            worker.spawn(async move {
                for at in [10, duration / 2, duration - 45] {
                    if at < 0 || at + 20 > duration || !crate::lyrics::AUDIO_TRANSCRIPTION.load(std::sync::atomic::Ordering::Relaxed) { continue; }
                    let src = path.clone();
                    let temp = path.with_file_name(format!("sample-{}-{session}-{at}.m4a", std::process::id()));
                    let dest = temp.clone();
                    let ok = tokio::task::spawn_blocking(move || {
                        let mut cmd = std::process::Command::new("ffmpeg");
                        #[cfg(windows)]
                        { use std::os::windows::process::CommandExt; cmd.creation_flags(0x08000000); }
                        cmd.args(["-nostdin","-v","error","-y","-protocol_whitelist","file","-ss",&at.to_string(),"-i"]).arg(src)
                            .args(["-t","20","-vn","-ac","1","-c:a","aac","-b:a","48k"]).arg(dest)
                            .status().is_ok_and(|s| s.success())
                    }).await.unwrap_or(false);
                    let raw = if ok { crate::lyrics::transcribe_download(&http, temp.clone(), None).await } else { None };
                    let _ = std::fs::remove_file(temp);
                    if let Some(raw) = raw && let Some(arr) = raw["cues"].as_array() {
                        let heard = arr.iter().filter_map(|v| serde_json::from_value(v.clone()).ok()).collect::<Vec<_>>();
                        if let Some(offset) = crate::podcast_transcript::TranscriptAlignment::match_sample(&cues, &heard, at as f64) {
                            inbox.lock().unwrap().push(Update::Anchor(session, id.clone(), at as f64, offset));
                            backend.wake();
                        }
                    }
                }
            });
        }
        Update::Transcript(session, bundle.source, bundle.cues)
    });
}

pub(super) fn refresh(app: &mut App) {
    match &app.page {
        Page::SpotifyPodcasts | Page::SpotifyPodcastShorts => {
            app.podcast_ui.refresh_downloads();
            app.podcast_ui.feed_checked = None;
            if !app.podcast_ui.loading { app.podcast_ui.requested = false; }
            load_feed(app);
        }
        Page::SpotifyPodcastShow(_) if !app.podcast_ui.show_loading => {
            if let Some(show) = app.podcast_ui.active_show.clone() { load_show(app, &show); }
        }
        Page::SpotifyPodcastPlayer if !app.podcast_ui.transcript_loading => {
            if let Some(ep) = app.podcast_ui.active_episode.clone() { request_transcript(app, &ep, true); }
        }
        _ => {}
    }
}

fn load_feed(app: &mut App) {
    if app.podcast_ui.requested && app.podcast_ui.feed_checked.is_some_and(|t| t.elapsed().as_secs() < 120) { return; }
    if app.podcast_ui.loading { return; }
    app.podcast_ui.feed_checked = Some(std::time::Instant::now());
    let signed_in = app.backend.spotify().has_cookie();
    if signed_in != app.podcast_ui.signed_in {
        app.podcast_ui.signed_in = signed_in;
        app.podcast_ui.remote_shows.clear();
        app.podcast_ui.latest.clear();
        app.podcast_ui.latest_requested = false;
    }
    {
        app.podcast_ui.ensure_feed();
        app.podcast_ui.requested = true;
        app.podcast_ui.loading = true;
        let http = app.backend.http();
        let sp = app.backend.spotify().clone();
        if sp.has_cookie() && !app.podcast_ui.following_busy {
            app.podcast_ui.following_busy = true;
            let service = sp.clone();
            run(app, async move {
                if let Ok(page) = service.web_get("https://api.spotify.com/v1/me/shows?limit=50&offset=0").await
                    && let Some(items) = page["items"].as_array() {
                    return Update::Following(Some(items.iter().filter_map(|it| crate::podcast::parse_show(&it["show"], None)).collect()));
                }
                let response = service.pathfinder_call("libraryV3", serde_json::json!({
                    "filters": ["Podcasts & Shows"], "textFilter": "", "features": ["LIKED_SONGS","YOUR_EPISODES_V2"],
                    "limit": 50, "offset": 0, "flatten": false, "includeFoldersWhenFlattening": true
                })).await.ok().flatten().unwrap_or_default();
                let shows = response.pointer("/data/me/libraryV3/items").and_then(|x| x.as_array())
                    .map(|items| items.iter().filter_map(|x| crate::podcast::parse_show(&x["item"], None)).collect());
                Update::Following(shows)
            });
        }
        run(app, async move {
            let home = async {
                if !sp.has_cookie() { return SpotifyPodcastFeed::default(); }
                sp.pathfinder_call("home", serde_json::json!({
                    "timeZone": localzone::get_local_zone().unwrap_or_else(|| "UTC".to_owned()), "sp_t": "",
                    "facet": "podcasts-chip", "sectionItemsLimit": 12, "homeEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                    "includeHomeChapterVideoCards": true, "includeEpisodeContentRatingsV2": false
                })).await.ok().flatten().as_ref().map(crate::podcast::parse_home_feed).unwrap_or_default()
            };
            let public_fut = tokio::time::timeout(
                std::time::Duration::from_secs(12),
                crate::podcast::fetch_public_discovery(&http),
            );
            let (mut feed, public_res) = tokio::join!(home, public_fut);
            if let Ok(Ok(public)) = public_res {
                for show in public.shows { if !feed.shows.iter().any(|s| s.id == show.id) { feed.shows.push(show); } }
                for ep in public.episodes { if !feed.episodes.iter().any(|e| e.id == ep.id) { feed.episodes.push(ep); } }
            }
            Update::Feed(feed)
        });
    }

}

pub fn render_hub(app: &mut App, ui: &mut Ui) {
    load_feed(app);
    // Single clean filter row right at the top (no "Podcast" header, no "Đang phát Podcast" pill, no long loading spinner)
    let dl_count = app.podcast_ui.downloaded.len();
    let dl_label = if dl_count > 0 { format!("Đã tải ({dl_count})") } else { "Đã tải".to_owned() };
    ui.horizontal(|ui| {
        for (idx, label) in [(0u8, "Khám phá"), (1, "Đang theo dõi"), (2, dl_label.as_str())] {
            if pill(ui, label, None, app.podcast_ui.feed_tab == idx).clicked() {
                app.podcast_ui.feed_tab = idx;
                app.podcast_ui.picker = false;
                if idx == 2 {
                    app.podcast_ui.refresh_downloads();
                }
            }
        }
    });
    ui.add_space(14.0);

    match app.podcast_ui.feed_tab {
        2 => {
            let entries = app.podcast_ui.downloaded.clone();
            if entries.is_empty() {
                settings_card(ui, |ui| {
                    ui.label(RichText::new("Chưa có tập podcast nào được tải offline.").color(theme::text_dim()));
                });
                return;
            }
            for entry in &entries {
                episode_glass_card(app, ui, &entry.episode, Some(entry.size_bytes));
                ui.add_space(8.0);
            }
        }
        1 => {
            following_page(app, ui);
        }
        _ => {
            let account = app.podcast_ui.feed.account_history();
            if app.podcast_ui.signed_in && !account.is_empty() {
                let g = super::arrive::group(ui, "pod-account");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Nghe gần đây", None));
                ui.add_space(6.0);
                let items: Vec<(SpotifyPodcastEpisode, bool)> = account
                    .iter()
                    .take(9)
                    .map(|ep| (ep.clone(), true))
                    .collect();
                ui.push_id("account-podcasts", |ui| {
                    recent_podcast_grid(app, ui, g, &items);
                });
                ui.add_space(14.0);
            } else if !app.podcast_ui.history.is_empty() {
                let g = super::arrive::group(ui, "pod-recent");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Đã nghe trên máy này", None));
                ui.add_space(6.0);
                let items: Vec<(SpotifyPodcastEpisode, bool)> = app
                    .podcast_ui
                    .history
                    .iter()
                    .take(9)
                    .map(|entry| (entry.episode.clone(), entry.duration_ms <= 0 || entry.position_ms < entry.duration_ms - 1_500))
                    .collect();
                ui.push_id("recent-podcasts", |ui| {
                    recent_podcast_grid(app, ui, g, &items);
                });
                ui.add_space(14.0);
            }
            let shows = app.podcast_ui.feed.shows.clone();
            let episodes = app.podcast_ui.feed.episodes.clone();
            if shows.is_empty() && episodes.is_empty() {
                settings_card(ui, |ui| {
                    ui.label(RichText::new("Podcast sẵn sàng — mở tập từ tìm kiếm Spotify hoặc dữ liệu cache cục bộ.").color(theme::text_dim()));
                });
                return;
            }
            if !shows.is_empty() {
                let g = super::arrive::group(ui, "pod-shows");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Chương trình nổi bật", None));
                ui.add_space(6.0);
                shows_grid(app, ui, &shows[..shows.len().min(8)]);
                ui.add_space(18.0);
            }
            let videos: Vec<&SpotifyPodcastEpisode> = episodes.iter().filter(|e| e.has_video()).take(6).collect();
            if !videos.is_empty() {
                let g = super::arrive::group(ui, "pod-videos");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Video Podcast", None));
                ui.add_space(6.0);
                ui.horizontal_wrapped(|ui| {
                    ui.spacing_mut().item_spacing = vec2(14.0, 14.0);
                    let w = ui.available_width();
                    let cols = if w >= 660.0 { 3.0 } else { 2.0 };
                    let cw = ((w - 14.0 * (cols - 1.0)) / cols - 0.5).max(200.0);
                    for (i, ep) in videos.into_iter().enumerate() {
                        super::arrive::item(ui, g, 1 + i / 3, 12.0, |ui| video_episode_card(app, ui, ep, cw));
                    }
                });
                ui.add_space(18.0);
            }
            if !episodes.is_empty() {
                let g = super::arrive::group(ui, "pod-episodes");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Tập mới nhất & đề xuất", None));
                ui.add_space(6.0);
                for (i, ep) in episodes.iter().enumerate() {
                    super::arrive::item(ui, g, 1 + i, 10.0, |ui| episode_glass_card(app, ui, ep, None));
                    ui.add_space(8.0);
                }
            }
        }
    }
}

pub(super) fn open_show(app: &mut App, show: &SpotifyPodcastShow) {
    load_feed(app);
    app.podcast_ui.active_show = Some(show.clone());
    app.podcast_ui.show_tab = 0;
    if let Some((details, episodes, _)) = app.podcast_ui.show_cache.iter()
        .find(|(item, _, time)| item.id == show.id && time.elapsed().as_secs() < 180) {
        app.podcast_ui.active_show = Some(details.clone());
        app.podcast_ui.show_episodes = episodes.clone();
        app.podcast_ui.show_loading = false;
    } else { load_show(app, show); }
    app.actions.push(Action::Go(Page::SpotifyPodcastShow(show.id.clone())));
}

fn load_show(app: &mut App, show: &SpotifyPodcastShow) {
    app.podcast_ui.show_loading = true;
    let (http, selected) = (app.backend.http(), show.clone());
    run(app, async move {
        let (details, eps) = crate::podcast::show_episodes(&http, &selected).await;
        Update::Show(details, eps)
    });
    if app.podcast_ui.show_episodes.first().is_some_and(|e| e.show.as_ref().is_some_and(|s| s.id == show.id)) { return; }
    app.podcast_ui.show_episodes = app
        .podcast_ui
        .feed
        .episodes
        .iter()
        .filter(|e| e.show.as_ref().is_some_and(|s| s.id == show.id))
        .cloned()
        .collect();
}

fn follows(state: &PodcastUiState, id: &str) -> bool {
    let shows = if state.signed_in { &state.remote_shows } else { &state.following };
    shows.iter().any(|s| s.id == id)
}

fn toggle_follow(app: &mut App, show: &SpotifyPodcastShow) {
    let state = &mut app.podcast_ui;
    let follow = !follows(state, &show.id);
    if !state.signed_in {
        state.following.retain(|s| s.id != show.id);
        if follow { state.following.insert(0, show.clone()); }
        state.latest_requested = false;
        state.latest.clear();
        cache("following", &state.following);
        return;
    }
    state.following_busy = true;
    let sp = app.backend.spotify().clone();
    let show = show.clone();
    run(app, async move {
        let op = if follow { "addToLibrary" } else { "removeFromLibrary" };
        let mut vars = serde_json::json!({"libraryItemUris":[format!("spotify:show:{}",show.id)]});
        if follow { vars["interactionId"] = serde_json::Value::Null; }
        let ok = sp.pathfinder_call(op, vars).await.ok().flatten()
            .is_some_and(|v| v["data"].is_object() && v["errors"].as_array().is_none_or(Vec::is_empty));
        Update::Followed(show, follow, ok)
    });
}

fn following_page(app: &mut App, ui: &mut Ui) {
    let state = &mut app.podcast_ui;
    if state.following_busy { ui.spinner(); }
    if state.follow_error { ui.label("Không tải được danh sách theo dõi. Hãy tải lại từ thanh trên cùng."); }
    if state.picker {
        section_label(ui, "Chọn podcast", None);
        let mut submit = false;
        ui.horizontal_wrapped(|ui| {
            let width = (ui.available_width() - 190.).clamp(144., 420.);
            let input = ui.allocate_ui(vec2(width, 38.), |ui| {
                super::dialogs::search_input(ui, &mut state.picker_query, 38., "Tìm kiếm podcast")
            }).inner;
            if input.changed() { state.picker_results.clear(); state.picker_loading = false; }
            submit = input.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) || ui.button("Tìm kiếm").clicked();
            if pill(ui, "Xong", None, true).clicked() { state.picker = false; }
        });
        ui.horizontal_wrapped(|ui| {
            for label in ["Tự lực", "Sách", "Nhạc", "Giáo dục"] {
                if pill(ui, label, None, state.picker_query == label).clicked() {
                    state.picker_query = label.into();
                    state.picker_loading = false;
                    state.picker_results.clear();
                    submit = true;
                }
            }
        });
        if !state.picker { return; }
        if submit && !state.picker_query.trim().is_empty() && !state.picker_loading {
            state.picker_loading = true;
            let q = state.picker_query.clone();
            let sp = app.backend.spotify().clone();
            run(app, async move {
                let rows = sp.search(&q).await.unwrap_or_default().shows.into_iter().filter_map(|hit| {
                    let crate::spotify::SearchHit::Spoken { title, subtitle, art, url } = hit else { return None };
                    let id = crate::podcast::spotify_entity_id(url.split("/show/").nth(1)?, "show")?;
                    Some(SpotifyPodcastShow { id, title, publisher: subtitle, artwork: art, ..Default::default() })
                }).collect();
                Update::Suggestions(q, rows)
            });
            return;
        }
        if state.picker_loading { ui.spinner(); return; }
        let rows = if state.picker_results.is_empty() {
            let q = state.picker_query.trim().to_lowercase();
            state.feed.shows.iter().filter(|s| {
                [&s.title, &s.publisher, &s.description].iter().any(|field| field.to_lowercase().contains(&q))
            }).cloned().collect()
        } else { state.picker_results.clone() };
        if rows.is_empty() { ui.label("Nhập từ khóa và nhấn Tìm kiếm."); }
        shows_grid(app, ui, &rows);
        return;
    }
    let shows = if state.signed_in { state.remote_shows.clone() } else { state.following.clone() };
    section_label(ui, "Các tập mới nhất", None);
    if shows.is_empty() {
        if state.following_busy || state.follow_error { return; }
        settings_card(ui, |ui| {
            ui.vertical_centered(|ui| {
                ui.add_space(18.);
                let center = ui.available_rect_before_wrap().center().x;
                let (area, _) = ui.allocate_exact_size(vec2(ui.available_width(), 90.), Sense::hover());
                for n in [0usize,4,1,3,2] {
                    if let Some(show) = state.feed.shows.get(n) {
                        let x = n as f32 - 2.;
                        let side = 86. - x.abs() * 14.;
                        paint_cover(ui, Rect::from_center_size(pos2(center + x * 36., area.center().y), vec2(side,side)), &show.thumbs(), 6., 1.);
                    }
                }
                ui.heading("Bạn chưa theo dõi podcast nào");
                ui.label("Hãy theo dõi podcast bạn yêu thích để cập nhật nội dung mới.");
                ui.add_space(12.);
                if ui.add(egui::Button::new(RichText::new("Duyệt xem podcast").strong().color(Color32::BLACK)).fill(Color32::WHITE).corner_radius(22.).min_size(vec2(190.,42.))).clicked() { state.picker = true; }
                ui.add_space(18.);
            });
        });
        return;
    }
    if pill(ui, "Chọn podcast", None, false).clicked() { state.picker = true; }
    if !state.latest_requested {
        state.latest_requested = true;
        let http = app.backend.http();
        let followed = shows.clone();
        let inbox = state.inbox.clone();
        let wake = app.backend.clone();
        run(app, async move {
            use futures_util::{stream, StreamExt};
            let ids: Vec<_> = followed.iter().map(|s| s.id.clone()).collect();
            let mut pending = stream::iter(followed.into_iter().map(|show| {
                let http = http.clone();
                async move {
                    crate::podcast::fetch_public_show_page(&http, &show.id).await.ok()
                        .map(|(_, eps, _)| eps.into_iter().take(3).collect::<Vec<_>>()).unwrap_or_default()
                }
            })).buffer_unordered(4);
            let mut rows = Vec::new();
            while let Some(batch) = pending.next().await {
                if batch.is_empty() { continue; }
                rows.extend(batch);
                rows.sort_by(|a,b| b.release_date.cmp(&a.release_date).then(a.id.cmp(&b.id)));
                rows.dedup_by(|a,b| a.id == b.id);
                rows.truncate(12);
                inbox.lock().unwrap().push(Update::Latest(ids.clone(), rows.clone()));
                wake.wake();
            }
            Update::Latest(ids, rows)
        });
    }
    let latest = app.podcast_ui.latest.clone();
    for ep in latest.iter().take(12) { episode_glass_card(app, ui, ep, None); }
    section_label(ui, "Chương trình đang theo dõi", None);
    shows_grid(app, ui, &shows);
}

fn shows_grid(app: &mut App, ui: &mut Ui, shows: &[SpotifyPodcastShow]) {
    let gap = 14.0;
    let w = ui.available_width();
    let cols = if app.podcast_ui.picker { 3.0 } else { ((w + gap) / (168.0 + gap)).floor().max(1.0) };
    let cw = ((w - gap * (cols - 1.0)) / cols - 0.5).clamp(54.0, 214.0);
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing = vec2(gap, gap);
        for show in shows {
            let (rect, resp) = ui.allocate_exact_size(vec2(cw, cw + 46.0), Sense::click());
            let resp = named(resp, &show.title).on_hover_cursor(egui::CursorIcon::PointingHand);
            let h = theme::anim_bool(ui.ctx(), resp.id.with("sh"), resp.hovered(), 0.14);
            ui.painter().rect_filled(rect, 12, theme::glass(0.05 + 0.06 * h));
            let art = Rect::from_min_size(rect.min + vec2(8.0, 8.0), vec2(cw - 16.0, cw - 16.0));
            paint_cover(ui, art, &pod_thumbs(&show.artwork), 10.0, 1.0);
            text_at(ui, pos2(rect.left() + 10.0, art.bottom() + 6.0), &show.title, theme::semibold(13.5), theme::text(), cw - 20.0);
            text_at(ui, pos2(rect.left() + 10.0, art.bottom() + 24.0), &show.publisher, theme::regular(11.5), theme::text_dim(), cw - 20.0);
            if app.podcast_ui.picker {
                let selected = follows(&app.podcast_ui, &show.id);
                let badge = art.right_bottom() - vec2(15., 15.);
                ui.painter().circle_filled(badge, 13., if selected { SPOTIFY_GREEN } else { Color32::WHITE });
                ui.painter().text(badge, egui::Align2::CENTER_CENTER, if selected { "✓" } else { "+" }, theme::bold(16.), Color32::BLACK);
                if resp.clicked() && !app.podcast_ui.following_busy { toggle_follow(app, show); }
            } else if resp.clicked() {
                open_show(app, show);
            }
        }
    });
}

fn video_episode_card(app: &mut App, ui: &mut Ui, ep: &SpotifyPodcastEpisode, cw: f32) {
    let ch = cw * 9.0 / 16.0;
    let (rect, _) = ui.allocate_exact_size(vec2(cw, ch + 56.0), Sense::hover());
    let resp = ui.interact(Rect::from_min_size(rect.min, vec2(cw,ch)), ui.auto_id_with(("video-play", &ep.id)), Sense::click());
    let add = Rect::from_center_size(rect.right_bottom() - vec2(22.,26.), vec2(38.,38.));
    if ui.interact(add, ui.auto_id_with(("video-add", &ep.id)), Sense::click()).on_hover_text("Thêm vào hàng đợi").clicked() { enqueue(app, ep); }
    let resp = named(resp, &ep.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    let hovered = resp.hovered();
    let h = theme::anim_bool(ui.ctx(), resp.id.with("vp"), hovered, 0.14);
    ui.painter().rect_filled(rect, 14, theme::glass(0.06 + 0.06 * h));
    widgets::icon_at(ui, add.center(), icon::LIST_PLUS, 17., theme::text());
    let art_r = Rect::from_min_size(rect.min, vec2(cw, ch));
    // Inline iOS-style video + audio + live karaoke subtitle preview on hover
    let mut painted_preview = false;
    if hovered {
        note_card_hover(app, ui, ep);
    }
    if hovered {
        if let Some(url) = ep.short_video_url().filter(|u| u.starts_with("https://")) {
            let preview = &mut app.podcast_ui.preview;
            if preview.as_ref().is_none_or(|p| p.0 != url) {
                *preview = Some((url.to_owned(), crate::video::Loop::start(url.into(), app.backend.http(), 360), None));
            }
            if let Some((_, player, texture)) = preview {
                if let Some(frame) = player.take_due(app.ui_time, true) {
                    *texture = Some(ui.ctx().load_texture("pod-card-preview", frame.image, egui::TextureOptions::LINEAR));
                }
                if let Some(tex) = texture {
                    ui.painter().image(
                        tex.id(),
                        art_r,
                        Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)),
                        Color32::WHITE,
                    );
                    painted_preview = true;
                }
                ui.ctx().request_repaint();
            }
        } else if app.podcast_ui.audio_preview.as_ref().is_some_and(|p| p.id == ep.id) {
            // Video podcast without a direct MP4 short preview: resolve YouTube H.264 stream (360p) and play in-card.
            if app.podcast_ui.video_preview_requested.as_deref() != Some(ep.id.as_str()) {
                app.podcast_ui.video_preview_requested = Some(ep.id.clone());
                let http = app.backend.http();
                let episode = ep.clone();
                let ep_id = ep.id.clone();
                let inbox = app.podcast_ui.inbox.clone();
                let backend = app.backend.clone();
                app.backend.spawn(async move {
                    let yt_ids = crate::podcast_transcript::search_youtube_episode_ids(&http, &episode).await;
                    for yt_id in yt_ids.into_iter().take(3) {
                        if let Ok(stream) = crate::innertube::video_stream(&http, &yt_id, "", 360).await {
                            inbox.lock().unwrap().push(Update::PreviewVideo(ep_id, stream));
                            backend.wake();
                            break;
                        }
                    }
                });
            }
            if let Some((pid, player, texture)) = &mut app.podcast_ui.video_preview_player
                && pid == &ep.id
            {
                if let Some(ap) = app.podcast_ui.audio_preview.as_ref().filter(|p| p.id == ep.id)
                    && ap.status.position_ms.load(std::sync::atomic::Ordering::Relaxed) == 0
                {
                    ap.status.position_ms.store(ap.started_at.elapsed().as_millis() as u64, std::sync::atomic::Ordering::Relaxed);
                }
                if let Some(frame) = player.take_due() {
                    *texture = Some(ui.ctx().load_texture("pod-yt-preview", frame.image, egui::TextureOptions::LINEAR));
                }
                if let Some(tex) = texture {
                    ui.painter().image(
                        tex.id(),
                        art_r,
                        Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)),
                        Color32::WHITE,
                    );
                    painted_preview = true;
                }
                ui.ctx().request_repaint();
            }
        }
    }
    if !painted_preview {
        paint_cover(ui, art_r, &pod_thumbs(&ep.video_artwork.clone().or_else(|| ep.artwork.clone())), 12.0, 1.0);
    }
    let preview_pos_sec = app
        .podcast_ui
        .audio_preview
        .as_ref()
        .filter(|p| p.id == ep.id)
        .map(|p| {
            let ms = p.status.position_ms.load(std::sync::atomic::Ordering::Relaxed);
            if ms > 0 {
                ms as f64 / 1000.0
            } else {
                p.started_at.elapsed().as_secs_f64()
            }
        });
    if hovered && let Some(pos_sec) = preview_pos_sec {
        if let Some(cues) = app.podcast_ui.preview_cues.get(&ep.id) {
            paint_preview_subtitle(ui, art_r, cues, pos_sec);
            ui.ctx().request_repaint_after(std::time::Duration::from_millis(60));
        }
    }
    if painted_preview || (hovered && preview_pos_sec.is_some()) {
        let badge_r = Rect::from_min_size(art_r.min + vec2(10.0, 10.0), vec2(84.0, 22.0));
        ui.painter().rect_filled(badge_r, 11, Color32::from_rgba_unmultiplied(0, 0, 0, 165));
        text_at(ui, badge_r.min + vec2(10.0, 3.0), "Xem trước", theme::semibold(11.0), SPOTIFY_GREEN, 70.0);
    } else {
        ui.painter().circle_filled(art_r.center(), 22.0, SPOTIFY_GREEN);
        widgets::icon_at(ui, art_r.center(), icon::PLAY, 20.0, Color32::from_rgb(7, 20, 11));
    }
    text_at(ui, pos2(rect.left() + 12.0, art_r.bottom() + 10.0), &ep.title, theme::semibold(14.0), theme::text(), cw - 55.0);
    let sub = ep.show.as_ref().map(|s| s.title.as_str()).unwrap_or("Video Podcast");
    text_at(ui, pos2(rect.left() + 12.0, art_r.bottom() + 30.0), sub, theme::regular(12.0), SPOTIFY_GREEN, cw - 55.0);
    episode_context_menu(app, &resp, ep);
    if resp.clicked() {
        play_episode(app, ep);
    }
}

/// Shared right-click context menu for podcast audio & video cards (styled identically to music `song_menu`).
fn episode_context_menu(app: &mut App, resp: &egui::Response, ep: &SpotifyPodcastEpisode) {
    let is_dl = app.podcast_ui.downloaded_ids.contains(&ep.id);
    widgets::context_popup(resp)
        .close_behavior(egui::PopupCloseBehavior::CloseOnClickOutside)
        .show(|ui| {
            widgets::menu_body(ui, crate::preset::active().app.menu_look.min_px);
            if widgets::menu_action(ui, Some(icon::PLAY), "Phát tập") {
                play_episode(app, ep);
                ui.close();
            }
            if widgets::menu_action(ui, Some(icon::LIST_PLUS), "Thêm vào hàng đợi") {
                enqueue(app, ep);
                ui.close();
            }
            if widgets::menu_action(
                ui,
                Some(if is_dl { icon::FOLDER_OPEN } else { icon::DOWNLOAD }),
                if is_dl { "Xóa bản tải offline" } else { "Tải xuống" },
            ) {
                if is_dl {
                    if crate::podcast::delete_podcast_download(&crate::data_dir(), &ep.id) {
                        app.podcast_ui.refresh_downloads();
                        app.toast("Đã xóa bản tải podcast");
                    } else {
                        app.toast("Không xóa được tệp");
                    }
                } else {
                    download(app, ep);
                }
                ui.close();
            }
            widgets::menu_divider(ui);
            if widgets::menu_action(ui, Some(icon::LINK), "Sao chép liên kết") {
                ui.ctx().copy_text(ep.url());
                app.toast("Đã sao chép liên kết tập podcast");
                ui.close();
            }
            if let Some(show) = ep.show.as_ref().filter(|s| !s.id.is_empty())
                && widgets::menu_action(ui, Some(icon::MIC_VOCAL), "Đi tới chương trình")
            {
                open_show(app, show);
                ui.close();
            }
            if widgets::menu_action(ui, Some(icon::CHECK), "Đánh dấu đã nghe xong") {
                app.podcast_ui.history = crate::podcast::SpotifyPodcastListeningEntry::record(
                    &crate::data_dir(),
                    ep,
                    ep.duration_ms.max(1000),
                    ep.duration_ms.max(1000),
                    true,
                );
                app.toast("Đã đánh dấu hoàn thành");
                ui.close();
            }
        });
}

/// Paint a Spotify/YouTube-style karaoke preview subtitle pill at the bottom of the preview frame:
/// words already spoken highlight in crisp bold white, upcoming words stay muted gray.
fn paint_preview_subtitle(ui: &Ui, art_r: Rect, cues: &[PodcastPreviewCue], pos_sec: f64) {
    if cues.is_empty() {
        return;
    }
    let cue = cues
        .iter()
        .find(|c| pos_sec >= c.start - 0.15 && pos_sec <= c.end + 0.35)
        .or_else(|| cues.iter().rev().find(|c| c.start <= pos_sec))
        .or_else(|| cues.first());
    let Some(cue) = cue else { return };
    let text = cue.text.trim();
    if text.is_empty() {
        return;
    }

    let pos_ms = (pos_sec * 1000.0) as i64;
    let max_w = (art_r.width() - 28.0).max(120.0);
    let active_fmt = egui::TextFormat {
        font_id: theme::bold(13.0),
        color: Color32::WHITE,
        ..Default::default()
    };
    let dim_fmt = egui::TextFormat {
        font_id: theme::semibold(13.0),
        color: Color32::from_rgba_unmultiplied(205, 205, 205, 165),
        ..Default::default()
    };

    let mut job = egui::text::LayoutJob::default();
    job.wrap = egui::text::TextWrapping {
        max_width: max_w,
        max_rows: 2,
        break_anywhere: false,
        overflow_character: Some('…'),
    };
    if !cue.timed_words.is_empty() {
        for (i, w) in cue.timed_words.iter().enumerate() {
            if i > 0 {
                job.append(" ", 0.0, dim_fmt.clone());
            }
            let fmt = if w.start_ms <= pos_ms { active_fmt.clone() } else { dim_fmt.clone() };
            job.append(w.text.trim(), 0.0, fmt);
        }
    } else {
        let words: Vec<&str> = text.split_whitespace().collect();
        let dur = (cue.end - cue.start).max(0.5);
        let frac = ((pos_sec - cue.start) / dur).clamp(0.0, 1.0);
        let lit_count = ((words.len() as f64) * frac).ceil() as usize;
        for (i, w) in words.iter().enumerate() {
            if i > 0 {
                job.append(" ", 0.0, dim_fmt.clone());
            }
            let fmt = if i < lit_count.max(1) { active_fmt.clone() } else { dim_fmt.clone() };
            job.append(w, 0.0, fmt);
        }
    }

    let gal = ui.fonts_mut(|f| f.layout_job(job));
    let pad = vec2(12.0, 6.0);
    let box_sz = gal.size() + pad * 2.0;
    let pill = Rect::from_center_size(
        pos2(art_r.center().x, art_r.bottom() - box_sz.y / 2.0 - 10.0),
        box_sz,
    );
    ui.painter().rect_filled(pill, 8, Color32::from_rgba_unmultiplied(12, 12, 14, 190));
    ui.painter().galley(pill.min + pad, gal, Color32::WHITE);
}

/// Start/maintain hover audio preview after a short 350ms dwell so accidental mouse sweeps
/// don't trigger playback; stops immediately when the pointer leaves or the user clicks play.
fn note_card_hover(app: &mut App, ui: &Ui, ep: &SpotifyPodcastEpisode) {
    app.podcast_ui.hover_seen = true;
    let now = ui.input(|i| i.time);
    let since = match &app.podcast_ui.hover_candidate {
        Some((id, t)) if id == &ep.id => *t,
        _ => {
            app.podcast_ui.hover_candidate = Some((ep.id.clone(), now));
            app.podcast_ui.audio_preview = None;
            app.podcast_ui.video_preview_player = None;
            app.podcast_ui.video_preview_requested = None;
            ui.ctx().request_repaint_after(std::time::Duration::from_millis(360));
            return;
        }
    };
    if now - since < 0.35 {
        ui.ctx().request_repaint_after(std::time::Duration::from_millis(80));
        return;
    }
    // Prefetch transcript cues for live preview subtitles if not yet cached.
    if !app.podcast_ui.preview_cues.contains_key(&ep.id) && !app.podcast_ui.preview_cues_loading.contains(&ep.id) {
        app.podcast_ui.preview_cues_loading.insert(ep.id.clone());
        let http = app.backend.http();
        let sp = app.backend.spotify().clone();
        let episode = ep.clone();
        let ep_id = ep.id.clone();
        run(app, async move {
            let bundle = crate::podcast_transcript::fetch_best_transcript(&http, &sp, &crate::data_dir(), &episode, false).await;
            Update::PreviewCues(ep_id, bundle.cues)
        });
    }
    if app.podcast_ui.audio_preview.as_ref().is_some_and(|p| p.id == ep.id) {
        return;
    }
    start_audio_preview(app, ep);
}

fn start_audio_preview(app: &mut App, ep: &SpotifyPodcastEpisode) {
    let cancel = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let status = std::sync::Arc::new(crate::audio::AudioStatus::default());
    status.playing.store(true, std::sync::atomic::Ordering::Relaxed);
    app.podcast_ui.audio_preview = Some(AudioPreview {
        id: ep.id.clone(),
        cancel: cancel.clone(),
        status: status.clone(),
        started_at: std::time::Instant::now(),
    });
    let http = app.backend.http();
    let episode = ep.clone();
    let vol = app.audio.volume().clamp(0.15, 0.85);
    app.backend.spawn(async move {
        let Ok(url) = crate::podcast::audio_url(&http, &episode).await else { return };
        if cancel.load(std::sync::atomic::Ordering::Relaxed) {
            return;
        }
        let Ok(resp) = http
            .get(&url)
            .header("Range", "bytes=0-460799")
            .timeout(std::time::Duration::from_secs(8))
            .send()
            .await
        else {
            return;
        };
        if !resp.status().is_success() || cancel.load(std::sync::atomic::Ordering::Relaxed) {
            return;
        }
        let Ok(bytes) = resp.bytes().await else { return };
        if bytes.is_empty() || cancel.load(std::sync::atomic::Ordering::Relaxed) {
            return;
        }
        let data = bytes.to_vec();
        let _ = tokio::task::spawn_blocking(move || {
            use rodio::cpal::traits::HostTrait;
            let Some(device) = rodio::cpal::default_host().default_output_device() else { return };
            let Ok(mut sink) = rodio::DeviceSinkBuilder::from_device(device)
                .and_then(|b| b.open_sink_or_fallback())
            else {
                return;
            };
            sink.log_on_drop(false);
            let len = data.len() as u64;
            let Ok(dec) = rodio::Decoder::builder()
                .with_data(std::io::Cursor::new(data))
                .with_byte_len(len)
                .with_seekable(true)
                .build()
            else {
                return;
            };
            let player = rodio::Player::connect_new(sink.mixer());
            player.set_volume(vol);
            player.append(dec);
            player.play();
            let started = std::time::Instant::now();
            while !player.empty()
                && started.elapsed() < std::time::Duration::from_secs(30)
                && !cancel.load(std::sync::atomic::Ordering::Relaxed)
            {
                status.position_ms.store(started.elapsed().as_millis() as u64, std::sync::atomic::Ordering::Relaxed);
                std::thread::sleep(std::time::Duration::from_millis(40));
            }
            status.playing.store(false, std::sync::atomic::Ordering::Relaxed);
            player.stop();
        })
        .await;
    });
}

/// Extract and cache the cover artwork's dominant accent color directly from egui's
/// already-loaded image cache (zero extra HTTP requests, O(1) per frame).
fn cover_tint_color(ui: &Ui, url: &str) -> Option<Color32> {
    let key = egui::Id::unique(("pod-art-tint", url));
    if let Some(cached) = ui.ctx().data(|d| d.get_temp::<Color32>(key)) {
        return Some(cached);
    }
    if let Ok(egui::load::ImagePoll::Ready { image }) = ui.ctx().try_load_image(url, egui::SizeHint::default())
        && let Some(art) = crate::art::from_cover_frame(&image)
    {
        ui.ctx().data_mut(|d| d.insert_temp(key, art.accent));
        return Some(art.accent);
    }
    None
}

/// Compact 3-column × 3-row Spotify-style shortcut grid for recently listened podcasts (max 9 items).
fn recent_podcast_grid(
    app: &mut App,
    ui: &mut Ui,
    g: Option<f64>,
    items: &[(SpotifyPodcastEpisode, bool)],
) {
    if items.is_empty() {
        return;
    }
    let gap = 10.0;
    let w = ui.available_width();
    let cols = if w >= 540.0 { 3.0 } else { 2.0 };
    let tw = ((w - gap * (cols - 1.0)) / cols - 0.5).max(150.0);
    let card_h = 56.0;
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing = vec2(gap, gap);
        for (i, (ep, has_dot)) in items.iter().take(9).enumerate() {
            let is_active = app.current_id().and_then(|id| id.strip_prefix("sp_ep:")) == Some(ep.id.as_str());
            super::arrive::item(ui, g, 1 + i / 3, 10.0, |ui| {
                let (rect, resp) = ui.allocate_exact_size(vec2(tw, card_h), Sense::click());
                let resp = named(resp, &ep.title).on_hover_cursor(egui::CursorIcon::PointingHand);
                let hovered = resp.hovered();
                if hovered {
                    note_card_hover(app, ui, ep);
                }
                let h = theme::anim_bool(ui.ctx(), resp.id.with("rp"), hovered, 0.14);
                let bg = if is_active {
                    theme::with_alpha(SPOTIFY_GREEN, 0.18 + 0.06 * h)
                } else {
                    theme::glass(0.08 + 0.07 * h)
                };
                ui.painter().rect_filled(rect, 6, bg);
                if is_active {
                    ui.painter().rect_stroke(
                        rect,
                        6,
                        egui::Stroke::new(1.0, theme::with_alpha(SPOTIFY_GREEN, 0.45)),
                        egui::StrokeKind::Inside,
                    );
                }
                let art_r = Rect::from_min_size(rect.min, vec2(card_h, card_h));
                paint_cover(ui, art_r, &pod_thumbs(&ep.artwork), 6.0, 1.0);

                let tx = art_r.right() + 12.0;
                let right_pad = if h > 0.05 { 46.0 } else if *has_dot || is_active { 26.0 } else { 12.0 };
                let text_w = (rect.right() - tx - right_pad).max(40.0);
                let label_color = if is_active { SPOTIFY_GREEN } else { Color32::WHITE };
                let gal = ui.fonts_mut(|f| {
                    let mut job = egui::text::LayoutJob::simple_singleline(ep.title.clone(), theme::bold(13.5), label_color);
                    job.wrap = egui::text::TextWrapping {
                        max_width: text_w,
                        max_rows: 1,
                        break_anywhere: false,
                        overflow_character: Some('…'),
                    };
                    f.layout_job(job)
                });
                ui.painter().galley(pos2(tx, rect.center().y - gal.size().y / 2.0), gal, label_color);

                if h > 0.05 {
                    let play_center = pos2(rect.right() - 22.0, rect.center().y);
                    ui.painter().circle_filled(play_center, 15.0, theme::with_alpha(SPOTIFY_GREEN, h));
                    widgets::icon_at(ui, play_center, icon::PLAY, 13.0, theme::with_alpha(Color32::from_rgb(7, 20, 11), h));
                } else if is_active {
                    ui.painter().circle_filled(pos2(rect.right() - 14.0, rect.center().y), 4.2, SPOTIFY_GREEN);
                } else if *has_dot {
                    ui.painter().circle_filled(pos2(rect.right() - 14.0, rect.center().y), 4.2, Color32::from_rgb(46, 119, 208));
                }

                episode_context_menu(app, &resp, ep);
                if resp.clicked() {
                    play_episode(app, ep);
                }
            });
        }
    });
}

/// Clean glass episode card: fixed height so zero layout-jump on hover, tinted by cover art!
fn episode_glass_card(app: &mut App, ui: &mut Ui, ep: &SpotifyPodcastEpisode, size_bytes: Option<u64>) {
    let is_active = app.current_id().and_then(|id| id.strip_prefix("sp_ep:")) == Some(ep.id.as_str());
    let is_dl = app.podcast_ui.downloaded_ids.contains(&ep.id);
    let w = ui.available_width();
    let (rect, _) = ui.allocate_exact_size(vec2(w, 96.0), Sense::hover());
    let body = Rect::from_min_max(rect.min, pos2(rect.right() - 130., rect.bottom()));
    let resp = ui.interact(body, ui.auto_id_with(("episode", &ep.id)), Sense::click());
    let resp = named(resp, &ep.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    let hovered = resp.hovered() || ui.rect_contains_pointer(rect);
    if hovered {
        note_card_hover(app, ui, ep);
    }
    let is_previewing = app.podcast_ui.audio_preview.as_ref().is_some_and(|p| p.id == ep.id);
    let h = theme::anim_bool(ui.ctx(), resp.id.with("ep"), hovered, 0.14);
    let cover_tint = ep.artwork.as_deref().filter(|u| !u.is_empty()).and_then(|u| cover_tint_color(ui, u));
    if is_active {
        ui.painter().rect_filled(rect, 14, theme::with_alpha(SPOTIFY_GREEN, 0.18));
    } else if let Some(c) = cover_tint {
        ui.painter().rect_filled(rect, 14, theme::glass(0.05));
        ui.painter().rect_filled(rect, 14, theme::with_alpha(c, 0.16 + 0.08 * h));
    } else {
        ui.painter().rect_filled(rect, 14, theme::glass(0.06 + 0.05 * h));
    }
    let stroke_col = if is_active {
        theme::with_alpha(SPOTIFY_GREEN, 0.42)
    } else if let Some(c) = cover_tint {
        theme::with_alpha(c, 0.30 + 0.12 * h)
    } else {
        theme::glass(0.10)
    };
    ui.painter().rect_stroke(
        rect,
        14,
        egui::Stroke::new(1.0, stroke_col),
        egui::StrokeKind::Inside,
    );

    let art_r = Rect::from_min_size(pos2(rect.left() + 12.0, rect.center().y - 36.0), vec2(72.0, 72.0));
    paint_cover(ui, art_r, &pod_thumbs(&ep.artwork), 10.0, 1.0);

    let tx = art_r.right() + 14.0;
    let tw = (rect.right() - tx - 140.0).max(80.0);
    let show_name = ep.show.as_ref().map(|s| s.title.as_str()).unwrap_or("Podcast");
    text_at(ui, pos2(tx, rect.top() + 12.0), show_name, theme::semibold(11.5), SPOTIFY_GREEN, tw);
    text_at(ui, pos2(tx, rect.top() + 30.0), &ep.title, theme::bold(14.5), theme::text(), tw);
    let mut meta = String::new();
    if !ep.release_date.is_empty() { meta.push_str(&ep.release_date); }
    if ep.duration_ms > 0 {
        if !meta.is_empty() { meta.push_str(" · "); }
        meta.push_str(&fmt_dur(ep.duration_ms));
    }
    if app.podcast_ui.download_busy.contains(&ep.id) { meta.push_str(" · Đang tải…"); }
    if is_previewing { meta.push_str(" · ♪ Đang xem trước"); }
    if let Some(bytes) = size_bytes {
        meta.push_str(&format!(" · {:.1} MB", bytes as f64 / 1_048_576.0));
    }
    text_at(ui, pos2(tx, rect.top() + 52.0), &meta, theme::regular(11.5), theme::text_dim(), tw);
    if !ep.description.is_empty() {
        text_at(ui, pos2(tx, rect.top() + 70.0), &ep.description, theme::regular(11.5), theme::text_faint(), tw);
    }

    // Inline right controls: Play circle, Download/Delete, Queue +
    let play_r = Rect::from_center_size(pos2(rect.right() - 30.0, rect.center().y), vec2(38.0, 38.0));
    let play_resp = ui.interact(play_r, ui.auto_id_with(("pod-play", &ep.id)), Sense::click())
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    ui.painter().circle_filled(play_r.center(), 19.0, SPOTIFY_GREEN);
    widgets::icon_at(ui, play_r.center(), icon::PLAY, 17.0, Color32::from_rgb(7, 20, 11));

    let dl_r = Rect::from_center_size(pos2(rect.right() - 74.0, rect.center().y), vec2(30.0, 30.0));
    let dl_resp = ui.interact(dl_r, ui.auto_id_with(("pod-dl", &ep.id)), Sense::click())
        .on_hover_text(if is_dl { "Xóa bản tải offline" } else { "Tải offline" })
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    widgets::icon_at(ui, dl_r.center(), if is_dl { icon::FOLDER_OPEN } else { icon::DOWNLOAD }, 15.0, if is_dl { SPOTIFY_GREEN } else { theme::text_dim() });

    let q_r = Rect::from_center_size(pos2(rect.right() - 108.0, rect.center().y), vec2(30.0, 30.0));
    let q_resp = ui.interact(q_r, ui.auto_id_with(("pod-q", &ep.id)), Sense::click())
        .on_hover_text("Thêm vào hàng đợi podcast")
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    widgets::icon_at(ui, q_r.center(), icon::LIST_PLUS, 15.0, theme::text_dim());

    episode_context_menu(app, &resp, ep);
    if q_resp.clicked() {
        enqueue(app, ep);
    } else if dl_resp.clicked() {
        if is_dl {
            if !crate::podcast::delete_podcast_download(&crate::data_dir(), &ep.id) { app.toast("Không xóa được tệp"); return; }
            app.podcast_ui.refresh_downloads();
            app.toast("Đã xóa bản tải podcast");
        } else {
            download(app, ep);
        }
    } else if play_resp.clicked() || resp.clicked() {
        play_episode(app, ep);
    }
}

pub fn render_show(app: &mut App, ui: &mut Ui, show_id: &str) {
    if ui.button("← Podcast").clicked() {
        app.actions.push(Action::Go(Page::SpotifyPodcasts));
    }
    if app.podcast_ui.active_show.as_ref().is_none_or(|s| s.id != show_id) {
        if let Some((show, rows, _)) = app.podcast_ui.show_cache.iter().find(|(s, _, _)| s.id == show_id) {
            app.podcast_ui.active_show = Some(show.clone());
            app.podcast_ui.show_episodes = rows.clone();
            app.podcast_ui.show_loading = false;
        } else {
            let show = app.podcast_ui.feed.shows.iter().find(|s| s.id == show_id).cloned()
                .unwrap_or_else(|| SpotifyPodcastShow { id: show_id.into(), ..Default::default() });
            app.podcast_ui.active_show = Some(show.clone());
            load_show(app, &show);
        }
        app.podcast_ui.show_tab = 0;
    }
    let Some(show) = app.podcast_ui.active_show.clone() else {
        settings_card(ui, |ui| {
            ui.label(RichText::new("Chưa tải thông tin chương trình.").color(theme::text_dim()));
        });
        return;
    };
    ui.add_space(10.0);
    ui.horizontal(|ui| {
        let (art_r, _) = ui.allocate_exact_size(vec2(148.0, 148.0), Sense::hover());
        paint_cover(ui, art_r, &pod_thumbs(&show.artwork), 14.0, 1.0);
        ui.add_space(18.0);
        ui.vertical(|ui| {
            ui.label(RichText::new(&show.title).font(theme::bold(28.0)).color(theme::text()));
            ui.label(RichText::new(&show.publisher).font(theme::semibold(14.0)).color(SPOTIFY_GREEN));
            ui.add_space(8.0);
            if !show.description.is_empty() {
                ui.add(egui::Label::new(RichText::new(&show.description).color(theme::text_dim())).wrap());
            }
        });
    });
    ui.add_space(14.0);
    ui.horizontal(|ui| {
        for (idx, label) in [(0u8, "Tập"), (1, "Giới thiệu"), (2, "Tương tự")] {
            if pill(ui, label, None, app.podcast_ui.show_tab == idx).clicked() {
                app.podcast_ui.show_tab = idx;
            }
        }
        let q_len = app.queue.entries.len();
        if q_len > 0 && pill(ui, &format!("Hàng đợi · {}", q_len), Some(icon::LIST_MUSIC), app.queue_open).clicked() {
            app.queue_open = !app.queue_open;
        }
    });
    ui.add_space(12.0);
    let followed = follows(&app.podcast_ui, &show.id);
    let label = if followed { "Bỏ theo dõi" } else if app.podcast_ui.signed_in { "Theo dõi" } else { "Theo dõi trên máy" };
    if ui.add_enabled(!app.podcast_ui.following_busy, egui::Button::new(label)).clicked() {
        toggle_follow(app, &show);
    }
    if app.podcast_ui.show_loading { ui.spinner(); }
    else if app.podcast_ui.show_tab == 0 && app.podcast_ui.show_episodes.is_empty() { ui.label("Không tìm thấy tập từ Spotify hoặc RSS."); }
    match app.podcast_ui.show_tab {
        1 => {
            settings_card(ui, |ui| {
                ui.label(RichText::new(if show.description.is_empty() { "Chưa có mô tả chi tiết." } else { &show.description }).color(theme::text()));
            });
        }
        2 => {
            let similar: Vec<SpotifyPodcastShow> = app.podcast_ui.feed.shows.iter().filter(|s| s.id != show.id).take(6).cloned().collect();
            shows_grid(app, ui, &similar);
        }
        _ => {
            let eps = app.podcast_ui.show_episodes.clone();
            for ep in &eps {
                episode_glass_card(app, ui, ep, None);
                ui.add_space(8.0);
            }
        }
    }
}

fn fmt_dur_spotify(ms: i64) -> String {
    let total_sec = (ms / 1000).max(0);
    let hrs = total_sec / 3600;
    let mins = (total_sec % 3600) / 60;
    let secs = total_sec % 60;
    if hrs > 0 {
        format!("{hrs} giờ {mins} phút")
    } else if mins > 0 && secs > 0 {
        format!("{mins} phút {secs} giây")
    } else if mins > 0 {
        format!("{mins} phút")
    } else {
        format!("{secs} giây")
    }
}

/// Spotify-authentic Podcast Episode Detail & Player page:
/// Full-bleed cover-tinted hero header -> metadata + circular green Play / Download / Queue / More bar
/// -> green-underlined `Mô tả` / `Lời thoại` tabs.
pub fn render_player(app: &mut App, ui: &mut Ui) {
    let Some(ep) = app.podcast_ui.active_episode.clone() else {
        settings_card(ui, |ui| {
            ui.label(RichText::new("Chưa có tập podcast đang phát.").color(theme::text_dim()));
        });
        return;
    };

    let target_id = format!("sp_ep:{}", ep.id);
    let is_this_ep = app.current_id() == Some(target_id.as_str());
    let is_playing = is_this_ep && app.audio.status.playing.load(std::sync::atomic::Ordering::Relaxed);
    let is_dl = app.podcast_ui.downloaded_ids.contains(&ep.id);
    let tint = ep.artwork.as_deref().filter(|u| !u.is_empty()).and_then(|u| cover_tint_color(ui, u))
        .unwrap_or(Color32::from_rgb(76, 68, 44));

    let full_w = ui.available_width().max(320.0);

    // 1. Hero Header Banner (cover backdrop + dark scrim + giant title + show pill)
    let hero_h = 224.0;
    let (hero_r, _) = ui.allocate_exact_size(vec2(full_w, hero_h), Sense::hover());
    let hero_cr = egui::CornerRadius { nw: 14, ne: 14, sw: 0, se: 0 };
    ui.painter().rect_filled(hero_r, hero_cr, theme::with_alpha(tint, 0.36));
    let bg_thumbs = pod_thumbs(&ep.video_artwork.clone().or_else(|| ep.artwork.clone()));
    if !bg_thumbs.is_empty() {
        let mut child_ui = ui.new_child(egui::UiBuilder::new().max_rect(hero_r));
        child_ui.set_clip_rect(hero_r.intersect(ui.clip_rect()));
        widgets::paint_cover_fill(&child_ui, hero_r, &bg_thumbs, Color32::from_rgba_unmultiplied(255, 255, 255, 42));
    }
    // Layered dark gradient scrim so giant white title always has crisp Spotify contrast
    ui.painter().rect_filled(hero_r, hero_cr, Color32::from_rgba_unmultiplied(12, 12, 12, 135));
    let bottom_fade = Rect::from_min_max(pos2(hero_r.left(), hero_r.bottom() - 96.0), hero_r.max);
    ui.painter().rect_filled(bottom_fade, 0, Color32::from_rgba_unmultiplied(12, 12, 12, 95));

    // Content inside hero
    let pad_x = 24.0;
    let mut hero_ui = ui.new_child(
        egui::UiBuilder::new()
            .max_rect(hero_r.shrink2(vec2(pad_x, 18.0)))
            .layout(egui::Layout::top_down(egui::Align::LEFT)),
    );
    hero_ui.add_space(26.0);
    hero_ui.label(RichText::new("Tập podcast").font(theme::semibold(13.0)).color(Color32::from_rgba_unmultiplied(255, 255, 255, 210)));
    hero_ui.add_space(6.0);
    let title_size = if ep.title.chars().count() > 48 { 32.0 } else if ep.title.chars().count() > 28 { 38.0 } else { 46.0 };
    hero_ui.add(egui::Label::new(RichText::new(&ep.title).font(theme::bold(title_size)).color(Color32::WHITE)).wrap());
    hero_ui.add_space(12.0);
    hero_ui.horizontal(|ui| {
        let show_art = ep.show.as_ref().and_then(|s| s.artwork.clone()).or_else(|| ep.artwork.clone());
        let (thumb_r, _) = ui.allocate_exact_size(vec2(26.0, 26.0), Sense::hover());
        paint_cover(ui, thumb_r, &pod_thumbs(&show_art), 5.0, 1.0);
        ui.add_space(8.0);
        let show_title = ep.show.as_ref().map(|s| s.title.as_str()).unwrap_or("Podcast");
        let show_resp = ui.add(
            egui::Label::new(RichText::new(show_title).font(theme::bold(16.5)).color(Color32::WHITE))
                .sense(Sense::click()),
        ).on_hover_cursor(egui::CursorIcon::PointingHand);
        if show_resp.clicked() && let Some(show) = ep.show.as_ref() {
            open_show(app, show);
        }
    });

    // 2. Subtle tinted metadata + action bar strip directly under hero
    let strip_h = 108.0;
    let (strip_r, _) = ui.allocate_exact_size(vec2(full_w, strip_h), Sense::hover());
    ui.painter().rect_filled(strip_r, 0, theme::with_alpha(tint, 0.14));
    ui.painter().rect_filled(strip_r, 0, Color32::from_rgba_unmultiplied(12, 12, 12, 125));

    let mut strip_ui = ui.new_child(
        egui::UiBuilder::new()
            .max_rect(strip_r.shrink2(vec2(pad_x, 12.0)))
            .layout(egui::Layout::top_down(egui::Align::LEFT)),
    );
    // Metadata row: [▶ Video · ] Release date · Duration
    let mut meta_parts: Vec<String> = Vec::new();
    if ep.has_video() {
        meta_parts.push("Video".to_owned());
    }
    if !ep.release_date.is_empty() {
        meta_parts.push(ep.release_date.clone());
    }
    let detected_ms = if is_this_ep { app.audio.status.duration_ms.load(std::sync::atomic::Ordering::Relaxed) as i64 } else { 0 };
    let dur_ms = if detected_ms > 0 { detected_ms } else { ep.duration_ms };
    if dur_ms > 0 {
        meta_parts.push(fmt_dur_spotify(dur_ms));
    }
    let meta_text = meta_parts.join(" · ");
    strip_ui.horizontal(|ui| {
        if ep.has_video() {
            let (ic_r, _) = ui.allocate_exact_size(vec2(16.0, 14.0), Sense::hover());
            ui.painter().rect_stroke(ic_r, 3.0, egui::Stroke::new(1.2, theme::text_dim()), egui::StrokeKind::Inside);
            widgets::play_triangle(ui, ic_r.center(), 3.2, theme::text_dim());
            ui.add_space(4.0);
        }
        ui.label(RichText::new(&meta_text).font(theme::regular(13.0)).color(theme::text_dim()));
    });
    strip_ui.add_space(12.0);

    // Action row: Big Spotify green Play circle + Download circle + Add (+) circle + More (⋯)
    strip_ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = 18.0;

        // Big green Play / Pause circle (54x54)
        let (play_r, play_resp) = ui.allocate_exact_size(vec2(54.0, 54.0), Sense::click());
        let play_resp = play_resp.on_hover_cursor(egui::CursorIcon::PointingHand);
        let ph = theme::anim_bool(ui.ctx(), play_resp.id.with("pplay"), play_resp.hovered(), 0.12);
        ui.painter().circle_filled(play_r.center(), 27.0 + ph * 1.2, SPOTIFY_GREEN);
        if is_playing {
            widgets::pause_bars(ui, play_r.center(), 8.0, Color32::from_rgb(7, 20, 11));
        } else {
            widgets::play_triangle(ui, play_r.center() + vec2(1.0, 0.0), 9.0, Color32::from_rgb(7, 20, 11));
        }
        if play_resp.clicked() {
            if is_this_ep {
                app.toggle();
            } else {
                play_episode(app, &ep);
            }
        }

        // Circular outlined Download button (34x34)
        let (dl_r, dl_resp) = ui.allocate_exact_size(vec2(34.0, 34.0), Sense::click());
        let dl_resp = dl_resp
            .on_hover_text(if is_dl { "Xóa bản tải offline" } else { "Tải offline" })
            .on_hover_cursor(egui::CursorIcon::PointingHand);
        let dl_col = if is_dl { SPOTIFY_GREEN } else if dl_resp.hovered() { Color32::WHITE } else { theme::text_dim() };
        ui.painter().circle_stroke(dl_r.center(), 15.0, egui::Stroke::new(1.6, dl_col));
        widgets::icon_at(ui, dl_r.center(), if is_dl { icon::FOLDER_OPEN } else { icon::DOWNLOAD }, 15.0, dl_col);
        if dl_resp.clicked() {
            if is_dl {
                if !crate::podcast::delete_podcast_download(&crate::data_dir(), &ep.id) {
                    app.toast("Không xóa được tệp");
                } else {
                    app.podcast_ui.refresh_downloads();
                    app.toast("Đã xóa bản tải podcast");
                }
            } else {
                download(app, &ep);
            }
        }

        // Circular outlined Add-to-Queue (+) button (34x34)
        let (q_r, q_resp) = ui.allocate_exact_size(vec2(34.0, 34.0), Sense::click());
        let q_resp = q_resp
            .on_hover_text("Thêm vào hàng đợi podcast")
            .on_hover_cursor(egui::CursorIcon::PointingHand);
        let q_col = if q_resp.hovered() { Color32::WHITE } else { theme::text_dim() };
        ui.painter().circle_stroke(q_r.center(), 15.0, egui::Stroke::new(1.6, q_col));
        let qc = q_r.center();
        ui.painter().line_segment([pos2(qc.x - 5.5, qc.y), pos2(qc.x + 5.5, qc.y)], egui::Stroke::new(1.8, q_col));
        ui.painter().line_segment([pos2(qc.x, qc.y - 5.5), pos2(qc.x, qc.y + 5.5)], egui::Stroke::new(1.8, q_col));
        if q_resp.clicked() {
            enqueue(app, &ep);
        }

        // More (⋯) button with speed / skip / queue popup menu
        let (more_r, more_resp) = ui.allocate_exact_size(vec2(34.0, 34.0), Sense::click());
        let more_resp = more_resp
            .on_hover_text("Tùy chọn phát & tốc độ")
            .on_hover_cursor(egui::CursorIcon::PointingHand);
        let m_col = if more_resp.hovered() { Color32::WHITE } else { theme::text_dim() };
        for dx in [-6.5f32, 0.0, 6.5] {
            ui.painter().circle_filled(more_r.center() + vec2(dx, 0.0), 2.1, m_col);
        }
        egui::Popup::menu(&more_resp)
            .close_behavior(egui::PopupCloseBehavior::CloseOnClickOutside)
            .show(|ui| {
                ui.set_min_width(210.0);
                if ui.button("Thêm vào hàng đợi").clicked() {
                    enqueue(app, &ep);
                    ui.close();
                }
                if ui.button(if is_dl { "Xóa bản tải offline" } else { "Tải xuống" }).clicked() {
                    if is_dl {
                        if crate::podcast::delete_podcast_download(&crate::data_dir(), &ep.id) {
                            app.podcast_ui.refresh_downloads();
                            app.toast("Đã xóa bản tải podcast");
                        } else {
                            app.toast("Không xóa được tệp");
                        }
                    } else {
                        download(app, &ep);
                    }
                    ui.close();
                }
                if let Some(show) = ep.show.as_ref() {
                    let followed = follows(&app.podcast_ui, &show.id);
                    if ui.add_enabled(!app.podcast_ui.following_busy, egui::Button::new(if followed { "Bỏ theo dõi chương trình" } else { "Theo dõi chương trình" })).clicked() {
                        toggle_follow(app, show);
                        ui.close();
                    }
                }
                if ui.button("Đánh dấu đã nghe xong").clicked() {
                    let dur = dur_ms.max(1);
                    app.podcast_ui.history = crate::podcast::SpotifyPodcastListeningEntry::record(&crate::data_dir(), &ep, dur, dur, true);
                    app.toast("Đã đánh dấu nghe xong");
                    ui.close();
                }
                ui.separator();
                if ui.button("Chia sẻ liên kết").clicked() {
                    ui.ctx().copy_text(ep.url());
                    app.toast("Đã sao chép liên kết tập podcast");
                    ui.close();
                }
                if ep.has_video() {
                    ui.hyperlink_to("Mở Video trên Spotify", ep.video_embed_url());
                }
            });
    });

    ui.add_space(14.0);

    // 3. Spotify Underline Tab Bar: Mô tả | Lời thoại (clean 2-tab layout matching Spotify)
    ui.horizontal(|ui| {
        ui.add_space(pad_x);
        ui.spacing_mut().item_spacing.x = 26.0;
        let tabs: &[(u8, &str)] = &[(0, "Mô tả"), (1, "Lời thoại")];
        for &(idx, label) in tabs {
            let active = app.podcast_ui.player_tab == idx;
            let col = if active { Color32::WHITE } else { theme::text_dim() };
            let galley = ui.painter().layout_no_wrap(label.to_owned(), theme::bold(14.5), col);
            let sz = vec2(galley.size().x, galley.size().y + 12.0);
            let (r, resp) = ui.allocate_exact_size(sz, Sense::click());
            let resp = resp.on_hover_cursor(egui::CursorIcon::PointingHand);
            let draw_col = if active || resp.hovered() { Color32::WHITE } else { theme::text_dim() };
            ui.painter().galley(r.min, galley, draw_col);
            if active {
                let line_y = r.bottom() - 2.0;
                ui.painter().line_segment(
                    [pos2(r.left(), line_y), pos2(r.right(), line_y)],
                    egui::Stroke::new(2.5, SPOTIFY_GREEN),
                );
            }
            if resp.clicked() {
                app.podcast_ui.player_tab = idx;
            }
        }
    });
    ui.add_space(18.0);

    // 4. Tab Body (padded to match header & tabs)
    ui.horizontal(|ui| {
        ui.add_space(pad_x);
        ui.vertical(|ui| {
            let body_w = (full_w - pad_x * 2.0).max(300.0);
            ui.set_max_width(body_w);

            match app.podcast_ui.player_tab {
                1 => {
                    let now = app.audio.status.position().as_secs_f64();
                    let raw_pos_sec = app.podcast_ui.alignment.corrected_time(now);
                    let pending_id = ui.scope_id().with(("pod-lyr-pending-seek", &ep.id));
                    let wall_now = ui.input(|i| i.time);
                    let pos_sec = if let Some((target_s, started_at)) = ui.ctx().data(|d| d.get_temp::<(f64, f64)>(pending_id)) {
                        if (raw_pos_sec - target_s).abs() <= 1.5 || wall_now - started_at > 4.0 {
                            ui.ctx().data_mut(|d| d.remove_temp::<(f64, f64)>(pending_id));
                            raw_pos_sec
                        } else {
                            target_s
                        }
                    } else {
                        raw_pos_sec
                    };
                    let cues = app.podcast_ui.transcript.clone();
                    let active_idx = cues.iter().rposition(|c| pos_sec >= c.start);
                    ui.horizontal(|ui| {
                        if app.podcast_ui.transcript_loading {
                            ui.spinner();
                            ui.add_space(6.0);
                        }
                        if !app.podcast_ui.transcript_source.is_empty() {
                            ui.label(RichText::new(format!("Nguồn: {}", app.podcast_ui.transcript_source)).font(theme::regular(12.5)).color(theme::text_dim()));
                            ui.add_space(12.0);
                        }
                        let delta = pos_sec - now;
                        ui.label(RichText::new(format!("Độ lệch: {delta:+.1}s")).font(theme::regular(12.5)).color(theme::text_dim()));
                        if pill(ui, "-0.5s", None, false).clicked()
                            && let Some(cur) = active_idx.and_then(|i| cues.get(i))
                        {
                            snap(app, &ep.id, (cur.start - 0.5).max(0.0));
                        }
                        if pill(ui, "+0.5s", None, false).clicked()
                            && let Some(cur) = active_idx.and_then(|i| cues.get(i))
                        {
                            snap(app, &ep.id, cur.start + 0.5);
                        }
                        if let Some(cur) = active_idx.and_then(|i| cues.get(i))
                            && pill(ui, "Khớp lời tại đây", Some(icon::REPEAT), false).clicked()
                        {
                            snap(app, &ep.id, cur.start);
                        }
                    });
                    ui.add_space(12.0);
                    if cues.is_empty() && !app.podcast_ui.transcript_loading {
                        ui.label(RichText::new("Chưa có lời thoại cho tập này.").font(theme::regular(14.5)).color(theme::text_dim()));
                    } else {
                        if is_playing {
                            ui.ctx().request_repaint_after(std::time::Duration::from_millis(80));
                        }
                        let focus_idx = active_idx.unwrap_or(0);
                        let last_scroll_id = ui.scope_id().with(("pod-lyr-scroll", &ep.id));
                        let prev_focus: Option<usize> = ui.ctx().data(|d| d.get_temp(last_scroll_id));
                        let should_scroll = active_idx.is_some() && prev_focus != active_idx;
                        if should_scroll {
                            ui.ctx().data_mut(|d| d.insert_temp(last_scroll_id, active_idx));
                        }
                        ui.vertical(|ui| {
                            ui.set_max_width(body_w.min(760.0));
                            ui.add_space(8.0);
                            for (idx, cue) in cues.iter().enumerate() {
                                let is_cur = active_idx == Some(idx);
                                let dist = idx.abs_diff(focus_idx);
                                let alpha: f32 = if is_cur {
                                    1.0
                                } else {
                                    match dist {
                                        1 => 0.56,
                                        2 => 0.38,
                                        3 => 0.28,
                                        _ => 0.20,
                                    }
                                };
                                let col = if is_cur { Color32::WHITE } else { theme::with_alpha(theme::text(), alpha) };
                                let font = if is_cur { theme::bold(24.0) } else { theme::semibold(20.0) };
                                let resp = ui.add(
                                    egui::Label::new(RichText::new(&cue.text).font(font).color(col))
                                        .wrap()
                                        .sense(Sense::click()),
                                );
                                if is_cur && should_scroll {
                                    resp.scroll_to_me(Some(egui::Align::Center));
                                }
                                if resp.secondary_clicked() {
                                    snap(app, &ep.id, cue.start);
                                }
                                let tip = format!("{} · Bấm để tua · Chuột phải để khớp lời", fmt_dur((cue.start * 1000.0) as i64));
                                if resp.on_hover_text(tip).on_hover_cursor(egui::CursorIcon::PointingHand).clicked() {
                                    let target = (app.podcast_ui.alignment.seek_time(cue.start, now) * 1000.0) as u64;
                                    ui.ctx().data_mut(|d| d.insert_temp(pending_id, (cue.start, wall_now)));
                                    app.audio.send(crate::audio::AudioCmd::Seek(std::time::Duration::from_millis(target)));
                                    ui.ctx().request_repaint();
                                }
                                ui.add_space(if is_cur { 18.0 } else { 14.0 });
                            }
                            ui.add_space(120.0);
                        });
                    }
                }
                2 => {
                    queue_rows(app, ui);
                }
                _ => {
                    // Tab 0: Mô tả (Spotify Description with expandable "... Xem thêm" / "Thu gọn")
                    let raw_desc = if !ep.description.trim().is_empty() {
                        ep.description.trim()
                    } else if let Some(s) = ep.show.as_ref().filter(|s| !s.description.trim().is_empty()) {
                        s.description.trim()
                    } else {
                        "Chưa có mô tả chi tiết cho tập podcast này."
                    };
                    let expand_id = ui.scope_id().with(("pod-desc-exp", &ep.id));
                    let expanded = ui.ctx().data(|d| d.get_temp::<bool>(expand_id)).unwrap_or(false);
                    let chars: Vec<char> = raw_desc.chars().collect();
                    let long = chars.len() > 280;
                    let shown = if long && !expanded {
                        chars[..280].iter().collect::<String>()
                    } else {
                        raw_desc.to_owned()
                    };
                    ui.vertical(|ui| {
                        ui.set_max_width(body_w.min(720.0));
                        ui.add(
                            egui::Label::new(
                                RichText::new(&shown)
                                    .font(theme::regular(14.5))
                                    .color(theme::text_dim()),
                            )
                            .wrap(),
                        );
                        if long {
                            ui.add_space(8.0);
                            let toggle_lbl = if expanded { "Thu gọn" } else { "... Xem thêm" };
                            let resp = ui.add(
                                egui::Label::new(RichText::new(toggle_lbl).font(theme::bold(14.0)).color(Color32::WHITE))
                                    .sense(Sense::click()),
                            ).on_hover_cursor(egui::CursorIcon::PointingHand);
                            if resp.clicked() {
                                ui.ctx().data_mut(|d| d.insert_temp(expand_id, !expanded));
                            }
                        }
                    });
                }
            }
        });
    });
}

/// Interactive Podcast Shorts view with keyboard Up/Down arrow navigation.
pub fn render_shorts(app: &mut App, ui: &mut Ui) {
    let pool = app.podcast_ui.feed.recommended_shorts();
    if pool.is_empty() {
        settings_card(ui, |ui| {
            ui.label(RichText::new("Chưa có clip Shorts.").color(theme::text_dim()));
        });
        return;
    }
    if ui.input(|i| i.key_pressed(egui::Key::ArrowDown)) {
        app.podcast_ui.shorts_index = (app.podcast_ui.shorts_index + 1).min(pool.len() - 1);
    }
    if ui.input(|i| i.key_pressed(egui::Key::ArrowUp)) {
        app.podcast_ui.shorts_index = app.podcast_ui.shorts_index.saturating_sub(1);
    }
    let idx = app.podcast_ui.shorts_index.min(pool.len() - 1);
    let ep = &pool[idx];
    ui.add_space(12.0);
    ui.vertical_centered(|ui| {
        let (card_r, _) = ui.allocate_exact_size(vec2(340.0, 500.0), Sense::hover());
        paint_cover(ui, card_r, &pod_thumbs(&ep.video_artwork.clone().or_else(|| ep.artwork.clone())), 18.0, 1.0);
        ui.add_space(10.0);
        if let Some(url) = ep.short_video_url().filter(|u| u.starts_with("https://")) {
            let preview = &mut app.podcast_ui.preview;
            if preview.as_ref().is_none_or(|p| p.0 != url) {
                *preview = Some((url.to_owned(), crate::video::Loop::start(url.into(), app.backend.http(), 480), None));
            }
            if let Some((_, player, texture)) = preview {
                if let Some(frame) = player.take_due(app.ui_time, true) {
                    *texture = Some(ui.ctx().load_texture("podcast-video", frame.image, egui::TextureOptions::LINEAR));
                }
                if let Some(tex) = texture {
                    let dst = egui::Rect::from_center_size(card_r.center(), tex.size_vec2() * (card_r.width()/tex.size_vec2().x).min(card_r.height()/tex.size_vec2().y));
                    ui.painter().image(tex.id(), dst, Rect::from_min_max(pos2(0.,0.),pos2(1.,1.)), Color32::WHITE);
                }
                if !player.failed() { ui.ctx().request_repaint_after(std::time::Duration::from_millis(33)); }
            }
            ui.hyperlink_to("Mở video", ep.video_embed_url());
        } else { app.podcast_ui.preview = None; }
        ui.label(RichText::new(&ep.title).font(theme::bold(17.0)).color(theme::text()));
        ui.label(RichText::new(format!("{} / {} · Dùng phím ↑ / ↓ để chuyển", idx + 1, pool.len())).color(theme::text_dim()));
        ui.add_space(6.0);
        if pill(ui, "Phát tập", Some(icon::PLAY), true).clicked() {
            play_episode(app, ep);
        }
    });
}

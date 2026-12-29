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
    Following(Vec<SpotifyPodcastShow>),
    Show(SpotifyPodcastShow, Vec<SpotifyPodcastEpisode>),
    Download(String, bool),
    Transcript(u64, Vec<PodcastPreviewCue>),
    Offset(u64, f64, f64),
    Anchor(u64, String, f64, f64),
    Notice(String),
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
            Update::Following(shows) => state.remote_shows = shows,
            Update::Feed(mut f) => {
                if f.episodes.is_empty() { f.episodes.clone_from(&state.feed.episodes); }
                if f.shows.is_empty() { f.shows.clone_from(&state.feed.shows); }
                state.feed = f;
                state.loading = false;
                cache("home", &state.feed);
            }
            Update::Show(show, eps) if state.active_show.as_ref().is_some_and(|s| s.id == show.id) => {
                for ep in eps.iter().filter(|ep| ep.has_video()) {
                    if !state.feed.episodes.iter().any(|e| e.id == ep.id) { state.feed.episodes.push(ep.clone()); }
                }
                state.active_show = Some(show);
                if !eps.is_empty() { state.show_episodes = eps; }
                state.show_loading = false;
            }
            Update::Transcript(n, cues) if n == state.session => state.transcript = cues,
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
            _ => {}
        }
    }
    if !matches!(app.page, Page::SpotifyPodcasts | Page::SpotifyPodcastShorts) { app.podcast_ui.preview = None; }
    let active = app.current_id().is_some_and(|id| id.starts_with("sp_ep:"));
    if active != app.podcast_ui.on_air {
        app.podcast_ui.on_air = active;
        app.sync_tempo();
    }
    if !active { app.podcast_ui.clip_stop = None; }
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

pub(super) fn advance(app: &mut App) -> bool {
    if !app.current_id().is_some_and(|id| id.starts_with("sp_ep:")) { return false; }
    if app.podcast_ui.clip_stop.take().is_some() || app.podcast_ui.queue.is_empty() {
        app.ended = true;
    } else {
        let next = app.podcast_ui.queue.remove(0);
        play_episode(app, &next);
    }
    true
}

pub(super) fn play_episode(app: &mut App, ep: &SpotifyPodcastEpisode) {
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
    let worker = app.backend.clone();
    let inbox = app.podcast_ui.inbox.clone();
    let (http, sp, episode) = (app.backend.http(), app.backend.spotify().clone(), ep.clone());
    run(app, async move {
        let bundle = crate::podcast_transcript::fetch_best_transcript(&http, &sp, &crate::data_dir(), &episode, false).await;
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
        Update::Transcript(session, bundle.cues)
    });
    let (http, id) = (app.backend.http(), ep.id.clone());
    run(app, async move {
        let (off, pos) = crate::podcast::fetch_cloud_podcast_offset(&http, &id).await.unwrap_or_default();
        Update::Offset(session, off, pos)
    });
    app.actions.push(Action::PlayFound(vec![track], 0));
    if !matches!(app.page, Page::SpotifyPodcastPlayer) { app.actions.push(Action::Go(Page::SpotifyPodcastPlayer)); }

}

pub fn render_hub(app: &mut App, ui: &mut Ui) {
    if !app.podcast_ui.requested {
        app.podcast_ui.ensure_feed();
        app.podcast_ui.requested = true;
        app.podcast_ui.loading = true;
        let http = app.backend.http();
        let sp = app.backend.spotify().clone();
        if sp.has_cookie() {
            let service = sp.clone();
            run(app, async move {
                let response = service.pathfinder_call("libraryV3", serde_json::json!({
                    "filters": ["Podcasts & Shows"], "textFilter": "", "features": ["LIKED_SONGS","YOUR_EPISODES_V2"],
                    "limit": 50, "offset": 0, "flatten": false, "includeFoldersWhenFlattening": true
                })).await.ok().flatten().unwrap_or_default();
                let shows = response.pointer("/data/me/libraryV3/items").and_then(|x| x.as_array())
                    .into_iter().flatten().filter_map(|x| crate::podcast::parse_show(&x["item"], None)).collect();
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
            let (mut feed, public) = tokio::join!(home, crate::podcast::fetch_public_discovery(&http));
            if let Ok(public) = public {
                for show in public.shows { if !feed.shows.iter().any(|s| s.id == show.id) { feed.shows.push(show); } }
                for ep in public.episodes { if !feed.episodes.iter().any(|e| e.id == ep.id) { feed.episodes.push(ep); } }
            }
            Update::Feed(feed)
        });
    }

    ui.horizontal(|ui| {
        page_title(ui, "Podcast");
        if app.podcast_ui.loading { ui.spinner(); }
        else if ui.button("Tải lại").clicked() { app.podcast_ui.requested = false; }
        ui.add_space(14.0);
        if app.podcast_ui.active_episode.is_some()
            && pill(ui, "Đang phát Podcast", Some(icon::PLAY), true).clicked()
        {
            app.actions.push(Action::Go(Page::SpotifyPodcastPlayer));
        }
    });
    ui.add_space(8.0);

    // Single clean filter row (no 4 stacked bars, no dev Audit button)
    let dl_count = app.podcast_ui.downloaded.len();
    let dl_label = if dl_count > 0 { format!("Đã tải ({dl_count})") } else { "Đã tải".to_owned() };
    ui.horizontal(|ui| {
        for (idx, label) in [(0u8, "Khám phá"), (1, "Đang theo dõi"), (2, dl_label.as_str())] {
            if pill(ui, label, None, app.podcast_ui.feed_tab == idx).clicked() {
                app.podcast_ui.feed_tab = idx;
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
            let mut shows = app.podcast_ui.following.clone();
            for show in &app.podcast_ui.remote_shows {
                if !shows.iter().any(|s| s.id == show.id) { shows.push(show.clone()); }
            }
            if shows.is_empty() {
                settings_card(ui, |ui| {
                    ui.label(RichText::new("Chưa có chương trình theo dõi.").color(theme::text_dim()));
                });
                return;
            }
            shows_grid(app, ui, &shows);
        }
        _ => {
            let shows = app.podcast_ui.feed.shows.clone();
            let episodes = app.podcast_ui.feed.episodes.clone();
            let recent: Vec<SpotifyPodcastEpisode> = app.podcast_ui.history.iter().take(10).map(|h| h.episode.clone()).collect();
            if recent.is_empty() && shows.is_empty() && episodes.is_empty() {
                settings_card(ui, |ui| {
                    ui.label(RichText::new("Podcast sẵn sàng — mở tập từ tìm kiếm Spotify hoặc dữ liệu cache cục bộ.").color(theme::text_dim()));
                });
                return;
            }
            // 1. Horizontal "Tập mới" / Recent strip matching iOS Podcast homepage top shelf
            if !recent.is_empty() {
                let g = super::arrive::group(ui, "pod-recent");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Tập mới", None));
                ui.add_space(6.0);
                egui::ScrollArea::horizontal().id_salt("pod-recent-scroll").show(ui, |ui| {
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 12.0;
                        for (i, ep) in recent.iter().enumerate() {
                            if super::arrive::item(ui, g, 1 + i, 12.0, |ui| recent_episode_tile(ui, ep)).clicked() {
                                play_episode(app, ep);
                            }
                        }
                    });
                });
                ui.add_space(18.0);
            }

            // 2. Interleaved Audio + Video podcast cards (matching iOS discoveryRows), with Shows shelf woven in between
            let audio_eps: Vec<&SpotifyPodcastEpisode> = episodes.iter().filter(|e| !e.has_video()).collect();
            let video_eps: Vec<&SpotifyPodcastEpisode> = episodes.iter().filter(|e| e.has_video()).collect();
            let mut interleaved: Vec<&SpotifyPodcastEpisode> = Vec::with_capacity(episodes.len());
            let (mut ai, mut vi) = (0usize, 0usize);
            while ai < audio_eps.len() || vi < video_eps.len() {
                // Alternate 2 audio cards then 1 video card for a balanced Spotify iOS feed cadence
                for _ in 0..2 {
                    if ai < audio_eps.len() {
                        interleaved.push(audio_eps[ai]);
                        ai += 1;
                    }
                }
                if vi < video_eps.len() {
                    interleaved.push(video_eps[vi]);
                    vi += 1;
                }
            }

            let split_at = interleaved.len().min(6);
            if !interleaved.is_empty() {
                let g = super::arrive::group(ui, "pod-feed-top");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Tập nổi bật & đề xuất", None));
                ui.add_space(8.0);
                render_interleaved_episodes(app, ui, &interleaved[..split_at], g, 1);
                ui.add_space(18.0);
            }

            if !shows.is_empty() {
                let g = super::arrive::group(ui, "pod-shows");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Khám phá chương trình", None));
                ui.add_space(6.0);
                shows_grid(app, ui, &shows[..shows.len().min(8)]);
                ui.add_space(18.0);
            }

            if split_at < interleaved.len() {
                let g = super::arrive::group(ui, "pod-feed-more");
                super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, "Khám phá thêm tập", None));
                ui.add_space(8.0);
                render_interleaved_episodes(app, ui, &interleaved[split_at..], g, 1);
            }
        }
    }
}

pub(super) fn open_show(app: &mut App, show: &SpotifyPodcastShow) {
    app.podcast_ui.active_show = Some(show.clone());
    app.podcast_ui.show_tab = 0;
    app.podcast_ui.show_loading = true;
    let (http, selected) = (app.backend.http(), show.clone());
    run(app, async move {
        let (details, eps) = crate::podcast::show_episodes(&http, &selected).await;
        Update::Show(details, eps)
    });
    app.podcast_ui.show_episodes = app
        .podcast_ui
        .feed
        .episodes
        .iter()
        .filter(|e| e.show.as_ref().is_some_and(|s| s.id == show.id))
        .cloned()
        .collect();
    app.actions.push(Action::Go(Page::SpotifyPodcastShow(show.id.clone())));
}

fn shows_grid(app: &mut App, ui: &mut Ui, shows: &[SpotifyPodcastShow]) {
    let gap = 14.0;
    let w = ui.available_width();
    let cols = ((w + gap) / (168.0 + gap)).floor().max(2.0);
    let cw = ((w - gap * (cols - 1.0)) / cols - 0.5).max(120.0);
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
            if resp.clicked() {
                open_show(app, show);
            }
        }
    });
}

fn video_episode_card(app: &mut App, ui: &mut Ui, ep: &SpotifyPodcastEpisode, cw: f32) {
    let ch = cw * 9.0 / 16.0;
    let (rect, resp) = ui.allocate_exact_size(vec2(cw, ch + 56.0), Sense::click());
    let resp = named(resp, &ep.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    let hovered = resp.hovered();
    let h = theme::anim_bool(ui.ctx(), resp.id.with("vp"), hovered, 0.14);
    ui.painter().rect_filled(rect, 14, theme::glass(0.06 + 0.06 * h));
    let art_r = Rect::from_min_size(rect.min, vec2(cw, ch));

    // Inline iOS-style video preview on hover when a short preview clip URL is available
    let mut painted_preview = false;
    if hovered && let Some(url) = ep.short_video_url().filter(|u| u.starts_with("https://")) {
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
    }
    if !painted_preview {
        paint_cover(ui, art_r, &pod_thumbs(&ep.video_artwork.clone().or_else(|| ep.artwork.clone())), 12.0, 1.0);
    }
    if painted_preview {
        let badge_r = Rect::from_min_size(art_r.min + vec2(10.0, 10.0), vec2(84.0, 22.0));
        ui.painter().rect_filled(badge_r, 11, Color32::from_rgba_unmultiplied(0, 0, 0, 165));
        text_at(ui, badge_r.min + vec2(10.0, 3.0), "Xem trước", theme::semibold(11.0), SPOTIFY_GREEN, 70.0);
    } else {
        ui.painter().circle_filled(art_r.center(), 22.0, SPOTIFY_GREEN);
        widgets::icon_at(ui, art_r.center(), icon::PLAY, 20.0, Color32::from_rgb(7, 20, 11));
    }
    text_at(ui, pos2(rect.left() + 12.0, art_r.bottom() + 10.0), &ep.title, theme::semibold(14.0), theme::text(), cw - 24.0);
    let sub = ep.show.as_ref().map(|s| s.title.as_str()).unwrap_or("Video Podcast");
    text_at(ui, pos2(rect.left() + 12.0, art_r.bottom() + 30.0), sub, theme::regular(12.0), SPOTIFY_GREEN, cw - 24.0);
    if resp.clicked() {
        play_episode(app, ep);
    }
}

fn recent_episode_tile(ui: &mut Ui, ep: &SpotifyPodcastEpisode) -> egui::Response {
    let (rect, resp) = ui.allocate_exact_size(vec2(136.0, 182.0), Sense::click());
    let resp = named(resp, &ep.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    let h = theme::anim_bool(ui.ctx(), resp.id.with("rec"), resp.hovered(), 0.14);
    ui.painter().rect_filled(rect, 12, theme::glass(0.04 + 0.06 * h));
    let art_r = Rect::from_min_size(rect.min + vec2(4.0, 4.0), vec2(128.0, 128.0));
    paint_cover(ui, art_r, &pod_thumbs(&ep.artwork), 11.0, 1.0);
    text_at(ui, pos2(rect.left() + 6.0, art_r.bottom() + 8.0), &ep.title, theme::semibold(12.5), theme::text(), 124.0);
    let sub = ep.show.as_ref().map(|s| s.title.as_str()).unwrap_or("Podcast");
    text_at(ui, pos2(rect.left() + 6.0, art_r.bottom() + 26.0), sub, theme::regular(11.0), theme::text_dim(), 124.0);
    resp
}

fn render_interleaved_episodes(
    app: &mut App,
    ui: &mut Ui,
    episodes: &[&SpotifyPodcastEpisode],
    group: Option<f64>,
    offset: usize,
) {
    let gap = 14.0;
    let w = ui.available_width();
    let cols = if w >= 720.0 { 2 } else { 1 };
    let cw = if cols == 2 { ((w - gap) / 2.0 - 0.5).max(300.0) } else { w };
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing = vec2(gap, gap);
        for (idx, ep) in episodes.iter().enumerate() {
            super::arrive::item(ui, group, offset + idx / 2, 12.0, |ui| {
                if ep.has_video() {
                    video_episode_card(app, ui, ep, cw);
                } else {
                    audio_episode_card_ios(app, ui, ep, cw, None);
                }
            });
        }
    });
}

fn fmt_dur_vi(ms: i64) -> String {
    let mins = ms / 60_000;
    if mins >= 60 {
        format!("{} giờ {} phút", mins / 60, mins % 60)
    } else {
        format!("{} phút", mins.max(1))
    }
}

/// iOS `SpotifyPodcastEpisodeCard` faithful Desktop port:
/// tinted rounded 18px glass card, 78x78 artwork + title/metadata top, 2-line description middle,
/// bottom action strip with download circle, queue + button, and Spotify green rounded-square Play button.
fn audio_episode_card_ios(app: &mut App, ui: &mut Ui, ep: &SpotifyPodcastEpisode, cw: f32, size_bytes: Option<u64>) {
    let is_active = app.current_id().and_then(|id| id.strip_prefix("sp_ep:")) == Some(ep.id.as_str());
    let is_dl = app.podcast_ui.downloaded_ids.contains(&ep.id);
    let card_h = 206.0;
    let (rect, resp) = ui.allocate_exact_size(vec2(cw, card_h), Sense::click());
    let resp = named(resp, &ep.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    let h = theme::anim_bool(ui.ctx(), resp.id.with("ep-ios"), resp.hovered(), 0.14);

    // Subtle per-show tinted glass surface (matching iOS palette?.secondary / 0x202832)
    let seed = ep.show.as_ref().map(|s| s.id.as_str()).unwrap_or(ep.id.as_str());
    let hash = seed.bytes().fold(0u32, |acc, b| acc.wrapping_mul(31).wrapping_add(b as u32));
    const TINTS: [(u8, u8, u8); 6] = [
        (32, 42, 54), (48, 36, 44), (30, 46, 42), (46, 42, 32), (38, 34, 52), (44, 34, 34),
    ];
    let (tr, tg, tb) = TINTS[(hash as usize) % TINTS.len()];
    let bg = if is_active {
        Color32::from_rgba_unmultiplied(29, 185, 84, 42)
    } else {
        let lift = (10.0 * h) as u8;
        Color32::from_rgba_unmultiplied(tr.saturating_add(lift), tg.saturating_add(lift), tb.saturating_add(lift), 215)
    };
    ui.painter().rect_filled(rect, 18, bg);
    ui.painter().rect_stroke(
        rect,
        18,
        egui::Stroke::new(1.0, if is_active { theme::with_alpha(SPOTIFY_GREEN, 0.48) } else { theme::glass(0.12) }),
        egui::StrokeKind::Inside,
    );

    // Top row: 78x78 rounded artwork + title + metadata
    let pad = 14.0;
    let art_r = Rect::from_min_size(pos2(rect.left() + pad, rect.top() + pad), vec2(78.0, 78.0));
    paint_cover(ui, art_r, &pod_thumbs(&ep.artwork), 13.0, 1.0);

    let tx = art_r.right() + 12.0;
    let tw = (rect.right() - tx - pad).max(80.0);
    let display_title = if ep.explicit { format!("E · {}", ep.title) } else { ep.title.clone() };
    let title_galley = ui.painter().layout(display_title, theme::bold(15.0), theme::text(), tw);
    let title_clip = Rect::from_min_size(pos2(tx, rect.top() + pad), vec2(tw, 42.0));
    ui.painter().with_clip_rect(title_clip.intersect(ui.clip_rect())).galley(title_clip.min, title_galley, theme::text());

    let mut meta_parts: Vec<String> = Vec::new();
    if let Some(show) = &ep.show && !show.title.is_empty() {
        meta_parts.push(show.title.clone());
    }
    if !ep.release_date.is_empty() {
        meta_parts.push(ep.release_date.clone());
    }
    if ep.duration_ms > 0 {
        meta_parts.push(fmt_dur_vi(ep.duration_ms));
    }
    let meta = meta_parts.join(" · ");
    text_at(ui, pos2(tx, rect.top() + pad + 48.0), &meta, theme::regular(12.0), theme::text_dim(), tw);

    // Middle row: 2-line description spanning full card width
    let desc_y = art_r.bottom() + 12.0;
    let desc_w = (cw - pad * 2.0).max(80.0);
    let desc_text = if ep.description.is_empty() {
        ep.show.as_ref().map(|s| s.publisher.as_str()).unwrap_or("Podcast âm thanh")
    } else {
        ep.description.as_str()
    };
    let desc_galley = ui.painter().layout(desc_text.to_owned(), theme::regular(12.5), theme::text_dim(), desc_w);
    let desc_clip = Rect::from_min_size(pos2(rect.left() + pad, desc_y), vec2(desc_w, 36.0));
    ui.painter().with_clip_rect(desc_clip.intersect(ui.clip_rect())).galley(desc_clip.min, desc_galley, theme::text_dim());

    // Bottom action strip matching iOS: interactive Preview pill on left; Download circle, Queue +, Green rounded-square Play on right
    let bar_cy = rect.bottom() - 28.0;
    let preview_label = if app.podcast_ui.download_busy.contains(&ep.id) {
        "Đang tải…".to_owned()
    } else if let Some(bytes) = size_bytes {
        format!("Offline · {:.1} MB", bytes as f64 / 1_048_576.0)
    } else if is_active {
        "Đang phát".to_owned()
    } else {
        "▶ Nghe thử".to_owned()
    };
    let preview_r = Rect::from_min_size(pos2(rect.left() + pad, bar_cy - 14.0), vec2(118.0, 28.0));
    let preview_resp = ui.interact(preview_r, ui.scope_id().with(("pod-prev", &ep.id)), Sense::click())
        .on_hover_text("Nghe thử tập podcast này")
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    ui.painter().rect_filled(
        preview_r,
        14,
        if is_active { theme::with_alpha(SPOTIFY_GREEN, 0.24) } else { theme::glass(if preview_resp.hovered() { 0.16 } else { 0.10 }) },
    );
    text_at(
        ui,
        pos2(preview_r.left() + 12.0, preview_r.top() + 6.0),
        &preview_label,
        theme::semibold(11.5),
        if is_active || is_dl { SPOTIFY_GREEN } else { theme::text() },
        100.0,
    );

    // Right: Spotify Green rounded-square Play button (42x42, r=14 matching iOS)
    let play_r = Rect::from_center_size(pos2(rect.right() - pad - 21.0, bar_cy), vec2(42.0, 42.0));
    let play_resp = ui.interact(play_r, ui.scope_id().with(("pod-play", &ep.id)), Sense::click())
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    ui.painter().rect_filled(play_r, 14, SPOTIFY_GREEN);
    widgets::icon_at(ui, play_r.center(), icon::PLAY, 17.0, Color32::from_rgb(7, 20, 11));

    // Queue (+) button
    let q_r = Rect::from_center_size(pos2(play_r.left() - 26.0, bar_cy), vec2(36.0, 36.0));
    let q_resp = ui.interact(q_r, ui.scope_id().with(("pod-q", &ep.id)), Sense::click())
        .on_hover_text("Thêm vào hàng đợi podcast")
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    ui.painter().circle_filled(q_r.center(), 17.0, theme::glass(0.08));
    widgets::icon_at(ui, q_r.center(), icon::LIST_PLUS, 15.0, theme::text());

    // Download circular button
    let dl_r = Rect::from_center_size(pos2(q_r.left() - 26.0, bar_cy), vec2(36.0, 36.0));
    let dl_resp = ui.interact(dl_r, ui.scope_id().with(("pod-dl", &ep.id)), Sense::click())
        .on_hover_text(if is_dl { "Xóa bản tải offline" } else { "Tải offline" })
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    ui.painter().circle_filled(dl_r.center(), 17.0, if is_dl { theme::with_alpha(SPOTIFY_GREEN, 0.20) } else { theme::glass(0.08) });
    widgets::icon_at(ui, dl_r.center(), if is_dl { icon::FOLDER_OPEN } else { icon::DOWNLOAD }, 15.0, if is_dl { SPOTIFY_GREEN } else { theme::text() });

    if q_resp.clicked() {
        if !app.podcast_ui.queue.iter().any(|e| e.id == ep.id) {
            app.podcast_ui.queue.push(ep.clone());
            app.toast(format!("Đã thêm \"{}\" vào hàng đợi", ep.title));
        }
    } else if dl_resp.clicked() {
        if is_dl {
            if !crate::podcast::delete_podcast_download(&crate::data_dir(), &ep.id) { app.toast("Không xóa được tệp"); return; }
            app.podcast_ui.refresh_downloads();
            app.toast("Đã xóa bản tải podcast");
        } else {
            download(app, ep);
        }
    } else if preview_resp.clicked() || play_resp.clicked() || resp.clicked() {
        play_episode(app, ep);
    }
}

/// Full-width wrapper used in Downloads / Show episode lists, preserving iOS card styling.
fn episode_glass_card(app: &mut App, ui: &mut Ui, ep: &SpotifyPodcastEpisode, size_bytes: Option<u64>) {
    let w = ui.available_width();
    audio_episode_card_ios(app, ui, ep, w, size_bytes);
}

pub fn render_show(app: &mut App, ui: &mut Ui, _show_id: &str) {
    if ui.button("← Podcast").clicked() {
        app.actions.push(Action::Go(Page::SpotifyPodcasts));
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
    });
    ui.add_space(12.0);
    let following = &mut app.podcast_ui.following;
    let followed = following.iter().any(|x| x.id == show.id);
    if ui.button(if followed { "Bỏ theo dõi" } else { "Theo dõi trên máy" }).clicked() {
        if followed { following.retain(|x| x.id != show.id); } else { following.push(show.clone()); }
        cache("following", following);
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

/// Integrated full-view 3-tab Podcast Player (NO disconnected floating `egui::Window`).
pub fn render_player(app: &mut App, ui: &mut Ui) {
    if ui.button("← Podcast").clicked() {
        app.actions.push(Action::Go(Page::SpotifyPodcasts));
    }
    let Some(ep) = app.podcast_ui.active_episode.clone() else {
        settings_card(ui, |ui| {
            ui.label(RichText::new("Chưa có tập podcast đang phát.").color(theme::text_dim()));
        });
        return;
    };
    ui.add_space(8.0);
    ui.horizontal(|ui| {
        for (idx, label) in [(0u8, "Phát"), (1, "Lời thoại"), (2, "Hàng đợi")] {
            if pill(ui, label, None, app.podcast_ui.player_tab == idx).clicked() {
                app.podcast_ui.player_tab = idx;
            }
        }
    });
    ui.add_space(16.0);

    if app.current_id() != Some(format!("sp_ep:{}", ep.id).as_str()) && app.podcast_ui.player_tab != 2 {
        if ui.button("Phát tập này").clicked() { play_episode(app, &ep); }
        return;
    }
    match app.podcast_ui.player_tab {
        1 => {
            let now = app.audio.status.position().as_secs_f64();
            let raw_pos_sec = app.podcast_ui.alignment.corrected_time(now);
            let pending_id = ui.id().with(("pod-lyr-pending-seek", &ep.id));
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
                ui.label(RichText::new("Lời podcast").font(theme::semibold(14.0)).color(theme::text()));
                ui.add_space(12.0);
                let delta = pos_sec - now;
                ui.label(RichText::new(format!("Độ lệch: {delta:+.1}s")).font(theme::regular(12.5)).color(theme::text_dim()));
                if pill(ui, "-0.5s", None, false).clicked() {
                    if let Some(cur) = active_idx.and_then(|i| cues.get(i)) {
                        snap(app, &ep.id, (cur.start - 0.5).max(0.0));
                    }
                }
                if pill(ui, "+0.5s", None, false).clicked() {
                    if let Some(cur) = active_idx.and_then(|i| cues.get(i)) {
                        snap(app, &ep.id, cur.start + 0.5);
                    }
                }
                if let Some(cur) = active_idx.and_then(|i| cues.get(i))
                    && pill(ui, "Khớp lời tại đây", Some(icon::REPEAT), false).clicked()
                {
                    snap(app, &ep.id, cur.start);
                }
            });
            ui.add_space(14.0);
            if cues.is_empty() {
                settings_card(ui, |ui| {
                    ui.label(RichText::new("Đang tìm hoặc chưa có lời thoại cho tập này.").color(theme::text_dim()));
                });
            } else {
                // Keep repainting smoothly while playing so the active line tracks speech in real time.
                if app.audio.status.playing.load(std::sync::atomic::Ordering::Relaxed) {
                    ui.ctx().request_repaint_after(std::time::Duration::from_millis(80));
                }
                let focus_idx = active_idx.unwrap_or(0);
                let last_scroll_id = ui.id().with(("pod-lyr-scroll", &ep.id));
                let prev_focus: Option<usize> = ui.ctx().data(|d| d.get_temp(last_scroll_id));
                let should_scroll = active_idx.is_some() && prev_focus != active_idx;
                if should_scroll {
                    ui.ctx().data_mut(|d| d.insert_temp(last_scroll_id, active_idx));
                }

                // Music-lyrics-style typography: large bold white active line, dimmed distant lines, click to seek.
                let max_w = (ui.available_width() - 40.0).clamp(320.0, 760.0);
                ui.vertical(|ui| {
                    ui.set_max_width(max_w);
                    ui.add_space(16.0);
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
                        let col = if is_cur {
                            Color32::WHITE
                        } else {
                            theme::with_alpha(theme::text(), alpha)
                        };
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
            let queue = app.podcast_ui.queue.clone();
            if queue.is_empty() {
                settings_card(ui, |ui| {
                    ui.label(RichText::new("Hàng đợi podcast trống.").color(theme::text_dim()));
                });
            } else {
                let mut remove_idx = None;
                let mut swap = None;
                for (idx, item) in queue.iter().enumerate() {
                    ui.horizontal(|ui| {
                        if ui.button("▶").clicked() {
                            play_episode(app, item);
                        }
                        ui.label(RichText::new(&item.title).color(theme::text()));
                        if idx > 0 && ui.small_button("↑").clicked() { swap = Some((idx, idx - 1)); }
                        if idx + 1 < queue.len() && ui.small_button("↓").clicked() { swap = Some((idx, idx + 1)); }
                        if ui.small_button("✕").clicked() {
                            remove_idx = Some(idx);
                        }
                    });
                }
                if let Some((a,b)) = swap { app.podcast_ui.queue.swap(a,b); }
                if let Some(i) = remove_idx {
                    app.podcast_ui.queue.remove(i);
                }
            }
        }
        _ => {
            let playing = app.audio.status.playing.load(std::sync::atomic::Ordering::Relaxed);
            ui.horizontal(|ui| {
                let (art_r, _) = ui.allocate_exact_size(vec2(240.0, 240.0), Sense::hover());
                paint_cover(ui, art_r, &pod_thumbs(&ep.artwork), 18.0, 1.0);
                ui.add_space(24.0);
                ui.vertical(|ui| {
                    ui.label(RichText::new(ep.show.as_ref().map(|s| s.title.as_str()).unwrap_or("Podcast")).font(theme::semibold(14.0)).color(SPOTIFY_GREEN));
                    ui.label(RichText::new(&ep.title).font(theme::bold(26.0)).color(theme::text()));
                    let detected = app.audio.status.duration_ms.load(std::sync::atomic::Ordering::Relaxed);
                    let duration = ((if detected > 0 { detected as i64 } else { ep.duration_ms }) / 1000).max(1) as i32;
                    let mut at = app.audio.status.position().as_secs() as i32;
                    if ui.add(egui::Slider::new(&mut at, 0..=duration).suffix(" s")).changed() {
                        app.podcast_ui.clip_stop = None;
                        app.audio.send(crate::audio::AudioCmd::Seek(std::time::Duration::from_secs(at as u64)));
                    }
                    ui.horizontal(|ui| {
                        if !app.podcast_ui.downloaded_ids.contains(&ep.id) && ui.button("Tải offline").clicked() { download(app, &ep); }
                        if ui.button("Cắt clip").clicked() {
                            app.podcast_ui.clip = Some(crate::podcast::PodcastClipRange::new(at, duration));
                        }
                        if ep.has_video() { ui.hyperlink_to("Video Spotify", ep.video_embed_url()); }
                    });
                    if let Some(range) = &mut app.podcast_ui.clip {
                        ui.horizontal(|ui| {
                            ui.add(egui::DragValue::new(&mut range.start).range(0..=range.end-1).suffix(" s"));
                            ui.add(egui::DragValue::new(&mut range.end).range(range.start+1..=duration).suffix(" s"));
                            if ui.button("Lưu đoạn").clicked() {
                                let clips = &mut app.podcast_ui.saved_clips;
                                clips.retain(|c| c.episode_id != ep.id);
                                clips.push(crate::podcast::SavedPodcastClip { id: format!("clip-{}", ep.id), episode_id: ep.id.clone(), is_preview: false, range: range.clone() });
                                crate::podcast::SavedPodcastClip::save_all(&crate::data_dir(), clips);
                            }
                            if ui.button("Nghe đoạn").clicked() {
                                app.podcast_ui.clip_stop = Some((range.start as f64, range.end as f64, false));
                                app.audio.send(crate::audio::AudioCmd::Seek(std::time::Duration::from_secs(range.start as u64)));
                                app.audio.send(crate::audio::AudioCmd::Resume);
                            }
                        });
                    }
                    ui.add_space(14.0);
                    ui.horizontal(|ui| {
                        if pill(ui, "-15s", None, false).clicked() {
                            let cur = app.audio.status.position();
                            app.audio.send(crate::audio::AudioCmd::Seek(cur.saturating_sub(std::time::Duration::from_secs(15))));
                        }
                        if pill(ui, if playing { "Tạm dừng" } else { "Phát" }, Some(if playing { icon::PAUSE } else { icon::PLAY }), true).clicked() {
                            if playing {
                                app.audio.send(crate::audio::AudioCmd::Pause);
                            } else {
                                app.audio.send(crate::audio::AudioCmd::Resume);
                            }
                        }
                        if pill(ui, "+15s", None, false).clicked() {
                            let cur = app.audio.status.position();
                            app.audio.send(crate::audio::AudioCmd::Seek(cur + std::time::Duration::from_secs(15)));
                        }
                    });
                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        ui.label(RichText::new("Tốc độ:").color(theme::text_dim()));
                        for spd in [0.75f32, 1.0, 1.25, 1.5, 2.0] {
                            let lbl = format!("{spd:.2}x").trim_end_matches('0').trim_end_matches('.').to_owned();
                            if pill(ui, &lbl, None, (app.podcast_ui.speed - spd).abs() < 0.01).clicked() {
                                app.podcast_ui.speed = spd;
                                app.sync_tempo();
                            }
                        }
                    });
                });
            });
        }
    }
}

/// Interactive Podcast Shorts view with keyboard Up/Down arrow navigation.
pub fn render_shorts(app: &mut App, ui: &mut Ui) {
    if ui.button("← Podcast").clicked() {
        app.actions.push(Action::Go(Page::SpotifyPodcasts));
    }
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

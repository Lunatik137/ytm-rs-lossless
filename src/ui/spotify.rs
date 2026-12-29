//! Native Spotify workspace pages: Personalized Home recommendations, Library & Liked
//! Songs, Search, Playlists/Albums/Artists, Real Account Like toggle, and Playlist Creator.

use egui::{Align2, Color32, Rect, RichText, Sense, Ui, pos2, vec2};

use super::pages::{page_title, section_label, settings_card};
use super::widgets::{self, named, paint_cover, pill, text_at};
use super::{Action, App, Page, Target};
use crate::backend::Req;
use crate::model::{Thumb, Track};
use crate::spotify::{
    SpotifyArtistPage, SpotifyCard, SpotifyCardKind, SpotifyCollection, SpotifyHome,
    SearchHit, SpotifyLibrary, SpotifySearchResults, SpotifyTrack,
};
use crate::theme::{self, icon};

const SPOTIFY_GREEN: Color32 = super::transfer::SPOTIFY;

#[derive(Default)]
pub struct SpotifyUiState {
    pub home: Option<SpotifyHome>,
    pub home_loading: bool,
    pub home_error: Option<String>,
    pub home_fetched_at: Option<std::time::Instant>,
    pub library: Option<SpotifyLibrary>,
    pub library_loading: bool,
    pub library_error: Option<String>,
    pub library_fetched_at: Option<std::time::Instant>,
    pub search: Option<SpotifySearchResults>,
    pub search_loading: bool,
    pub search_error: Option<String>,
    pub collection: Option<SpotifyCollection>,
    pub collection_loading: bool,
    pub collection_error: Option<String>,
    pub playlist_move_pending: bool,
    pub artist: Option<SpotifyArtistPage>,
    pub artist_loading: bool,
    pub artist_error: Option<String>,

    // Create Playlist dialog
    pub create_open: bool,
    pub create_name: String,
    pub create_desc: String,
    pub create_public: bool,
    pub create_tracks: Vec<String>,
    pub create_saved_id: Option<String>,
    pub create_error: Option<String>,
    pub creating: bool,

    // Add to Spotify Playlist dialog
    pub add_track_ids: Vec<String>,

    // Per-platform isolated search history & live suggestions
    pub recent_searches: Vec<String>,
    pub suggest: (String, Vec<String>, Vec<crate::model::Card>),

    // Spotify Genres & Categories browse state
    pub browse_sections: Vec<crate::spotify::BrowseSection>,
    pub browse_loading: bool,
    pub browse_error: Option<String>,
    pub browse_updated_at: Option<std::time::Instant>,
    pub browse_pages: std::collections::HashMap<String, crate::spotify::BrowsePage>,
    pub browse_page_loading: std::collections::HashSet<String>,

    // Phase 2 UI state: Library tabs/filter & Search scope
    pub library_tab: u8,
    pub library_filter: String,
    pub search_scope: u8,
}

impl SpotifyUiState {
    pub fn record_search(&mut self, query: &str) {
        let q = query.trim();
        if q.is_empty() {
            return;
        }
        self.recent_searches.retain(|s| !s.eq_ignore_ascii_case(q));
        self.recent_searches.insert(0, q.to_owned());
        self.recent_searches.truncate(15);
    }

    pub fn remove_search(&mut self, query: &str) {
        self.recent_searches.retain(|s| s != query);
    }

    pub fn filtered_searches(&self, filter: &str) -> Vec<String> {
        let q = filter.trim().to_ascii_lowercase();
        self.recent_searches
            .iter()
            .filter(|s| q.is_empty() || s.to_ascii_lowercase().contains(&q))
            .take(10)
            .cloned()
            .collect()
    }
}

/// Parses `open.spotify.com/...` or `spotify:...` URLs directly into native Spotify pages.
pub fn parse_spotify_link(raw: &str) -> Option<Page> {
    let w = raw.trim().trim_matches(['<', '>', '"', '\'']);
    if let Some(rest) = w.strip_prefix("spotify:") {
        let mut parts = rest.split(':');
        let kind = parts.next()?;
        let id = parts.next()?.trim();
        if id.len() == 22 && id.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return match kind {
                "playlist" => Some(Page::SpotifyPlaylist(id.to_owned())),
                "album" => Some(Page::SpotifyAlbum(id.to_owned())),
                "artist" => Some(Page::SpotifyArtist(id.to_owned())),
                "track" => Some(Page::SpotifySearch(id.to_owned())),
                _ => None,
            };
        }
    }
    let after_scheme = w.strip_prefix("https://").or_else(|| w.strip_prefix("http://")).unwrap_or(w);
    let path = after_scheme.strip_prefix("open.spotify.com/")?;
    let path = path.split(['?', '#']).next()?;
    let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let (kind, id) = if segs.first().is_some_and(|s| s.starts_with("intl-")) && segs.len() >= 3 {
        (segs[1], segs[2])
    } else if segs.len() >= 2 {
        (segs[0], segs[1])
    } else {
        return None;
    };
    if id.len() != 22 || !id.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return None;
    }
    match kind {
        "playlist" => Some(Page::SpotifyPlaylist(id.to_owned())),
        "album" => Some(Page::SpotifyAlbum(id.to_owned())),
        "artist" => Some(Page::SpotifyArtist(id.to_owned())),
        _ => None,
    }
}

fn thumbs_for(art: &Option<String>) -> Vec<Thumb> {
    let Some(u) = art.as_deref() else {
        return Vec::new();
    };
    crate::spotify::spotify_thumbs(u)
}

pub fn render_home(app: &mut App, ui: &mut Ui) {
    let greeting = app
        .spotify_ui
        .home
        .as_ref()
        .map(|h| h.greeting.trim())
        .filter(|g| !g.is_empty())
        .unwrap_or(crate::tr!("spotify-home-title"))
        .to_owned();
    render_platform_header(app, ui, &greeting);
    ui.add_space(10.0);

    let guest = !app.backend.spotify().has_cookie();
    if guest {
        settings_card(ui, |ui| {
            ui.horizontal_wrapped(|ui| {
                let (r, _) = ui.allocate_exact_size(vec2(32.0, 32.0), Sense::hover());
                super::transfer::badge(ui, r);
                ui.add_space(10.0);
                ui.vertical(|ui| {
                    ui.label(
                        RichText::new(crate::tr!("spotify-sign-in-banner-title"))
                            .font(theme::semibold(15.0))
                            .color(theme::text()),
                    );
                    ui.label(
                        RichText::new(crate::tr!("spotify-sign-in-banner-desc"))
                            .font(theme::regular(12.5))
                            .color(theme::text_dim()),
                    );
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if pill(ui, crate::tr!("transfer-sign-in-spotify"), Some(icon::CIRCLE_USER), false).clicked() {
                        app.start_spotify_sign_in(ui.ctx());
                    }
                });
            });
        });
        ui.add_space(12.0);
    }

    if guest && app.spotify_ui.home.as_ref().is_none_or(|h| h.shelves.is_empty() && h.recommended_tracks.is_empty() && h.recently_played.is_empty()) {
        static CHARTS: std::sync::LazyLock<[SpotifyCard; 2]> = std::sync::LazyLock::new(|| {
            [
                ("Top 50 - Vietnam", "37i9dQZEVXbLdGSmz6xilI", "vn"),
                ("Top 50 - Global", "37i9dQZEVXbMDoHDwVN2tF", "global"),
            ].map(|(title, id, region)| SpotifyCard {
                title: title.into(),
                subtitle: "Spotify".into(),
                art: Some(format!("https://charts-images.scdn.co/assets/locale_en/regional/daily/region_{region}_large.jpg")),
                kind: SpotifyCardKind::Playlist(id.into()),
                tracks_count: None,
            })
        });
        render_card_shelf(app, ui, &CHARTS[..]);
    }
    if app.spotify_ui.home_loading && app.spotify_ui.home.is_none() {
        widgets::loader(ui);
        return;
    }
    if let Some(err) = app.spotify_ui.home_error.clone()
        && app.spotify_ui.home.is_none()
    {
        app.poll_reachable(ui.ctx(), ui.input(|i| i.time));
        error_retry(ui, &err, || {
            app.backend.clear_api_backoff();
            app.spotify_ui.home_loading = true;
            app.spotify_ui.home_error = None;
            app.backend.request(Req::SpotifyHome);
        });
        return;
    }

    let Some(home) = app.spotify_ui.home.clone() else {
        if !app.spotify_ui.home_loading {
            app.spotify_ui.home_loading = true;
            app.backend.request(Req::SpotifyHome);
        }
        widgets::loader(ui);
        return;
    };

    if home.recommended_tracks.is_empty() && home.recently_played.is_empty() && home.shelves.is_empty() {
        settings_card(ui, |ui| {
            ui.horizontal(|ui| {
                ui.label(RichText::new(crate::tr!("nav-load-failed")).font(theme::regular(13.0)).color(theme::text_dim()));
                ui.add_space(10.0);
                if pill(ui, crate::tr!("ui-try-again"), None, false).clicked() {
                    app.spotify_ui.home_loading = true;
                    app.spotify_ui.home_error = None;
                    app.backend.request(Req::SpotifyHome);
                }
            });
        });
        return;
    }

    // Compact 2x3 shortcut grid at top of Spotify Home (matching iOS/Android)
    let shortcuts: Vec<SpotifyCard> = home
        .shelves
        .first()
        .map(|s| s.cards.iter().take(6).cloned().collect::<Vec<_>>())
        .filter(|v| v.len() >= 4)
        .unwrap_or_default();
    if !shortcuts.is_empty() {
        let gap = 10.0;
        let w = ui.available_width();
        let cols = if w >= 720.0 { 3.0 } else { 2.0 };
        let tw = ((w - gap * (cols - 1.0)) / cols - 0.5).max(160.0);
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = vec2(gap, gap);
            for c in &shortcuts {
                let (rect, resp) = ui.allocate_exact_size(vec2(tw, 56.0), Sense::click());
                let resp = named(resp, &c.title).on_hover_cursor(egui::CursorIcon::PointingHand);
                let h = theme::anim_bool(ui.ctx(), resp.id.with("sc"), resp.hovered(), 0.14);
                ui.painter().rect_filled(rect, 8, theme::glass(0.08 + 0.06 * h));
                let art_r = Rect::from_min_size(rect.min, vec2(56.0, 56.0));
                paint_cover(ui, art_r, &thumbs_for(&c.art), 8.0, 1.0);
                text_at(ui, pos2(art_r.right() + 10.0, rect.center().y - 9.0), &c.title, theme::semibold(13.5), theme::text(), tw - 74.0);
                if resp.clicked() {
                    match &c.kind {
                        SpotifyCardKind::Playlist(id) => app.actions.push(Action::Go(Page::SpotifyPlaylist(id.clone()))),
                        SpotifyCardKind::Album(id) => app.actions.push(Action::Go(Page::SpotifyAlbum(id.clone()))),
                        SpotifyCardKind::Artist(id) => app.actions.push(Action::Go(Page::SpotifyArtist(id.clone()))),
                    }
                }
            }
        });
        ui.add_space(16.0);
    }

    for shelf in home.shelves.iter().take(2) {
        section_label(ui, &shelf.title, None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &shelf.cards);
        ui.add_space(16.0);
    }

    if !home.recommended_tracks.is_empty() {
        section_label(ui, crate::tr!("spotify-recommended-title"), None);
        ui.add_space(6.0);
        render_track_list(app, ui, &home.recommended_tracks, true);
        ui.add_space(16.0);
    }

    if !home.recently_played.is_empty() {
        section_label(ui, crate::tr!("spotify-recently-played"), None);
        ui.add_space(6.0);
        let limit = home.recently_played.len().min(8);
        render_track_list(app, ui, &home.recently_played[..limit], true);
        ui.add_space(16.0);
    }

    for shelf in home.shelves.iter().skip(2) {
        section_label(ui, &shelf.title, None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &shelf.cards);
        ui.add_space(16.0);
    }
}

pub fn render_library(app: &mut App, ui: &mut Ui) {
    render_platform_header(app, ui, crate::tr!("spotify-library-title"));
    ui.add_space(10.0);

    if !app.backend.spotify().has_cookie() {
        settings_card(ui, |ui| {
            ui.vertical(|ui| {
                ui.label(
                    RichText::new(crate::tr!("spotify-sign-in-required"))
                        .font(theme::semibold(15.0))
                        .color(theme::text()),
                );
                ui.add_space(6.0);
                if pill(ui, crate::tr!("transfer-sign-in-spotify"), Some(icon::CIRCLE_USER), false).clicked() {
                    app.start_spotify_sign_in(ui.ctx());
                }
            });
        });
        return;
    }

    if app.spotify_ui.library_loading && app.spotify_ui.library.is_none() {
        widgets::loader(ui);
        return;
    }
    if let Some(err) = app.spotify_ui.library_error.clone()
        && app.spotify_ui.library.is_none()
    {
        app.poll_reachable(ui.ctx(), ui.input(|i| i.time));
        error_retry(ui, &err, || {
            app.backend.clear_api_backoff();
            app.spotify_ui.library_loading = true;
            app.spotify_ui.library_error = None;
            app.backend.request(Req::SpotifyLibrary);
        });
        return;
    }

    let Some(lib) = app.spotify_ui.library.clone() else {
        return;
    };

    // Hero row: Liked Songs + Quick Create Playlist
    ui.horizontal_wrapped(|ui| {
        let card_w = (ui.available_width() * 0.48).clamp(240.0, 380.0);
        let (rect, resp) = ui.allocate_exact_size(vec2(card_w, 96.0), Sense::click());
        let resp = named(resp, crate::tr!("transfer-liked-songs")).on_hover_cursor(egui::CursorIcon::PointingHand);
        let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.14);
        let bg = theme::lerp_color(Color32::from_rgb(66, 46, 178), Color32::from_rgb(92, 68, 212), h);
        ui.painter().rect_filled(rect, 12.0, bg);
        widgets::heart(ui, pos2(rect.left() + 38.0, rect.center().y), 28.0, 1.0, Color32::WHITE, Color32::WHITE);
        text_at(
            ui,
            pos2(rect.left() + 72.0, rect.top() + 24.0),
            crate::tr!("transfer-liked-songs"),
            theme::bold(17.0),
            Color32::WHITE,
            card_w - 86.0,
        );
        text_at(
            ui,
            pos2(rect.left() + 72.0, rect.top() + 50.0),
            &crate::tr!("spotify-tracks-count", count = lib.liked_total),
            theme::regular(13.0),
            Color32::from_rgba_unmultiplied(255, 255, 255, 210),
            card_w - 86.0,
        );
        if resp.clicked() && !lib.liked_tracks.is_empty() {
            play_spotify_slice(app, &lib.liked_tracks, 0, false);
        }

        ui.add_space(10.0);

        ui.vertical(|ui| {
            ui.add_space(12.0);
            if pill(ui, crate::tr!("spotify-new-playlist"), Some(icon::LIST_PLUS), false).clicked() {
                open_create_playlist_dialog(app, Vec::new());
            }
            if !lib.liked_tracks.is_empty() {
                ui.add_space(6.0);
                if pill(ui, crate::tr!("ui-shuffle"), Some(icon::SHUFFLE), false).clicked() {
                    play_spotify_slice(app, &lib.liked_tracks, 0, true);
                }
            }
        });
    });

    ui.add_space(12.0);
    ui.horizontal_wrapped(|ui| {
        for (idx, label) in [(0u8, "Tất cả"), (1, "Playlist"), (2, "Bài hát đã thích"), (3, "Playlist cá nhân")] {
            if pill(ui, label, None, app.spotify_ui.library_tab == idx).clicked() {
                app.spotify_ui.library_tab = idx;
            }
        }
        ui.add_space(8.0);
        ui.add(
            egui::TextEdit::singleline(&mut app.spotify_ui.library_filter)
                .hint_text("Lọc thư viện…")
                .desired_width(180.0),
        );
    });
    ui.add_space(12.0);

    let tab = app.spotify_ui.library_tab;
    let filt = app.spotify_ui.library_filter.trim().to_lowercase();
    if tab == 3 {
        super::personal_playlists::render_index(app, ui);
        return;
    }
    if (tab == 0 || tab == 1) && !lib.playlists.is_empty() {
        let pls: Vec<SpotifyCard> = lib.playlists.iter()
            .filter(|c| filt.is_empty() || c.title.to_lowercase().contains(&filt))
            .cloned()
            .collect();
        if !pls.is_empty() {
            section_label(ui, crate::tr!("nav-playlists"), None);
            ui.add_space(6.0);
            render_card_shelf(app, ui, &pls);
            ui.add_space(16.0);
        }
    }
    if (tab == 0 || tab == 2) && !lib.liked_tracks.is_empty() {
        let liked: Vec<SpotifyTrack> = lib.liked_tracks.iter()
            .filter(|t| filt.is_empty() || t.title.to_lowercase().contains(&filt) || t.artist_line().to_lowercase().contains(&filt))
            .cloned()
            .collect();
        if !liked.is_empty() {
            section_label(ui, crate::tr!("transfer-liked-songs"), None);
            ui.add_space(6.0);
            render_track_list(app, ui, &liked, false);
        }
    }
}

pub fn render_search(app: &mut App, ui: &mut Ui, q: &str) {
    page_title(ui, &format!("Spotify: {q}"));
    ui.add_space(10.0);

    if app.spotify_ui.search_loading
        && app.spotify_ui.search.as_ref().is_none_or(|s| s.query != q)
    {
        widgets::loader(ui);
        return;
    }
    if let Some(err) = app.spotify_ui.search_error.clone() {
        app.poll_reachable(ui.ctx(), ui.input(|i| i.time));
        error_retry(ui, &err, || {
            app.backend.clear_api_backoff();
            app.spotify_ui.search_loading = true;
            app.spotify_ui.search_error = None;
            app.backend.request(Req::SpotifySearch(q.to_owned()));
        });
        return;
    }
    let Some(res) = app.spotify_ui.search.clone() else {
        return;
    };

    ui.horizontal_wrapped(|ui| {
        for (idx, label) in [(0u8, "Tất cả"), (1, "Bài hát"), (2, "Nghệ sĩ"), (3, "Album"), (4, "Playlist"), (5, "Podcast")] {
            if pill(ui, label, None, app.spotify_ui.search_scope == idx).clicked() {
                app.spotify_ui.search_scope = idx;
            }
        }
    });
    ui.add_space(10.0);
    let scope = app.spotify_ui.search_scope;

    if scope == 0 {
        render_search_hits(app, ui, crate::tr!("nav-top-result"), &res.top);
    }
    if (scope == 0 || scope == 1) && !res.tracks.is_empty() {
        section_label(ui, crate::tr!("nav-songs"), None);
        ui.add_space(6.0);
        let limit = if scope == 1 { res.tracks.len() } else { res.tracks.len().min(4) };
        render_track_list(app, ui, &res.tracks[..limit], true);
        ui.add_space(16.0);
    }
    if (scope == 0 || scope == 2) && !res.artists.is_empty() {
        section_label(ui, crate::tr!("nav-artists"), None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &res.artists);
        ui.add_space(16.0);
    }
    if (scope == 0 || scope == 3) && !res.albums.is_empty() {
        section_label(ui, crate::tr!("nav-albums"), None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &res.albums);
        ui.add_space(16.0);
    }
    if scope == 0 && res.tracks.len() > 4 {
        section_label(ui, crate::tr!("nav-more-songs"), None);
        render_track_list(app, ui, &res.tracks[4..], true);
        ui.add_space(16.0);
    }
    if (scope == 0 || scope == 4) && !res.playlists.is_empty() {
        section_label(ui, crate::tr!("nav-playlists"), None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &res.playlists);
    }
    if scope == 0 || scope == 5 {
        render_search_hits(app, ui, crate::tr!("nav-podcasts"), &res.shows);
        render_search_hits(app, ui, crate::tr!("nav-episodes"), &res.episodes);
    }
}

fn render_search_hits(app: &mut App, ui: &mut Ui, title: &str, hits: &[SearchHit]) {
    if hits.is_empty() { return; }
    section_label(ui, title, None);
    egui::ScrollArea::horizontal().id_salt(("spotify-search-hits", title)).show(ui, |ui| {
        ui.horizontal(|ui| {
            for hit in hits {
                let (name, sub, art) = match hit {
                    SearchHit::Song(t) => (&t.title, t.artist_line(), &t.art),
                    SearchHit::Music(c) => (&c.title, c.subtitle.clone(), &c.art),
                    SearchHit::Spoken { title, subtitle, art, .. } => (title, subtitle.clone(), art),
                };
                let (rect, response) = ui.allocate_exact_size(vec2(154.0, 206.0), Sense::click());
                let response = named(response, name).on_hover_cursor(egui::CursorIcon::PointingHand);
                ui.painter().rect_filled(rect, 12.0, theme::glass(if response.hovered() { 0.10 } else { 0.04 }));
                let cover = Rect::from_min_size(rect.min + vec2(10.0, 10.0), vec2(134.0, 134.0));
                paint_cover(ui, cover, &thumbs_for(art), 8.0, 1.0);
                text_at(ui, cover.left_bottom() + vec2(0.0, 8.0), name, theme::semibold(13.5), theme::text(), 134.0);
                text_at(ui, cover.left_bottom() + vec2(0.0, 26.0), &sub, theme::regular(11.5), theme::text_dim(), 134.0);
                if response.clicked() {
                    match hit {
                        SearchHit::Song(track) => play_spotify_single_radio(app, track),
                        SearchHit::Music(card) => app.actions.push(Action::Go(match &card.kind {
                            SpotifyCardKind::Artist(id) => Page::SpotifyArtist(id.clone()),
                            SpotifyCardKind::Album(id) => Page::SpotifyAlbum(id.clone()),
                            SpotifyCardKind::Playlist(id) => Page::SpotifyPlaylist(id.clone()),
                        })),
                        SearchHit::Spoken { url, title, subtitle, art } => {
                            let id = url.rsplit('/').next().unwrap_or_default();
                            if url.contains("/show/") {
                                super::podcast::open_show(app, &crate::podcast::SpotifyPodcastShow {
                                    id: id.to_owned(), title: title.clone(), publisher: subtitle.clone(), artwork: art.clone(), ..Default::default()
                                });
                            } else {
                                super::podcast::play_episode(app, &crate::podcast::SpotifyPodcastEpisode {
                                    id: id.to_owned(), title: title.clone(), artwork: art.clone(), ..Default::default()
                                });
                            }
                        }
                    }
                }
            }
        });
    });
    ui.add_space(16.0);
}

pub fn render_collection(app: &mut App, ui: &mut Ui, id: &str, is_playlist: bool) {
    let collection_matches = app
        .spotify_ui
        .collection
        .as_ref()
        .is_some_and(|c| c.id == id && c.is_playlist == is_playlist);
    if app.spotify_ui.collection_loading && !collection_matches {
        widgets::loader(ui);
        return;
    }
    if let Some(err) = app.spotify_ui.collection_error.clone()
        && !collection_matches
    {
        error_retry(ui, &err, || {
            app.spotify_ui.collection_loading = true;
            app.spotify_ui.collection_error = None;
            app.backend.request(if is_playlist {
                Req::SpotifyPlaylist(id.to_owned())
            } else {
                Req::SpotifyAlbum(id.to_owned())
            });
        });
        return;
    }
    let Some(col) = app.spotify_ui.collection.as_ref()
        .filter(|col| col.id == id && col.is_playlist == is_playlist).cloned() else {
        // Trigger a fresh fetch instead of rendering a blank page if state was cleared or stale.
        app.spotify_ui.collection_loading = true;
        app.spotify_ui.collection_error = None;
        app.backend.request(if is_playlist {
            Req::SpotifyPlaylist(id.to_owned())
        } else {
            Req::SpotifyAlbum(id.to_owned())
        });
        widgets::loader(ui);
        return;
    };

    ui.horizontal(|ui| {
        let (cover_r, _) = ui.allocate_exact_size(vec2(140.0, 140.0), Sense::hover());
        paint_cover(ui, cover_r, &thumbs_for(&col.art), 12.0, 1.0);
        ui.add_space(16.0);
        ui.vertical(|ui| {
            ui.label(
                RichText::new(if col.is_playlist { "SPOTIFY PLAYLIST" } else { "SPOTIFY ALBUM" })
                    .font(theme::bold(11.0))
                    .color(SPOTIFY_GREEN),
            );
            ui.add_space(4.0);
            ui.label(RichText::new(&col.title).font(theme::bold(24.0)).color(theme::text()));
            if !col.subtitle.is_empty() {
                ui.label(RichText::new(&col.subtitle).font(theme::regular(14.0)).color(theme::text_dim()));
            }
            let desc = crate::spotify::clean_spotify_html(&col.description);
            if !desc.is_empty() {
                ui.label(RichText::new(desc).font(theme::regular(12.5)).color(theme::text_faint()));
            }
            ui.add_space(10.0);
            ui.horizontal(|ui| {
                if !col.tracks.is_empty() && pill(ui, crate::tr!("ui-play"), Some(icon::PLAY), true).clicked() {
                    play_spotify_slice(app, &col.tracks, 0, false);
                }
                if !col.tracks.is_empty() && pill(ui, crate::tr!("ui-shuffle"), Some(icon::SHUFFLE), false).clicked() {
                    play_spotify_slice(app, &col.tracks, 0, true);
                }
                let download_id = format!("spotify:{}:{}", if col.is_playlist { "playlist" } else { "album" }, col.id);
                let downloading = app.download_runs.iter().any(|r| r.key == download_id);
                let label = if downloading { crate::tr!("ui-download-view-progress") } else { crate::tr!("settings-download") };
                if !col.tracks.is_empty() && !app.spotify_ui.collection_loading && pill(ui, label, Some(icon::DOWNLOAD), false).clicked() {
                    if downloading {
                        app.open_download_progress(&download_id);
                        return;
                    }
                    let tracks: Vec<Track> = col.tracks.iter().map(|s| {
                        let t = s.to_track();
                        app.backend.remember_track(&t);
                        t
                    }).collect();
                    let target = if col.is_playlist { Target::Playlist(download_id) } else { Target::Album(download_id) };
                    app.actions.push(Action::DownloadMany(Some(target), col.title.clone(), Some(tracks)));
                }
            });
        });
    });

    ui.add_space(18.0);
    let editable = col.can_reorder && col.tracks.len() >= 2 && app.backend.spotify().has_cookie();
    let moving = app.spotify_ui.collection_loading || app.spotify_ui.playlist_move_pending;
    let playlist = editable.then_some((col.id.as_str(), !moving));
    if let Some(drop) = render_spotify_rows(app, ui, &col.tracks, false, playlist)
        && col.tracks.get(drop.from).is_some_and(|track| track.ytm_track_id() == drop.id)
    {
        app.spotify_ui.playlist_move_pending = true;
        app.backend.request(Req::SpotifyMoveInPlaylist {
            playlist_id: col.id,
            shown: col.tracks.into_iter().map(|track| track.id).collect(),
            from: drop.from,
            gap: drop.gap,
        });
    }
}

pub fn render_artist(app: &mut App, ui: &mut Ui, id: &str) {
    let artist_matches = app.spotify_ui.artist.as_ref().is_some_and(|a| a.id == id);
    if app.spotify_ui.artist_loading && !artist_matches {
        widgets::loader(ui);
        return;
    }
    if let Some(err) = app.spotify_ui.artist_error.clone()
        && !artist_matches
    {
        error_retry(ui, &err, || {
            app.spotify_ui.artist_loading = true;
            app.spotify_ui.artist_error = None;
            app.backend.request(Req::SpotifyArtist(id.to_owned()));
        });
        return;
    }
    let Some(artist) = app.spotify_ui.artist.as_ref().filter(|a| a.id == id).cloned() else {
        app.spotify_ui.artist_loading = true;
        app.spotify_ui.artist_error = None;
        app.backend.request(Req::SpotifyArtist(id.to_owned()));
        widgets::loader(ui);
        return;
    };

    ui.horizontal(|ui| {
        let (cover_r, _) = ui.allocate_exact_size(vec2(120.0, 120.0), Sense::hover());
        paint_cover(ui, cover_r, &thumbs_for(&artist.art), 60.0, 1.0);
        ui.add_space(16.0);
        ui.vertical(|ui| {
            ui.label(RichText::new("SPOTIFY ARTIST").font(theme::bold(11.0)).color(SPOTIFY_GREEN));
            ui.label(RichText::new(&artist.name).font(theme::bold(26.0)).color(theme::text()));
            if let Some(f) = artist.followers {
                ui.label(
                    RichText::new(crate::tr!("spotify-followers", count = f))
                        .font(theme::regular(13.0))
                        .color(theme::text_dim()),
                );
            }
            ui.add_space(8.0);
            if !artist.top_tracks.is_empty() && pill(ui, crate::tr!("ui-play"), Some(icon::PLAY), true).clicked() {
                play_spotify_slice(app, &artist.top_tracks, 0, false);
            }
        });
    });

    ui.add_space(16.0);
    if !artist.top_tracks.is_empty() {
        section_label(ui, crate::tr!("nav-songs"), None);
        ui.add_space(6.0);
        render_track_list(app, ui, &artist.top_tracks, false);
        ui.add_space(16.0);
    }
    if !artist.albums.is_empty() {
        section_label(ui, crate::tr!("nav-albums"), None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &artist.albums);
        ui.add_space(16.0);
    }
    if !artist.related_artists.is_empty() {
        section_label(ui, crate::tr!("spotify-related-artists"), None);
        ui.add_space(6.0);
        render_card_shelf(app, ui, &artist.related_artists);
    }
}

pub fn render_dialogs(app: &mut App, ctx: &egui::Context) {
    if app.spotify_ui.create_open {
        let id = egui::Id::unique("spotify-create-playlist");
        widgets::modal_extras(ctx, id);
        let mut cancel = false;
        let modal = egui::Modal::new(id).frame(super::notes::surface()).backdrop_color(theme::shade(0.55)).show(ctx, |ui| {
            ui.set_width(440.0_f32.min(ctx.content_rect().width() - 48.0));
            egui::Frame::new().inner_margin(20).show(ui, |ui| {
                let spotify = &mut app.spotify_ui;
                let new_playlist = spotify.create_saved_id.is_none();
                ui.label(RichText::new(crate::tr!("spotify-new-playlist")).font(theme::bold(21.0)).color(theme::text()));
                ui.add_space(16.0);
                ui.add_enabled_ui(new_playlist && !spotify.creating, |ui| {
                    super::dialogs::text_field(ui, crate::tr!("spotify-playlist-name"), &mut spotify.create_name, false, crate::tr!("dialog-my-playlist"));
                    ui.add_space(8.0);
                    super::dialogs::text_field(ui, crate::tr!("spotify-playlist-desc"), &mut spotify.create_desc, false, crate::tr!("dialog-optional-description"));
                    ui.add_space(8.0);
                    ui.checkbox(&mut spotify.create_public, crate::tr!("spotify-playlist-public"));
                });
                if let Some(error) = &spotify.create_error {
                    ui.add_space(8.0);
                    ui.label(RichText::new(error).color(theme::text_dim()));
                }
                ui.add_space(12.0);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let can_submit = !spotify.create_name.trim().is_empty() && !spotify.creating;
                    let label = if new_playlist { crate::tr!("ui-create") } else { crate::tr!("dialog-retry-add") };
                    if ui.add_enabled_ui(can_submit, |ui| pill(ui, label, None, true).clicked()).inner {
                        spotify.creating = true;
                        spotify.create_error = None;
                        app.backend.request(if let Some(id) = &spotify.create_saved_id {
                            Req::SpotifyAddToPlaylist { playlist_id: id.clone(), track_ids: spotify.create_tracks.clone() }
                        } else {
                            Req::SpotifyCreatePlaylist {
                                name: spotify.create_name.trim().to_owned(),
                                description: spotify.create_desc.trim().to_owned(),
                                public: spotify.create_public,
                                tracks: spotify.create_tracks.clone(),
                            }
                        });
                    }
                    cancel = ui.add_enabled_ui(!spotify.creating, |ui| pill(ui, crate::tr!("ui-cancel"), None, false).clicked()).inner;
                    if spotify.creating {
                        widgets::loader(ui);
                    }
                });
            });
        });
        if !app.spotify_ui.creating && (cancel || modal.should_close()) {
            app.spotify_ui.create_open = false;
        }
    }
    if !app.spotify_ui.add_track_ids.is_empty() {
        use super::dialogs as picker;
        let track_ids = app.spotify_ui.add_track_ids.clone();
        if app.spotify_ui.library.is_none() && !app.spotify_ui.library_loading
            && app.spotify_ui.library_error.is_none()
        {
            app.spotify_ui.library_loading = true;
            app.backend.request(Req::SpotifyLibrary);
        }
        let cards: Vec<_> = app.spotify_ui.library.iter().flat_map(|library| &library.playlists)
            .filter_map(|playlist| {
                let SpotifyCardKind::Playlist(id) = &playlist.kind else { return None };
                Some(crate::model::Card {
                    title: playlist.title.clone(),
                    subtitle: playlist.tracks_count.map_or_else(
                        || playlist.subtitle.clone(),
                        |count| crate::tr!("spotify-tracks-count", count = count),
                    ),
                    thumbs: thumbs_for(&playlist.art),
                    target: Target::Playlist(format!("sp:playlist:{id}")),
                    round: false,
                    links: Vec::new(),
                    album: None,
                })
            }).collect();

        let id = egui::Id::unique("spotify-playlist-picker");
        widgets::modal_extras(ctx, id);
        let mut close = false;
        let mut create = false;
        let mut picked = None;
        let modal = egui::Modal::new(id).frame(super::notes::surface()).backdrop_color(theme::shade(0.55)).show(ctx, |ui| {
            ui.set_width(440.0_f32.min(ctx.content_rect().width() - 48.0));
            egui::Frame::new().inner_margin(20).show(ui, |ui| {
                close = picker::playlist_picker_header(ui, track_ids.len());
                ui.add_space(12.0);
                let tall = picker::playlist_picker_height(ctx);
                egui::ScrollArea::vertical().max_height(tall).min_scrolled_height(tall).show(ui, |ui| {
                    picked = picker::recent_playlist_cards(ui, &app.recent_playlists, &cards, |_| false);
                    picker::playlist_picker_section(ui, crate::tr!("dialog-all-playlists"));
                    if app.spotify_ui.library_loading && cards.is_empty() {
                        widgets::loader(ui);
                    } else if let Some(error) = app.spotify_ui.library_error.as_deref() {
                        ui.label(error);
                    } else if cards.is_empty() {
                        ui.label(RichText::new(crate::tr!("dialog-no-playlists")).color(theme::text_dim()));
                    }
                    for card in &cards {
                        let Target::Playlist(id) = &card.target else { continue };
                        if ui.push_id(id, |ui| picker::playlist_picker_row(ui, card, None)).inner {
                            picked = Some(id.clone());
                        }
                    }
                });
                create = picker::playlist_picker_footer(ui);
            });
        });
        if create {
            open_create_playlist_dialog(app, track_ids);
        } else if let Some(id) = picked.as_deref().and_then(|id| id.strip_prefix("sp:playlist:")) {
            app.backend.request(Req::SpotifyAddToPlaylist { playlist_id: id.to_owned(), track_ids });
        }
        if close || create || picked.is_some() || modal.should_close() {
            app.spotify_ui.add_track_ids.clear();
        }
    }
}

pub fn open_create_playlist_dialog(app: &mut App, initial_tracks: Vec<String>) {
    if !app.backend.spotify().has_cookie() {
        app.toast(crate::tr!("spotify-sign-in-required"));
        return;
    }
    app.spotify_ui.create_name.clear();
    app.spotify_ui.create_desc.clear();
    app.spotify_ui.create_public = false;
    app.spotify_ui.create_tracks = initial_tracks;
    app.spotify_ui.create_saved_id = None;
    app.spotify_ui.create_error = None;
    app.spotify_ui.creating = false;
    app.spotify_ui.create_open = true;
}

fn render_platform_header(app: &mut App, ui: &mut Ui, heading: &str) {
    let (badge_name, badge_av) = app.backend.spotify().profile_badge();
    let av_url = badge_av
        .or_else(|| app.spotify_ui.home.as_ref().and_then(|h| h.avatar_url.clone()))
        .or_else(|| app.spotify_ui.library.as_ref().and_then(|l| l.avatar_url.clone()));
    let name = badge_name
        .or_else(|| {
            app.spotify_ui
                .home
                .as_ref()
                .map(|h| h.display_name.clone())
                .filter(|n| !n.is_empty())
        })
        .or_else(|| {
            app.spotify_ui
                .library
                .as_ref()
                .map(|l| l.display_name.clone())
                .filter(|n| !n.is_empty())
        });

    ui.horizontal_wrapped(|ui| {
        let (r, _) = ui.allocate_exact_size(vec2(28.0, 28.0), Sense::hover());
        super::transfer::badge(ui, r);
        ui.add_space(8.0);
        page_title(ui, heading);

        // The actions share the title's wrapping layout when the content pane is narrow.
        if app.backend.spotify().has_cookie() {
            if name.is_some() || av_url.is_some() {
                let avatar_size = 22.0;
                let name_gap = 6.0;
                let side_margin = 8;
                let border = 1.0;
                let name_font = theme::semibold(12.5);
                let name_width = name.as_ref().map_or(0.0, |name| {
                    name_gap + ui.painter().layout_no_wrap(name.clone(), name_font.clone(), theme::text()).size().x
                });
                let chip_width = avatar_size + name_width + 2.0 * (f32::from(side_margin) + border);
                if chip_width > ui.available_size_before_wrap().x {
                    ui.end_row();
                }
                let chip_resp = egui::Frame::new()
                    .fill(theme::with_alpha(SPOTIFY_GREEN, 0.14))
                    .stroke(egui::Stroke::new(border, theme::with_alpha(SPOTIFY_GREEN, 0.35)))
                    .corner_radius(15.0)
                    .inner_margin(egui::Margin::symmetric(side_margin, 3))
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.spacing_mut().item_spacing.x = name_gap;
                            let (ar, _) = ui.allocate_exact_size(vec2(avatar_size, avatar_size), Sense::hover());
                            let initial = name.as_deref().and_then(|n| n.chars().next()).unwrap_or('S');
                            ui.painter().circle_filled(ar.center(), 11.0, theme::lerp_color(SPOTIFY_GREEN, Color32::BLACK, 0.5));
                            ui.painter().text(ar.center(), Align2::CENTER_CENTER, initial, theme::bold(11.0), Color32::WHITE);
                            if let Some(u) = &av_url {
                                widgets::paint_remote(ui, u, ar, 11.0, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
                            }
                            if let Some(n) = &name {
                                ui.add(egui::Label::new(RichText::new(n).font(name_font).color(theme::text())).truncate());
                            }
                        });
                    })
                    .response
                    .interact(Sense::click())
                    .on_hover_cursor(egui::CursorIcon::PointingHand);
                if chip_resp.clicked() {
                    app.actions.push(Action::Go(Page::SpotifyLibrary));
                }
            }
            if pill(ui, crate::tr!("spotify-new-playlist"), Some(icon::LIST_PLUS), false).clicked() {
                open_create_playlist_dialog(app, Vec::new());
            }
        } else if pill(ui, crate::tr!("transfer-sign-in-spotify"), Some(icon::CIRCLE_USER), false).clicked() {
            app.start_spotify_sign_in(ui.ctx());
        }

        if pill(ui, crate::tr!("nav-refresh"), None, false).clicked() {
            match &app.page {
                Page::SpotifyHome => {
                    app.spotify_ui.home_loading = true;
                    app.spotify_ui.home_error = None;
                    app.backend.request(Req::SpotifyHome);
                }
                Page::SpotifyLibrary => {
                    app.spotify_ui.library_loading = true;
                    app.spotify_ui.library_error = None;
                    app.backend.request(Req::SpotifyLibrary);
                }
                _ => {}
            }
        }
    });
}

fn render_track_list(app: &mut App, ui: &mut Ui, tracks: &[SpotifyTrack], single_radio: bool) {
    render_spotify_rows(app, ui, tracks, single_radio, None);
}

fn render_spotify_rows(app: &mut App, ui: &mut Ui, tracks: &[SpotifyTrack], single_radio: bool,
                       playlist: Option<(&str, bool)>) -> Option<super::row_drag::Dropped> {
    let svc = app.backend.spotify().clone();
    let playing_id = app.playing_id().map(str::to_owned);
    let mut play_idx: Option<usize> = None;
    let top = ui.cursor().top();
    let list_id = playlist.filter(|(_, can_drag)| *can_drag)
        .map(|(id, _)| ui.make_persistent_id(("spotify-playlist", id)));
    let row_height = if playlist.is_some() { widgets::row_height(ui) - ui.spacing().item_spacing.y } else { 56.0 };

    let mut row = |ui: &mut Ui, idx: usize| {
        let t = &tracks[idx];
        let sp_id = t.ytm_track_id();
        let ytm_t = t.to_track();
        if let Some(list) = list_id {
            super::row_drag::grip(ui, &mut app.row_drag, list, idx, &ytm_t);
        }
        let is_playing = playing_id.as_deref() == Some(sp_id.as_str());
        let is_liked = svc.is_liked(&t.id);
        let saved_path = crate::downloads::file_for(&ytm_t);

        let w = ui.available_width();
        let (rect, resp) = ui.allocate_exact_size(vec2(w, row_height), Sense::click());
        let resp = named(resp, &t.title).on_hover_cursor(egui::CursorIcon::PointingHand);
        let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.12);
        ui.painter().rect_filled(
            rect,
            10.0,
            if is_playing {
                theme::with_alpha(SPOTIFY_GREEN, 0.14)
            } else {
                theme::glass(0.05 * h)
            },
        );

        let art_r = Rect::from_min_size(pos2(rect.left() + 8.0, rect.center().y - 21.0), vec2(42.0, 42.0));
        paint_cover(ui, art_r, &thumbs_for(&t.art), 6.0, 1.0);

        let right_controls_w = 166.0;
        let tx = art_r.right() + 12.0;
        let tw = (rect.right() - tx - right_controls_w).max(60.0);
        text_at(
            ui,
            pos2(tx, rect.top() + 10.0),
            &t.title,
            theme::semibold(14.5),
            if is_playing { SPOTIFY_GREEN } else { theme::text() },
            tw,
        );
        let sub = match &t.album {
            Some(alb) => format!("{} · {alb}", t.artist_line()),
            None => t.artist_line(),
        };
        text_at(ui, pos2(tx, rect.top() + 30.0), &sub, theme::regular(12.5), theme::text_dim(), tw);

        // Right controls: Duration, Download/Folder, Like Heart (Spotify account), + Playlist
        let add_r = Rect::from_center_size(pos2(rect.right() - 22.0, rect.center().y), vec2(28.0, 28.0));
        let add_resp = named(ui.interact(add_r, ui.scope_id().with(("sp-add", idx, &t.id)), Sense::click()), crate::tr!("spotify-add-to-playlist"))
            .on_hover_text(crate::tr!("spotify-add-to-playlist"))
            .on_hover_cursor(egui::CursorIcon::PointingHand);
        let ah = theme::anim_bool(ui.ctx(), add_resp.id.with("h"), add_resp.hovered(), 0.12);
        if ah > 0.0 {
            ui.painter().rect_filled(add_r, 14.0, theme::glass(0.10 * ah));
        }
        widgets::icon_at(ui, add_r.center(), icon::LIST_PLUS, 15.0, theme::text_dim());
        if add_resp.clicked() {
            if !svc.has_cookie() {
                app.toast(crate::tr!("spotify-sign-in-required"));
            } else {
                app.spotify_ui.add_track_ids = vec![t.id.clone()];

            }
        }

        let dl_r = Rect::from_center_size(pos2(rect.right() - 56.0, rect.center().y), vec2(28.0, 28.0));
        let upgrade_flac = saved_path.as_ref().is_some_and(|p| crate::downloads::needs_flac_upgrade(p));
        let is_lossless_saved = saved_path.is_some() && !upgrade_flac;
        let (dl_icon, dl_tip) = if upgrade_flac {
            (icon::DOWNLOAD, crate::tr!("ui-upgrade-flac"))
        } else if saved_path.is_some() {
            (icon::FOLDER_OPEN, crate::tr!("widget-show-in-folder"))
        } else {
            (icon::DOWNLOAD, crate::tr!("settings-download"))
        };
        let dl_resp = named(ui.interact(dl_r, ui.scope_id().with(("sp-dl", idx, &t.id)), Sense::click()), dl_tip)
            .on_hover_text(dl_tip)
            .on_hover_cursor(egui::CursorIcon::PointingHand);
        let dh = theme::anim_bool(ui.ctx(), dl_resp.id.with("h"), dl_resp.hovered(), 0.12);
        if dh > 0.0 {
            ui.painter().rect_filled(dl_r, 14.0, theme::glass(0.10 * dh));
        }
        widgets::icon_at(ui, dl_r.center(), dl_icon, 15.0, if is_lossless_saved { SPOTIFY_GREEN } else { theme::text_dim() });
        if dl_resp.clicked() {
            if let Some(p) = saved_path.as_ref().filter(|_| !upgrade_flac) {
                crate::downloads::show_file(p);
            } else {
                app.backend.remember_track(&ytm_t);
                app.actions.push(Action::Download(ytm_t.clone()));
            }
        }

        let heart_r = Rect::from_center_size(pos2(rect.right() - 90.0, rect.center().y), vec2(28.0, 28.0));
        let heart_resp = named(
            ui.interact(heart_r, ui.scope_id().with(("sp-like", idx, &t.id)), Sense::click()),
            if is_liked { crate::tr!("ui-unlike") } else { crate::tr!("ui-like-song") },
        )
        .on_hover_cursor(egui::CursorIcon::PointingHand);
        let fill_color = if is_liked { SPOTIFY_GREEN } else { theme::text_dim() };
        widgets::heart(
            ui,
            heart_r.center(),
            14.5,
            if is_liked { 1.0 } else { 0.0 },
            fill_color,
            SPOTIFY_GREEN,
        );
        if heart_resp.clicked() {
            if !svc.has_cookie() {
                app.toast(crate::tr!("spotify-sign-in-required"));
            } else {
                let want = !is_liked;
                app.set_liked(std::slice::from_ref(&ytm_t), want);
                app.backend.request(Req::SpotifySetLiked {
                    track_id: t.id.clone(),
                    like: want,
                });
            }
        }

        if let Some(sec) = t.duration_sec {
            let dur = format!("{}:{:02}", sec / 60, sec % 60);
            ui.painter().text(
                pos2(rect.right() - 114.0, rect.center().y),
                Align2::RIGHT_CENTER,
                dur,
                theme::regular(12.5),
                theme::text_faint(),
            );
        }

        widgets::context_popup(&resp)
            .close_behavior(egui::PopupCloseBehavior::CloseOnClickOutside)
            .show(|ui| {
                app.backend.remember_track(&ytm_t);
                widgets::song_menu(ui, &ytm_t, None, is_liked, None, &mut app.actions);
            });

        if resp.clicked() && !heart_resp.hovered() && !add_resp.hovered() && !dl_resp.hovered() {
            play_idx = Some(idx);
        }
    };
    if playlist.is_some() {
        widgets::visible_rows(ui, tracks.len(), row);
    } else {
        for idx in 0..tracks.len() {
            row(ui, idx);
        }
    }

    if let Some(i) = play_idx {
        if single_radio {
            play_spotify_single_radio(app, &tracks[i]);
        } else {
            play_spotify_slice(app, tracks, i, false);
        }
    }
    list_id.and_then(|list| super::row_drag::feedback(ui, &mut app.row_drag, list,
        super::row_drag::Rows { top, first: 0, lowest: 0, end: tracks.len(), accent: SPOTIFY_GREEN, spaced: None }))
}

fn render_card_shelf(app: &mut App, ui: &mut Ui, cards: &[SpotifyCard]) {
    let shelf_key = ("sp-shelf", cards.len(), cards.first().map(|c| c.title.as_str()).unwrap_or(""));
    let g = super::arrive::group(ui, shelf_key);
    egui::ScrollArea::horizontal()
        .id_salt(shelf_key)
        .show(ui, |ui| {
            ui.horizontal(|ui| {
                for (i, c) in cards.iter().enumerate() {
                    let clicked = super::arrive::item(ui, g, i, 14.0, |ui| {
                        let (rect, resp) = ui.allocate_exact_size(vec2(154.0, 206.0), Sense::click());
                        let resp = named(resp, &c.title).on_hover_cursor(egui::CursorIcon::PointingHand);
                        let h = theme::anim_bool(ui.ctx(), resp.id.with(("sh", i)), resp.hovered(), 0.14);
                        ui.painter().rect_filled(rect, 12.0, theme::glass(0.04 + 0.06 * h));
                        let art_r = Rect::from_min_size(pos2(rect.left() + 10.0, rect.top() + 10.0), vec2(134.0, 134.0));
                        let radius = if matches!(c.kind, SpotifyCardKind::Artist(_)) { 67.0 } else { 8.0 };
                        paint_cover(ui, art_r, &thumbs_for(&c.art), radius, 1.0);
                        text_at(ui, pos2(rect.left() + 10.0, art_r.bottom() + 8.0), &c.title, theme::semibold(13.5), theme::text(), 134.0);
                        text_at(ui, pos2(rect.left() + 10.0, art_r.bottom() + 26.0), &c.subtitle, theme::regular(11.5), theme::text_dim(), 134.0);
                        resp.clicked()
                    });
                    if clicked {
                        let page = match &c.kind {
                            SpotifyCardKind::Playlist(id) => Page::SpotifyPlaylist(id.clone()),
                            SpotifyCardKind::Album(id) => Page::SpotifyAlbum(id.clone()),
                            SpotifyCardKind::Artist(id) => Page::SpotifyArtist(id.clone()),
                        };
                        app.actions.push(Action::Go(page));
                    }
                }
            });
        });
}

fn play_spotify_single_radio(app: &mut App, track: &SpotifyTrack) {
    let ytm_t = track.to_track();
    app.backend.remember_track(&ytm_t);
    if app.playing_song().is(&ytm_t.id) {
        app.actions.push(Action::TogglePlay);
    } else {
        app.actions.push(Action::Open(Target::Song(ytm_t)));
    }
}

fn play_spotify_slice(app: &mut App, tracks: &[SpotifyTrack], idx: usize, shuffle: bool) {
    let list: Vec<Track> = tracks
        .iter()
        .map(|s| {
            let t = s.to_track();
            app.backend.remember_track(&t);
            t
        })
        .collect();
    if shuffle {
        app.actions.push(Action::Shuffle(list));
    } else {
        app.actions.push(Action::PlayFound(list, idx));
    }
}

fn error_retry(ui: &mut Ui, err: &str, retry: impl FnOnce()) {
    settings_card(ui, |ui| {
        ui.label(RichText::new(err).font(theme::regular(13.0)).color(theme::RED));
        ui.add_space(6.0);
        if pill(ui, crate::tr!("ui-try-again"), None, false).clicked() {
            retry();
        }
    });
}

fn parse_hex_color(hex: &str) -> Color32 {
    let cleaned = hex.trim().trim_start_matches('#');
    if cleaned.len() == 6
        && let Ok(v) = u32::from_str_radix(cleaned, 16)
    {
        return Color32::from_rgb(((v >> 16) & 0xFF) as u8, ((v >> 8) & 0xFF) as u8, (v & 0xFF) as u8);
    }
    Color32::from_rgb(71, 125, 149)
}

fn genre_tile(ui: &mut Ui, cat: &crate::spotify::BrowseCategory, w: f32) -> egui::Response {
    let (rect, resp) = ui.allocate_exact_size(vec2(w, 98.0), Sense::click());
    let resp = named(resp, &cat.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    if !ui.is_rect_visible(rect) {
        return resp;
    }
    let h = theme::anim_bool(ui.ctx(), resp.id.with("gh"), resp.hovered(), 0.14);
    let base = parse_hex_color(&cat.color_hex);
    let card_rect = rect.translate(vec2(0.0, -1.5 * h));
    let p = ui.painter();
    p.rect_filled(card_rect, 10, base);
    p.rect_filled(
        Rect::from_min_max(card_rect.min, pos2(card_rect.right(), card_rect.top() + 36.0)),
        egui::CornerRadius { nw: 10, ne: 10, sw: 0, se: 0 },
        Color32::from_rgba_unmultiplied(255, 255, 255, (20.0 + 18.0 * h) as u8),
    );
    if !cat.artwork_url.is_empty() {
        let art_rect = Rect::from_min_size(pos2(card_rect.right() - 72.0, card_rect.bottom() - 68.0), vec2(66.0, 66.0));
        widgets::paint_remote(ui, &cat.artwork_url, art_rect, 8.0, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
    }
    text_at(ui, pos2(card_rect.left() + 14.0, card_rect.top() + 14.0), &cat.title, theme::bold(16.0), Color32::WHITE, w - 78.0);
    resp
}

pub fn render_genres(app: &mut App, ui: &mut Ui) {
    let stale = app.spotify_ui.browse_updated_at.is_none_or(|t| t.elapsed() >= std::time::Duration::from_secs(600));
    if (app.spotify_ui.browse_sections.is_empty() || stale) && !app.spotify_ui.browse_loading && app.spotify_ui.browse_error.is_none() {
        app.spotify_ui.browse_loading = true;
        app.backend.request(Req::SpotifyBrowseAll);
    }
    ui.horizontal(|ui| {
        page_title(ui, "Thể loại");
        ui.add_space(12.0);
        if pill(ui, crate::tr!("nav-refresh"), None, false).clicked() {
            app.spotify_ui.browse_loading = true;
            app.spotify_ui.browse_error = None;
            app.backend.request(Req::SpotifyBrowseAll);
        }
    });
    ui.add_space(8.0);
    if app.spotify_ui.browse_loading && app.spotify_ui.browse_sections.is_empty() {
        ui.label(RichText::new("Đang tải thể loại Spotify…").color(theme::text_dim()));
        return;
    }
    if let Some(err) = app.spotify_ui.browse_error.clone()
        && app.spotify_ui.browse_sections.is_empty()
    {
        error_retry(ui, &err, || {
            app.spotify_ui.browse_loading = true;
            app.spotify_ui.browse_error = None;
            app.backend.request(Req::SpotifyBrowseAll);
        });
        return;
    }
    let sections = app.spotify_ui.browse_sections.clone();
    for sec in sections {
        if sec.categories.is_empty() {
            continue;
        }
        let g = super::arrive::group(ui, ("sp-genres", &sec.id));
        super::arrive::item(ui, g, 0, 10.0, |ui| section_label(ui, &sec.title, None));
        ui.add_space(6.0);
        let gap = 14.0;
        let w = ui.available_width();
        let cols = ((w + gap) / (210.0 + gap)).floor().max(2.0);
        let bw = ((w - gap * (cols - 1.0)) / cols - 0.5).max(120.0);
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = vec2(gap, gap);
            for (i, cat) in sec.categories.iter().enumerate() {
                if super::arrive::item(ui, g, 1 + i / 2, 12.0, |ui| genre_tile(ui, cat, bw)).clicked() {
                    app.actions.push(Action::Go(Page::SpotifyGenrePage {
                        uri: cat.uri.clone(),
                        title: cat.title.clone(),
                    }));
                }
            }
        });
        ui.add_space(18.0);
    }
}

pub fn render_genre_page(app: &mut App, ui: &mut Ui, uri: &str, title: &str) {
    if ui.button("← Thể loại").clicked() {
        app.actions.push(Action::Go(Page::SpotifyGenres));
    }
    if let Some(page) = app.spotify_ui.browse_pages.get(uri).cloned() {
        page_title(ui, if page.title.is_empty() { title } else { &page.title });
        ui.add_space(8.0);
        if !page.subcategories.is_empty() {
            let g = super::arrive::group(ui, ("sp-genre-sub", uri));
            let gap = 14.0;
            let w = ui.available_width();
            let cols = ((w + gap) / (210.0 + gap)).floor().max(2.0);
            let bw = ((w - gap * (cols - 1.0)) / cols - 0.5).max(120.0);
            ui.horizontal_wrapped(|ui| {
                ui.spacing_mut().item_spacing = vec2(gap, gap);
                for (i, cat) in page.subcategories.iter().enumerate() {
                    if super::arrive::item(ui, g, i / 2, 12.0, |ui| genre_tile(ui, cat, bw)).clicked() {
                        app.actions.push(Action::Go(Page::SpotifyGenrePage {
                            uri: cat.uri.clone(),
                            title: cat.title.clone(),
                        }));
                    }
                }
            });
            ui.add_space(16.0);
        }
        for shelf in &page.shelves {
            if !shelf.cards.is_empty() {
                section_label(ui, &shelf.title, None);
                ui.add_space(4.0);
                render_card_shelf(app, ui, &shelf.cards);
                ui.add_space(14.0);
            }
        }
    } else {
        page_title(ui, title);
        ui.add_space(8.0);
        if !app.spotify_ui.browse_page_loading.contains(uri) {
            app.spotify_ui.browse_page_loading.insert(uri.to_owned());
            app.backend.request(Req::SpotifyBrowsePage { uri: uri.to_owned(), title: title.to_owned() });
        }
        ui.label(RichText::new("Đang tải danh mục…").color(theme::text_dim()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_spotify_links_and_tracks_isolated_search_history() {
        assert_eq!(
            parse_spotify_link("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc"),
            Some(Page::SpotifyPlaylist("37i9dQZF1DXcBWIGoYBM5M".into()))
        );
        assert_eq!(
            parse_spotify_link("spotify:album:5IBigZKJt8uffeMjKw5uEl"),
            Some(Page::SpotifyAlbum("5IBigZKJt8uffeMjKw5uEl".into()))
        );
        assert_eq!(
            parse_spotify_link("https://music.youtube.com/watch?v=dQw4w9WgXcQ"),
            None
        );

        let mut st = SpotifyUiState::default();
        st.record_search("Justin Bieber");
        st.record_search("Daft Punk");
        st.record_search("justin bieber");
        assert_eq!(st.recent_searches, vec!["justin bieber", "Daft Punk"]);
        assert_eq!(st.filtered_searches("daft"), vec!["Daft Punk"]);
        st.remove_search("Daft Punk");
        assert_eq!(st.recent_searches, vec!["justin bieber"]);
    }
}

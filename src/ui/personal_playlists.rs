//! Personal Mixed Playlists (Music + Podcast) & iOS wire-compatible `.spotubeplaylist`
//! import/export UI for Windows.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use base64::Engine;
use egui::{Align2, Color32, ColorImage, Context, Rect, RichText, Sense, TextureHandle, TextureOptions, Ui, Vec2, pos2, vec2};

use super::pages::{page_title, section_label, settings_card};
use super::widgets::{self, named, pill, text_at};
use super::{Action, App, Page, Platform};
use crate::model::Track;
use crate::personal_library::{
    LibraryPlatform, LibrarySortOrder, PersonalLibraryStore, PersonalPlaylist,
    encode_cover_image, suggest_page,
};
use crate::theme::{self, icon};

const SPOTIFY_GREEN: Color32 = super::transfer::SPOTIFY;

pub struct PersonalPlaylistsState {
    pub spotify: PersonalLibraryStore,
    pub youtube: PersonalLibraryStore,
    pub sort: LibrarySortOrder,
    pub pinned_only: bool,
    pub grid_view: bool,
    pub suggestion_offset: usize,

    // Create / edit modal
    pub editor_open: bool,
    pub editing_id: Option<String>,
    pub editor_title: String,
    pub editor_desc: String,
    pub editor_cover: Option<String>,
    pub editor_error: Option<String>,

    // Add-to-playlist picker modal
    pub picker_open: bool,
    pub pending_track: Option<Track>,

    // Cached decoded cover textures (playlist_id -> (b64_len, TextureHandle))
    cover_tex: HashMap<String, (usize, TextureHandle)>,
}

impl PersonalPlaylistsState {
    pub fn load(data_dir: &Path) -> Self {
        Self {
            spotify: PersonalLibraryStore::load(data_dir, LibraryPlatform::Spotify),
            youtube: PersonalLibraryStore::load(data_dir, LibraryPlatform::Youtube),
            sort: LibrarySortOrder::Recent,
            pinned_only: false,
            grid_view: false,
            suggestion_offset: 0,
            editor_open: false,
            editing_id: None,
            editor_title: String::new(),
            editor_desc: String::new(),
            editor_cover: None,
            editor_error: None,
            picker_open: false,
            pending_track: None,
            cover_tex: HashMap::new(),
        }
    }

    pub fn store(&self, platform: Platform) -> &PersonalLibraryStore {
        match platform {
            Platform::Spotify => &self.spotify,
            Platform::YouTube => &self.youtube,
        }
    }

    pub fn store_mut(&mut self, platform: Platform) -> &mut PersonalLibraryStore {
        match platform {
            Platform::Spotify => &mut self.spotify,
            Platform::YouTube => &mut self.youtube,
        }
    }

    fn texture_for(&mut self, ctx: &Context, pl: &PersonalPlaylist) -> Option<TextureHandle> {
        let b64 = pl.cover.as_deref()?;
        if let Some((len, tex)) = self.cover_tex.get(&pl.id)
            && *len == b64.len()
        {
            return Some(tex.clone());
        }
        let bytes = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
        let img = image::load_from_memory(&bytes).ok()?.to_rgba8();
        let size = [img.width() as usize, img.height() as usize];
        let color = ColorImage::from_rgba_unmultiplied(size, img.as_raw());
        let tex = ctx.load_texture(format!("personal-cover-{}", pl.id), color, TextureOptions::LINEAR);
        self.cover_tex.insert(pl.id.clone(), (b64.len(), tex.clone()));
        Some(tex)
    }
}

pub fn open_create(app: &mut App) {
    let suggested = app.personal_playlists.store(app.platform).next_title();
    app.personal_playlists.editing_id = None;
    app.personal_playlists.editor_title = suggested;
    app.personal_playlists.editor_desc.clear();
    app.personal_playlists.editor_cover = None;
    app.personal_playlists.editor_error = None;
    app.personal_playlists.editor_open = true;
}

pub fn open_edit(app: &mut App, pl: &PersonalPlaylist) {
    app.personal_playlists.editing_id = Some(pl.id.clone());
    app.personal_playlists.editor_title = pl.title.clone();
    app.personal_playlists.editor_desc = pl.description.clone();
    app.personal_playlists.editor_cover = pl.cover.clone();
    app.personal_playlists.editor_error = None;
    app.personal_playlists.editor_open = true;
}

pub fn open_add_track(app: &mut App, track: Track) {
    app.personal_playlists.pending_track = Some(track);
    app.personal_playlists.picker_open = true;
}

pub fn import_from_path(app: &mut App, path: &Path) {
    match app.personal_playlists.store_mut(app.platform).import_file(path) {
        Ok(pl) => {
            app.toast(format!("Đã nhập playlist \"{}\"", pl.title));
            app.go(Page::PersonalPlaylist(pl.id));
        }
        Err(e) => {
            app.toast(format!("Lỗi nhập playlist: {e:#}"));
        }
    }
}

pub fn render_sidebar_section(app: &mut App, ui: &mut Ui, go_to: &mut Option<Page>, a: f32, t: f32) {
    if a <= 0.05 {
        return;
    }
    ui.add_space(10.0);
    let (head, _) = ui.allocate_exact_size(vec2(ui.available_width(), 20.0 * (1.0 - t)), Sense::hover());
    ui.painter().text(
        head.left_top(),
        Align2::LEFT_TOP,
        "PLAYLIST CÁ NHÂN",
        theme::semibold(10.5),
        theme::with_alpha(theme::text_faint(), a),
    );
    ui.horizontal(|ui| {
        if ui.small_button("+ Tạo").clicked() {
            open_create(app);
        }
        if ui.small_button("Nhập").clicked()
            && let Some(path) = rfd::FileDialog::new()
                .add_filter("Spotube Playlist", &["spotubeplaylist", "json"])
                .pick_file()
        {
            import_from_path(app, &path);
        }
        if ui.small_button("Tất cả").clicked() {
            *go_to = Some(Page::PersonalPlaylists);
        }
    });

    let sort = app.personal_playlists.sort;
    let items: Vec<(String, String, String, bool)> = {
        let store = app.personal_playlists.store(app.platform);
        store
            .sorted_playlists(sort)
            .into_iter()
            .map(|p| (p.id.clone(), p.title.clone(), p.item_summary(), store.data.pinned_ids.contains(&p.id)))
            .collect()
    };

    for (id, title, summary, pinned) in items {
        let (rect, resp) = ui.allocate_exact_size(vec2(ui.available_width(), 38.0), Sense::click());
        let resp = named(resp, &title).on_hover_cursor(egui::CursorIcon::PointingHand);
        let selected = app.page == Page::PersonalPlaylist(id.clone());
        let h = theme::anim_bool(ui.ctx(), resp.id.with(("pp", &id)), resp.hovered(), 0.14);
        ui.painter().rect_filled(rect, 8.0, theme::glass(0.05 * h + if selected { 0.08 } else { 0.0 }));
        let prefix = if pinned { "★ " } else { "" };
        text_at(ui, rect.min + vec2(8.0, 4.0), &format!("{prefix}{title}"), theme::semibold(12.5), theme::with_alpha(theme::text(), a), rect.width() - 16.0);
        text_at(ui, rect.min + vec2(8.0, 20.0), &summary, theme::regular(10.5), theme::with_alpha(theme::text_dim(), a), rect.width() - 16.0);
        if resp.clicked() {
            *go_to = Some(Page::PersonalPlaylist(id));
        }
    }
}

pub fn render_page(app: &mut App, ui: &mut Ui, id: &str) {
    let platform = app.platform;
    let Some(pl) = app
        .personal_playlists
        .store(platform)
        .data
        .playlists
        .iter()
        .find(|p| p.id == id)
        .cloned()
    else {
        page_title(ui, "Playlist cá nhân");
        settings_card(ui, |ui| {
            ui.label(RichText::new("Không tìm thấy playlist cá nhân này.").color(theme::text_dim()));
        });
        return;
    };

    let pinned = app.personal_playlists.store(platform).data.pinned_ids.contains(&pl.id);
    let cover_tex = app.personal_playlists.texture_for(ui.ctx(), &pl);

    settings_card(ui, |ui| {
        ui.horizontal(|ui| {
            let (cover_r, _) = ui.allocate_exact_size(Vec2::splat(124.0), Sense::hover());
            if let Some(tex) = cover_tex {
                ui.painter().image(
                    tex.id(),
                    cover_r,
                    Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)),
                    Color32::WHITE,
                );
            } else {
                ui.painter().rect_filled(cover_r, 12.0, theme::glass(0.12));
                widgets::icon_at(ui, cover_r.center(), icon::MUSIC, 36.0, SPOTIFY_GREEN);
            }
            ui.add_space(16.0);
            ui.vertical(|ui| {
                ui.label(RichText::new("PLAYLIST CÁ NHÂN").font(theme::bold(11.0)).color(SPOTIFY_GREEN));
                ui.label(RichText::new(&pl.title).font(theme::bold(26.0)).color(theme::text()));
                if !pl.description.is_empty() {
                    ui.label(RichText::new(&pl.description).font(theme::regular(13.0)).color(theme::text_dim()));
                }
                ui.label(RichText::new(pl.item_summary()).font(theme::semibold(12.5)).color(theme::text_dim()));
                ui.add_space(10.0);
                ui.horizontal_wrapped(|ui| {
                    let tracks: Vec<Track> = pl.tracks.iter().map(|t| t.to_track()).collect();
                    if !tracks.is_empty() && pill(ui, "Phát", Some(icon::PLAY), true).clicked() {
                        app.actions.push(Action::PlayFound(tracks.clone(), 0));
                    }
                    if !tracks.is_empty() && pill(ui, "Trộn bài", Some(icon::SHUFFLE), false).clicked() {
                        app.actions.push(Action::Shuffle(tracks));
                    }
                    if pill(ui, "Chỉnh sửa", Some(icon::SETTINGS), false).clicked() {
                        open_edit(app, &pl);
                    }
                    if pill(ui, if pinned { "Bỏ ghim" } else { "Ghim" }, Some(icon::PIN), false).clicked() {
                        app.personal_playlists.store_mut(platform).toggle_pin(&pl.id);
                    }
                    if pill(ui, "Xuất .spotubeplaylist", Some(icon::DOWNLOAD), false).clicked() {
                        let suggested = pl.export_filename();
                        if let Some(path) = rfd::FileDialog::new()
                            .set_file_name(&suggested)
                            .add_filter("Spotube Playlist", &["spotubeplaylist"])
                            .save_file()
                        {
                            match pl.export_bytes().and_then(|b| std::fs::write(&path, b).map_err(Into::into)) {
                                Ok(()) => app.toast("Đã xuất .spotubeplaylist tương thích iOS"),
                                Err(e) => app.toast(format!("Xuất thất bại: {e:#}")),
                            }
                        }
                    }
                    if pill(ui, "Xóa", Some(icon::TRASH_2), false).clicked() {
                        app.personal_playlists.store_mut(platform).delete_playlist(&pl.id);
                        app.toast("Đã xóa playlist cá nhân");
                        app.go(match platform {
                            Platform::Spotify => Page::SpotifyLibrary,
                            Platform::YouTube => Page::Library(super::LibTab::Playlists),
                        });
                    }
                });
            });
        });
    });

    ui.add_space(16.0);
    // Tracks section
    section_label(ui, &format!("Bài hát ({})", pl.tracks.len()), None);
    ui.add_space(6.0);
    if pl.tracks.is_empty() {
        ui.label(RichText::new("Chưa có bài hát nào. Thêm từ gợi ý bên dưới hoặc menu bài hát.").color(theme::text_dim()));
    } else {
        let mut move_op: Option<(usize, usize)> = None;
        let mut remove_idx: Option<usize> = None;
        let tracks: Vec<Track> = pl.tracks.iter().map(|t| t.to_track()).collect();
        for (i, t) in pl.tracks.iter().enumerate() {
            settings_card(ui, |ui| {
                ui.horizontal(|ui| {
                    if ui.small_button("▶").clicked() {
                        app.actions.push(Action::PlayFound(tracks.clone(), i));
                    }
                    ui.vertical(|ui| {
                        ui.label(RichText::new(&t.title).font(theme::semibold(13.5)).color(theme::text()));
                        ui.label(RichText::new(&t.artist).font(theme::regular(11.5)).color(theme::text_dim()));
                    });
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.small_button("Xóa").clicked() { remove_idx = Some(i); }
                        if i + 1 < pl.tracks.len() && ui.small_button("↓").clicked() { move_op = Some((i, i + 1)); }
                        if i > 0 && ui.small_button("↑").clicked() { move_op = Some((i, i - 1)); }
                    });
                });
            });
            ui.add_space(4.0);
        }
        if let Some((from, to)) = move_op {
            let store = app.personal_playlists.store_mut(platform);
            if let Some(target) = store.data.playlists.iter_mut().find(|p| p.id == pl.id) {
                let item = target.tracks.remove(from);
                target.tracks.insert(to, item);
                store.save();
            }
        }
        if let Some(idx) = remove_idx {
            let store = app.personal_playlists.store_mut(platform);
            if let Some(target) = store.data.playlists.iter_mut().find(|p| p.id == pl.id) {
                target.tracks.remove(idx);
                store.save();
            }
        }
    }

    // PlaylistSuggestions 5-track rotating picker
    ui.add_space(18.0);
    let existing_keys: HashSet<String> = pl.tracks.iter().map(|t| t.id.clone()).collect();
    let pool = gather_suggestion_pool(app, platform);
    let suggestions = suggest_page(&pool, &existing_keys, app.personal_playlists.suggestion_offset);
    if !suggestions.is_empty() {
        ui.horizontal(|ui| {
            section_label(ui, "Gợi ý thêm bài hát", None);
            if ui.small_button("Đổi gợi ý").clicked() {
                app.personal_playlists.suggestion_offset += 5;
            }
        });
        ui.add_space(6.0);
        for item in suggestions {
            settings_card(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.vertical(|ui| {
                        ui.label(RichText::new(&item.title).font(theme::semibold(13.0)).color(theme::text()));
                        ui.label(RichText::new(item.artist_line()).font(theme::regular(11.5)).color(theme::text_dim()));
                    });
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if pill(ui, "Thêm", Some(icon::LIST_PLUS), false).clicked() {
                            app.personal_playlists.store_mut(platform).add_track(&pl.id, &item);
                            app.toast("Đã thêm vào playlist");
                        }
                    });
                });
            });
            ui.add_space(4.0);
        }
    }
}

fn gather_suggestion_pool(app: &App, platform: Platform) -> Vec<Track> {
    let mut out = Vec::new();
    match platform {
        Platform::Spotify => {
            if let Some(lib) = &app.spotify_ui.library {
                for t in &lib.liked_tracks {
                    out.push(t.to_track());
                }
            }
            if let Some(home) = &app.spotify_ui.home {
                for t in home.recommended_tracks.iter().chain(home.recently_played.iter()) {
                    out.push(t.to_track());
                }
            }
        }
        Platform::YouTube => {
            if let Some(h) = &app.history {
                for t in h {
                    out.push(t.clone());
                }
            }
        }
    }
    out
}

pub fn render_dialogs(app: &mut App, ctx: &Context) {
    render_editor_modal(app, ctx);
    render_picker_modal(app, ctx);
}

fn render_editor_modal(app: &mut App, ctx: &Context) {
    if !app.personal_playlists.editor_open {
        return;
    }
    let mut open = true;
    let is_edit = app.personal_playlists.editing_id.is_some();
    egui::Window::new(if is_edit { "Chỉnh sửa playlist" } else { "Tạo playlist cá nhân" })
        .open(&mut open)
        .collapsible(false)
        .default_width(420.0)
        .anchor(Align2::CENTER_CENTER, Vec2::ZERO)
        .show(ctx, |ui| {
            ui.label("Tên playlist");
            ui.text_edit_singleline(&mut app.personal_playlists.editor_title);
            ui.add_space(6.0);
            ui.label("Mô tả");
            ui.text_edit_multiline(&mut app.personal_playlists.editor_desc);
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                if pill(ui, "Chọn ảnh bìa (512×512)", Some(icon::UPLOAD), false).clicked()
                    && let Some(path) = rfd::FileDialog::new()
                        .add_filter("Hình ảnh", &["png", "jpg", "jpeg", "webp"])
                        .pick_file()
                {
                    match encode_cover_image(&path) {
                        Ok(b64) => {
                            app.personal_playlists.editor_cover = Some(b64);
                            app.personal_playlists.editor_error = None;
                        }
                        Err(e) => app.personal_playlists.editor_error = Some(format!("Không thể đọc ảnh: {e:#}")),
                    }
                }
                if app.personal_playlists.editor_cover.is_some() && ui.small_button("Xóa ảnh bìa").clicked() {
                    app.personal_playlists.editor_cover = None;
                }
            });
            if let Some(err) = &app.personal_playlists.editor_error {
                ui.label(RichText::new(err).color(theme::RED));
            }
            ui.add_space(10.0);
            if pill(ui, if is_edit { "Lưu" } else { "Tạo" }, Some(icon::CHECK), true).clicked() {
                let title = app.personal_playlists.editor_title.trim().to_owned();
                if title.is_empty() {
                    app.personal_playlists.editor_error = Some("Vui lòng nhập tên playlist.".to_owned());
                    return;
                }
                let desc = app.personal_playlists.editor_desc.clone();
                let cover = app.personal_playlists.editor_cover.clone();
                let platform = app.platform;
                if let Some(id) = app.personal_playlists.editing_id.clone() {
                    app.personal_playlists.store_mut(platform).update_metadata(&id, title, desc, cover);
                    app.personal_playlists.editor_open = false;
                    app.toast("Đã cập nhật playlist");
                } else {
                    let created = app.personal_playlists.store_mut(platform).create_playlist(title, desc, cover);
                    app.personal_playlists.editor_open = false;
                    app.toast(format!("Đã tạo \"{}\"", created.title));
                    app.go(Page::PersonalPlaylist(created.id));
                }
            }
        });
    if !open {
        app.personal_playlists.editor_open = false;
    }
}

pub fn render_index(app: &mut App, ui: &mut Ui) {
    page_title(ui, "Playlist cá nhân");
    ui.add_space(8.0);
    ui.horizontal(|ui| {
        if pill(ui, "+ Tạo playlist", Some(icon::LIST_PLUS), true).clicked() {
            open_create(app);
        }
        if pill(ui, if app.personal_playlists.pinned_only { "Chỉ đã ghim ✓" } else { "Tất cả" }, Some(icon::PIN), app.personal_playlists.pinned_only).clicked() {
            app.personal_playlists.pinned_only = !app.personal_playlists.pinned_only;
        }
        if pill(ui, if app.personal_playlists.grid_view { "Lưới" } else { "Danh sách" }, Some(icon::LIBRARY), app.personal_playlists.grid_view).clicked() {
            app.personal_playlists.grid_view = !app.personal_playlists.grid_view;
        }
    });
    ui.add_space(12.0);
    let platform = app.platform;
    let pinned_only = app.personal_playlists.pinned_only;
    let grid = app.personal_playlists.grid_view;
    let pinned_set = app.personal_playlists.store(platform).data.pinned_ids.clone();
    let items: Vec<PersonalPlaylist> = app
        .personal_playlists
        .store(platform)
        .sorted_playlists(app.personal_playlists.sort)
        .into_iter()
        .filter(|p| !pinned_only || pinned_set.contains(&p.id))
        .cloned()
        .collect();
    if items.is_empty() {
        settings_card(ui, |ui| {
            ui.label(RichText::new("Chưa có playlist cá nhân phù hợp.").color(theme::text_dim()));
        });
        return;
    }
    if grid {
        let gap = 14.0;
        let w = ui.available_width();
        let cols = ((w + gap) / (180.0 + gap)).floor().max(2.0);
        let cw = ((w - gap * (cols - 1.0)) / cols - 0.5).max(120.0);
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = vec2(gap, gap);
            for pl in &items {
                let (rect, resp) = ui.allocate_exact_size(vec2(cw, cw + 52.0), Sense::click());
                let resp = named(resp, &pl.title).on_hover_cursor(egui::CursorIcon::PointingHand);
                ui.painter().rect_filled(rect, 10, theme::glass(if resp.hovered() { 0.12 } else { 0.06 }));
                let cover_rect = Rect::from_min_size(rect.min + vec2(8.0, 8.0), vec2(cw - 16.0, cw - 16.0));
                if let Some(tex) = app.personal_playlists.texture_for(ui.ctx(), pl) {
                    ui.painter().image(tex.id(), cover_rect, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
                } else {
                    ui.painter().rect_filled(cover_rect, 8, Color32::from_rgb(31, 44, 58));
                    ui.painter().text(cover_rect.center(), Align2::CENTER_CENTER, icon::LIBRARY, theme::icon_font(28.0), SPOTIFY_GREEN);
                }
                text_at(ui, pos2(rect.left() + 10.0, cover_rect.bottom() + 8.0), &pl.title, theme::semibold(14.0), theme::text(), cw - 20.0);
                text_at(ui, pos2(rect.left() + 10.0, cover_rect.bottom() + 26.0), &pl.item_summary(), theme::regular(11.5), theme::text_dim(), cw - 20.0);
                if resp.clicked() {
                    app.actions.push(Action::Go(Page::PersonalPlaylist(pl.id.clone())));
                }
            }
        });
    } else {
        for pl in &items {
            let (rect, resp) = ui.allocate_exact_size(vec2(ui.available_width(), 64.0), Sense::click());
            let resp = named(resp, &pl.title).on_hover_cursor(egui::CursorIcon::PointingHand);
            ui.painter().rect_filled(rect, 10, theme::glass(if resp.hovered() { 0.12 } else { 0.05 }));
            let art = Rect::from_center_size(pos2(rect.left() + 34.0, rect.center().y), vec2(48.0, 48.0));
            if let Some(tex) = app.personal_playlists.texture_for(ui.ctx(), pl) {
                ui.painter().image(tex.id(), art, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
            } else {
                ui.painter().rect_filled(art, 8, Color32::from_rgb(31, 44, 58));
                ui.painter().text(art.center(), Align2::CENTER_CENTER, icon::LIBRARY, theme::icon_font(20.0), SPOTIFY_GREEN);
            }
            text_at(ui, pos2(art.right() + 12.0, rect.top() + 14.0), &pl.title, theme::semibold(14.5), theme::text(), rect.width() - 80.0);
            text_at(ui, pos2(art.right() + 12.0, rect.top() + 34.0), &pl.item_summary(), theme::regular(12.0), theme::text_dim(), rect.width() - 80.0);
            if resp.clicked() {
                app.actions.push(Action::Go(Page::PersonalPlaylist(pl.id.clone())));
            }
            ui.add_space(4.0);
        }
    }
}

fn render_picker_modal(app: &mut App, ctx: &Context) {
    if !app.personal_playlists.picker_open {
        return;
    }
    let mut open = true;
    let platform = app.platform;
    let playlists: Vec<(String, String, String)> = app
        .personal_playlists
        .store(platform)
        .data
        .playlists
        .iter()
        .map(|p| (p.id.clone(), p.title.clone(), p.item_summary()))
        .collect();
    egui::Window::new("Lưu vào playlist cá nhân")
        .open(&mut open)
        .collapsible(false)
        .default_width(360.0)
        .anchor(Align2::CENTER_CENTER, Vec2::ZERO)
        .show(ctx, |ui| {
            if playlists.is_empty() {
                ui.label(RichText::new("Chưa có playlist cá nhân nào.").color(theme::text_dim()));
                if pill(ui, "+ Tạo playlist mới", Some(icon::LIST_PLUS), true).clicked() {
                    app.personal_playlists.picker_open = false;
                    open_create(app);
                }
                return;
            }
            for (pid, title, summary) in playlists {
                if ui.button(format!("{title} ({summary})")).clicked() {
                    if let Some(t) = app.personal_playlists.pending_track.take() {
                        let added = app.personal_playlists.store_mut(platform).add_track(&pid, &t);
                        app.toast(if added { "Đã thêm bài hát vào playlist" } else { "Bài hát đã có trong playlist" });
                    }
                    app.personal_playlists.picker_open = false;
                }
            }
        });
    if !open {
        app.personal_playlists.picker_open = false;
    }
}

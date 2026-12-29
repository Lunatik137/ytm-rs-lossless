//! Dialogs: new and edited playlists, collaborators, confirmations, and their parts.

use std::collections::{HashSet, VecDeque};

use egui::{Color32, Ui};

use crate::backend::{CoverChange, Req};
use crate::model::{Target, Track};
use crate::theme;
use crate::ytm::Duplicates;

use super::{Action, App, Dialog, NewCover, Page, BackupPrompt, SongCredits, notes, pages, widgets};

/// A large download asked about before it starts, even while another dialog is open.
pub(super) struct DownloadConfirmation {
    pub target: Option<Target>,
    pub title: String,
    pub tracks: Vec<Track>,
    pub count: usize,
    pub kept: bool,
    /// A manual request also waiting for this answer, independently of Keep downloaded.
    pub manual: bool,
}

impl DownloadConfirmation {
    fn kept_id(&self) -> Option<&str> {
        match &self.target {
            Some(Target::Playlist(id)) if self.kept => Some(id),
            _ => None,
        }
    }
}

#[derive(Default)]
pub(super) struct DownloadConfirmations(VecDeque<DownloadConfirmation>);

impl DownloadConfirmations {
    pub(super) fn push(&mut self, prompt: DownloadConfirmation) {
        if matches!(prompt.target, Some(Target::Playlist(_)))
            && let Some(queued) = self.0.iter_mut().find(|p| p.target == prompt.target)
        {
            // A manual download covers the whole playlist; a kept check can be for new songs only.
            if !queued.manual && prompt.manual {
                *queued = DownloadConfirmation { kept: queued.kept || prompt.kept, ..prompt };
            } else {
                queued.kept |= prompt.kept;
            }
        } else {
            self.0.push_back(prompt);
        }
    }

    pub(super) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub(super) fn contains_kept(&self, id: &str) -> bool {
        self.0.iter().any(|p| p.kept_id() == Some(id))
    }

    pub(super) fn cancel_kept(&mut self, id: &str) {
        self.0.retain_mut(|p| {
            if p.kept_id() == Some(id) {
                p.kept = false;
            }
            p.kept || p.manual
        });
    }

    pub(super) fn clear_kept(&mut self) {
        self.0.retain_mut(|p| {
            p.kept = false;
            p.manual
        });
    }

    fn ask(&mut self, show: impl FnOnce(&DownloadConfirmation) -> Option<bool>) -> Option<(DownloadConfirmation, bool)> {
        let accepted = show(self.0.front()?)?;
        self.0.pop_front().map(|prompt| (prompt, accepted))
    }
}

impl App {
    pub(super) fn draw_dialog(&mut self, ctx: &egui::Context) {
        if self.dialog.is_none() {
            if !self.download_confirmations.is_empty() {
                self.draw_download_confirmation(ctx);
            } else if self.backup_prompt == BackupPrompt::Open {
                if self.backup_stream {
                    self.backup_prompt = BackupPrompt::Hidden;
                } else {
                    self.backup_stream_dialog(ctx);
                }
            }
            return;
        }
        self.draw_active_dialog(ctx);
        if self.dialog.is_none() && !self.download_confirmations.is_empty() {
            ctx.request_repaint();
        }
    }

    fn draw_active_dialog(&mut self, ctx: &egui::Context) {
        if let Some(Dialog::ConfirmCancelDownload { key }) = &self.dialog {
            let key = key.clone();
            if !self.download_runs.iter().any(|r| r.key == key && !r.cancelled) {
                self.dialog = None;
                return;
            }
            let label = crate::tr!("ui-cancel-download");
            let body = if self.wants_downloaded(&key) {
                crate::tr!("dialog-stop-kept-download-body")
            } else {
                crate::tr!("dialog-stop-download-body")
            };
            match confirm_with_dismiss(ctx, crate::tr!("dialog-stop-download-title"), body, label, label, crate::tr!("dialog-continue-download")) {
                Some(true) => {
                    self.dialog = None;
                    if self.wants_downloaded(&key) {
                        self.keep_downloaded(&key, false);
                    }
                    self.backend.cancel_downloads(&key);
                }
                Some(false) => self.dialog = None,
                None => {}
            }
            return;
        }
        if let Some(Dialog::ConfirmClearCache) = &self.dialog {
            let body = match self.storage.known() {
                Some(n) => crate::tr!("dialog-cache-freed-size", size = crate::cache::size_text(n)),
                None => crate::tr!("dialog-cache-frees-space").to_owned(),
            };
            match confirm(ctx, crate::tr!("dialog-clear-cache-title"), &body, crate::tr!("settings-clear"), crate::tr!("settings-clear-cache")) {
                Some(true) => {
                    self.clear_cache(ctx);
                    self.dialog = None;
                }
                Some(false) => self.dialog = None,
                None => {}
            }
            return;
        }
        if let Some(Dialog::ConfirmDelete { id, title }) = &self.dialog {
            let (id, title) = (id.clone(), title.clone());
            let body = crate::tr!("dialog-delete-playlist-body", title = title.as_str());
            match confirm(ctx, crate::tr!("dialog-delete-playlist-title"), &body, crate::tr!("ui-delete"), crate::tr!("dialog-delete-playlist")) {
                Some(true) => {
                    self.dialog = None;
                    self.delete_soon(id);
                }
                Some(false) => self.dialog = None,
                None => {}
            }
            return;
        }
        if let Some(Dialog::ConfirmDeleteUpload { entity, title }) = &self.dialog {
            let (entity, title) = (entity.clone(), title.clone());
            let body = crate::tr!("dialog-delete-upload-body", title = title.as_str());
            match confirm(ctx, crate::tr!("dialog-delete-upload-title"), &body, crate::tr!("ui-delete"), crate::tr!("dialog-delete-upload")) {
                Some(true) => {
                    self.dialog = None;
                    self.backend.request(Req::DeleteUpload { entity, title });
                }
                Some(false) => self.dialog = None,
                None => {}
            }
            return;
        }
        let Some(mut dialog) = self.dialog.take() else { return };
        let accent = self.accent_color();
        let mut done = false;
        let heading = match &dialog {
            Dialog::PickPlaylist { .. } => crate::tr!("ui-add-playlist"),
            Dialog::NewPlaylist { .. } => crate::tr!("ui-new-playlist"),
            Dialog::EditPlaylist { .. } => crate::tr!("dialog-edit-playlist"),
            Dialog::ConfirmDelete { .. } => crate::tr!("dialog-delete-playlist"),
            Dialog::ConfirmDeleteUpload { .. } => crate::tr!("dialog-delete-upload"),
            Dialog::ConfirmClearCache => crate::tr!("settings-clear-cache"),
            Dialog::ConfirmCancelDownload { .. } => crate::tr!("ui-cancel-download"),
            Dialog::ConfirmAddDuplicates { .. } => crate::tr!("dialog-add-duplicates-title"),
            Dialog::Collaborate { .. } => crate::tr!("ui-collaborate"),
            Dialog::SongInfo { .. } => crate::tr!("ui-song-info"),
        };
        // A distinct area id per dialog kind. egui keeps an area's previous size when its
        // content shrinks, so a small dialog opened after a big one (the duplicates
        // question after "Add to playlist") would otherwise get the stale, taller rect
        // and draw with a large empty gap below its buttons. Song info's height goes with
        // its song's credits, so each song gets its own.
        let modal_id = egui::Id::unique((
            "playlist-dialog",
            match &dialog {
                Dialog::SongInfo { track, .. } => track.id.as_str(),
                _ => "",
            },
            match &dialog {
                Dialog::PickPlaylist { .. } => 0,
                Dialog::NewPlaylist { .. } => 1,
                Dialog::EditPlaylist { .. } => 2,
                Dialog::ConfirmAddDuplicates { .. } => 3,
                Dialog::Collaborate { .. } => 5,
                Dialog::SongInfo { .. } => 7,
                Dialog::ConfirmDelete { .. } | Dialog::ConfirmDeleteUpload { .. } | Dialog::ConfirmClearCache | Dialog::ConfirmCancelDownload { .. } => 6,
            },
        ));
        // The same modal card as "Delete playlist?" and the update dialog.
        widgets::modal_extras(ctx, modal_id);
        let modal = egui::Modal::new(modal_id).frame(notes::surface()).backdrop_color(theme::shade(0.55)).show(ctx, |ui| {
            let width: f32 = if matches!(&dialog, Dialog::SongInfo { .. }) { 520.0 } else { 440.0 };
            ui.set_width(width.min(ctx.content_rect().width() - 48.0));
            egui::Frame::new().inner_margin(egui::Margin { left: 26, right: 26, top: 24, bottom: 22 }).show(ui, |ui| {
                ui.spacing_mut().item_spacing = egui::vec2(0.0, 0.0);
                if let Dialog::PickPlaylist { tracks, .. } = &dialog {
                    done |= playlist_picker_header(ui, tracks.len());
                } else {
                    ui.label(egui::RichText::new(heading).font(theme::bold(22.0)).color(theme::text()));
                }
                ui.add_space(18.0);
                match &mut dialog {
                    Dialog::PickPlaylist { tracks, query, ticks } => {
                        let changed = search_field(ui, query, 38.0);
                        let cards = self.playlists_to_add_to(query);
                        ui.add_space(10.0);
                        // A press that started before YouTube said which have the song was
                        // on a box that wasn't ticked yet: its release doesn't untick.
                        let down = ui.input(|i| i.pointer.any_down());
                        if ticks.known == Membership::Asking {
                            ticks.held = down;
                        }
                        // As tall as the list, up to 340 and leaving room for the rest of the
                        // dialog in a short window: the modal's last size caps the room the
                        // list gets, so without a floor it stays one row high after a search.
                        let tall = playlist_picker_height(ctx);
                        let mut selected = None;
                        let mut list = egui::ScrollArea::vertical().max_height(tall).min_scrolled_height(tall).auto_shrink([false, true]);
                        if changed { list = list.vertical_scroll_offset(0.0); }
                        list.show(ui, |ui| {
                            if query.trim().is_empty() {
                                selected = recent_playlist_cards(ui, &self.recent_playlists, &cards, |id| {
                                    matches!(ticks.tick(id), Tick::On | Tick::Stays)
                                });
                            }
                            playlist_picker_section(ui, crate::tr!("dialog-all-playlists"));
                            for card in &cards {
                                if let Target::Playlist(id) = &card.target {
                                    // Keyed by playlist, so a row the list shifts under a press
                                    // isn't clicked in its place.
                                    if ui.push_id(id, |ui| playlist_picker_row(ui, card, Some(ticks.tick(id)))).inner {
                                        selected = Some(id.clone());
                                    }
                                }
                            }
                            if cards.is_empty() {
                                let empty = if query.trim().is_empty() { crate::tr!("dialog-no-playlists") } else { crate::tr!("nav-no-results") };
                                ui.label(egui::RichText::new(empty).font(theme::regular(14.0)).color(theme::text_dim()));
                            }
                        });
                        if let Some(id) = selected {
                            match ticks.tick(&id) {
                                Tick::Off | Tick::Unknown => {
                                    if tracks.len() == 1 && self.removal_pending(&id, &tracks[0].id) {
                                        self.undo();
                                    } else {
                                        self.add_to_playlist(id.clone(), tracks, Duplicates::Ask);
                                    }
                                    ticks.on.insert(id);
                                }
                                Tick::On if !ticks.held => {
                                    ticks.on.remove(&id);
                                    self.untick(id, &tracks[0]);
                                }
                                Tick::On | Tick::Stays => {}
                            }
                        }
                        ticks.held &= down;
                        if playlist_picker_footer(ui) {
                            self.actions.push(Action::NewPlaylist(tracks.clone()));
                            done = true;
                        }
                    }
                    Dialog::NewPlaylist { title, tracks } => {
                        let name = text_field(ui, crate::tr!("dialog-name"), title, false, crate::tr!("dialog-my-playlist"));
                        if ui.memory(|m| m.focused().is_none()) { name.request_focus(); }
                        ui.add_space(8.0);
                        ui.label(egui::RichText::new(crate::tr!("dialog-private-desc")).font(theme::regular(12.5)).color(theme::text_faint()));
                        ui.add_space(24.0);
                        let enter = name.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                        let (ok, _, cancel) = dialog_buttons(ui, crate::tr!("ui-create"), None, !title.trim().is_empty(), accent);
                        if (ok || enter) && !title.trim().is_empty() {
                            self.backend.request(Req::CreatePlaylist { title: title.trim().to_owned(), video_ids: tracks.iter().map(|t| t.id.clone()).collect() });
                            done = true;
                        }
                        done |= cancel;
                    }
                    Dialog::EditPlaylist { id, title, description, privacy, thumbs, cover } => {
                        let picked = {
                            let mut slot = self.picked_cover.lock().unwrap();
                            if slot.as_ref().is_some_and(|(of, _)| of == id) { slot.take().map(|(_, r)| r) } else { None }
                        };
                        match picked {
                            Some(Ok(jpeg)) => {
                                let uri = format!("bytes://playlist-cover-{}.jpg", PICKS.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
                                if let Some(NewCover::Picked(old, _)) = cover.replace(NewCover::Picked(uri, jpeg.into())) { ui.ctx().forget_image(&old); }
                            }
                            Some(Err(e)) => {
                                log::warn!("playlist picture: {e:#}");
                                self.toast(crate::tr!("status-picture-unreadable"));
                            }
                            None => {}
                        }
                        match cover_picker(ui, thumbs, cover.as_ref()) {
                            Some(CoverPick::Change) => self.pick_cover(ui.ctx(), id.clone()),
                            Some(CoverPick::Remove) => {
                                if let Some(NewCover::Picked(old, _)) = cover.replace(NewCover::Removed) { ui.ctx().forget_image(&old); }
                            }
                            None => {}
                        }
                        ui.add_space(16.0);
                        text_field(ui, crate::tr!("dialog-name"), title, false, crate::tr!("dialog-playlist-name"));
                        ui.add_space(16.0);
                        text_field(ui, crate::tr!("dialog-description"), description, true, crate::tr!("dialog-optional-description"));
                        ui.add_space(16.0);
                        field_label(ui, crate::tr!("dialog-visibility"));
                        privacy_picker(ui, privacy);
                        ui.add_space(26.0);
                        let (ok, _, cancel) = dialog_buttons(ui, crate::tr!("settings-save"), None, !title.trim().is_empty(), accent);
                        if ok {
                            let cover = cover.as_ref().map(|c| match c {
                                NewCover::Picked(_, jpeg) => CoverChange::Set(jpeg.to_vec()),
                                NewCover::Removed => CoverChange::Remove,
                            });
                            self.backend.request(Req::EditPlaylist { id: id.clone(), title: title.trim().to_owned(), description: description.clone(), privacy: privacy.clone(), cover });
                            done = true;
                        }
                        done |= cancel;
                    }
                    Dialog::ConfirmAddDuplicates { playlist_id, playlist_title, tracks, duplicates } => {
                        let body = duplicates_body(playlist_title, duplicates);
                        ui.add(egui::Label::new(egui::RichText::new(body).font(theme::regular(14.0)).color(theme::text_dim())).wrap());
                        ui.add_space(22.0);
                        // Of several songs, adding just the new ones is the likely answer.
                        let (add, skip, cancel) = if tracks.len() > 1 {
                            let (skip, add, cancel) = dialog_buttons(ui, crate::tr!("dialog-skip-duplicates"), Some(crate::tr!("dialog-add-anyway")), true, accent);
                            (add, skip, cancel)
                        } else {
                            dialog_buttons(ui, crate::tr!("dialog-add-anyway"), None, true, accent)
                        };
                        if add || skip {
                            let how = if add { Duplicates::Add } else { Duplicates::Skip };
                            self.add_to_playlist(playlist_id.clone(), tracks, how);
                        }
                        done = add || skip || cancel;
                    }
                    Dialog::Collaborate { info, busy, confirm_off, .. } => done = self.collaborate_dialog(ui, info, busy, confirm_off, accent),
                    Dialog::SongInfo { track, credits } => done = self.song_info_dialog(ui, track, credits, accent),
                    Dialog::ConfirmDelete { .. } | Dialog::ConfirmDeleteUpload { .. } | Dialog::ConfirmClearCache | Dialog::ConfirmCancelDownload { .. } => unreachable!("drawn by confirm"),
                }
            });
        });
        let dismissed = modal.should_close() || ctx.input(|i| i.key_pressed(egui::Key::Escape));
        if !done && !dismissed {
            self.dialog = Some(dialog);
        } else if let Dialog::EditPlaylist { cover: Some(NewCover::Picked(uri, _)), .. } = &dialog {
            ctx.forget_image(uri);
        }
    }

    fn draw_download_confirmation(&mut self, ctx: &egui::Context) {
        let accent = self.accent_color();
        let Some((prompt, accepted)) = self.download_confirmations.ask(|prompt| download_confirmation(ctx, prompt, accent)) else { return };
        let DownloadConfirmation { target, title, tracks, kept, .. } = prompt;
        if let (true, Some(Target::Playlist(id))) = (kept, &target) {
            if accepted {
                self.request_kept_download(id, title, tracks, true);
            } else {
                self.keep_downloaded(id, false);
            }
        } else if accepted {
            self.backend.request(Req::DownloadMany { target, title, tracks: Some(tracks), confirmed: true, kept: None });
        }
        ctx.request_repaint();
    }

    fn backup_stream_dialog(&mut self, ctx: &egui::Context) {
        let id = egui::Id::unique("backup-stream-dialog");
        widgets::modal_extras(ctx, id);
        let modal = egui::Modal::new(id).frame(notes::surface()).backdrop_color(theme::shade(0.55)).show(ctx, |ui| {
            ui.set_width(400.0_f32.min(ctx.content_rect().width() - 48.0));
            egui::Frame::new().inner_margin(egui::Margin { left: 26, right: 26, top: 24, bottom: 22 }).show(ui, |ui| {
                ui.label(egui::RichText::new(tr!("settings-backup-stream-prompt-title")).font(theme::bold(22.0)).color(theme::text()));
                ui.add_space(10.0);
                let body = tr!("settings-backup-stream-prompt-body");
                ui.add(egui::Label::new(egui::RichText::new(body).font(theme::regular(14.0)).color(theme::text_dim())).wrap());
                ui.add_space(22.0);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.spacing_mut().item_spacing.x = 10.0;
                    let enable = widgets::pill(ui, tr!("settings-backup-stream-prompt-enable"), None, true).clicked();
                    let open = widgets::pill(ui, tr!("settings-backup-stream-prompt-settings"), None, false).clicked();
                    let dismiss = widgets::pill(ui, tr!("settings-backup-stream-prompt-dismiss"), None, false).clicked();
                    (enable, open, dismiss)
                }).inner
            }).inner
        });
        let (enable, open, dismiss) = modal.inner;
        let pressed_outside = modal.is_top_modal && ctx.input(|input| {
            input.events.iter().any(|event| {
                matches!(event, egui::Event::PointerButton { pos, pressed: true, .. } if !modal.response.rect.contains(*pos))
            })
        });
        if enable || open || dismiss || pressed_outside || modal.should_close() {
            self.backup_prompt = BackupPrompt::Dismissed;
        }
        if enable {
            self.backup_stream = true;
            self.backend.set_backup_stream(true);
            // The song waits where it stopped: reopen it there, now on the backup stream.
            if let Some(at) = self.resume_at {
                self.play_current_at(at, false);
            }
        }
        if open {
            self.settings_query.clear();
            self.settings_tab = pages::SettingsTab::Advanced;
            self.settings_page = true;
            self.reveal_backup_setting = true;
            self.go(Page::Settings);
        }
    }

    /// The Collaborate dialog's body: the two switches, the invite link and who has
    /// joined. True once it's closed.
    fn collaborate_dialog(&mut self, ui: &mut Ui, info: &mut Option<crate::ytm::Collaboration>, busy: &mut bool, confirm_off: &mut bool, accent: Color32) -> bool {
        use crate::ytm::CollabChange;
        let Some(c) = info.clone() else {
            ui.label(egui::RichText::new(crate::tr!("ui-loading")).font(theme::regular(14.0)).color(theme::text_dim()));
            ui.add_space(24.0);
            return done_button(ui);
        };
        let mut change = None;
        if *confirm_off {
            ui.label(egui::RichText::new(crate::tr!("dialog-stop-collaboration")).font(theme::semibold(15.0)).color(theme::text()));
            ui.add_space(6.0);
            ui.label(egui::RichText::new(crate::tr!("dialog-stop-collaboration-desc")).font(theme::regular(13.0)).color(theme::text_dim()));
            ui.add_space(24.0);
            let (ok, _, cancel) = dialog_buttons(ui, crate::tr!("dialog-turn-off"), None, !*busy, accent);
            if ok {
                change = Some(CollabChange::Collaborate(false));
            }
            if ok || cancel {
                *confirm_off = false;
            }
        } else {
            ui.add_enabled_ui(!*busy, |ui| {
                let desc = if c.private && !c.on { crate::tr!("dialog-collaboration-allow-private") } else { crate::tr!("dialog-collaboration-allow") };
                pages::setting_row(ui, crate::tr!("ui-collaborate"), Some(desc), |ui| {
                    let mut on = c.on;
                    if pages::toggle(ui, &mut on, crate::tr!("ui-collaborate")).changed() {
                        if on { change = Some(CollabChange::Collaborate(true)) } else { *confirm_off = true }
                    }
                });
                if c.on {
                    pages::setting_row(ui, crate::tr!("dialog-new-collaborators"), Some(crate::tr!("dialog-new-collaborators-desc")), |ui| {
                        let mut on = c.allow_new;
                        if pages::toggle(ui, &mut on, crate::tr!("dialog-new-collaborators")).changed() {
                            change = Some(CollabChange::AllowNew(on));
                        }
                    });
                }
            });
            if c.on {
                ui.add_space(10.0);
                if let Some(link) = c.invite_link.as_deref().filter(|_| c.allow_new) {
                    if widgets::pill(ui, crate::tr!("dialog-copy-invite"), Some(theme::icon::LINK), true).clicked() {
                        ui.ctx().copy_text(link.to_owned());
                        self.toast(crate::tr!("dialog-invite-copied"));
                    }
                    ui.add_space(8.0);
                    ui.label(egui::RichText::new(crate::tr!("dialog-invite-instructions")).font(theme::regular(12.5)).color(theme::text_faint()));
                } else {
                    ui.label(egui::RichText::new(crate::tr!("dialog-invites-off")).font(theme::regular(12.5)).color(theme::text_faint()));
                }
                ui.add_space(16.0);
                field_label(ui, crate::tr!("dialog-collaborators"));
                if c.collaborators.is_empty() {
                    ui.label(egui::RichText::new(crate::tr!("dialog-no-collaborators")).font(theme::regular(13.5)).color(theme::text_dim()));
                }
                for name in &c.collaborators {
                    ui.label(egui::RichText::new(name).font(theme::regular(14.0)).color(theme::text()));
                    ui.add_space(4.0);
                }
            }
            ui.add_space(24.0);
            // Each switch applies right away, so there's nothing to cancel.
            if done_button(ui) {
                return true;
            }
        }
        if let Some(change) = change {
            *busy = true;
            self.backend.request(Req::SetCollaboration { info: c, change });
        }
        false
    }
}

fn field_label(ui: &mut Ui, label: &str) {
    ui.label(egui::RichText::new(label).font(theme::semibold(13.0)).color(theme::text_dim()));
    ui.add_space(8.0);
}

/// Pictures picked for Edit playlist so far: each gets an image URI of its own, so the
/// one shown is never a picture picked before it.
static PICKS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// A button under Edit playlist's picture.
enum CoverPick {
    Change,
    Remove,
}

/// Edit playlist's picture: the cover now, the one picked to replace it, or none once
/// it's to be removed; and the buttons to pick one or remove it.
fn cover_picker(ui: &mut Ui, thumbs: &[crate::model::Thumb], change: Option<&NewCover>) -> Option<CoverPick> {
    use egui::{Sense, pos2, vec2};
    field_label(ui, crate::tr!("dialog-picture"));
    let (row, _) = ui.allocate_exact_size(vec2(ui.available_width(), 88.0), Sense::hover());
    let art = egui::Rect::from_min_size(row.min, vec2(88.0, 88.0));
    match change {
        Some(NewCover::Picked(uri, jpeg)) => {
            egui::Image::from_bytes(uri.clone(), egui::load::Bytes::Shared(jpeg.clone())).corner_radius(8).paint_at(ui, art);
        }
        // YouTube Music picks its own once Save is done; until then, no picture.
        Some(NewCover::Removed) => widgets::paint_cover(ui, art, &[], 8.0, 1.0),
        None => widgets::paint_cover(ui, art, thumbs, 8.0, 1.0),
    }
    let buttons = egui::Rect::from_min_max(pos2(art.right() + 18.0, row.top()), row.max);
    let mut child = ui.new_child(egui::UiBuilder::new().max_rect(buttons).layout(egui::Layout::left_to_right(egui::Align::Center)));
    child.spacing_mut().item_spacing.x = 8.0;
    let mut pick = None;
    if widgets::pill(&mut child, crate::tr!("dialog-change-picture"), Some(theme::icon::UPLOAD), false).clicked() {
        pick = Some(CoverPick::Change);
    }
    if !matches!(change, Some(NewCover::Removed)) && widgets::pill(&mut child, crate::tr!("dialog-remove-picture"), None, false).clicked() {
        pick = Some(CoverPick::Remove);
    }
    pick
}

/// The playlist picker's search box, focused as it opens so typing narrows the list at once.
/// Whether the query changed.
pub(super) fn search_field(ui: &mut Ui, query: &mut String, height: f32) -> bool {
    let edit = search_input(ui, query, height, &crate::tr!("dialog-search-playlists"));
    if ui.memory(|m| m.focused().is_none()) {
        edit.request_focus();
    }
    edit.changed()
}

pub(super) fn search_input(ui: &mut Ui, query: &mut String, height: f32, hint: &str) -> egui::Response {
    use egui::{Sense, pos2, vec2};
    let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), height), Sense::hover());
    ui.painter().rect_filled(rect, height / 2.0, theme::glass(0.08));
    widgets::icon_at(ui, pos2(rect.left() + 18.0, rect.center().y), theme::icon::SEARCH, 15.0, theme::text_dim());
    let inner = egui::Rect::from_min_max(pos2(rect.left() + 34.0, rect.top() + 3.0), pos2(rect.right() - 12.0, rect.bottom() - 3.0));
    let edit = ui.put(
        inner,
        egui::TextEdit::singleline(query)
            .hint_text(egui::RichText::new(hint).color(theme::text_faint()))
            .font(theme::regular(14.0))
            .frame(egui::Frame::NONE)
            .align(egui::Align2::LEFT_CENTER)
            .desired_width(inner.width()),
    );
    edit
}

/// A labelled text box on a glass fill, like the jam and transfer pages' inputs.
pub(super) fn text_field(ui: &mut Ui, label: &str, text: &mut String, multiline: bool, hint: &str) -> egui::Response {
    use egui::{Sense, vec2};
    field_label(ui, label);
    let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), if multiline { 96.0 } else { 42.0 }), Sense::hover());
    // Painted first, so the text box draws over it.
    let bg = ui.painter().add(egui::Shape::Noop);
    let inner = rect.shrink2(vec2(14.0, if multiline { 10.0 } else { 4.0 }));
    let edit = if multiline { egui::TextEdit::multiline(text).desired_rows(4) } else { egui::TextEdit::singleline(text).align(egui::Align2::LEFT_CENTER) };
    let resp = ui.put(
        inner,
        edit.hint_text(egui::RichText::new(hint).color(theme::text_faint())).font(theme::regular(14.0)).frame(egui::Frame::NONE).desired_width(inner.width()),
    );
    let focus = theme::anim_bool(ui.ctx(), resp.id.with("focus"), resp.has_focus(), 0.15);
    ui.painter().set(bg, egui::Shape::Vec(vec![
        egui::Shape::rect_filled(rect, 10.0, theme::glass(0.08 + 0.03 * focus)),
        egui::Shape::rect_stroke(rect, 10.0, egui::Stroke::new(1.0, theme::glass(0.06 + 0.18 * focus)), egui::StrokeKind::Inside),
    ]));
    resp
}

/// Private / Unlisted / Public as one segmented control; nothing picked keeps the current setting.
fn privacy_picker(ui: &mut Ui, privacy: &mut Option<String>) {
    use egui::{Sense, vec2};
    let (track, _) = ui.allocate_exact_size(vec2(ui.available_width(), 38.0), Sense::hover());
    ui.painter().rect_filled(track, 10.0, theme::glass(0.08));
    let options = [("PRIVATE", crate::tr!("dialog-private")), ("UNLISTED", crate::tr!("dialog-unlisted")), ("PUBLIC", crate::tr!("dialog-public"))];
    let w = (track.width() - 6.0) / options.len() as f32;
    for (i, (value, label)) in options.into_iter().enumerate() {
        let r = egui::Rect::from_min_size(track.min + vec2(3.0 + w * i as f32, 3.0), vec2(w, track.height() - 6.0));
        let resp = widgets::named(ui.interact(r, ui.scope_id().with(("privacy", value)), Sense::click()), label).on_hover_cursor(egui::CursorIcon::PointingHand);
        let on = privacy.as_deref() == Some(value);
        let s = theme::anim_bool(ui.ctx(), resp.id.with("s"), on, 0.15);
        let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.12);
        let fill = theme::lerp_color(theme::glass(0.06 * h), theme::text(), s);
        if fill.a() > 0 { ui.painter().rect_filled(r, 8.0, fill); }
        let color = theme::lerp_color(theme::with_alpha(theme::text(), 0.7 + 0.3 * h), theme::on_text(), s);
        ui.painter().text(r.center(), egui::Align2::CENTER_CENTER, label, theme::semibold(13.0), color);
        if resp.clicked() {
            *privacy = if on { None } else { Some(value.to_owned()) };
        }
    }
    if privacy.is_none() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(crate::tr!("dialog-visibility-prompt")).font(theme::regular(12.5)).color(theme::text_faint()));
    }
}

/// Which songs `playlist` has already, by title: the first three, and how many more.
/// None named: YouTube Music only said some are.
pub(super) fn duplicates_body(playlist: &str, duplicates: &[String]) -> String {
    if duplicates.is_empty() {
        return crate::tr!("dialog-add-duplicates-some", title = playlist);
    }
    let shown = duplicates.len().min(3);
    let songs = duplicates[..shown].join(", ");
    crate::tr!("dialog-add-duplicates-body", title = playlist, songs = songs.as_str(), count = duplicates.len(), more = duplicates.len() - shown)
}

/// Cancel, an optional middle pill and a primary button, right-aligned:
/// (primary clicked, middle clicked, cancel clicked).
fn dialog_buttons(ui: &mut Ui, primary: &str, middle: Option<&str>, enabled: bool, accent: Color32) -> (bool, bool, bool) {
    use egui::{Sense, vec2};
    let (mut ok, mut middle_clicked, mut cancel) = (false, false, false);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        ui.spacing_mut().item_spacing.x = 10.0;
        let fg = theme::on_fill(accent);
        let g = ui.painter().layout_no_wrap(primary.to_owned(), theme::semibold(14.0), fg);
        let (rect, resp) = ui.allocate_exact_size(vec2(g.size().x + 40.0, 38.0), if enabled { Sense::click() } else { Sense::hover() });
        let resp = widgets::named(resp, primary);
        let resp = if enabled { resp.on_hover_cursor(egui::CursorIcon::PointingHand) } else { resp };
        let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered() && enabled, 0.15);
        let fill = theme::lerp_color(accent, Color32::WHITE, 0.12 * h);
        ui.painter().rect_filled(rect, 19.0, theme::with_alpha(fill, if enabled { 1.0 } else { 0.35 }));
        ui.painter().galley_with_override_text_color(rect.center() - g.size() / 2.0, g, theme::with_alpha(fg, if enabled { 1.0 } else { 0.6 }));
        ok = resp.clicked();
        if let Some(pill) = middle {
            middle_clicked = widgets::pill(ui, pill, None, false).clicked();
        }
        cancel = widgets::pill(ui, crate::tr!("ui-cancel"), None, false).clicked();
    });
    (ok, middle_clicked, cancel)
}

/// Song info: track metadata, live stream specifications & live source switcher, then credits.
impl App {
    fn song_info_dialog(&mut self, ui: &mut Ui, track: &Track, credits: &SongCredits, accent: Color32) -> bool {
        let line = |ui: &mut Ui, text: &str, font: egui::FontId, color: Color32| {
            ui.add(egui::Label::new(egui::RichText::new(text).font(font).color(color)).wrap());
        };
        let is_current = self.playing_song().is(&track.id);

        line(ui, &track.title, theme::semibold(15.0), theme::text());
        ui.add_space(2.0);
        line(ui, &track.artist_line(), theme::regular(13.0), theme::text_dim());
        if let Some(album) = &track.album
            && !album.name.trim().is_empty()
        {
            ui.add_space(2.0);
            line(ui, &album.name, theme::regular(12.5), theme::text_faint());
        }
        ui.add_space(14.0);

        egui::ScrollArea::vertical().max_height(460.0).auto_shrink([false, true]).show(ui, |ui| {
            if is_current {
                let mut stream_info = self.audio.status.stream_info(self.generation);
                let live_telem = self.backend.current_stream_telemetry();
                let buf_prog = live_telem.as_ref().map(|(_, f, b, t)| (*f, *b, *t));
                if let Some((mut t_info, _, _, _)) = live_telem {
                    if let Some(ai) = &stream_info {
                        if t_info.sample_rate.is_none() {
                            t_info.sample_rate = ai.sample_rate;
                        }
                        if t_info.channels.is_none() {
                            t_info.channels = ai.channels;
                        }
                        if t_info.bit_depth.is_none() {
                            t_info.bit_depth = ai.bit_depth;
                        }
                    }
                    stream_info = Some(t_info);
                }

                egui::Frame::new()
                    .fill(theme::glass(0.05))
                    .stroke(egui::Stroke::new(1.0, theme::glass(0.10)))
                    .corner_radius(10.0)
                    .inner_margin(12.0)
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new(crate::tr!("song-info-stream-section")).font(theme::semibold(13.5)).color(theme::text()));
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                if let Some(info) = &stream_info {
                                    let gold = egui::Color32::from_rgb(240, 185, 85);
                                    let (badge, fg, bg) = if info.lossless {
                                        (crate::tr!("song-info-lossless-badge"), accent, theme::with_alpha(accent, 0.16))
                                    } else if info.ext_id.is_some() {
                                        (crate::tr!("song-info-hq-badge"), gold, theme::with_alpha(gold, 0.14))
                                    } else {
                                        (crate::tr!("song-info-standard-badge"), theme::text_dim(), theme::glass(0.08))
                                    };
                                    egui::Frame::new()
                                        .fill(bg)
                                        .stroke(egui::Stroke::new(1.0, theme::with_alpha(fg, 0.45)))
                                        .corner_radius(8.0)
                                        .inner_margin(egui::Margin::symmetric(8, 2))
                                        .show(ui, |ui| {
                                            ui.label(egui::RichText::new(badge).font(theme::semibold(11.0)).color(fg));
                                        });
                                }
                            });
                        });
                        ui.add_space(8.0);

                        let spec_row = |ui: &mut Ui, label: &str, value: &str| {
                            ui.horizontal_top(|ui| {
                                ui.add_sized([128.0, 18.0], egui::Label::new(egui::RichText::new(label).font(theme::regular(12.0)).color(theme::text_faint())));
                                ui.add(egui::Label::new(egui::RichText::new(value).font(theme::regular(12.5)).color(theme::text())).wrap());
                            });
                            ui.add_space(4.0);
                        };

                        if let Some(info) = &stream_info {
                            let src_str = match &info.provider {
                                Some(p) if !p.is_empty() && p != &info.source_label => format!("{} ({p})", info.source_label),
                                _ => info.source_label.clone(),
                            };
                            spec_row(ui, crate::tr!("song-info-source"), &src_str);

                            let mut parts = vec![info.codec.clone()];
                            if let Some(b) = info.bit_depth {
                                parts.push(format!("{b}-bit"));
                            }
                            if let Some(sr) = info.sample_rate {
                                parts.push(format!("{:.1} kHz", sr as f64 / 1000.0));
                            }
                            if let Some(ch) = info.channels {
                                parts.push(if ch == 2 { "Stereo".into() } else if ch == 1 { "Mono".into() } else { format!("{ch}ch") });
                            }
                            if let Some(kbps) = info.bitrate_kbps {
                                parts.push(format!("{kbps} kbps"));
                            }
                            spec_row(ui, crate::tr!("song-info-format"), &parts.join(" · "));

                            let buf_preset = self.backend.ext().health().prefs().buffer_mode.label();
                            let mode_val = if info.mode_label.is_empty() {
                                format!("{} · {buf_preset}", self.backend.ext().source_mode_label())
                            } else {
                                format!("{} · {buf_preset}", info.mode_label)
                            };
                            spec_row(ui, crate::tr!("song-info-routing-mode"), &mode_val);

                            let (bp_on, hw_rate, hw_ch, hw_matched) = self.audio.status.bit_perfect_status();
                            if bp_on {
                                let bp_val = if hw_rate > 0 {
                                    let rate_str = if hw_rate % 1000 == 0 {
                                        format!("{}", hw_rate / 1000)
                                    } else {
                                        format!("{:.1}", hw_rate as f64 / 1000.0)
                                    };
                                    let mode_str = if hw_matched {
                                        crate::tr!("settings-bit-perfect-matched")
                                    } else {
                                        crate::tr!("settings-bit-perfect-shared")
                                    };
                                    crate::tr!("settings-bit-perfect-active", rate = rate_str.as_str(), ch = hw_ch, mode = mode_str)
                                } else {
                                    crate::tr!("settings-bit-perfect-shared").to_owned()
                                };
                                spec_row(ui, crate::tr!("settings-bit-perfect"), &bp_val);
                            } else if self.automix {
                                spec_row(ui, crate::tr!("settings-automix"), &format!("{}s", self.crossfade_secs));
                            }

                            if let Some((fetched, blocks, total_bytes)) = buf_prog {
                                let pct = if blocks > 0 { ((fetched * 100) / blocks).min(100) } else { 0 };
                                let size_str = match info.size_bytes.or((total_bytes > 0).then_some(total_bytes)) {
                                    Some(b) => format!("{:.1} MB", b as f64 / (1024.0 * 1024.0)),
                                    None => "-".into(),
                                };
                                let buf_val = format!("{pct}% ({fetched}/{blocks}) · {size_str}");
                                spec_row(ui, crate::tr!("song-info-buffer"), &buf_val);
                                let frac = if blocks > 0 { fetched as f32 / blocks as f32 } else { 0.0 };
                                let (bar_r, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 4.0), egui::Sense::hover());
                                ui.painter().rect_filled(bar_r, 2.0, theme::glass(0.08));
                                let fill_r = egui::Rect::from_min_size(bar_r.min, egui::vec2(bar_r.width() * frac.clamp(0.0, 1.0), bar_r.height()));
                                ui.painter().rect_filled(fill_r, 2.0, accent);
                                ui.add_space(6.0);
                            } else if let Some(b) = info.size_bytes {
                                spec_row(ui, crate::tr!("song-info-buffer"), &format!("{:.1} MB", b as f64 / (1024.0 * 1024.0)));
                            }

                            if let Some(host) = &info.stream_host {
                                spec_row(ui, crate::tr!("song-info-cdn-host"), host);
                            }
                            if let Some(ms) = info.resolve_ms {
                                spec_row(ui, crate::tr!("song-info-resolve-time"), &format!("{ms} ms"));
                            }
                        } else {
                            line(ui, crate::tr!("song-info-waiting-stream"), theme::regular(12.5), theme::text_dim());
                            ui.add_space(6.0);
                        }

                        let mut id_line = track.id.clone();
                        if let Some(sp) = self.backend.spotify().cached_track(&track.id)
                            && let Some(isrc) = sp.isrc
                        {
                            id_line.push_str(&format!(" · ISRC {isrc}"));
                        }
                        spec_row(ui, crate::tr!("song-info-track-id"), &id_line);

                        if let Some(info) = &stream_info
                            && !info.trace.is_empty()
                        {
                            ui.add_space(4.0);
                            egui::CollapsingHeader::new(egui::RichText::new(crate::tr!("song-info-trace")).font(theme::semibold(12.0)).color(theme::text_dim()))
                                .id_salt(("song-info-trace", &track.id))
                                .default_open(false)
                                .show(ui, |ui| {
                                    for step in &info.trace {
                                        let mark = if step.matched { "+" } else { "-" };
                                        let color = if step.matched { accent } else { theme::text_dim() };
                                        let txt = format!("[{mark}] {} ({}ms): {}", step.ext_name, step.elapsed_ms, step.outcome);
                                        ui.add(egui::Label::new(egui::RichText::new(txt).font(theme::regular(11.5)).color(color)).wrap());
                                    }
                                });
                        }

                        ui.add_space(8.0);
                        field_label(ui, crate::tr!("song-info-switch-stream"));
                        ui.add_space(4.0);
                        let ext_mgr = self.backend.ext().clone();
                        let cur_mode = ext_mgr.source_mode();
                        let snaps = ext_mgr.snapshots();
                        let mut next_mode: Option<(crate::ext::SourceMode, Option<String>)> = None;

                        ui.horizontal_wrapped(|ui| {
                            ui.spacing_mut().item_spacing = egui::vec2(6.0, 6.0);
                            let mut mode_chip = |label: &str, selected: bool| -> bool {
                                let font = theme::semibold(12.0);
                                let g = ui.painter().layout_no_wrap(label.to_owned(), font, if selected { accent } else { theme::text() });
                                let sz = egui::vec2(g.size().x + 18.0, 26.0);
                                let (r, resp) = ui.allocate_exact_size(sz, egui::Sense::click());
                                let resp = resp.on_hover_cursor(egui::CursorIcon::PointingHand);
                                let fill = if selected { theme::with_alpha(accent, 0.18) } else if resp.hovered() { theme::glass(0.12) } else { theme::glass(0.06) };
                                let stroke = if selected { theme::with_alpha(accent, 0.55) } else { theme::glass(0.12) };
                                ui.painter().rect_filled(r, 13.0, fill);
                                ui.painter().rect_stroke(r, 13.0, egui::Stroke::new(1.0, stroke), egui::StrokeKind::Inside);
                                ui.painter().galley_with_override_text_color(r.center() - g.size() / 2.0, g, if selected { accent } else { theme::text() });
                                resp.clicked()
                            };
                            if !snaps.is_empty() && mode_chip(crate::tr!("ext-mode-auto-short"), cur_mode == crate::ext::SourceMode::Auto) {
                                next_mode = Some((crate::ext::SourceMode::Auto, None));
                            }
                            for s in &snaps {
                                let pinned = matches!(&cur_mode, crate::ext::SourceMode::Pinned { id } if *id == s.id);
                                if mode_chip(&format!("#{} {}", s.rank, s.name), pinned) {
                                    let enable_id = (!s.enabled).then(|| s.id.clone());
                                    next_mode = Some((crate::ext::SourceMode::Pinned { id: s.id.clone() }, enable_id));
                                }
                            }
                            if mode_chip(crate::tr!("ext-mode-native"), cur_mode == crate::ext::SourceMode::NativeOnly) {
                                next_mode = Some((crate::ext::SourceMode::NativeOnly, None));
                            }
                        });
                        if let Some((m, enable_id)) = next_mode {
                            if let Some(id) = enable_id {
                                ext_mgr.set_enabled(&id, true);
                            }
                            self.hot_switch_stream_mode(m);
                        }
                    });
                ui.add_space(14.0);
            }

            if let Some(d) = track.duration {
                field_label(ui, crate::tr!("ui-duration"));
                line(ui, &super::fmt_time(d), theme::regular(14.0), theme::text());
                ui.add_space(14.0);
            }
            match credits {
                SongCredits::None => {}
                SongCredits::Loading => line(ui, crate::tr!("ui-loading"), theme::regular(14.0), theme::text_dim()),
                SongCredits::Failed => line(ui, crate::tr!("dialog-credits-failed"), theme::regular(14.0), theme::text_dim()),
                SongCredits::Loaded(credits) if credits.is_empty() => line(ui, crate::tr!("dialog-no-credits"), theme::regular(14.0), theme::text_dim()),
                SongCredits::Loaded(credits) => {
                    for (i, c) in credits.iter().enumerate() {
                        if i > 0 {
                            ui.add_space(14.0);
                        }
                        field_label(ui, &c.role);
                        for name in &c.names {
                            line(ui, name, theme::regular(14.0), theme::text());
                            ui.add_space(4.0);
                        }
                    }
                }
            }
        });
        ui.add_space(18.0);
        done_button(ui)
    }
}

/// A lone right-aligned Done for a dialog whose changes apply as they're made.
fn done_button(ui: &mut Ui) -> bool {
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| widgets::pill(ui, crate::tr!("ui-done"), None, true).clicked()).inner
}

/// Which playlists the Add to playlist dialog ticks: the ones the songs were added to
/// here, and for one song, the ones YouTube Music says have it.
pub(super) struct Ticks {
    pub on: HashSet<String>,
    known: Membership,
    /// The pointer went down while YouTube was being asked, and hasn't come up.
    held: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Membership {
    /// YouTube Music is being asked which playlists have the song.
    Asking,
    /// `on` is every playlist that has the song: an untick takes it out.
    Known,
    /// `on` is only the ones ticked here (several songs, or YouTube Music didn't say),
    /// which stay ticked.
    AddOnly,
}

/// A playlist row's box.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Tick {
    Off,
    On,
    /// Ticked, and unticking can't take the songs out.
    Stays,
    /// Not known yet.
    Unknown,
}

impl Ticks {
    pub fn new(known: Membership) -> Self {
        Ticks { on: HashSet::new(), known, held: false }
    }

    /// Playlist `id` has the song after all (an untick undone or refused): ticked again.
    /// Only where unticks take songs out, one song's, YouTube having said which have it.
    pub fn put_back(&mut self, id: &str) {
        if self.known == Membership::Known {
            self.on.insert(id.to_owned());
        }
    }

    /// YouTube Music's answer: the playlists that have the song, or `None` if it didn't
    /// say. Ones ticked meanwhile stay.
    pub fn answered(&mut self, ids: Option<HashSet<String>>) {
        if self.known != Membership::Asking {
            return;
        }
        match ids {
            Some(ids) => {
                self.on.extend(ids);
                self.known = Membership::Known;
            }
            None => self.known = Membership::AddOnly,
        }
    }

    fn tick(&self, id: &str) -> Tick {
        match (self.on.contains(id), self.known) {
            (true, Membership::Known) => Tick::On,
            (true, _) => Tick::Stays,
            (false, Membership::Asking) => Tick::Unknown,
            (false, _) => Tick::Off,
        }
    }
}

/// Bound the horizontal row. An unbounded centered layout consumes the modal's
/// remaining height and pushes the search field and playlists below the screen.
pub(super) fn playlist_picker_header(ui: &mut Ui, count: usize) -> bool {
    ui.allocate_ui_with_layout(egui::vec2(ui.available_width(), 34.0), egui::Layout::right_to_left(egui::Align::Center), |ui| {
        let close = widgets::icon_button(ui, theme::icon::X, 17.0, crate::tr!("ui-close"), false).clicked();
        ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
            let title = egui::RichText::new(crate::tr!("dialog-save-playlist-title", count = count))
                .font(theme::bold(19.0)).color(theme::text());
            ui.add(egui::Label::new(title).truncate());
        });
        close
    }).inner
}

pub(super) fn playlist_picker_height(ctx: &egui::Context) -> f32 {
    (ctx.content_rect().height() - 245.0).clamp(72.0, 395.0)
}

pub(super) fn playlist_picker_section(ui: &mut Ui, label: &str) {
    ui.label(egui::RichText::new(label).font(theme::semibold(14.0)).color(theme::text()));
    ui.add_space(8.0);
}

pub(super) fn playlist_picker_footer(ui: &mut Ui) -> bool {
    pages::divider(ui);
    ui.add_space(12.0);
    ui.allocate_ui_with_layout(egui::vec2(ui.available_width(), 38.0), egui::Layout::right_to_left(egui::Align::Center), |ui| {
        widgets::pill(ui, crate::tr!("ui-new-playlist"), Some(theme::icon::LIST_PLUS), true).clicked()
    }).inner
}

pub(super) fn recent_playlist_cards(
    ui: &mut Ui, recent: &[String], cards: &[crate::model::Card], checked: impl Fn(&str) -> bool,
) -> Option<String> {
    use egui::{Sense, pos2, vec2};
    let cards: Vec<_> = recent.iter().filter_map(|id| {
        cards.iter().find(|c| matches!(&c.target, Target::Playlist(p) if p == id)).map(|c| (id, c))
    }).take(6).collect();
    if cards.is_empty() {
        return None;
    }
    playlist_picker_section(ui, crate::tr!("dialog-recent-playlists"));
    let mut selected = None;
    egui::ScrollArea::horizontal().id_salt("recent-playlists").show(ui, |ui| {
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 10.0;
            for (id, card) in cards {
                ui.push_id(id, |ui| {
                    let (r, response) = ui.allocate_exact_size(vec2(84.0, 119.0), Sense::click());
                    let response = widgets::named(response, &card.title).on_hover_cursor(egui::CursorIcon::PointingHand);
                    let cover = egui::Rect::from_min_size(r.min, vec2(84.0, 84.0));
                    playlist_picker_art(ui, cover, &card.thumbs);
                    if checked(id) {
                        let point = cover.right_bottom() - vec2(13.0, 13.0);
                        ui.painter().circle_filled(point, 10.0, theme::text());
                        widgets::icon_at(ui, point, theme::icon::CHECK, 13.0, theme::on_text());
                    }
                    let color = if response.hovered() { theme::text() } else { theme::text_dim() };
                    widgets::text_at(ui, pos2(r.left(), r.top() + 88.0), &card.title, theme::semibold(13.0), theme::text(), r.width());
                    widgets::text_at(ui, pos2(r.left(), r.top() + 104.0), &card.subtitle, theme::regular(11.5), color, r.width());
                    if response.clicked() { selected = Some(id.clone()); }
                });
            }
        });
    });
    ui.add_space(8.0);
    pages::divider(ui);
    ui.add_space(8.0);
    selected
}

fn playlist_picker_art(ui: &Ui, rect: egui::Rect, thumbs: &[crate::model::Thumb]) {
    if thumbs.is_empty() {
        ui.painter().rect_filled(rect, 6.0, theme::glass_panel(0.1));
        widgets::icon_at(ui, rect.center(), theme::icon::LIST_MUSIC, 19.0, theme::text_dim());
    } else {
        widgets::paint_cover(ui, rect, thumbs, 6.0, 1.0);
    }
}

pub(super) fn playlist_picker_row(ui: &mut Ui, card: &crate::model::Card, tick: Option<Tick>) -> bool {
    use egui::{Sense, pos2, vec2};
    let (rect, resp) = ui.allocate_exact_size(vec2(ui.available_width(), 52.0), Sense::click());
    let resp = widgets::named(resp, &card.title).on_hover_cursor(egui::CursorIcon::PointingHand);
    let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.12);
    if h > 0.0 { ui.painter().rect_filled(rect, 10.0, theme::glass(0.08 * h)); }
    let art = egui::Rect::from_center_size(pos2(rect.left() + 28.0, rect.center().y), vec2(40.0, 40.0));
    playlist_picker_art(ui, art, &card.thumbs);
    let x = art.right() + 14.0;
    let right = match tick {
        Some(tick) => {
            let on = theme::anim_bool(ui.ctx(), resp.id.with("on"), matches!(tick, Tick::On | Tick::Stays), 0.15);
            let b = egui::Rect::from_center_size(pos2(rect.right() - 22.0, rect.center().y), vec2(20.0, 20.0));
            // Faint while YouTube Music is asked which have the song.
            let a = if tick == Tick::Unknown { 0.4 } else { 1.0 };
            let edge = theme::with_alpha(theme::text_dim(), a * (1.0 - on));
            ui.painter().rect_stroke(b, 6.0, egui::Stroke::new(1.5, edge), egui::StrokeKind::Inside);
            if on > 0.0 {
                ui.painter().rect_filled(b, 6.0, theme::with_alpha(theme::text(), on));
                widgets::icon_at(ui, b.center(), theme::icon::CHECK, 14.0, theme::with_alpha(theme::on_text(), on));
            }
            b.left() - 12.0
        }
        None => rect.right() - 10.0,
    };
    let title_y = rect.center().y - if card.subtitle.is_empty() { 9.0 } else { 17.0 };
    widgets::text_at(ui, pos2(x, title_y), &card.title, theme::semibold(14.0), theme::text(), right - x);
    if !card.subtitle.is_empty() {
        widgets::text_at(ui, pos2(x, rect.center().y + 1.0), &card.subtitle, theme::regular(12.0), theme::text_dim(), right - x);
    }
    resp.clicked()
}

fn download_confirmation(ctx: &egui::Context, prompt: &DownloadConfirmation, accent: Color32) -> Option<bool> {
    let DownloadConfirmation { target, title, count, .. } = prompt;
    let body = if target.is_some() {
        crate::tr!("dialog-download-collection-body", title = title.as_str(), count = *count)
    } else {
        crate::tr!("dialog-download-body", count = *count)
    };
    let id = egui::Id::unique("confirm-download");
    widgets::modal_extras(ctx, id);
    let modal = egui::Modal::new(id).frame(notes::surface()).backdrop_color(theme::shade(0.55)).show(ctx, |ui| {
        ui.set_width(440.0_f32.min(ctx.content_rect().width() - 48.0));
        egui::Frame::new().inner_margin(egui::Margin { left: 26, right: 26, top: 24, bottom: 22 }).show(ui, |ui| {
            ui.spacing_mut().item_spacing = egui::vec2(0.0, 0.0);
            ui.label(egui::RichText::new(crate::tr!("settings-download")).font(theme::bold(22.0)).color(theme::text()));
            ui.add_space(18.0);
            ui.add(egui::Label::new(egui::RichText::new(body).font(theme::regular(14.0)).color(theme::text_dim())).wrap());
            ui.add_space(22.0);
            let (ok, _, cancel) = dialog_buttons(ui, &crate::tr!("dialog-download-count", count = *count), None, true, accent);
            (ok, cancel)
        }).inner
    });
    let (ok, cancel) = modal.inner;
    if ok {
        Some(true)
    } else if cancel || modal.should_close() {
        Some(false)
    } else {
        None
    }
}

/// A question like "Delete playlist?" as a modal card, its answer in red: Some(true)
/// yes, Some(false) cancel, None still open. `name` is the button's, for screen readers.
fn confirm(ctx: &egui::Context, heading: &str, body: &str, label: &str, name: &str) -> Option<bool> {
    confirm_with_dismiss(ctx, heading, body, label, name, crate::tr!("ui-cancel"))
}

fn confirm_with_dismiss(ctx: &egui::Context, heading: &str, body: &str, label: &str, name: &str, dismiss: &str) -> Option<bool> {
    let mut answer = None;
    widgets::modal_extras(ctx, egui::Id::unique("confirm-delete"));
    let modal = egui::Modal::new(egui::Id::unique("confirm-delete")).frame(notes::surface()).backdrop_color(theme::shade(0.55)).show(ctx, |ui| {
        ui.set_width(400.0_f32.min(ctx.content_rect().width() - 48.0));
        egui::Frame::new().inner_margin(egui::Margin { left: 26, right: 26, top: 24, bottom: 22 }).show(ui, |ui| {
            ui.spacing_mut().item_spacing = egui::vec2(0.0, 0.0);
            ui.label(egui::RichText::new(heading).font(theme::bold(22.0)).color(theme::text()));
            ui.add_space(10.0);
            ui.add(egui::Label::new(egui::RichText::new(body).font(theme::regular(14.0)).color(theme::text_dim())).wrap());
            ui.add_space(22.0);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.spacing_mut().item_spacing.x = 10.0;
                // Destructive action in red, white text.
                let g = ui.painter().layout_no_wrap(label.to_owned(), theme::semibold(14.0), Color32::WHITE);
                let (rect, resp) = ui.allocate_exact_size(egui::vec2(g.size().x + 40.0, 38.0), egui::Sense::click());
                let resp = widgets::named(resp, name).on_hover_cursor(egui::CursorIcon::PointingHand);
                let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.15);
                ui.painter().rect_filled(rect, 19.0, theme::lerp_color(Color32::from_rgb(214, 40, 57), Color32::from_rgb(236, 56, 72), h));
                ui.painter().galley(rect.center() - g.size() / 2.0, g, Color32::WHITE);
                if resp.clicked() {
                    answer = Some(true);
                }
                if widgets::pill(ui, dismiss, None, false).clicked() {
                    answer = Some(false);
                }
            });
        });
    });
    if answer.is_none() && (modal.should_close() || ctx.input(|i| i.key_pressed(egui::Key::Escape))) {
        answer = Some(false);
    }
    answer
}

#[cfg(test)]
mod tests {
    #[test]
    fn playlist_picker_fits() {
        use super::{playlist_picker_footer, playlist_picker_header, playlist_picker_height, search_field, theme};
        use egui::{vec2, Pos2, Rect};
        let ctx = egui::Context::default();
        let mut fonts = egui::FontDefinitions::default();
        let faces = fonts.families[&egui::FontFamily::Proportional].clone();
        for font in [theme::bold(19.0), theme::semibold(14.0), theme::regular(14.0), theme::icon_font(17.0)] {
            fonts.families.insert(font.family, faces.clone());
        }
        ctx.set_fonts(fonts);
        for size in [vec2(1365.0, 720.0), vec2(640.0, 400.0), vec2(390.0, 540.0)] {
            for search in [true, false] {
                let screen = Rect::from_min_size(Pos2::ZERO, size);
                let mut bounds = Rect::NOTHING;
                let mut header = 0.0;
                for _ in 0..4 {
                    let raw = egui::RawInput { screen_rect: Some(screen), ..Default::default() };
                    ctx.run_ui(raw, |_| {
                        let modal = egui::Modal::new(egui::Id::unique("picker-test")).frame(super::notes::surface()).show(&ctx, |ui| {
                            ui.set_width(440.0_f32.min(size.x - 48.0));
                            egui::Frame::new().inner_margin(26).show(ui, |ui| {
                                ui.spacing_mut().item_spacing = egui::Vec2::ZERO;
                                let top = ui.cursor().top();
                                playlist_picker_header(ui, 1);
                                header = ui.cursor().top() - top;
                                ui.add_space(18.0);
                                if search {
                                    search_field(ui, &mut String::new(), 38.0);
                                    ui.add_space(10.0);
                                }
                                let h = playlist_picker_height(&ctx);
                                egui::ScrollArea::vertical().max_height(h).min_scrolled_height(h).show(ui, |ui| {
                                    ui.allocate_space(vec2(200.0, 1800.0));
                                });
                                playlist_picker_footer(ui);
                            });
                        });
                        bounds = modal.response.rect;
                    }).textures_delta.clear();
                }
                eprintln!("picker {size:?} search={search} bounds={bounds:?} header={header}");
                assert!((33.0..=36.0).contains(&header));
                assert!(screen.contains_rect(bounds), "{bounds:?} outside {screen:?}");
            }
        }
    }

    use super::{DownloadConfirmation, DownloadConfirmations, Target};

    fn playlist(id: &str, kept: bool, count: usize) -> DownloadConfirmation {
        DownloadConfirmation { target: Some(Target::Playlist(id.into())), title: id.into(), tracks: Vec::new(), count, kept, manual: !kept }
    }

    #[test]
    fn two_kept_download_confirmations_are_answered_in_order() {
        let mut confirmations = DownloadConfirmations::default();
        confirmations.push(playlist("A", true, 101));
        confirmations.push(playlist("B", true, 102));
        confirmations.push(playlist("A", true, 101));
        assert!(confirmations.contains_kept("A") && confirmations.contains_kept("B"));
        assert!(confirmations.ask(|prompt| {
            assert_eq!(prompt.kept_id(), Some("A"));
            None
        }).is_none());

        for id in ["A", "B"] {
            let (prompt, accepted) = confirmations.ask(|prompt| {
                assert_eq!(prompt.kept_id(), Some(id));
                Some(true)
            }).unwrap();
            assert!(accepted);
            assert_eq!(prompt.kept_id(), Some(id));
            assert!(!confirmations.contains_kept(id));
        }
        assert!(confirmations.is_empty());
    }

    #[test]
    fn cancelling_a_queued_kept_download_preserves_the_other_prompts() {
        let mut confirmations = DownloadConfirmations::default();
        confirmations.push(playlist("A", true, 101));
        confirmations.push(playlist("B", true, 102));
        confirmations.push(playlist("C", true, 103));
        confirmations.push(playlist("A", false, 104));
        confirmations.push(playlist("C", false, 105));
        confirmations.cancel_kept("B");
        confirmations.cancel_kept("C");

        let (first, accepted) = confirmations.ask(|_| Some(false)).unwrap();
        assert!(!accepted);
        assert_eq!(first.kept_id(), Some("A"));
        assert_eq!(first.count, 104);
        let (next, accepted) = confirmations.ask(|_| Some(true)).unwrap();
        assert!(accepted);
        assert_eq!(next.title, "C");
        assert_eq!(next.count, 105);
        assert_eq!(next.kept_id(), None);
        assert!(confirmations.is_empty());
    }
}

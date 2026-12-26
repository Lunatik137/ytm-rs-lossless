//! Extensions Settings page and Player Bar quick audio-source switcher.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use crossbeam_channel::Receiver;
use egui::{Align2, Color32, Rect, RichText, Sense, Ui, pos2, vec2};

use super::pages::{divider, dropdown_button, option_row, section_label, setting_row, setting_row_wide, settings_card, toggle};
use super::vector;
use super::widgets::{self, named, pill};
use super::{App, pages};
use crate::backend::Req;
use crate::ext::health::BufferMode;
use crate::ext::store::StoreEntry;
use crate::ext::{ExtSnapshot, SourceMode, TestTrackReport};
use crate::theme::{self, icon};

/// Lucide SVG paths (pure M/L/H/V/C/Z segments for `vector::lucide`).
pub const PLUG_SVG: &str = "M12 22v-5M9 7V2M15 7V2M6 7h12v4c0 3.314-2.686 6-6 6s-6-2.686-6-6V7z";
pub const ARROW_UP_SVG: &str = "M12 19V5M5 12l7-7 7 7";
pub const ARROW_DOWN_SVG: &str = "M12 5v14M19 12l-7 7-7-7";
pub const KEY_SVG: &str = "M14 10c0 2.21-1.79 4-4 4s-4-1.79-4-4 1.79-4 4-4 4 1.79 4 4zM13 13l8 8M18 18l-2 2M20 20l-2 2";
pub const REFRESH_SVG: &str = "M20 11c-.5-3.9-3.9-7-8-7-3.1 0-5.8 1.8-7.1 4.4M4 4v5h5M4 13c.5 3.9 3.9 7 8 7 3.1 0 5.8-1.8 7.1-4.4M20 20v-5h-5";

#[derive(Default, Clone, Copy, PartialEq, Eq)]
pub enum ExtSettingsTab {
    #[default]
    Installed,
    Store,
}

#[derive(Default)]
pub struct ExtUiState {
    pub tab: ExtSettingsTab,
    nct_open: bool,
    nct_email: bool,
    nct_consent: bool,
    nct_account: String,
    nct_password: String,
    nct_pending: Option<Receiver<bool>>,
    nct_failed: bool,
    pub expanded: HashSet<String>,
    pub drafts: HashMap<(String, String), String>,
    pub reveal_secrets: HashSet<(String, String)>,
    pub testing: bool,
    pub test_report: Option<TestTrackReport>,
    pub install_rx: Option<Receiver<PathBuf>>,
    pub install_error: Option<String>,
    pub confirm_remove: Option<String>,
    pub show_logs: bool,
    pub store_repo_input: String,
    /// Last toast shown from an extension notice `(ext, msg, at)` for deduplication/cooldown.
    pub last_notice: Option<(String, String, f64)>,
    pub store_loading: bool,
    pub store_installing_id: Option<String>,
    pub store_error: Option<String>,
}

fn nct_login_screen(
    ctx: &egui::Context,
    state: &mut ExtUiState,
    busy: bool,
    submission: &mut Option<(String, String)>,
) -> egui::ModalResponse<()> {
    let gold = Color32::from_rgb(250, 231, 180);
    let muted = Color32::from_rgb(204, 192, 173);
    let dark = Color32::from_rgb(30, 26, 22);
    let edge = Color32::from_rgb(89, 76, 60);
    let screen = ctx.content_rect();
    let compact = screen.height() < 560.0;
    let id = egui::Id::unique("nct_sign_in");
    egui::Modal::new(id)
        .area(egui::Modal::default_area(id).default_size(screen.size()))
        .frame(egui::Frame::NONE.fill(Color32::from_rgb(36, 31, 27))
            .inner_margin(if compact { 14 } else { 22 }).corner_radius(24).stroke((1.0, edge)))
        .show(ctx, |ui| {
            ui.set_width((screen.width() - 68.0).clamp(240.0, 420.0));
            ui.visuals_mut().override_text_color = Some(Color32::from_rgb(255, 249, 235));
            ui.visuals_mut().hyperlink_color = gold;
            ui.visuals_mut().selection.bg_fill = edge;
            ui.spacing_mut().item_spacing = vec2(8.0, if compact { 5.0 } else { 10.0 });
            ui.add_enabled_ui(!busy, |ui| {
                ui.horizontal(|ui| {
                    if widgets::icon_button(ui, icon::CHEVRON_LEFT, 20.0, "Quay lại", false).clicked() {
                        state.nct_open = false;
                    }
                    ui.label(RichText::new("Đăng nhập bằng mật khẩu").font(theme::semibold(20.0)));
                });
                ui.label(RichText::new("Spotube dùng tiện ích NCT Flow để đăng nhập bằng tài khoản NhacCuaTui của bạn.").color(muted));
                egui::Frame::NONE.inner_margin(3).corner_radius(12).fill(Color32::from_rgb(51, 45, 38))
                    .stroke((1.0, edge)).show(ui, |ui| {
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 0.0;
                        let width = ui.available_width() / 2.0;
                        for (email, title) in [(false, "SĐT"), (true, "Email / tên đăng nhập")] {
                            let active = state.nct_email == email;
                            let tab = egui::Button::new(RichText::new(title).color(if active { dark } else { muted }))
                                .fill(if active { gold } else { Color32::TRANSPARENT })
                                .stroke(egui::Stroke::NONE).corner_radius(10);
                            if ui.add_sized([width, 36.0], tab).clicked() {
                                state.nct_email = email;
                                state.nct_failed = false;
                            }
                        }
                    });
                });
                let field = |ui: &mut Ui, value: &mut String, hint: &str, secret: bool, prefix: bool| {
                    egui::Frame::NONE.fill(dark).corner_radius(14).stroke((1.0, edge))
                        .inner_margin(egui::Margin::symmetric(14, if compact { 6 } else { 10 })).show(ui, |ui| {
                        ui.horizontal(|ui| {
                            let (rect, _) = ui.allocate_exact_size(vec2(18.0, 22.0), Sense::hover());
                            let c = rect.center();
                            if secret {
                                ui.painter().circle_stroke(c - vec2(0.0, 3.0), 4.0, (2.0, muted));
                                ui.painter().rect_filled(Rect::from_center_size(c + vec2(0.0, 3.0), vec2(13.0, 10.0)), 2, muted);
                            } else {
                                widgets::icon_at(ui, c, icon::USER, 17.0, muted);
                            }
                            if prefix { ui.label(RichText::new("+84").strong()); }
                            ui.separator();
                            ui.add(egui::TextEdit::singleline(value).frame(egui::Frame::NONE)
                                .font(theme::regular(16.0)).password(secret).hint_text(RichText::new(hint).color(muted))
                                .desired_width(ui.available_width()))
                        }).inner
                    }).inner
                };
                let phone = !state.nct_email;
                field(ui, &mut state.nct_account, if phone { "Số điện thoại" } else { "Email hoặc tên đăng nhập" }, false, phone);
                let password = field(ui, &mut state.nct_password, "Mật khẩu NCT", true, false);
                let account = state.nct_account.trim();
                let number: String = account.chars().filter(|c| !c.is_whitespace() && !"-().".contains(*c)).collect();
                let local = number.strip_prefix("+84").or_else(|| number.strip_prefix("84").filter(|s| s.len() >= 9)).unwrap_or(&number);
                let local = if local.len() == 10 { local.strip_prefix('0').unwrap_or(local) } else { local };
                let invalid = phone && (local.len() != 9 || !local.bytes().all(|b| b.is_ascii_digit()));
                if invalid && !account.is_empty() {
                    ui.label(RichText::new("Nhập số Việt Nam gồm 9 chữ số sau +84.").color(muted));
                } else if state.nct_failed {
                    ui.colored_label(Color32::LIGHT_RED, "Kiểm tra tài khoản, kết nối và phiên bản NCT Flow.");
                }
                let valid = !invalid && !account.is_empty() && !state.nct_password.is_empty() && state.nct_consent;
                let (rect, response) = ui.allocate_exact_size(vec2(ui.available_width(), 46.0), if valid { Sense::click() } else { Sense::hover() });
                let left = if valid { gold } else { Color32::from_rgb(171, 151, 104) };
                let right = if valid { Color32::from_rgb(204, 158, 67) } else { Color32::from_rgb(138, 111, 62) };
                let band = rect.shrink2(vec2(23.0, 0.0));
                ui.painter().circle_filled(band.left_center(), 23.0, left);
                ui.painter().circle_filled(band.right_center(), 23.0, right);
                super::shell::hgradient(ui.painter(), band, left, right);
                ui.painter().text(rect.center(), Align2::CENTER_CENTER, if busy { "Đang kết nối…" } else { "Đăng nhập" }, theme::semibold(16.0), dark);
                if valid && (response.on_hover_cursor(egui::CursorIcon::PointingHand).clicked()
                    || password.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter))) {
                    let login = if phone { format!("+84{local}") } else { account.to_owned() };
                    *submission = Some((login, std::mem::take(&mut state.nct_password)));
                }
                ui.horizontal(|ui| {
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.hyperlink_to("Quên mật khẩu", "https://mid.nhaccuatui.com/quen-mat-khau");
                    });
                });
                ui.horizontal(|ui| {
                    ui.checkbox(&mut state.nct_consent, "");
                    ui.vertical(|ui| {
                        ui.spacing_mut().item_spacing = vec2(3.0, 1.0);
                        ui.visuals_mut().override_text_color = Some(muted);
                        ui.label(RichText::new("Tôi đã đọc, hiểu rõ và tự nguyện đồng ý với các điều khoản về việc thu thập, xử lý dữ liệu cá nhân, quyền và nghĩa vụ được quy định trong").size(12.0));
                        ui.horizontal_wrapped(|ui| {
                            ui.hyperlink_to(RichText::new("Chính sách quyền riêng tư").size(12.0).color(gold).underline(), "https://www.nhaccuatui.com/privacy-policy");
                            ui.label(RichText::new("và").size(12.0));
                            ui.hyperlink_to(RichText::new("Điều khoản sử dụng,").size(12.0).color(gold).underline(), "https://www.nhaccuatui.com/terms-of-use");
                        });
                        ui.label(RichText::new("cũng như các chính sách khác do NCT ban hành").size(12.0));
                    });
                });
            });
        })
}

#[test]
fn nct_login_fits_window_without_scrolling() {
    for [w, h] in [crate::MIN_SIZE, [1366.0, 720.0], [1920.0, 1080.0]] {
        let ctx = egui::Context::default();
        theme::install_fonts(&ctx, "", &[]);
        theme::install_style(&ctx);
        let screen = Rect::from_min_size(egui::Pos2::ZERO, vec2(w, h));
        let mut state = ExtUiState { nct_open: true, nct_failed: true, ..Default::default() };
        for email in [false, true] {
            state.nct_email = email;
            let mut rect = Rect::NOTHING;
            for _ in 0..3 {
                let input = egui::RawInput { screen_rect: Some(screen), ..Default::default() };
                ctx.run_ui(input, |ui| {
                    rect = nct_login_screen(ui.ctx(), &mut state, false, &mut None).response.rect;
                }).textures_delta.clear();
            }
            assert!(screen.shrink(4.0).contains_rect(rect), "{rect:?} outside {screen:?}");
            assert!(rect.center().distance(screen.center()) < 2.0, "{rect:?} off center");
        }
    }
}

pub(super) fn nct_account(app: &mut App, ui: &mut Ui) {
    let manager = app.backend.ext().clone();
    let connected = manager.nct_connected();
    let state = &mut app.ext_ui;
    if let Some(rx) = &state.nct_pending {
        match rx.try_recv() {
            Err(crossbeam_channel::TryRecvError::Empty) => {}
            result => {
                state.nct_pending = None;
                state.nct_failed = !matches!(result, Ok(true));
                if !state.nct_failed {
                    state.nct_open = false;
                    state.nct_account.clear();
                }
            }
        }
    }
    let busy = state.nct_pending.is_some();
    let mut request = None;
    let subtitle = if connected { "Đã đăng nhập · NhacCuaTui" } else { "Đăng nhập để ưu tiên bản FLAC trên NhacCuaTui" };
    setting_row(ui, "NCT Flow", Some(subtitle), |ui| {
        if busy {
            widgets::loader(ui);
        } else if connected {
            if pill(ui, "Đăng xuất", None, false).clicked() {
                request = Some(None);
            }
        } else if pill(ui, "Đăng nhập", Some(icon::CIRCLE_USER), true).clicked() {
            state.nct_open = true;
            state.nct_email = false;
            state.nct_consent = false;
            state.nct_failed = false;
        }
    });
    if state.nct_failed && !state.nct_open {
        ui.label("Không thể cập nhật tài khoản NCT Flow.");
    }
    if state.nct_open {
        let mut submission = None;
        let modal = nct_login_screen(ui.ctx(), state, busy, &mut submission);
        if let Some(login) = submission {
            request = Some(Some(login));
        }
        if !busy && modal.should_close() { state.nct_open = false; }
        if !state.nct_open {
            state.nct_password.clear();
            state.nct_account.clear();
            state.nct_failed = false;
        }
    }
    if let Some(login) = request {
        let (tx, rx) = crossbeam_channel::bounded(1);
        state.nct_pending = Some(rx);
        state.nct_failed = false;
        let ctx = ui.ctx().clone();
        app.backend.spawn(async move {
            let _ = tx.send(manager.nct_account(login).await.is_ok());
            ctx.request_repaint();
        });
    }
}

pub fn settings(app: &mut App, ui: &mut Ui) {
    poll_installer(app, ui);

    let ext_mgr = app.backend.ext().clone();
    let snaps = ext_mgr.snapshots();
    let mode = ext_mgr.source_mode();
    let accent = app.accent_color();
    let enabled_count = snaps.iter().filter(|e| e.enabled).count();

    section_label(ui, tr!("settings-extensions"), None);
    widgets::note(ui, tr!("ext-page-subtitle"), theme::regular(13.0), theme::text_dim());
    ui.add_space(10.0);

    ui.horizontal(|ui| {
        if pill(ui, tr!("ext-installed-heading"), None, app.ext_ui.tab == ExtSettingsTab::Installed).clicked() {
            app.ext_ui.tab = ExtSettingsTab::Installed;
        }
        if pill(ui, tr!("ext-store-title"), None, app.ext_ui.tab == ExtSettingsTab::Store).clicked() {
            app.ext_ui.tab = ExtSettingsTab::Store;
        }
    });
    ui.add_space(12.0);

    if app.ext_ui.tab == ExtSettingsTab::Store {
        render_store(app, ui, &ext_mgr, &snaps, accent);
        return;
    }

    // 1. Live Playback Stream & Source Priority Routing Card
    settings_card(ui, |ui| {
        render_active_stream_row(app, ui, accent);
        divider(ui);

        let mode_desc = match &mode {
            SourceMode::Auto => tr!("ext-mode-auto-desc", count = enabled_count),
            SourceMode::Pinned { .. } => tr!("ext-mode-pinned-desc").to_owned(),
            SourceMode::NativeOnly => tr!("ext-mode-native-desc").to_owned(),
        };
        let current_mode_label = match &mode {
            SourceMode::Auto => tr!("ext-mode-auto-short").to_owned(),
            SourceMode::Pinned { id } => crate::ext::native_lossless::builtin_source_label(id)
                .map(str::to_owned)
                .or_else(|| {
                    snaps
                        .iter()
                        .find(|s| s.id == *id)
                        .map(|s| format!("#{} {}", s.rank, s.name))
                })
                .unwrap_or_else(|| id.clone()),
            SourceMode::NativeOnly => tr!("ext-mode-native").to_owned(),
        };

        let mut new_mode: Option<(SourceMode, Option<String>)> = None;
        let auto_total = crate::ext::native_lossless::BUILTIN_SOURCES.len() + snaps.len();
        setting_row_wide(ui, tr!("ext-playback-source"), Some(&mode_desc), 240.0, |ui| {
            let btn = dropdown_button(ui, &current_mode_label, 236.0, tr!("ext-playback-source"));
            widgets::menu_popup(&btn).show(|ui| {
                widgets::menu_body(ui, 260.0);
                if option_row(ui, &tr!("ext-mode-auto", n = auto_total), mode == SourceMode::Auto).clicked() {
                    new_mode = Some((SourceMode::Auto, None));
                    ui.close();
                }
                widgets::menu_divider(ui);
                if let Some(s) = snaps.iter().find(|s| s.id == crate::ext::NCT) {
                    let is_pinned = matches!(&mode, SourceMode::Pinned { id } if *id == s.id);
                    let lbl = s.name.clone();
                    if option_row(ui, &lbl, is_pinned).clicked() {
                        let enable_id = (!s.enabled).then(|| s.id.clone());
                        new_mode = Some((SourceMode::Pinned { id: s.id.clone() }, enable_id));
                        ui.close();
                    }
                }
                for spec in crate::ext::native_lossless::BUILTIN_SOURCES {
                    let is_pinned = matches!(&mode, SourceMode::Pinned { id } if id == spec.id);
                    if option_row(ui, spec.label, is_pinned).clicked() {
                        new_mode = Some((SourceMode::Pinned { id: spec.id.to_owned() }, None));
                        ui.close();
                    }
                }
                if snaps.iter().any(|s| s.id != crate::ext::NCT) {
                    widgets::menu_divider(ui);
                    ui.horizontal(|ui| {
                        ui.add_space(10.0);
                        ui.label(
                            RichText::new(tr!("ext-mode-pinned"))
                                .font(theme::semibold(11.0))
                                .color(theme::text_dim()),
                        );
                    });
                    for s in snaps.iter().filter(|s| s.id != crate::ext::NCT) {
                        let is_pinned = matches!(&mode, SourceMode::Pinned { id } if *id == s.id);
                        let lbl = format!("#{} {}", s.rank, s.name);
                        if option_row(ui, &lbl, is_pinned).clicked() {
                            let enable_id = (!s.enabled).then(|| s.id.clone());
                            new_mode = Some((SourceMode::Pinned { id: s.id.clone() }, enable_id));
                            ui.close();
                        }
                    }
                }
                widgets::menu_divider(ui);
                if option_row(ui, tr!("ext-mode-native"), mode == SourceMode::NativeOnly).clicked() {
                    new_mode = Some((SourceMode::NativeOnly, None));
                    ui.close();
                }
            });
        });
        if let Some((m, enable_id)) = new_mode {
            if let Some(id) = enable_id {
                ext_mgr.set_enabled(&id, true);
            }
            app.hot_switch_stream_mode(m);
        }

        // Implicit Adaptive Priority, Hedged Lookup & Streaming Buffer Preset
        let mut prefs = ext_mgr.health().prefs();
        let mut prefs_changed = false;

        divider(ui);
        setting_row_wide(ui, tr!("ext-buffer-preset"), Some(tr!("ext-buffer-preset-desc")), 240.0, |ui| {
            let cur_lbl = prefs.buffer_mode.label();
            let btn = dropdown_button(ui, cur_lbl, 236.0, tr!("ext-buffer-preset"));
            widgets::menu_popup(&btn).show(|ui| {
                widgets::menu_body(ui, 240.0);
                for bm in [BufferMode::FastStart, BufferMode::Balanced, BufferMode::DeepBuffer] {
                    if option_row(ui, bm.label(), prefs.buffer_mode == bm).clicked() {
                        prefs.buffer_mode = bm;
                        prefs_changed = true;
                        ui.close();
                    }
                }
            });
        });

        divider(ui);
        setting_row(ui, tr!("ext-smart-priority"), Some(tr!("ext-smart-priority-desc")), |ui| {
            if toggle(ui, &mut prefs.smart_priority, tr!("ext-smart-priority")).changed() {
                prefs_changed = true;
            }
        });

        divider(ui);
        setting_row(ui, tr!("ext-hedged-lookup"), Some(tr!("ext-hedged-lookup-desc")), |ui| {
            if toggle(ui, &mut prefs.hedged_lookup, tr!("ext-hedged-lookup")).changed() {
                prefs_changed = true;
            }
        });

        divider(ui);
        setting_row(ui, tr!("ext-preload-queue"), Some(tr!("ext-preload-queue-desc")), |ui| {
            if toggle(ui, &mut prefs.preload_queue, tr!("ext-preload-queue")).changed() {
                prefs_changed = true;
            }
        });

        divider(ui);
        setting_row(ui, tr!("ext-allow-lossy-fallback"), Some(tr!("ext-allow-lossy-fallback-desc")), |ui| {
            if toggle(ui, &mut prefs.allow_lossy_fallback, tr!("ext-allow-lossy-fallback")).changed() {
                prefs_changed = true;
            }
        });

        if prefs_changed {
            ext_mgr.health().set_prefs(prefs);
            app.backend.clear_ext_prefetch();
        }

        divider(ui);
        render_toolbar_row(app, ui, &snaps);
    });

    if let Some(err) = app.ext_ui.install_error.clone() {
        ui.add_space(8.0);
        ui.label(RichText::new(err).font(theme::regular(12.5)).color(theme::RED));
    }

    // 2. Live Test Result Card (if a test ran or is running)
    if app.ext_ui.testing || app.ext_ui.test_report.is_some() {
        ui.add_space(12.0);
        render_test_report_card(app, ui, accent);
    }

    // 3. Extension Priority Cards
    section_label(
        ui,
        tr!("ext-installed-heading"),
        Some(&tr!("ext-enabled-count", enabled = enabled_count, total = snaps.len())),
    );

    if snaps.is_empty() {
        settings_card(ui, |ui| {
            ui.add_space(12.0);
            ui.label(RichText::new(tr!("ext-none-installed")).font(theme::regular(13.5)).color(theme::text_dim()));
            ui.add_space(12.0);
        });
    } else {
        for snap in &snaps {
            ui.add_space(8.0);
            render_ext_card(app, ui, &ext_mgr, snap, &mode, accent);
        }
    }

    // 4. Recent Activity Log
    section_label(ui, tr!("ext-recent-activity"), None);
    render_logs_card(app, ui, &ext_mgr);
    ui.add_space(20.0);
}

fn render_active_stream_row(app: &App, ui: &mut Ui, accent: Color32) {
    let info = app.audio.status.stream_info(app.generation);
    let playing = app.playing_track().map(|t| format!("{} — {}", t.title, t.artist_line()));
    let summary = match (&info, playing) {
        (Some(i), Some(song)) => {
            let mut parts = vec![i.codec.clone()];
            if let Some(bits) = i.bit_depth {
                parts.push(format!("{bits}-bit"));
            }
            if let Some(rate) = i.sample_rate {
                parts.push(format!("{:.1} kHz", rate as f64 / 1000.0));
            } else if let Some(kbps) = i.bitrate_kbps {
                parts.push(format!("{kbps} kbps"));
            }
            let via = i
                .provider
                .as_deref()
                .filter(|p| !p.is_empty() && *p != i.source_label)
                .map(|p| format!("{} ({})", p, i.source_label))
                .unwrap_or_else(|| i.source_label.clone());
            format!("{song}\n{} • {via}", parts.join(" / "))
        }
        (_, Some(song)) => song,
        (Some(_), None) | (None, None) => tr!("ext-idle-stream").to_owned(),
    };
    setting_row_wide(ui, tr!("ext-now-playing-badge"), Some(&summary), 160.0, |ui| {
        let hq_label;
        let (label, color, filled) = match &info {
            Some(i) if i.lossless => ("LOSSLESS FLAC", accent, true),
            Some(i) if i.ext_id.is_some() => {
                hq_label = match i.bitrate_kbps {
                    Some(kbps) => format!("HQ · {} {kbps}k", i.codec),
                    None => format!("HQ · {}", i.codec),
                };
                (hq_label.as_str(), Color32::from_rgb(240, 185, 85), false)
            }
            Some(_) => ("YOUTUBE MUSIC", theme::text_dim(), false),
            None => (tr!("ext-idle-short"), theme::text_dim(), false),
        };
        draw_badge_pill(ui, label, color, filled);
    });
}

fn render_toolbar_row(app: &mut App, ui: &mut Ui, _snaps: &[ExtSnapshot]) {
    let can_test = app.playing_track().is_some();
    setting_row_wide(ui, tr!("ext-actions-heading"), Some(tr!("ext-actions-desc")), 420.0, |ui| {
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing.x = 8.0;
            let test_lbl = if app.ext_ui.testing {
                tr!("ext-testing")
            } else {
                tr!("ext-test-song")
            };
            let test_resp = ui.add_enabled(
                can_test && !app.ext_ui.testing,
                |ui: &mut Ui| pill(ui, test_lbl, Some(icon::PLAY), can_test),
            );
            if test_resp.clicked()
                && let Some(track) = app.playing_track().cloned()
            {
                app.ext_ui.testing = true;
                app.ext_ui.test_report = None;
                app.backend.request(Req::TestExt(track));
            }
            if pill(ui, tr!("ext-install-zip"), Some(icon::DOWNLOAD), false).clicked() {
                start_pick_extension(app, false, ui.ctx().clone());
            }
            if pill(ui, tr!("ext-install-folder"), Some(icon::FOLDER_OPEN), false).clicked() {
                start_pick_extension(app, true, ui.ctx().clone());
            }
            if vector_pill_button(ui, REFRESH_SVG, tr!("ext-reload"), false, app.accent_color()).clicked() {
                app.backend.ext().reload_from_disk();
                app.backend.clear_ext_prefetch();
                app.toast(tr!("ext-reloaded"));
            }
        });
    });
}

fn render_test_report_card(app: &mut App, ui: &mut Ui, accent: Color32) {
    settings_card(ui, |ui| {
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            ui.label(RichText::new(tr!("ext-test-result-title")).font(theme::semibold(14.5)).color(theme::text()));
            if app.ext_ui.testing {
                ui.add_space(8.0);
                widgets::loader(ui);
                ui.label(RichText::new(tr!("ext-testing")).font(theme::regular(12.5)).color(theme::text_dim()));
            }
        });
        if let Some(report) = &app.ext_ui.test_report {
            ui.add_space(4.0);
            let isrc_str = report.isrc.as_deref().unwrap_or("—");
            ui.label(
                RichText::new(format!(
                    "{}  |  ISRC: {}  |  {} ms",
                    report.track_label, isrc_str, report.elapsed_ms
                ))
                .font(theme::regular(12.5))
                .color(theme::text_dim()),
            );
            ui.add_space(6.0);
            match &report.resolved {
                Some(res) => {
                    let rate = res.sample_rate.map_or(String::new(), |r| format!("{:.1} kHz", r as f64 / 1000.0));
                    let bits = res.bit_depth.map_or(String::new(), |b| format!("{b}-bit "));
                    let msg = format!(
                        "HIT: {} ({}) — FLAC {}{} • {}",
                        res.ext_name,
                        res.provider,
                        bits,
                        rate,
                        if res.parsed_mpd.is_some() { "MPEG-DASH" } else { "Direct HTTP" }
                    );
                    ui.label(RichText::new(msg).font(theme::semibold(13.0)).color(accent));
                }
                None => {
                    ui.label(
                        RichText::new(tr!("ext-test-fallback-yt"))
                            .font(theme::semibold(13.0))
                            .color(Color32::from_rgb(235, 175, 75)),
                    );
                }
            }
            if !report.trace.is_empty() {
                ui.add_space(6.0);
                for (idx, step) in report.trace.iter().enumerate() {
                    let prefix = if step.matched { "✓" } else { "·" };
                    let color = if step.matched { accent } else { theme::text_dim() };
                    ui.label(
                        RichText::new(format!(
                            "  {prefix} #{}. {} ({} ms): {}",
                            idx + 1,
                            step.ext_name,
                            step.elapsed_ms,
                            step.outcome
                        ))
                        .font(theme::regular(12.0))
                        .color(color),
                    );
                }
            }
        }
        ui.add_space(6.0);
    });
}

fn render_ext_card(
    app: &mut App,
    ui: &mut Ui,
    ext_mgr: &crate::ext::ExtManager,
    snap: &ExtSnapshot,
    mode: &SourceMode,
    accent: Color32,
) {
    let is_pinned = matches!(mode, SourceMode::Pinned { id } if *id == snap.id);
    let bypassed_by_pin = matches!(mode, SourceMode::Pinned { id } if *id != snap.id) || *mode == SourceMode::NativeOnly;
    let active_in_flow = snap.enabled && !bypassed_by_pin;
    let expanded = app.ext_ui.expanded.contains(&snap.id);

    let mut pin_switch: Option<(SourceMode, bool)> = None;
    settings_card(ui, |ui| {
        ui.add_space(6.0);
        // Header Row: Rank + Title + Status + Controls
        ui.horizontal(|ui| {
            let rank_label = format!("#{}", snap.rank);
            draw_badge_pill(
                ui,
                &rank_label,
                if active_in_flow { accent } else { theme::text_dim() },
                active_in_flow,
            );
            ui.add_space(6.0);
            ui.vertical(|ui| {
                ui.horizontal(|ui| {
                    ui.label(
                        RichText::new(&snap.name)
                            .font(theme::semibold(15.0))
                            .color(if snap.enabled { theme::text() } else { theme::text_dim() }),
                    );
                    if !snap.version.is_empty() {
                        ui.label(RichText::new(format!("v{}", snap.version)).font(theme::regular(12.0)).color(theme::text_dim()));
                    }
                    if is_pinned {
                        draw_badge_pill(ui, tr!("ext-pinned-badge"), accent, true);
                    } else if snap.in_cooldown {
                        draw_badge_pill(ui, tr!("ext-cooldown-badge"), Color32::from_rgb(235, 165, 65), true);
                    } else if snap.auth_state.in_flight {
                        draw_badge_pill(ui, tr!("ext-auth-running"), Color32::from_rgb(240, 175, 70), true);
                    } else if snap.auth_state.needs_auth.is_some() {
                        draw_badge_pill(ui, tr!("ext-auth-needed"), Color32::from_rgb(240, 110, 90), true);
                    }
                    if let Some(ms) = snap.ema_ms {
                        let txt = match snap.success_rate {
                            Some(rate) => format!("~{ms} ms · {}%", (rate * 100.0).round() as u32),
                            None => format!("~{ms} ms"),
                        };
                        draw_badge_pill(ui, &txt, theme::text_dim(), false);
                    }
                });
                let byline = if snap.author.is_empty() {
                    snap.id.clone()
                } else {
                    format!("{} • {}", snap.author, snap.id)
                };
                ui.label(RichText::new(byline).font(theme::regular(12.0)).color(theme::text_dim()));
            });

            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let mut on = snap.enabled;
                if toggle(ui, &mut on, &snap.name).changed() {
                    ext_mgr.set_enabled(&snap.id, on);
                    app.backend.clear_ext_prefetch();
                }
                ui.add_space(4.0);

                // Move down
                let can_down = snap.rank < snap.total;
                if vector_icon_button(ui, ARROW_DOWN_SVG, tr!("ext-move-down"), can_down, false, accent).clicked() {
                    ext_mgr.move_priority(&snap.id, 1);
                    app.backend.clear_ext_prefetch();
                }
                // Move up
                let can_up = snap.rank > 1;
                if vector_icon_button(ui, ARROW_UP_SVG, tr!("ext-move-up"), can_up, false, accent).clicked() {
                    ext_mgr.move_priority(&snap.id, -1);
                    app.backend.clear_ext_prefetch();
                }
                // Pin / Auto cascade toggle
                let pin_tip = if is_pinned { tr!("ext-unpin") } else { tr!("ext-pin") };
                if widgets::icon_button(ui, if is_pinned { icon::PIN } else { icon::PIN_OFF }, 15.0, pin_tip, is_pinned).clicked() {
                    let next_mode = if is_pinned {
                        SourceMode::Auto
                    } else {
                        SourceMode::Pinned { id: snap.id.clone() }
                    };
                    pin_switch = Some((next_mode, !is_pinned && !snap.enabled));
                }
                // Auth / Connect quick trigger (opens WebView2 popup)
                if let Some(btn_key) = &snap.auth_button_key {
                    let highlight = snap.auth_state.needs_auth.is_some();
                    if vector_pill_button(ui, KEY_SVG, tr!("ext-auth-btn"), highlight, accent).clicked() {
                        if !snap.enabled {
                            ext_mgr.set_enabled(&snap.id, true);
                        }
                        ext_mgr.click_button(&snap.id, btn_key);
                    }
                }
            });
        });

        // Description + Live Status + Expand/Settings button
        if !snap.description.trim().is_empty() {
            ui.add_space(4.0);
            ui.label(RichText::new(snap.description.trim()).font(theme::regular(12.5)).color(theme::text_dim()));
        }

        ui.add_space(4.0);
        ui.horizontal(|ui| {
            let role_text = if !snap.enabled {
                tr!("ext-role-off").to_owned()
            } else if *mode == SourceMode::NativeOnly {
                tr!("ext-role-native-bypass").to_owned()
            } else if is_pinned {
                tr!("ext-role-pinned").to_owned()
            } else if bypassed_by_pin {
                tr!("ext-role-bypassed-by-pin").to_owned()
            } else {
                tr!("ext-role-auto", rank = snap.rank, total = snap.total)
            };
            ui.label(RichText::new(role_text).font(theme::regular(12.0)).color(if active_in_flow { accent } else { theme::text_dim() }));

            if !snap.status_text.is_empty() {
                ui.label(RichText::new("•").color(theme::text_dim()));
                ui.label(RichText::new(&snap.status_text).font(theme::regular(12.0)).color(theme::text()));
            } else if let Some(need) = &snap.auth_state.needs_auth {
                ui.label(RichText::new("•").color(theme::text_dim()));
                ui.label(RichText::new(need).font(theme::regular(12.0)).color(Color32::from_rgb(240, 120, 95)));
            }

            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if app.ext_ui.confirm_remove.as_deref() == Some(&snap.id) {
                    if pill(ui, tr!("settings-clear"), None, true).clicked() {
                        let _ = ext_mgr.remove_extension(&snap.id);
                        app.ext_ui.confirm_remove = None;
                    }
                    if pill(ui, tr!("ui-cancel"), None, false).clicked() {
                        app.ext_ui.confirm_remove = None;
                    }
                } else if widgets::icon_button(ui, icon::TRASH_2, 14.0, tr!("ext-remove"), false).clicked() {
                    app.ext_ui.confirm_remove = Some(snap.id.clone());
                }

                if !snap.settings_defs.is_empty() {
                    let lbl = if expanded {
                        tr!("ext-hide-settings")
                    } else {
                        tr!("ext-settings-toggle")
                    };
                    if pill(ui, lbl, Some(if expanded { icon::CHEVRON_UP } else { icon::CHEVRON_DOWN }), false).clicked() {
                        if expanded {
                            app.ext_ui.expanded.remove(&snap.id);
                        } else {
                            app.ext_ui.expanded.insert(snap.id.clone());
                        }
                    }
                }
            });
        });

        if expanded && !snap.settings_defs.is_empty() {
            ui.add_space(6.0);
            divider(ui);
            render_ext_settings_list(app, ui, ext_mgr, snap);
        }
        ui.add_space(4.0);
    });
    if let Some((next_mode, need_enable)) = pin_switch {
        if need_enable {
            ext_mgr.set_enabled(&snap.id, true);
        }
        app.hot_switch_stream_mode(next_mode);
    }
}

fn render_ext_settings_list(
    app: &mut App,
    ui: &mut Ui,
    ext_mgr: &crate::ext::ExtManager,
    snap: &ExtSnapshot,
) {
    for (idx, def) in snap.settings_defs.iter().enumerate() {
        if idx > 0 {
            divider(ui);
        }
        ui.push_id((&snap.id, &def.key), |ui| {
            let val = snap.settings_vals.get(&def.key).or(def.default.as_ref());
            let desc = def.description.as_deref();
            match def.kind.as_str() {
                "toggle" => {
                    let mut on = val.and_then(|v| v.as_bool()).unwrap_or(false);
                    setting_row(ui, &def.label, desc, |ui| {
                        if toggle(ui, &mut on, &def.label).changed() {
                            ext_mgr.set_setting(&snap.id, &def.key, serde_json::Value::Bool(on));
                            app.backend.clear_ext_prefetch();
                        }
                    });
                }
                "choice" => {
                    let cur = val
                        .and_then(|v| v.as_str())
                        .map(str::to_owned)
                        .or_else(|| def.options.first().cloned())
                        .unwrap_or_default();
                    let mut picked = None;
                    setting_row_wide(ui, &def.label, desc, 210.0, |ui| {
                        let btn = dropdown_button(ui, &cur, 200.0, &def.label);
                        widgets::menu_popup(&btn).show(|ui| {
                            widgets::menu_body(ui, 220.0);
                            for opt in &def.options {
                                if option_row(ui, opt, *opt == cur).clicked() {
                                    picked = Some(opt.clone());
                                    ui.close();
                                }
                            }
                        });
                    });
                    if let Some(p) = picked {
                        ext_mgr.set_setting(&snap.id, &def.key, serde_json::Value::String(p));
                        app.backend.clear_ext_prefetch();
                    }
                }
                "button" => {
                    setting_row_wide(ui, &def.label, desc, 180.0, |ui| {
                        if pill(ui, &def.label, None, false).clicked() {
                            if !snap.enabled {
                                ext_mgr.set_enabled(&snap.id, true);
                            }
                            ext_mgr.click_button(&snap.id, &def.key);
                        }
                    });
                }
                _ => {
                    // text / secret / number
                    let saved_str = val
                        .and_then(|v| {
                            v.as_str()
                                .map(str::to_owned)
                                .or_else(|| (!v.is_null()).then(|| v.to_string()))
                        })
                        .unwrap_or_default();
                    let draft_key = (snap.id.clone(), def.key.clone());
                    let entry = app.ext_ui.drafts.entry(draft_key.clone()).or_insert_with(|| saved_str.clone());
                    let dirty = *entry != saved_str;
                    let is_secret = def.kind == "secret";
                    let revealed = app.ext_ui.reveal_secrets.contains(&draft_key);

                    ui.add_space(6.0);
                    ui.label(RichText::new(&def.label).font(theme::semibold(13.5)).color(theme::text()));
                    if let Some(d) = desc {
                        ui.label(RichText::new(d).font(theme::regular(12.0)).color(theme::text_dim()));
                    }
                    ui.add_space(4.0);
                    let mut submit = false;
                    ui.horizontal(|ui| {
                        let w = (ui.available_width() - if is_secret { 150.0 } else { 90.0 }).max(180.0);
                        let edit = egui::TextEdit::singleline(entry)
                            .password(is_secret && !revealed)
                            .desired_width(w)
                            .hint_text(def.key.as_str());
                        let resp = ui.add(edit);
                        if resp.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) {
                            submit = true;
                        }
                        if is_secret && pill(ui, if revealed { tr!("ext-hide") } else { tr!("ext-show") }, None, false).clicked() {
                            if revealed {
                                app.ext_ui.reveal_secrets.remove(&draft_key);
                            } else {
                                app.ext_ui.reveal_secrets.insert(draft_key.clone());
                            }
                        }
                        if pill(ui, if dirty { tr!("settings-save") } else { tr!("settings-saved") }, None, dirty).clicked() {
                            submit = true;
                        }
                    });
                    if submit {
                        let v = entry.clone();
                        ext_mgr.set_setting(&snap.id, &def.key, serde_json::Value::String(v));
                    }
                    ui.add_space(6.0);
                }
            }
        });
    }
}

fn render_logs_card(app: &mut App, ui: &mut Ui, ext_mgr: &crate::ext::ExtManager) {
    let logs = ext_mgr.global_logs();
    settings_card(ui, |ui| {
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            ui.label(
                RichText::new(tr!("ext-log-entries", count = logs.len()))
                    .font(theme::regular(12.5))
                    .color(theme::text_dim()),
            );
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if pill(ui, tr!("ext-clear-logs"), Some(icon::TRASH_2), false).clicked() {
                    ext_mgr.clear_global_logs();
                }
                if pill(ui, tr!("ext-copy-logs"), Some(icon::COPY), false).clicked() {
                    let dump: String = logs
                        .iter()
                        .map(|e| format!("[{}] {}: {}", e.timestamp, e.ext_name, e.message))
                        .collect::<Vec<_>>()
                        .join("\n");
                    ui.ctx().copy_text(dump);
                    app.toast(tr!("ext-logs-copied"));
                }
                if pill(
                    ui,
                    if app.ext_ui.show_logs { tr!("ext-hide") } else { tr!("ext-show") },
                    None,
                    false,
                )
                .clicked()
                {
                    app.ext_ui.show_logs = !app.ext_ui.show_logs;
                }
            });
        });

        if app.ext_ui.show_logs {
            ui.add_space(6.0);
            divider(ui);
            egui::ScrollArea::vertical()
                .id_salt("ext-activity-logs")
                .max_height(220.0)
                .stick_to_bottom(true)
                .show(ui, |ui| {
                    if logs.is_empty() {
                        ui.label(RichText::new(tr!("ext-logs-empty")).font(theme::regular(12.0)).color(theme::text_dim()));
                    } else {
                        for entry in &logs {
                            ui.label(
                                RichText::new(format!("[{}] {} — {}", entry.timestamp, entry.ext_name, entry.message))
                                    .font(theme::regular(12.0))
                                    .color(theme::text_dim()),
                            );
                        }
                    }
                });
        }
        ui.add_space(4.0);
    });
}

fn render_store(
    app: &mut App,
    ui: &mut Ui,
    ext_mgr: &std::sync::Arc<crate::ext::ExtManager>,
    snaps: &[ExtSnapshot],
    accent: Color32,
) {
    let (repos, entries) = ext_mgr.store_snapshot();

    settings_card(ui, |ui| {
        ui.add_space(6.0);
        ui.label(
            RichText::new(tr!("ext-store-add-label"))
                .font(theme::semibold(14.0))
                .color(theme::text()),
        );
        widgets::note(ui, tr!("ext-store-add-hint"), theme::regular(12.5), theme::text_dim());
        ui.add_space(8.0);
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 210.0).max(160.0);
            let edit = ui.add_sized(
                vec2(w, 30.0),
                egui::TextEdit::singleline(&mut app.ext_ui.store_repo_input)
                    .hint_text("https://github.com/owner/repo, gitlab.com/..., codeberg.org/..."),
            );
            let submit = edit.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
            let busy = app.ext_ui.store_loading;
            let can_add = !app.ext_ui.store_repo_input.trim().is_empty() && !busy;
            ui.add_enabled_ui(can_add, |ui| {
                if pill(ui, tr!("ext-store-add-btn"), Some(icon::LIST_PLUS), true).clicked() || (submit && can_add) {
                    let url = app.ext_ui.store_repo_input.trim().to_owned();
                    app.ext_ui.store_loading = true;
                    app.ext_ui.store_error = None;
                    app.backend.request(Req::StoreAddRepo(url));
                    app.ext_ui.store_repo_input.clear();
                }
            });
            ui.add_enabled_ui(!repos.is_empty() && !busy, |ui| {
                if pill(ui, crate::tr!("nav-refresh"), None, false).clicked() {
                    app.ext_ui.store_loading = true;
                    app.ext_ui.store_error = None;
                    app.backend.request(Req::StoreRefreshAll);
                }
            });
        });
        if app.ext_ui.store_loading {
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                widgets::loader(ui);
                ui.add_space(6.0);
                ui.label(RichText::new(tr!("ext-store-fetching")).font(theme::regular(12.0)).color(theme::text_dim()));
            });
        }
        if let Some(err) = &app.ext_ui.store_error {
            ui.add_space(6.0);
            ui.label(RichText::new(err).font(theme::regular(12.5)).color(theme::RED));
        }

        let visible_repos: Vec<_> = repos
            .iter()
            .filter(|r| !r.hidden && !crate::ext::store::is_builtin_repo(&r.url))
            .collect();
        if !visible_repos.is_empty() {
            divider(ui);
            ui.add_space(4.0);
            ui.horizontal_wrapped(|ui| {
                for r in visible_repos {
                    ui.horizontal(|ui| {
                        draw_badge_pill(ui, &format!("{}: {} ({})", r.host_kind.label(), r.label, r.entry_count), theme::text_dim(), false);
                        if widgets::icon_button(ui, icon::X, 13.0, tr!("ext-remove"), false).clicked() {
                            ext_mgr.remove_store_repo(&r.url);
                        }
                    });
                }
            });
        }
        ui.add_space(6.0);
    });

    ui.add_space(12.0);
    section_label(
        ui,
        tr!("ext-store-catalog"),
        Some(&tr!("ext-store-count", count = entries.len())),
    );

    if entries.is_empty() {
        settings_card(ui, |ui| {
            ui.add_space(12.0);
            ui.label(RichText::new(tr!("ext-store-empty")).font(theme::regular(13.0)).color(theme::text_dim()));
            ui.add_space(12.0);
        });
        return;
    }

    for entry in &entries {
        ui.add_space(8.0);
        render_store_entry_card(app, ui, entry, snaps, accent);
    }
    ui.add_space(20.0);
}

fn render_store_entry_card(
    app: &mut App,
    ui: &mut Ui,
    entry: &StoreEntry,
    snaps: &[ExtSnapshot],
    accent: Color32,
) {
    let installed = snaps.iter().find(|s| s.id == entry.id);
    let busy_id = app.ext_ui.store_installing_id.as_deref() == Some(entry.id.as_str());

    settings_card(ui, |ui| {
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            let source_badge = if crate::ext::store::is_builtin_repo(&entry.repo_url) {
                tr!("ext-store-builtin")
            } else {
                entry.repo_kind.label()
            };
            draw_badge_pill(ui, source_badge, accent, true);
            ui.add_space(6.0);
            ui.vertical(|ui| {
                ui.horizontal(|ui| {
                    ui.label(RichText::new(&entry.name).font(theme::semibold(15.0)).color(theme::text()));
                    if !entry.version.is_empty() {
                        ui.label(RichText::new(format!("v{}", entry.version)).font(theme::regular(12.0)).color(theme::text_dim()));
                    }
                    if let Some(inst) = installed {
                        draw_badge_pill(
                            ui,
                            &format!("{} v{}", tr!("ext-store-installed-badge"), inst.version),
                            Color32::from_rgb(72, 188, 120),
                            true,
                        );
                    }
                });
                let byline = if entry.author.is_empty() {
                    entry.id.clone()
                } else {
                    format!("{} • {}", entry.author, entry.id)
                };
                ui.label(RichText::new(byline).font(theme::regular(12.0)).color(theme::text_dim()));
            });

            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let btn_label = if busy_id {
                    tr!("ext-store-installing").to_owned()
                } else if let Some(inst) = installed {
                    if inst.version != entry.version && !entry.version.is_empty() {
                        tr!("ext-store-update").to_owned()
                    } else {
                        tr!("ext-store-reinstall").to_owned()
                    }
                } else {
                    tr!("ext-store-download").to_owned()
                };
                ui.add_enabled_ui(!busy_id, |ui| {
                    if pill(ui, &btn_label, Some(icon::DOWNLOAD), installed.is_none()).clicked() {
                        app.ext_ui.store_installing_id = Some(entry.id.clone());
                        app.ext_ui.store_error = None;
                        app.backend.request(Req::StoreInstall(entry.clone()));
                    }
                });
            });
        });

        if !entry.description.is_empty() {
            ui.add_space(4.0);
            widgets::note(ui, &entry.description, theme::regular(12.5), theme::text_dim());
        }
        if !entry.provides.is_empty() {
            ui.add_space(4.0);
            ui.horizontal_wrapped(|ui| {
                for p in &entry.provides {
                    draw_badge_pill(ui, p, theme::text_dim(), false);
                }
            });
        }
        ui.add_space(6.0);
    });
}

fn source_chip_badge(app: &App) -> Option<(Vec<crate::ext::ExtSnapshot>, Option<crate::stream::StreamSourceInfo>, SourceMode, String, bool, bool)> {
    let snaps = app.backend.ext().snapshots();
    let info = app.audio.status.stream_info(app.generation);
    let mode = app.backend.ext().source_mode();
    let is_lossless = info.as_ref().is_some_and(|i| i.lossless);
    let is_hq_ext = info.as_ref().is_some_and(|i| !i.lossless && i.ext_id.is_some());
    let any_needs_auth = snaps.iter().any(|s| s.enabled && s.auth_state.needs_auth.is_some());

    let chip_text = match &info {
        Some(i) if i.lossless => {
            let depth = i.bit_depth.map_or(String::new(), |b| format!(" {b}b"));
            let path_tag = if app.bit_perfect { "BP" } else if app.audio.status.is_mixing() { "MIX" } else { "DSP" };
            format!("{}{depth} · {path_tag}", i.codec)
        }
        Some(i) if i.ext_id.is_some() => match i.bitrate_kbps {
            Some(kbps) => format!("{} {kbps}k", i.codec),
            None => format!("EXT·{}", i.codec),
        },
        Some(_) => match &mode {
            SourceMode::Pinned { .. } => "PIN·YT".into(),
            _ => "YT".into(),
        },
        None => match &mode {
            SourceMode::Auto => "AUTO".into(),
            SourceMode::Pinned { .. } => "PIN".into(),
            SourceMode::NativeOnly => "YT".into(),
        },
    };
    let _ = is_hq_ext;
    Some((snaps, info, mode, chip_text, is_lossless, any_needs_auth))
}

/// Exact horizontal width reserved in the player bar for `source_chip`, including spacing.
pub fn source_chip_reserve(app: &App, ui: &Ui) -> f32 {
    let Some((_, _, _, chip_text, _, _)) = source_chip_badge(app) else {
        return 0.0;
    };
    let text_w = ui.painter().layout_no_wrap(chip_text, theme::semibold(11.0), Color32::WHITE).size().x;
    (text_w + 18.0).max(42.0) + 10.0
}

/// Compact clickable audio-source chip placed cleanly in the Player Bar.
pub fn source_chip(app: &mut App, ui: &mut Ui, center_y: f32, right_x: f32) -> Option<f32> {
    let (snaps, info, mode, chip_text, is_lossless, any_needs_auth) = source_chip_badge(app)?;
    let accent = app.accent_color();
    let is_hq_ext = info.as_ref().is_some_and(|i| !i.lossless && i.ext_id.is_some());

    let font = theme::semibold(11.0);
    let text_w = ui.painter().layout_no_wrap(chip_text.clone(), font.clone(), Color32::WHITE).size().x;
    let w = (text_w + 18.0).max(42.0);
    let rect = Rect::from_center_size(pos2(right_x - w / 2.0 - 4.0, center_y), vec2(w, 24.0));
    let resp = named(ui.interact(rect, ui.scope_id().with("ext-source-chip"), Sense::click()), tr!("settings-extensions"))
        .on_hover_cursor(egui::CursorIcon::PointingHand);
    let open = egui::Popup::is_id_open(ui.ctx(), egui::Popup::default_response_id(&resp));
    let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered() || open, 0.12);

    let gold = Color32::from_rgb(240, 185, 85);
    let bg = if is_lossless {
        theme::with_alpha(accent, 0.18 + 0.10 * h)
    } else if is_hq_ext {
        theme::with_alpha(gold, 0.14 + 0.10 * h)
    } else {
        theme::glass(0.08 + 0.08 * h)
    };
    let fg = if is_lossless {
        accent
    } else if is_hq_ext {
        gold
    } else if any_needs_auth {
        Color32::from_rgb(240, 120, 90)
    } else {
        theme::text_dim()
    };
    ui.painter().rect_filled(rect, 12.0, bg);
    if is_lossless || is_hq_ext || any_needs_auth {
        ui.painter().rect_stroke(rect, 12.0, egui::Stroke::new(1.0, theme::with_alpha(fg, 0.45)), egui::StrokeKind::Inside);
    }
    ui.painter().text(rect.center(), Align2::CENTER_CENTER, &chip_text, font, fg);

    let tip = match &info {
        Some(i) => {
            let path_desc = if app.bit_perfect {
                "Bit-Perfect output"
            } else if app.audio.status.is_mixing() {
                "AutoMix DSP active"
            } else {
                "DSP active"
            };
            let base = format!(
                "{}{}{} • {} ({path_desc})",
                i.codec,
                i.bitrate_kbps.map_or(String::new(), |k| format!(" {k} kbps")),
                i.sample_rate.map_or(String::new(), |r| format!(" {:.1} kHz", r as f64 / 1000.0)),
                i.provider.as_deref().unwrap_or(&i.source_label)
            );
            if !i.lossless && i.ext_id.is_none() && matches!(mode, SourceMode::Pinned { .. }) {
                format!("{base} (Pinned fallback)")
            } else {
                base
            }
        }
        None => tr!("settings-extensions").to_owned(),
    };
    let resp = resp.on_hover_text(tip);

    widgets::menu_popup(&resp)
        .align(egui::RectAlign::TOP_END)
        .align_alternatives(&[egui::RectAlign::BOTTOM_END])
        .show(|ui| {
            widgets::menu_body(ui, 260.0);
            let ext_mgr = app.backend.ext().clone();
            if option_row(ui, &tr!("ext-mode-auto-short"), mode == SourceMode::Auto).clicked() {
                app.hot_switch_stream_mode(SourceMode::Auto);
                ui.close();
            }
            widgets::menu_divider(ui);
            if let Some(s) = snaps.iter().find(|s| s.id == crate::ext::NCT) {
                let pinned = matches!(&mode, SourceMode::Pinned { id } if *id == s.id);
                let label = s.name.clone();
                if option_row(ui, &label, pinned).clicked() {
                    if !s.enabled {
                        ext_mgr.set_enabled(&s.id, true);
                    }
                    app.hot_switch_stream_mode(SourceMode::Pinned { id: s.id.clone() });
                    ui.close();
                }
            }
            for spec in crate::ext::native_lossless::BUILTIN_SOURCES {
                let pinned = matches!(&mode, SourceMode::Pinned { id } if id == spec.id);
                if option_row(ui, spec.short_label, pinned).clicked() {
                    app.hot_switch_stream_mode(SourceMode::Pinned { id: spec.id.to_owned() });
                    ui.close();
                }
            }
            if snaps.iter().any(|s| s.id != crate::ext::NCT) {
                widgets::menu_divider(ui);
                for s in snaps.iter().filter(|s| s.id != crate::ext::NCT) {
                    let pinned = matches!(&mode, SourceMode::Pinned { id } if *id == s.id);
                    let label = format!("#{} {}", s.rank, s.name);
                    if option_row(ui, &label, pinned).clicked() {
                        if !s.enabled {
                            ext_mgr.set_enabled(&s.id, true);
                        }
                        app.hot_switch_stream_mode(SourceMode::Pinned { id: s.id.clone() });
                        ui.close();
                    }
                }
            }
            widgets::menu_divider(ui);
            if option_row(ui, tr!("ext-mode-native"), mode == SourceMode::NativeOnly).clicked() {
                app.hot_switch_stream_mode(SourceMode::NativeOnly);
                ui.close();
            }
            if let Some(track) = app.playing_track().cloned() {
                widgets::menu_divider(ui);
                if option_row(ui, tr!("ext-stream-info-open"), false).clicked() {
                    app.actions.push(super::Action::SongInfo(track));
                    ui.close();
                }
            } else {
                widgets::menu_divider(ui);
            }
            if option_row(ui, tr!("settings-extensions"), false).clicked() {
                app.settings_tab = pages::SettingsTab::Extensions;
                app.settings_open = true;
                app.settings_page = true;
                ui.close();
            }
        });

    Some(rect.left() - 6.0)
}

fn draw_badge_pill(ui: &mut Ui, label: &str, color: Color32, filled: bool) {
    let font = theme::semibold(11.5);
    let text_w = ui.painter().layout_no_wrap(label.to_owned(), font.clone(), color).size().x;
    let (rect, _) = ui.allocate_exact_size(vec2(text_w + 16.0, 22.0), Sense::hover());
    ui.painter().rect_filled(
        rect,
        11.0,
        if filled { theme::with_alpha(color, 0.16) } else { theme::glass(0.06) },
    );
    ui.painter().rect_stroke(
        rect,
        11.0,
        egui::Stroke::new(1.0, theme::with_alpha(color, if filled { 0.45 } else { 0.18 })),
        egui::StrokeKind::Inside,
    );
    ui.painter().text(rect.center(), Align2::CENTER_CENTER, label, font, color);
}

fn vector_icon_button(
    ui: &mut Ui,
    svg: &'static str,
    tip: &str,
    enabled: bool,
    active: bool,
    accent: Color32,
) -> egui::Response {
    let (rect, mut resp) = ui.allocate_exact_size(vec2(30.0, 30.0), if enabled { Sense::click() } else { Sense::hover() });
    if enabled {
        resp = named(resp, tip).on_hover_text(tip).on_hover_cursor(egui::CursorIcon::PointingHand);
    } else {
        resp = resp.on_hover_text(tip);
    }
    let h = if enabled { theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.12) } else { 0.0 };
    if active || h > 0.0 {
        ui.painter().rect_filled(
            rect,
            15.0,
            if active { theme::with_alpha(accent, 0.20) } else { theme::glass(0.08 * h) },
        );
    }
    let color = if !enabled {
        theme::with_alpha(theme::text_dim(), 0.35)
    } else if active {
        accent
    } else {
        theme::lerp_color(theme::text_dim(), theme::text(), h)
    };
    vector::lucide(ui, svg, rect.center(), 15.0, color);
    resp
}

fn vector_pill_button(
    ui: &mut Ui,
    svg: &'static str,
    label: &str,
    highlight: bool,
    accent: Color32,
) -> egui::Response {
    let font = theme::semibold(13.0);
    let text_w = ui.painter().layout_no_wrap(label.to_owned(), font.clone(), theme::text()).size().x;
    let w = text_w + 38.0;
    let (rect, resp) = ui.allocate_exact_size(vec2(w, 32.0), Sense::click());
    let resp = named(resp, label).on_hover_cursor(egui::CursorIcon::PointingHand);
    let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.12);
    let fill = if highlight {
        theme::with_alpha(accent, 0.22 + 0.10 * h)
    } else {
        theme::glass(0.09 + 0.06 * h)
    };
    let fg = if highlight { accent } else { theme::text() };
    ui.painter().rect_filled(rect, 16.0, fill);
    if highlight {
        ui.painter().rect_stroke(rect, 16.0, egui::Stroke::new(1.0, theme::with_alpha(accent, 0.5)), egui::StrokeKind::Inside);
    }
    vector::lucide(ui, svg, pos2(rect.left() + 16.0, rect.center().y), 14.0, fg);
    ui.painter().text(pos2(rect.left() + 28.0, rect.center().y), Align2::LEFT_CENTER, label, font, fg);
    resp
}

fn start_pick_extension(app: &mut App, folder: bool, ctx: egui::Context) {
    let (tx, rx) = crossbeam_channel::bounded(1);
    app.ext_ui.install_rx = Some(rx);
    app.ext_ui.install_error = None;
    let title = if folder {
        tr!("ext-install-folder").to_owned()
    } else {
        tr!("ext-install-zip").to_owned()
    };
    std::thread::spawn(move || {
        let dialog = rfd::FileDialog::new().set_title(title);
        let picked = if folder {
            dialog.pick_folder()
        } else {
            dialog.add_filter("Extension Archive", &["zip"]).pick_file()
        };
        if let Some(p) = picked {
            let _ = tx.send(p);
            ctx.request_repaint();
        }
    });
}

fn poll_installer(app: &mut App, _ui: &mut Ui) {
    let picked = app
        .ext_ui
        .install_rx
        .as_ref()
        .and_then(|rx| rx.try_recv().ok());
    if let Some(path) = picked {
        app.ext_ui.install_rx = None;
        match app.backend.ext().install_path(&path) {
            Ok(id) => {
                app.ext_ui.install_error = None;
                app.ext_ui.expanded.insert(id.clone());
                app.backend.clear_ext_prefetch();
                app.toast(tr!("ext-installed-ok", id = id.as_str()));
            }
            Err(e) => {
                app.ext_ui.install_error = Some(format!("{e:#}"));
            }
        }
    }
}

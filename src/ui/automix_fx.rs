//! Apple Music iOS 26-style AutoMix visual effects:
//! - Liquid-Glass "Mixing" capsule with animated iridescent border sweep & interlocking glyph
//! - Dual-artwork crossfade morph + pulsing luminous halo
//! - Iridescent shimmer wave along the playback progress bar
//! - Player Bar quick AutoMix toggle / live "Mixing" indicator

use std::f32::consts::{FRAC_PI_2, PI, TAU};

use egui::{Align2, Color32, CornerRadius, Pos2, Rect, Sense, Stroke, StrokeKind, Ui, pos2, vec2};

use super::App;
use super::widgets::{self, named};
use crate::model::Thumb;
use crate::theme;

#[derive(Clone)]
pub struct AutoMixVisual {
    pub prev_thumbs: Vec<Thumb>,
    pub prev_accent: Color32,
    pub started_at: f64,
}

/// Returns active mix progress `0.0..1.0` strictly from the live audio engine
/// (never from a UI fallback timer).
pub fn active_progress(app: &App, _now: f64) -> Option<f32> {
    if app.bit_perfect || !app.audio.status.is_mixing() {
        return None;
    }
    app.audio.status.mix_progress()
}

pub fn mixed_accent(app: &App, progress: Option<f32>) -> Color32 {
    let next = app.accent_color();
    match (progress, app.automix_visual.as_ref()) {
        (Some(p), Some(v)) => theme::lerp_color(v.prev_accent, next, p),
        _ => next,
    }
}

/// Iridescent shimmer palette color parameterized by spatial phase `u` and time `t`.
fn iridescent_color(prev: Color32, next: Color32, u: f32, t: f32) -> Color32 {
    let wave = 0.5 + 0.5 * ((u * TAU) - t * 2.8).sin();
    let pearl = Color32::from_rgb(235, 245, 255);
    let prism = Color32::from_rgb(175, 215, 255);
    let mix_base = theme::lerp_color(prev, next, (u + 0.5 * (t * 0.7).sin()).fract().abs());
    let highlight = theme::lerp_color(prism, pearl, wave);
    theme::lerp_color(mix_base, highlight, 0.35 + 0.45 * wave)
}

/// Interlocking dual-circle + infinity wave AutoMix glyph.
pub fn paint_automix_icon(painter: &egui::Painter, center: Pos2, size: f32, color: Color32, phase: f32) {
    let r = size * 0.27;
    let dx = size * (0.18 + 0.03 * phase.sin());
    let stroke_w = (size * 0.11).clamp(1.3, 2.2);
    let c_left = pos2(center.x - dx, center.y);
    let c_right = pos2(center.x + dx, center.y);
    painter.circle_stroke(c_left, r, Stroke::new(stroke_w, color));
    painter.circle_stroke(c_right, r, Stroke::new(stroke_w, theme::with_alpha(color, 0.85)));
    let bridge = [
        pos2(center.x - dx * 0.65, center.y + r * 0.35 * (phase * 1.4).cos()),
        pos2(center.x, center.y - r * 0.35 * (phase * 1.4).sin()),
        pos2(center.x + dx * 0.65, center.y - r * 0.35 * (phase * 1.4).cos()),
    ];
    painter.line_segment([bridge[0], bridge[1]], Stroke::new(stroke_w, color));
    painter.line_segment([bridge[1], bridge[2]], Stroke::new(stroke_w, color));
}

/// Pulsing luminous halo painted behind artwork during an active AutoMix blend.
pub fn paint_cover_halo(
    painter: &egui::Painter,
    art: Rect,
    radius: f32,
    round: bool,
    progress: f32,
    prev_accent: Color32,
    next_accent: Color32,
    now: f64,
) {
    let envelope = (progress * PI).sin().clamp(0.0, 1.0);
    if envelope <= 0.01 {
        return;
    }
    let reduced = theme::anim_off();
    let t = if reduced { 0.0 } else { now as f32 };
    let glow_c = theme::lerp_color(prev_accent, next_accent, progress);
    let shimmer_c = iridescent_color(prev_accent, next_accent, progress, t);
    for (i, expand, alpha_scale) in [(0, 26.0, 0.22), (1, 14.0, 0.34), (2, 5.0, 0.48)] {
        let pulse = if reduced { 1.0 } else { 1.0 + 0.025 * (t * 3.1 + i as f32).sin() };
        let rect = art.expand(expand * envelope * pulse);
        let c = theme::with_alpha(if i == 2 { shimmer_c } else { glow_c }, envelope * alpha_scale);
        if round {
            painter.circle_stroke(rect.center(), rect.width() / 2.0, Stroke::new(6.0, c));
        } else {
            painter.rect_stroke(
                rect,
                CornerRadius::same((radius + expand * 0.45).min(255.0) as u8),
                Stroke::new(5.0, c),
                StrokeKind::Outside,
            );
        }
    }
}

/// Smoothly dissolves outgoing album cover (`prev_thumbs`) over incoming cover + liquid sheen sweep.
#[allow(clippy::too_many_arguments)]
pub fn paint_cover_morph_overlay(
    ui: &mut Ui,
    art: Rect,
    radius: f32,
    cr: CornerRadius,
    round: bool,
    px: u32,
    progress: f32,
    prev_thumbs: &[Thumb],
    prev_accent: Color32,
    next_accent: Color32,
    now: f64,
) {
    let p = progress.clamp(0.0, 1.0);
    let reduced = theme::anim_off();
    let fade_out = (p * FRAC_PI_2).cos().max(0.0).powf(1.35);
    let t = if reduced { 0.0 } else { now as f32 };

    if fade_out > 0.01 && !prev_thumbs.is_empty() {
        let ease = theme::ease_out(p);
        let shrink = if reduced { 0.0 } else { art.width() * 0.032 * ease };
        let drift_x = if reduced { 0.0 } else { -14.0 * ease };
        let out_rect = art.shrink(shrink).translate(vec2(drift_x, 0.0));
        if round {
            widgets::paint_disc(
                ui,
                out_rect.center(),
                out_rect.width() / 2.0,
                prev_thumbs,
                0.0,
                theme::with_alpha(Color32::WHITE, fade_out),
                px,
            );
        } else {
            ui.scope(|ui| {
                ui.multiply_opacity(fade_out);
                widgets::paint_cover_px(ui, out_rect, prev_thumbs, radius, 1.0, px);
            });
        }
    }

    if !reduced {
        // Translucent liquid-glass sheen ribbon sweeping across artwork while mixing.
        let sweep = ((t * 0.55) + p * 1.1).fract();
        let band_x = art.left() - art.width() * 0.35 + sweep * (art.width() * 1.7);
        let band_w = (art.width() * 0.38).max(40.0);
        let sheen = Rect::from_min_max(pos2(band_x - band_w * 0.5, art.top()), pos2(band_x + band_w * 0.5, art.bottom()))
            .intersect(art);
        if sheen.width() > 2.0 {
            let alpha = 0.14 * (p * PI).sin();
            let sheen_c = theme::with_alpha(iridescent_color(prev_accent, next_accent, sweep, t), alpha);
            let painter = ui.painter_at(art);
            if round {
                painter.circle_filled(art.center(), art.width() / 2.0, theme::with_alpha(sheen_c, alpha * 0.45));
            } else {
                painter.rect_filled(sheen, cr, sheen_c);
            }
        }
    }
}

/// Apple Music Liquid-Glass "Mixing" capsule placed centered below the scrubber between timestamps.
#[allow(clippy::too_many_arguments)]
pub fn paint_mixing_pill(
    ui: &Ui,
    center_x: f32,
    center_y: f32,
    progress: f32,
    prev_accent: Color32,
    next_accent: Color32,
    bpm: Option<f32>,
    now: f64,
) {
    let reduced = theme::anim_off();
    let t = if reduced { 0.0 } else { now as f32 };
    let envelope = (progress * PI).sin().clamp(0.25, 1.0);
    let label = match bpm {
        Some(b) => format!("Mixing · {:.0} BPM", b),
        None => "Mixing".to_owned(),
    };
    let font = theme::semibold(11.5);
    let text_w = ui.painter().layout_no_wrap(label.clone(), font.clone(), Color32::WHITE).size().x;
    let w = text_w + 42.0;
    let h = 24.0;
    let rect = Rect::from_center_size(pos2(center_x, center_y), vec2(w, h));
    let cr = CornerRadius::same(12);
    let p = ui.painter();

    // Soft ambient backdrop halo behind capsule
    p.rect_filled(
        rect.expand(2.5),
        CornerRadius::same(14),
        theme::with_alpha(theme::lerp_color(prev_accent, next_accent, progress), 0.18 * envelope),
    );
    // Frosted dark glass core
    p.rect_filled(rect, cr, Color32::from_rgba_unmultiplied(16, 18, 26, 212));
    // Specular liquid top reflection
    let top_glaze = Rect::from_min_max(rect.min, pos2(rect.right(), rect.center().y));
    p.rect_filled(top_glaze, CornerRadius { nw: 12, ne: 12, sw: 3, se: 3 }, Color32::from_rgba_unmultiplied(255, 255, 255, 24));

    // Iridescent animated capsule rim
    let rim_base = iridescent_color(prev_accent, next_accent, progress, t);
    let rim_hi = iridescent_color(next_accent, prev_accent, (progress + 0.35).fract(), t + 0.9);
    p.rect_stroke(rect, cr, Stroke::new(1.15, theme::with_alpha(rim_base, 0.88)), StrokeKind::Inside);
    p.rect_stroke(rect.shrink(1.0), CornerRadius::same(11), Stroke::new(0.75, theme::with_alpha(rim_hi, 0.45)), StrokeKind::Inside);

    // Animated interlocking AutoMix icon
    paint_automix_icon(p, pos2(rect.left() + 15.0, rect.center().y), 13.5, Color32::WHITE, t * 2.4);

    // "Mixing" text
    p.text(
        pos2(rect.left() + 28.0, rect.center().y),
        Align2::LEFT_CENTER,
        label,
        font,
        Color32::WHITE,
    );

    // Micro liquid progress bar inside capsule footer
    let track = Rect::from_min_max(
        pos2(rect.left() + 12.0, rect.bottom() - 3.0),
        pos2(rect.right() - 12.0, rect.bottom() - 1.5),
    );
    p.rect_filled(track, 1.0, Color32::from_rgba_unmultiplied(255, 255, 255, 36));
    let fill_w = (track.width() * progress.clamp(0.03, 1.0)).max(2.0);
    let fill = Rect::from_min_size(track.min, vec2(fill_w, track.height()));
    p.rect_filled(fill, 1.0, rim_base);
}

/// Returns `(source_and_output_label, is_lossless)` distinguishing source fidelity from DSP vs Bit-Perfect output.
pub fn scrubber_quality_label(app: &App) -> Option<(String, bool)> {
    let info = app.audio.status.stream_info(app.generation)?;
    let output_tag = if app.bit_perfect {
        "Bit-Perfect"
    } else if app.audio.status.is_mixing() {
        "AutoMix DSP"
    } else {
        "DSP"
    };
    let text = if info.lossless {
        match info.bit_depth {
            Some(b) => format!("{} {b}b · {output_tag}", info.codec),
            None => format!("{} · {output_tag}", info.codec),
        }
    } else if app.bit_perfect {
        format!("{} · Bit-Perfect", info.codec)
    } else {
        info.codec
    };
    Some((text, info.lossless))
}

/// Renders either the Liquid-Glass "Mixing" badge (ONLY while genuinely mixing) or the quiet
/// source quality badge centered between timestamps directly beneath a scrubber.
pub fn paint_scrubber_center_slot(app: &App, ui: &Ui, center_x: f32, center_y: f32, now: f64) {
    if let Some(p) = active_progress(app, now) {
        let prev_c = app.automix_visual.as_ref().map_or(app.accent_color(), |v| v.prev_accent);
        let next_c = app.accent_color();
        paint_mixing_pill(ui, center_x, center_y, p, prev_c, next_c, app.audio.status.mix_bpm(), now);
        return;
    }
    if let Some((label, is_lossless)) = scrubber_quality_label(app) {
        let font = theme::semibold(10.5);
        let c = if is_lossless { theme::with_alpha(app.accent_color(), 0.92) } else { theme::with_alpha(Color32::WHITE, 0.72) };
        let w = ui.painter().layout_no_wrap(label.clone(), font.clone(), c).size().x + 16.0;
        let pill = Rect::from_center_size(pos2(center_x, center_y), vec2(w, 18.0));
        ui.painter().rect_filled(pill, 9.0, Color32::from_rgba_unmultiplied(18, 20, 26, 130));
        ui.painter().text(pill.center(), Align2::CENTER_CENTER, label, font, c);
    }
}

/// Paints an animated iridescent wave overlay along the seek/progress line during AutoMix.
pub fn paint_progress_shimmer(
    painter: &egui::Painter,
    line: Rect,
    radius: f32,
    progress: f32,
    prev_accent: Color32,
    next_accent: Color32,
    now: f64,
) {
    let reduced = theme::anim_off();
    let t = if reduced { 0.0 } else { now as f32 };
    let envelope = (progress * PI).sin().clamp(0.2, 1.0);
    let segs = 10usize;
    let seg_w = line.width() / segs as f32;
    for i in 0..segs {
        let u = (i as f32 + 0.5) / segs as f32;
        let x0 = line.left() + i as f32 * seg_w;
        let seg = Rect::from_min_size(pos2(x0, line.top()), vec2((seg_w + 0.5).min(line.right() - x0), line.height()));
        let col = iridescent_color(prev_accent, next_accent, u, t * 1.4);
        painter.rect_filled(seg, radius, theme::with_alpha(col, 0.72 * envelope));
    }
    if !reduced {
        let pulse_x = line.left() + ((t * 0.45).fract()) * line.width();
        let glint = Rect::from_center_size(pos2(pulse_x, line.center().y), vec2(28.0, line.height() + 2.0)).intersect(line.expand(1.0));
        if glint.width() > 1.0 {
            painter.rect_filled(glint, radius, Color32::from_rgba_unmultiplied(255, 255, 255, (140.0 * envelope) as u8));
        }
    }
}

pub fn automix_bar_reserve(app: &App, ui: &Ui, now: f64) -> f32 {
    if app.bit_perfect {
        return 0.0;
    }
    if active_progress(app, now).is_some() {
        let text_w = ui.painter().layout_no_wrap("Mixing".into(), theme::semibold(11.0), Color32::WHITE).size().x;
        return text_w + 34.0 + 8.0;
    }
    34.0
}

/// Player Bar button for AutoMix: compact toggle when idle, live "Mixing" glass pill while active.
pub fn automix_bar_button(app: &mut App, ui: &mut Ui, cy: f32, rx: f32, now: f64) -> f32 {
    if app.bit_perfect {
        return rx;
    }
    let mix_p = active_progress(app, now);
    let mixing = mix_p.is_some();
    let font = theme::semibold(11.0);
    let text = if mixing { "Mixing" } else { "" };
    let w = if mixing {
        let text_w = ui.painter().layout_no_wrap(text.into(), font.clone(), Color32::WHITE).size().x;
        text_w + 32.0
    } else {
        26.0
    };
    let rect = Rect::from_center_size(pos2(rx - w / 2.0 - 4.0, cy), vec2(w, 24.0));
    let resp = named(
        ui.interact(rect, ui.scope_id().with("automix-bar-btn"), Sense::click()),
        crate::tr!("settings-automix"),
    )
    .on_hover_cursor(egui::CursorIcon::PointingHand);
    let h = theme::anim_bool(ui.ctx(), resp.id.with("h"), resp.hovered(), 0.12);
    let accent = mixed_accent(app, mix_p);

    if let Some(p) = mix_p {
        let t = if theme::anim_off() { 0.0 } else { now as f32 };
        let prev_c = app.automix_visual.as_ref().map_or(accent, |v| v.prev_accent);
        let rim = iridescent_color(prev_c, app.accent_color(), p, t);
        ui.painter().rect_filled(rect, 12.0, theme::with_alpha(rim, 0.24 + 0.08 * h));
        ui.painter().rect_stroke(rect, 12.0, Stroke::new(1.1, theme::with_alpha(rim, 0.80)), StrokeKind::Inside);
        paint_automix_icon(ui.painter(), pos2(rect.left() + 13.0, rect.center().y), 13.0, Color32::WHITE, t * 2.4);
        ui.painter().text(pos2(rect.left() + 24.0, rect.center().y), Align2::LEFT_CENTER, text, font, Color32::WHITE);
        if !theme::anim_off() {
            super::pace::repaint_after(ui.ctx(), std::time::Duration::from_millis(16));
        }
    } else {
        let on = app.transition_mode == crate::mix::TransitionMode::AutoMix;
        let bg = if on {
            theme::with_alpha(accent, 0.16 + 0.08 * h)
        } else {
            theme::glass(0.06 + 0.08 * h)
        };
        let fg = if on { accent } else { theme::text_dim() };
        ui.painter().rect_filled(rect, 12.0, bg);
        if on {
            ui.painter().rect_stroke(rect, 12.0, Stroke::new(1.0, theme::with_alpha(fg, 0.42)), StrokeKind::Inside);
        }
        paint_automix_icon(ui.painter(), rect.center(), 14.0, fg, 0.0);
    }

    let tip = if mixing {
        "Apple Music AutoMix · Đang trộn nhạc"
    } else if app.transition_mode == crate::mix::TransitionMode::AutoMix {
        "AutoMix: Bật (nhấn để tắt)"
    } else {
        "AutoMix: Tắt (nhấn để bật)"
    };
    if resp.on_hover_text(tip).clicked() {
        let next = if app.transition_mode == crate::mix::TransitionMode::AutoMix {
            crate::mix::TransitionMode::Off
        } else {
            crate::mix::TransitionMode::AutoMix
        };
        app.set_transition_mode(next);
    }
    rect.left() - 6.0
}

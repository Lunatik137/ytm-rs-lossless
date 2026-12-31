//! Native keyless lossless & HQ audio resolver (Windows/macOS/Linux parity with Mobile).
//!
//! Queries 5 keyless sources concurrently (`Qobuz Hi-Res` via Arcod, `Monochrome FLAC`,
//! `NetEase`, `QQ Music Direct`, and `JioSaavn Direct` with DES-ECB URL decryption),
//! normalizes Vietnamese diacritics + featured artists, verifies `fLaC` STREAMINFO headers,
//! and ranks 24-bit Hi-Res > 16-bit FLAC > 320 kbps HQ.

use std::collections::HashSet;
use std::time::{Duration, Instant};

use base64::Engine as _;
use serde_json::{Value, json};
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

use super::{ExtTrackInput, ResolveTraceStep, ResolvedExtStream, parse_flac_streaminfo};

const VISIONOS_UA: &str =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15";
const PER_SOURCE_TIMEOUT: Duration = Duration::from_millis(4500);
const PINNED_SOURCE_TIMEOUT: Duration = Duration::from_millis(8000);
static QOBUZ_RETRY_AT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn qobuz_rate_limited() -> bool {
    QOBUZ_RETRY_AT.load(std::sync::atomic::Ordering::Relaxed) > crate::unix_secs()
}

fn record_qobuz_rate_limit(response: &reqwest::Response) {
    if response.status() != reqwest::StatusCode::TOO_MANY_REQUESTS {
        return;
    }
    let seconds = response.headers().get(reqwest::header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.trim().parse::<u64>().ok())
        .unwrap_or(60)
        .max(1);
    QOBUZ_RETRY_AT.fetch_max(crate::unix_secs().saturating_add(seconds), std::sync::atomic::Ordering::Relaxed);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BuiltinSourceSpec {
    pub id: &'static str,
    pub label: &'static str,
    pub short_label: &'static str,
    pub tier_priority: u8,
}

pub const BUILTIN_SOURCES: &[BuiltinSourceSpec] = &[
    BuiltinSourceSpec {
        id: "builtin.qobuz",
        label: "Qobuz Hi-Res (24-bit FLAC)",
        short_label: "Qobuz Hi-Res",
        tier_priority: 5,
    },
    BuiltinSourceSpec {
        id: "builtin.monochrome",
        label: "Monochrome FLAC (Tidal)",
        short_label: "Monochrome FLAC",
        tier_priority: 4,
    },
    BuiltinSourceSpec {
        id: "builtin.netease",
        label: "NetEase (FLAC / 320k)",
        short_label: "NetEase",
        tier_priority: 3,
    },
    BuiltinSourceSpec {
        id: "builtin.qqmusic",
        label: "QQ Music (FLAC / 320k)",
        short_label: "QQ Music",
        tier_priority: 2,
    },
    BuiltinSourceSpec {
        id: "builtin.jiosaavn",
        label: "JioSaavn Direct (AAC 320k)",
        short_label: "JioSaavn Direct",
        tier_priority: 1,
    },
];

pub fn find_builtin_source(id: &str) -> Option<&'static BuiltinSourceSpec> {
    BUILTIN_SOURCES.iter().find(|s| s.id == id)
}

pub fn is_builtin_source(id: &str) -> bool {
    find_builtin_source(id).is_some()
}

pub fn builtin_source_label(id: &str) -> Option<&'static str> {
    find_builtin_source(id).map(|s| s.label)
}

pub async fn resolve_builtin_pinned(
    http: &reqwest::Client,
    track: &ExtTrackInput,
    source_id: &str,
    allow_lossy: bool,
) -> (Option<ResolvedExtStream>, ResolveTraceStep) {
    let spec = match find_builtin_source(source_id) {
        Some(s) => s,
        None => {
            return (
                None,
                ResolveTraceStep {
                    ext_id: source_id.to_owned(),
                    ext_name: source_id.to_owned(),
                    elapsed_ms: 0,
                    outcome: "unknown built-in source".into(),
                    matched: false,
                },
            );
        }
    };
    probe_single_source(http, track, spec, allow_lossy, PINNED_SOURCE_TIMEOUT).await
}

pub async fn resolve_builtin_auto(
    http: &reqwest::Client,
    track: &ExtTrackInput,
    exclude_ids: &[String],
    allow_lossy: bool,
) -> (
    Option<ResolvedExtStream>,
    Option<ResolvedExtStream>,
    Vec<ResolveTraceStep>,
) {
    let enabled_specs: Vec<&'static BuiltinSourceSpec> = BUILTIN_SOURCES
        .iter()
        .filter(|spec| !exclude_ids.iter().any(|ex| ex == spec.id))
        .filter(|spec| allow_lossy || spec.id != "builtin.jiosaavn")
        .collect();

    if enabled_specs.is_empty() {
        return (None, None, Vec::new());
    }

    let mut handles: Vec<(
        &'static BuiltinSourceSpec,
        tokio::task::JoinHandle<(Option<ResolvedExtStream>, ResolveTraceStep)>,
    )> = Vec::with_capacity(enabled_specs.len());

    for &spec in &enabled_specs {
        let http_c = http.clone();
        let track_c = track.clone();
        let h = tokio::spawn(async move {
            probe_single_source(&http_c, &track_c, spec, allow_lossy, PER_SOURCE_TIMEOUT).await
        });
        handles.push((spec, h));
    }

    let mut lossless_cands: Vec<ResolvedExtStream> = Vec::new();
    let mut hq_cands: Vec<ResolvedExtStream> = Vec::new();
    let mut trace: Vec<ResolveTraceStep> = Vec::new();

    // 1. Qobuz Hi-Res fast path: if verified 24-bit FLAC arrives first, return immediately.
    let mut qobuz_idx = handles.iter().position(|(s, _)| s.id == "builtin.qobuz");
    if let Some(idx) = qobuz_idx.take() {
        let (spec, handle) = handles.remove(idx);
        let qres = await_handle_with_timeout(spec, handle, Duration::from_millis(4700)).await;
        let is_24bit = qres
            .0
            .as_ref()
            .is_some_and(|s| s.lossless && s.bit_depth.unwrap_or(16) >= 24);
        trace.push(qres.1);
        if let Some(stream) = qres.0 {
            if is_24bit {
                for (_, h) in handles {
                    h.abort();
                }
                mark_winning_step(&mut trace, &stream.ext_id);
                return (Some(stream), None, trace);
            }
            if stream.lossless {
                lossless_cands.push(stream);
            } else {
                hq_cands.push(stream);
            }
        }
    }

    // 2. Collect lossless sources (Monochrome, NetEase, QQ Music) before deciding winner.
    let mut remaining_handles = Vec::new();
    let mut lossless_handles = Vec::new();
    for (spec, h) in handles {
        if spec.id == "builtin.jiosaavn" {
            remaining_handles.push((spec, h));
        } else {
            lossless_handles.push((spec, h));
        }
    }

    let lossless_futs = lossless_handles
        .into_iter()
        .map(|(spec, h)| await_handle_with_timeout(spec, h, Duration::from_millis(4200)));
    for (stream_opt, step) in futures_util::future::join_all(lossless_futs).await {
        trace.push(step);
        if let Some(stream) = stream_opt {
            if stream.lossless {
                lossless_cands.push(stream);
            } else {
                hq_cands.push(stream);
            }
        }
    }

    if let Some(best_lossless) = pick_best_lossless(lossless_cands) {
        for (_, h) in remaining_handles {
            h.abort();
        }
        mark_winning_step(&mut trace, &best_lossless.ext_id);
        return (Some(best_lossless), None, trace);
    }

    // 3. No lossless stream matched -> collect JioSaavn HQ (and return highest-bitrate HQ if enabled).
    if allow_lossy && !remaining_handles.is_empty() {
        let hq_futs = remaining_handles
            .into_iter()
            .map(|(spec, h)| await_handle_with_timeout(spec, h, Duration::from_millis(3800)));
        for (stream_opt, step) in futures_util::future::join_all(hq_futs).await {
            trace.push(step);
            if let Some(stream) = stream_opt {
                hq_cands.push(stream);
            }
        }
    } else {
        for (_, h) in remaining_handles {
            h.abort();
        }
    }

    let best_hq = if allow_lossy {
        pick_best_hq(hq_cands)
    } else {
        None
    };
    if let Some(ref hq) = best_hq {
        mark_winning_step(&mut trace, &hq.ext_id);
    }

    (None, best_hq, trace)
}

async fn await_handle_with_timeout(
    spec: &'static BuiltinSourceSpec,
    mut handle: tokio::task::JoinHandle<(Option<ResolvedExtStream>, ResolveTraceStep)>,
    budget: Duration,
) -> (Option<ResolvedExtStream>, ResolveTraceStep) {
    let t0 = Instant::now();
    tokio::select! {
        res = &mut handle => {
            match res {
                Ok(pair) => pair,
                Err(e) => (
                    None,
                    ResolveTraceStep {
                        ext_id: spec.id.to_owned(),
                        ext_name: spec.label.to_owned(),
                        elapsed_ms: t0.elapsed().as_millis() as u64,
                        outcome: format!("task panicked: {e}"),
                        matched: false,
                    },
                ),
            }
        }
        _ = tokio::time::sleep(budget) => {
            handle.abort();
            (
                None,
                ResolveTraceStep {
                    ext_id: spec.id.to_owned(),
                    ext_name: spec.label.to_owned(),
                    elapsed_ms: t0.elapsed().as_millis() as u64,
                    outcome: "timeout".into(),
                    matched: false,
                },
            )
        }
    }
}

fn mark_winning_step(trace: &mut [ResolveTraceStep], ext_id: &str) {
    if let Some(step) = trace.iter_mut().rev().find(|s| s.ext_id == ext_id) {
        step.matched = true;
    }
}

fn pick_best_lossless(cands: Vec<ResolvedExtStream>) -> Option<ResolvedExtStream> {
    cands.into_iter().max_by_key(|s| {
        let hi_res_tier = u8::from(s.bit_depth.unwrap_or(16) >= 24);
        let bits = s.bit_depth.unwrap_or(16);
        let sr = s.sample_rate.unwrap_or(44_100);
        let tier = find_builtin_source(&s.ext_id).map_or(0, |sp| sp.tier_priority);
        (hi_res_tier, bits, sr, tier)
    })
}

fn pick_best_hq(cands: Vec<ResolvedExtStream>) -> Option<ResolvedExtStream> {
    cands
        .into_iter()
        .filter(|s| s.bitrate_kbps.unwrap_or(0) >= 256)
        .max_by_key(|s| {
            let kbps = s.bitrate_kbps.unwrap_or(0);
            let codec_prio: u8 = match s.codec.as_str() {
                "AAC" | "M4A" => 2,
                "MP3" => 1,
                _ => 0,
            };
            let tier = find_builtin_source(&s.ext_id).map_or(0, |sp| sp.tier_priority);
            (kbps, codec_prio, tier)
        })
}

async fn probe_single_source(
    http: &reqwest::Client,
    track: &ExtTrackInput,
    spec: &'static BuiltinSourceSpec,
    allow_lossy: bool,
    timeout: Duration,
) -> (Option<ResolvedExtStream>, ResolveTraceStep) {
    let t0 = Instant::now();
    let res = tokio::time::timeout(timeout, async {
        match spec.id {
            "builtin.qobuz" => try_qobuz_hires(http, track).await,
            "builtin.monochrome" => try_monochrome_flac(http, track).await,
            "builtin.netease" => try_netease(http, track, allow_lossy).await,
            "builtin.qqmusic" => try_qqmusic(http, track, allow_lossy).await,
            "builtin.jiosaavn" if allow_lossy => try_jiosaavn(http, track).await,
            _ => None,
        }
    })
    .await;

    let elapsed_ms = t0.elapsed().as_millis() as u64;
    match res {
        Ok(Some(stream)) => {
            let outcome = if stream.lossless {
                format!(
                    "FLAC verified ({}{}) via {} in {}ms",
                    stream
                        .bit_depth
                        .map_or(String::new(), |b| format!("{b}-bit")),
                    stream
                        .sample_rate
                        .map_or(String::new(), |r| format!(" / {:.1} kHz", r as f64 / 1000.0)),
                    stream.provider,
                    elapsed_ms
                )
            } else {
                format!(
                    "HQ fallback ({} / {} kbps) via {} in {}ms",
                    stream.codec,
                    stream.bitrate_kbps.unwrap_or(320),
                    stream.provider,
                    elapsed_ms
                )
            };
            (
                Some(stream),
                ResolveTraceStep {
                    ext_id: spec.id.to_owned(),
                    ext_name: spec.label.to_owned(),
                    elapsed_ms,
                    outcome,
                    matched: false,
                },
            )
        }
        Ok(None) => (
            None,
            ResolveTraceStep {
                ext_id: spec.id.to_owned(),
                ext_name: spec.label.to_owned(),
                elapsed_ms,
                outcome: if spec.id == "builtin.qobuz" && qobuz_rate_limited() {
                    "rate-limited (HTTP 429)"
                } else {
                    "no matching stream"
                }.into(),
                matched: false,
            },
        ),
        Err(_) => (
            None,
            ResolveTraceStep {
                ext_id: spec.id.to_owned(),
                ext_name: spec.label.to_owned(),
                elapsed_ms,
                outcome: "timeout".into(),
                matched: false,
            },
        ),
    }
}

async fn try_qobuz_hires(http: &reqwest::Client, track: &ExtTrackInput) -> Option<ResolvedExtStream> {
    if qobuz_rate_limited() {
        return None;
    }
    let mut queries = Vec::new();
    if let Some(isrc) = track.isrc.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        queries.push(isrc.to_owned());
    }
    for q in build_queries(track).into_iter().take(3) {
        if !queries.iter().any(|existing| existing == &q) {
            queries.push(q);
        }
    }
    if queries.is_empty() {
        return None;
    }

    #[derive(Clone)]
    struct QobuzCand {
        id: String,
        score: f64,
        dur_sec: u64,
        bits: u32,
        rate_hz: u32,
    }

    let mut ranked_all: Vec<QobuzCand> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    for q in queries {
        let search_url = format!("https://arcod.xyz/api/search?q={}&limit=20", enc(&q));
        let Ok(resp) = http
            .get(&search_url)
            .header(reqwest::header::USER_AGENT, VISIONOS_UA)
            .header(reqwest::header::ACCEPT, "application/json")
            .timeout(Duration::from_millis(2800))
            .send()
            .await
        else {
            continue;
        };
        record_qobuz_rate_limit(&resp);
        if qobuz_rate_limited() {
            return None;
        }
        if !resp.status().is_success() {
            continue;
        }
        let Ok(root) = resp.json::<Value>().await else {
            continue;
        };
        let Some(items) = root
            .pointer("/data/tracks/items")
            .and_then(|v| v.as_array())
        else {
            continue;
        };

        for obj in items {
            let Some(raw_id) = json_str(obj.get("id")) else {
                continue;
            };
            let id = raw_id.strip_prefix("tidal:").unwrap_or(&raw_id).trim().to_owned();
            if id.is_empty() || !seen_ids.insert(id.clone()) {
                continue;
            }
            let base_title = json_str(obj.get("title")).unwrap_or_default();
            let full_title = match json_str(obj.get("version")) {
                Some(v) if !v.is_empty() => format!("{base_title} ({v})"),
                _ => base_title,
            };
            let artist = json_str(obj.pointer("/performer/name"))
                .or_else(|| json_str(obj.pointer("/artist/name")))
                .or_else(|| json_str(obj.get("artist")))
                .or_else(|| json_str(obj.pointer("/composer/name")))
                .unwrap_or_default();
            let dur = normalize_duration_sec(json_u64(obj.get("duration")).unwrap_or(0));
            let cand_isrc = json_str(obj.get("isrc"));
            let sc = score_match(track, &full_title, &artist, dur, cand_isrc.as_deref());
            if sc >= 0.56 {
                let cat_bits = json_u64(obj.get("maximum_bit_depth"))
                    .and_then(|b| u32::try_from(b).ok())
                    .unwrap_or(16);
                let rate_khz = obj
                    .get("maximum_sampling_rate")
                    .and_then(|v| v.as_f64().or_else(|| v.as_str()?.parse().ok()))
                    .unwrap_or(44.1);
                let rate_hz = if rate_khz < 1000.0 {
                    (rate_khz * 1000.0).round() as u32
                } else {
                    rate_khz.round() as u32
                };
                let bonus = if cat_bits >= 24 { 0.05 } else { 0.0 };
                ranked_all.push(QobuzCand {
                    id,
                    score: sc + bonus,
                    dur_sec: dur,
                    bits: cat_bits,
                    rate_hz,
                });
            }
        }
        if ranked_all.iter().any(|c| c.score >= 0.90) {
            break;
        }
    }

    ranked_all.sort_by(|a, b| b.score.total_cmp(&a.score));
    for cand in ranked_all.into_iter().take(3) {
        for q_tier in ["27", "7", "6"] {
            let stream_url = format!(
                "https://arcod.xyz/api/player/stream/{}?quality={q_tier}",
                cand.id
            );
            let Ok(resp) = http
                .get(&stream_url)
                .header(reqwest::header::USER_AGENT, VISIONOS_UA)
                .header(reqwest::header::ACCEPT, "application/json")
                .timeout(Duration::from_millis(2800))
                .send()
                .await
            else {
                continue;
            };
            record_qobuz_rate_limit(&resp);
            if qobuz_rate_limited() {
                return None;
            }
            if !resp.status().is_success() {
                continue;
            }
            let Ok(root) = resp.json::<Value>().await else {
                continue;
            };
            let data = root.get("data").filter(|v| v.is_object()).unwrap_or(&root);
            if json_bool(data.get("sample")) == Some(true)
                || json_bool(data.get("preview")) == Some(true)
                || json_bool(data.get("encrypted")) == Some(true)
            {
                continue;
            }
            let Some(cdn_url) = json_str(data.get("url"))
                .or_else(|| json_str(data.get("streamUrl")))
                .or_else(|| json_str(data.get("downloadUrl")))
            else {
                continue;
            };
            if !cdn_url.starts_with("https://") || cdn_url.to_ascii_lowercase().contains(".mpd") {
                continue;
            }
            let eff_dur = if cand.dur_sec > 0 {
                cand.dur_sec
            } else {
                track.duration_ms.unwrap_or(0) / 1000
            };
            if let Some(stream) = probe_flac_header(
                http,
                &cdn_url,
                cand.bits,
                cand.rate_hz,
                eff_dur,
                "builtin.qobuz",
                "Qobuz Hi-Res",
                "Qobuz Hi-Res",
            )
            .await
            {
                return Some(stream);
            }
        }
    }
    None
}

async fn try_monochrome_flac(
    http: &reqwest::Client,
    track: &ExtTrackInput,
) -> Option<ResolvedExtStream> {
    let queries = build_queries(track);
    if queries.is_empty() {
        return None;
    }

    for base in ["https://apiv2.monochrome.st/default", "https://tracks.monochrome.st"] {
        let mut seen_ids: HashSet<String> = HashSet::new();
        let mut ranked: Vec<(String, f64, u64)> = Vec::new();

        for q in queries.iter().take(2) {
            let search_url = format!("{base}/search/tracks?q={}&limit=12", enc(q));
            let Ok(resp) = http
                .get(&search_url)
                .header(reqwest::header::USER_AGENT, VISIONOS_UA)
                .header(reqwest::header::ACCEPT, "application/json")
                .timeout(Duration::from_millis(2500))
                .send()
                .await
            else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(el) = resp.json::<Value>().await else {
                continue;
            };
            let arr = if let Some(obj) = el.as_object() {
                obj.get("tracks")
                    .or_else(|| obj.get("items"))
                    .or_else(|| obj.get("data"))
                    .or_else(|| obj.get("results"))
                    .and_then(|v| v.as_array())
            } else {
                el.as_array()
            };
            let Some(items) = arr else {
                continue;
            };

            for obj in items {
                if json_bool(obj.get("playable")) == Some(false) {
                    continue;
                }
                let Some(id) = json_str(obj.get("id"))
                    .or_else(|| json_str(obj.get("trackId")))
                    .or_else(|| json_str(obj.get("track_id")))
                else {
                    continue;
                };
                if id.is_empty() || !seen_ids.insert(id.clone()) {
                    continue;
                }
                let title = json_str(obj.get("title")).unwrap_or_default();
                let artist = json_str(obj.get("artist"))
                    .or_else(|| json_str(obj.pointer("/artists/0/name")))
                    .or_else(|| {
                        obj.get("artistNames")
                            .and_then(|v| v.as_array())
                            .map(|a| {
                                a.iter()
                                    .filter_map(|x| x.as_str())
                                    .collect::<Vec<_>>()
                                    .join(", ")
                            })
                    })
                    .or_else(|| json_str(obj.get("artistName")))
                    .unwrap_or_default();
                let dur = normalize_duration_sec(
                    json_u64(obj.get("duration"))
                        .or_else(|| json_u64(obj.get("duration_sec")))
                        .unwrap_or(0),
                );
                let cand_isrc = json_str(obj.get("isrc"));
                let sc = score_match(track, &title, &artist, dur, cand_isrc.as_deref());
                if sc >= 0.54 {
                    ranked.push((id, sc, dur));
                }
            }
            if ranked.iter().any(|(_, s, _)| *s >= 0.90) {
                break;
            }
        }

        ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
        for (id, _, dur_sec) in ranked.into_iter().take(2) {
            let track_url = format!("{base}/track/{id}");
            let eff_dur = if dur_sec > 0 {
                dur_sec
            } else {
                track.duration_ms.unwrap_or(0) / 1000
            };
            if let Some(direct) = probe_flac_header(
                http,
                &track_url,
                16,
                44_100,
                eff_dur,
                "builtin.monochrome",
                "Monochrome FLAC (Tidal)",
                "Monochrome FLAC",
            )
            .await
            {
                return Some(direct);
            }

            if let Ok(resp) = http
                .get(&track_url)
                .header(reqwest::header::USER_AGENT, VISIONOS_UA)
                .header(reqwest::header::ACCEPT, "application/json")
                .timeout(Duration::from_millis(2500))
                .send()
                .await
                && resp.status().is_success()
                && let Ok(root) = resp.json::<Value>().await
            {
                let data = root.get("data").filter(|v| v.is_object()).unwrap_or(&root);
                if let Some(json_url) = json_str(data.get("url"))
                    .or_else(|| json_str(data.get("streamUrl")))
                    .or_else(|| json_str(data.get("downloadUrl")))
                    && json_url.starts_with("http")
                    && let Some(probed) = probe_flac_header(
                        http,
                        &json_url,
                        16,
                        44_100,
                        eff_dur,
                        "builtin.monochrome",
                        "Monochrome FLAC (Tidal)",
                        "Monochrome FLAC",
                    )
                    .await
                {
                    return Some(probed);
                }
            }
        }
    }
    None
}

async fn try_netease(
    http: &reqwest::Client,
    track: &ExtTrackInput,
    allow_lossy: bool,
) -> Option<ResolvedExtStream> {
    let queries = build_queries(track);
    if queries.is_empty() {
        return None;
    }

    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut ranked: Vec<(String, f64, u64)> = Vec::new();

    // 1. Primary fast catalog search: music.163.com cloudsearch
    for q in queries.iter().take(2) {
        let search_url = format!(
            "https://music.163.com/api/cloudsearch/pc?s={}&type=1&limit=10&offset=0",
            enc(q)
        );
        let Ok(resp) = http
            .get(&search_url)
            .header(reqwest::header::USER_AGENT, VISIONOS_UA)
            .header(reqwest::header::REFERER, "https://music.163.com/")
            .header(reqwest::header::ACCEPT, "application/json")
            .timeout(Duration::from_millis(2500))
            .send()
            .await
        else {
            continue;
        };
        if !resp.status().is_success() {
            continue;
        }
        let Ok(root) = resp.json::<Value>().await else {
            continue;
        };
        let Some(songs) = root.pointer("/result/songs").and_then(|v| v.as_array()) else {
            continue;
        };
        for obj in songs {
            let Some(id) = json_str(obj.get("id")) else {
                continue;
            };
            if id.is_empty() || !seen_ids.insert(id.clone()) {
                continue;
            }
            let title = json_str(obj.get("name")).unwrap_or_default();
            let artists = obj
                .get("ar")
                .or_else(|| obj.get("artists"))
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| json_str(x.get("name")))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            let dur = normalize_duration_sec(
                json_u64(obj.get("dt"))
                    .or_else(|| json_u64(obj.get("duration")))
                    .unwrap_or(0),
            );
            let sc = score_match(track, &title, &artists, dur, None);
            if sc >= 0.56 {
                ranked.push((id, sc, dur));
            }
        }
        if ranked.iter().any(|(_, s, _)| *s >= 0.88) {
            break;
        }
    }

    // 2. Fallback catalog search via GDStudio
    if ranked.is_empty() {
        for q in queries.iter().take(2) {
            let search_url = format!(
                "https://music-api.gdstudio.xyz/api.php?types=search&source=netease&name={}&count=8&pages=1",
                enc(q)
            );
            let Ok(resp) = http
                .get(&search_url)
                .header(reqwest::header::USER_AGENT, VISIONOS_UA)
                .timeout(Duration::from_millis(2500))
                .send()
                .await
            else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(Value::Array(items)) = resp.json::<Value>().await else {
                continue;
            };
            for obj in items {
                let Some(id) = json_str(obj.get("id")) else {
                    continue;
                };
                if id.is_empty() || !seen_ids.insert(id.clone()) {
                    continue;
                }
                let title = json_str(obj.get("name")).unwrap_or_default();
                let artists = obj
                    .get("artist")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|x| x.as_str())
                            .collect::<Vec<_>>()
                            .join(", ")
                    })
                    .unwrap_or_default();
                let sc = score_match(track, &title, &artists, 0, None);
                if sc >= 0.56 {
                    ranked.push((id, sc, 0));
                }
            }
            if ranked.iter().any(|(_, s, _)| *s >= 0.88) {
                break;
            }
        }
    }

    ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
    let br_tiers: &[u32] = if allow_lossy { &[999, 320] } else { &[999] };

    let mut lossy_fallback = None;
    for &br in br_tiers {
        for (best_id, _, cand_dur) in ranked.iter().take(2) {
            let dur_sec = if *cand_dur > 0 {
                *cand_dur
            } else {
                track.duration_ms.unwrap_or(0) / 1000
            };
            let url_req = format!(
                "https://music-api.gdstudio.xyz/api.php?types=url&source=netease&id={best_id}&br={br}"
            );
            let Ok(resp) = http
                .get(&url_req)
                .header(reqwest::header::USER_AGENT, VISIONOS_UA)
                .timeout(Duration::from_millis(2500))
                .send()
                .await
            else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(obj) = resp.json::<Value>().await else {
                continue;
            };
            let Some(raw_url) = json_str(obj.get("url")) else {
                continue;
            };
            let cdn_url = upgrade_https(&raw_url);
            if !cdn_url.starts_with("https://") {
                continue;
            }
            let size = json_u64(obj.get("size")).unwrap_or(0);
            let actual_br = json_u64(obj.get("br"))
                .and_then(|b| u32::try_from(b).ok())
                .unwrap_or(br);

            // Guard against 30s VIP preview clips
            if (1..=600_000).contains(&size) {
                continue;
            }
            if dur_sec > 65 && size > 0 && actual_br > 0 {
                let est_sec = (size as f64 * 8.0) / (actual_br as f64 * 1000.0);
                if est_sec < 48.0 {
                    continue;
                }
            }

            let flac_hint = cdn_url.to_ascii_lowercase().contains(".flac") || actual_br >= 740;
            if (br == 999 || flac_hint)
                && let Some(probed) = probe_flac_header(
                    http,
                    &cdn_url,
                    16,
                    44_100,
                    dur_sec,
                    "builtin.netease",
                    "NetEase (FLAC / 320k)",
                    "NetEase FLAC",
                )
                .await
            {
                return Some(probed);
            }
            if !flac_hint && allow_lossy
                && lossy_fallback.as_ref().is_none_or(|s: &ResolvedExtStream| actual_br > s.bitrate_kbps.unwrap_or(0))
                && probe_direct_audio_url(http, &cdn_url).await
            {
                lossy_fallback = Some(ResolvedExtStream {
                    ext_id: "builtin.netease".into(),
                    ext_name: "NetEase (FLAC / 320k)".into(),
                    provider: "NetEase HQ".into(),
                    url: Some(cdn_url),
                    parsed_mpd: None,
                    headers: Vec::new(),
                    codec: "MP3".into(),
                    bit_depth: None,
                    sample_rate: Some(44_100),
                    bitrate_kbps: Some(if actual_br > 0 { actual_br } else { 320 }),
                    duration_ms: (dur_sec > 0).then_some(dur_sec * 1000),
                    expires_in_ms: None,
                    lossless: false,
                });
            }
        }
    }
    lossy_fallback
}

async fn try_qqmusic(
    http: &reqwest::Client,
    track: &ExtTrackInput,
    allow_lossy: bool,
) -> Option<ResolvedExtStream> {
    let queries = build_queries(track);
    let q = queries.first()?;
    let guid = "7890123456";

    let search_body = json!({
        "comm": { "ct": 24, "cv": 0 },
        "req": {
            "module": "music.search.SearchCgiService",
            "method": "DoSearchForQQMusicDesktop",
            "param": {
                "grp": 1,
                "num_per_page": 10,
                "page_num": 1,
                "query": q,
                "search_type": 0
            }
        }
    });

    let resp = http
        .post("https://u.y.qq.com/cgi-bin/musicu.fcg")
        .header(reqwest::header::USER_AGENT, VISIONOS_UA)
        .header(reqwest::header::REFERER, "https://y.qq.com/")
        .header(reqwest::header::ORIGIN, "https://y.qq.com")
        .json(&search_body)
        .timeout(Duration::from_millis(2600))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let root = resp.json::<Value>().await.ok()?;
    let song_list = root
        .pointer("/req/data/body/song/list")
        .and_then(|v| v.as_array())?;

    let mut ranked: Vec<(String, String, u64, f64)> = song_list
        .iter()
        .filter_map(|obj| {
            let mid = json_str(obj.get("mid")).filter(|s| !s.is_empty())?;
            let media_mid = json_str(obj.pointer("/file/media_mid")).unwrap_or_else(|| mid.clone());
            let base_title = json_str(obj.get("title"))
                .or_else(|| json_str(obj.get("name")))
                .unwrap_or_default();
            let full_title = match json_str(obj.get("subtitle")).filter(|s| !s.is_empty()) {
                Some(sub) => format!("{base_title} ({sub})"),
                None => base_title,
            };
            let singers = obj
                .get("singer")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| json_str(x.get("name")))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            let dur = normalize_duration_sec(json_u64(obj.get("interval")).unwrap_or(0));
            let sc = score_match(track, &full_title, &singers, dur, None);
            (sc >= 0.56).then_some((mid, media_mid, dur, sc))
        })
        .collect();
    ranked.sort_by(|a, b| b.3.total_cmp(&a.3));
    let (mid, media_mid, dur_sec, _) = ranked.into_iter().next()?;

    let tiers: &[(&str, &str, bool)] = if allow_lossy {
        &[("F000", ".flac", true), ("M800", ".mp3", false), ("C400", ".m4a", false)]
    } else {
        &[("F000", ".flac", true)]
    };
    let filenames: Vec<String> = tiers
        .iter()
        .map(|(prefix, ext, _)| format!("{prefix}{media_mid}{ext}"))
        .collect();
    let songmids: Vec<&str> = vec![mid.as_str(); filenames.len()];
    let songtypes: Vec<u32> = vec![0; filenames.len()];

    let vkey_body = json!({
        "comm": { "ct": 24, "cv": 0 },
        "req_0": {
            "module": "music.vkey.GetVkey",
            "method": "UrlGetVkey",
            "param": {
                "uin": "0",
                "guid": guid,
                "songmid": songmids,
                "filename": filenames,
                "songtype": songtypes,
                "ctx": 0,
                "loginflag": 1,
                "platform": "20"
            }
        }
    });

    let vresp = http
        .post("https://u.y.qq.com/cgi-bin/musicu.fcg")
        .header(reqwest::header::USER_AGENT, VISIONOS_UA)
        .header(reqwest::header::REFERER, "https://y.qq.com/")
        .header(reqwest::header::ORIGIN, "https://y.qq.com")
        .json(&vkey_body)
        .timeout(Duration::from_millis(2600))
        .send()
        .await
        .ok()?;
    if !vresp.status().is_success() {
        return None;
    }
    let vroot = vresp.json::<Value>().await.ok()?;
    let vdata = vroot.pointer("/req_0/data")?;
    let midurlinfo = vdata.get("midurlinfo").and_then(|v| v.as_array())?;
    let host_base = vdata
        .get("sip")
        .and_then(|v| v.as_array())
        .and_then(|arr| arr.first())
        .and_then(|v| v.as_str())
        .map(|s| upgrade_https(s.trim_end_matches('/')))
        .filter(|s| s.starts_with("https://"))
        .unwrap_or_else(|| "https://isure.stream.qqmusic.qq.com".to_owned());

    for (idx, (_, ext, is_flac_tier)) in tiers.iter().enumerate() {
        let Some(item) = midurlinfo.get(idx) else {
            break;
        };
        let Some(purl) = json_str(item.get("purl")).filter(|s| !s.is_empty()) else {
            continue;
        };
        let low = purl.to_ascii_lowercase();
        if [".mflac", ".mgg", ".mmp4", ".mnac"]
            .iter()
            .any(|bad| low.contains(bad))
        {
            continue;
        }
        let full_url = if low.starts_with("http://") || low.starts_with("https://") {
            upgrade_https(&purl)
        } else {
            format!("{host_base}/{}", purl.trim_start_matches('/'))
        };
        let eff_dur = if dur_sec > 0 {
            dur_sec
        } else {
            track.duration_ms.unwrap_or(0) / 1000
        };
        if *is_flac_tier {
            if let Some(probed) = probe_flac_header(
                http,
                &full_url,
                16,
                44_100,
                eff_dur,
                "builtin.qqmusic",
                "QQ Music (FLAC / 320k)",
                "QQ Music FLAC",
            )
            .await
            {
                return Some(probed);
            }
        } else if allow_lossy && probe_direct_audio_url(http, &full_url).await {
            return Some(ResolvedExtStream {
                ext_id: "builtin.qqmusic".into(),
                ext_name: "QQ Music (FLAC / 320k)".into(),
                provider: "QQ Music HQ".into(),
                url: Some(full_url),
                parsed_mpd: None,
                headers: Vec::new(),
                codec: if *ext == ".m4a" {
                    "AAC".into()
                } else {
                    "MP3".into()
                },
                bit_depth: None,
                sample_rate: Some(44_100),
                bitrate_kbps: Some(if *ext == ".mp3" { 320 } else { 192 }),
                duration_ms: (eff_dur > 0).then_some(eff_dur * 1000),
                expires_in_ms: None,
                lossless: false,
            });
        }
    }
    None
}

async fn try_jiosaavn(http: &reqwest::Client, track: &ExtTrackInput) -> Option<ResolvedExtStream> {
    let queries = build_queries(track);
    if queries.is_empty() {
        return None;
    }

    // 1. Direct JioSaavn API + DES-ECB decrypt
    for q in queries.iter().take(2) {
        let search_url = format!(
            "https://www.jiosaavn.com/api.php?__call=search.getResults&_format=json&_marker=0&api_version=4&ctx=web6dot0&p=1&n=10&q={}",
            enc(q)
        );
        let Ok(resp) = http
            .get(&search_url)
            .header(reqwest::header::USER_AGENT, VISIONOS_UA)
            .header(reqwest::header::ACCEPT, "application/json")
            .timeout(Duration::from_millis(2400))
            .send()
            .await
        else {
            continue;
        };
        if !resp.status().is_success() {
            continue;
        }
        let Ok(root) = resp.json::<Value>().await else {
            continue;
        };
        let Some(items) = root.get("results").and_then(|v| v.as_array()) else {
            continue;
        };

        let mut best: Option<(String, bool, u64, f64)> = None;
        for obj in items {
            let title = json_str(obj.get("title"))
                .or_else(|| json_str(obj.get("song")))
                .unwrap_or_default();
            let more = obj.get("more_info");
            let enc_url = more
                .and_then(|m| json_str(m.get("encrypted_media_url")))
                .or_else(|| json_str(obj.get("encrypted_media_url")))
                .unwrap_or_default();
            if title.is_empty() || enc_url.is_empty() {
                continue;
            }
            let artist = more
                .and_then(|m| m.pointer("/artistMap/primary_artists"))
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| json_str(x.get("name")))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .filter(|s| !s.is_empty())
                .or_else(|| json_str(obj.get("primary_artists")))
                .or_else(|| {
                    json_str(obj.get("subtitle"))
                        .map(|s| s.split(" - ").next().unwrap_or("").trim().to_owned())
                })
                .unwrap_or_default();
            let dur = normalize_duration_sec(
                more.and_then(|m| json_u64(m.get("duration")))
                    .or_else(|| json_u64(obj.get("duration")))
                    .unwrap_or(0),
            );
            let is_320 = more
                .and_then(|m| json_str(m.get("320kbps")))
                .or_else(|| json_str(obj.get("320kbps")))
                .is_some_and(|v| v.eq_ignore_ascii_case("true"));
            let sc = score_match(track, &title, &artist, dur, None);
            if sc >= 0.62 && best.as_ref().is_none_or(|b| sc > b.3) {
                best = Some((enc_url, is_320, dur, sc));
            }
        }

        if let Some((enc_url, is_320, dur_sec, _)) = best
            && let Some(decrypted) = saavn_decrypt_url(&enc_url)
        {
            let mut urls_to_try: Vec<String> = Vec::new();
            if is_320 {
                urls_to_try.push(replace_saavn_bitrate(&decrypted, "_320"));
            }
            urls_to_try.push(replace_saavn_bitrate(&decrypted, "_160"));
            urls_to_try.push(decrypted);
            urls_to_try.dedup();

            for (idx, cand_url) in urls_to_try.into_iter().enumerate() {
                if probe_direct_audio_url(http, &cand_url).await {
                    let kbps = if cand_url.contains("_320.") || (is_320 && idx == 0) {
                        320
                    } else if cand_url.contains("_160.") {
                        160
                    } else {
                        128
                    };
                    let eff_dur = if dur_sec > 0 {
                        dur_sec
                    } else {
                        track.duration_ms.unwrap_or(0) / 1000
                    };
                    return Some(ResolvedExtStream {
                        ext_id: "builtin.jiosaavn".into(),
                        ext_name: "JioSaavn Direct (AAC 320k)".into(),
                        provider: "JioSaavn Direct".into(),
                        url: Some(cand_url),
                        parsed_mpd: None,
                        headers: Vec::new(),
                        codec: "AAC".into(),
                        bit_depth: None,
                        sample_rate: Some(44_100),
                        bitrate_kbps: Some(kbps),
                        duration_ms: (eff_dur > 0).then_some(eff_dur * 1000),
                        expires_in_ms: None,
                        lossless: false,
                    });
                }
            }
        }
    }

    // 2. Fallback via GDStudio JioSaavn mirror
    let q = queries.first()?;
    let gds_search = format!(
        "https://music-api.gdstudio.xyz/api.php?types=search&source=jiosaavn&name={}&count=5&pages=1",
        enc(q)
    );
    let resp = http
        .get(&gds_search)
        .header(reqwest::header::USER_AGENT, VISIONOS_UA)
        .timeout(Duration::from_millis(2400))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let Value::Array(cands) = resp.json::<Value>().await.ok()? else {
        return None;
    };
    let best_id = cands
        .into_iter()
        .filter_map(|obj| {
            let id = json_str(obj.get("id")).filter(|s| !s.is_empty())?;
            let title = json_str(obj.get("name")).unwrap_or_default();
            let artists = obj
                .get("artist")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str())
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            let sc = score_match(track, &title, &artists, 0, None);
            (sc >= 0.62).then_some((id, sc))
        })
        .max_by(|a, b| a.1.total_cmp(&b.1))?
        .0;

    let url_req = format!(
        "https://music-api.gdstudio.xyz/api.php?types=url&source=jiosaavn&id={best_id}&br=320"
    );
    let uresp = http
        .get(&url_req)
        .header(reqwest::header::USER_AGENT, VISIONOS_UA)
        .timeout(Duration::from_millis(2400))
        .send()
        .await
        .ok()?;
    if !uresp.status().is_success() {
        return None;
    }
    let obj = uresp.json::<Value>().await.ok()?;
    let raw_url = json_str(obj.get("url"))?;
    let cdn_url = upgrade_https(&raw_url);
    if !cdn_url.starts_with("https://") {
        return None;
    }
    let size = json_u64(obj.get("size")).unwrap_or(0);
    if (1..=600_000).contains(&size) {
        return None;
    }
    if !probe_direct_audio_url(http, &cdn_url).await {
        return None;
    }
    let eff_dur = track.duration_ms.unwrap_or(0) / 1000;
    Some(ResolvedExtStream {
        ext_id: "builtin.jiosaavn".into(),
        ext_name: "JioSaavn Direct (AAC 320k)".into(),
        provider: "JioSaavn HQ".into(),
        url: Some(cdn_url),
        parsed_mpd: None,
        headers: Vec::new(),
        codec: "AAC".into(),
        bit_depth: None,
        sample_rate: Some(44_100),
        bitrate_kbps: Some(320),
        duration_ms: (eff_dur > 0).then_some(eff_dur * 1000),
        expires_in_ms: None,
        lossless: false,
    })
}

fn replace_saavn_bitrate(url: &str, target: &str) -> String {
    for tag in ["_96.mp4", "_160.mp4", "_96.m4a", "_160.m4a"] {
        if let Some(pos) = url.to_ascii_lowercase().rfind(tag) {
            let ext = &url[pos + tag.len() - 4..];
            let mut out = String::with_capacity(url.len() + 4);
            out.push_str(&url[..pos]);
            out.push_str(target);
            out.push_str(ext);
            return out;
        }
    }
    url.to_owned()
}

#[allow(clippy::too_many_arguments)]
async fn probe_flac_header(
    http: &reqwest::Client,
    url: &str,
    _fallback_bits: u32,
    _fallback_rate: u32,
    dur_sec: u64,
    ext_id: &str,
    ext_name: &str,
    provider: &str,
) -> Option<ResolvedExtStream> {
    let resp = http
        .get(url)
        .header(reqwest::header::RANGE, "bytes=0-63")
        .header(reqwest::header::USER_AGENT, VISIONOS_UA)
        .timeout(Duration::from_millis(2800))
        .send()
        .await
        .ok()?;
    let status = resp.status();
    if !status.is_success() && status.as_u16() != 206 {
        return None;
    }
    let final_url = resp.url().to_string();
    let mut response = resp;
    let mut head = Vec::with_capacity(42);
    while head.len() < 42 {
        let chunk = response.chunk().await.ok()??;
        let n = (42 - head.len()).min(chunk.len());
        head.extend_from_slice(&chunk[..n]);
    }
    let (bits, sr) = parse_flac_streaminfo(&head)?;
    Some(ResolvedExtStream {
        ext_id: ext_id.to_owned(),
        ext_name: ext_name.to_owned(),
        provider: provider.to_owned(),
        url: Some(final_url),
        parsed_mpd: None,
        headers: Vec::new(),
        codec: "FLAC".into(),
        bit_depth: Some(bits),
        sample_rate: Some(sr),
        bitrate_kbps: None,
        duration_ms: (dur_sec > 0).then_some(dur_sec * 1000),
        expires_in_ms: None,
        lossless: true,
    })
}

async fn probe_direct_audio_url(http: &reqwest::Client, url: &str) -> bool {
    let Ok(resp) = http
        .get(url)
        .header(reqwest::header::RANGE, "bytes=0-31")
        .header(reqwest::header::USER_AGENT, VISIONOS_UA)
        .timeout(Duration::from_millis(2400))
        .send()
        .await
    else {
        return false;
    };
    let status = resp.status();
    if !status.is_success() && status.as_u16() != 206 {
        return false;
    }
    let ctype = resp
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or_default()
        .to_ascii_lowercase();
    if ctype.contains("text/html") || ctype.contains("json") {
        return false;
    }
    let Ok(head) = resp.bytes().await else {
        return false;
    };
    !head.is_empty() && !(head.len() >= 5 && head[0] == b'<')
}

pub fn build_queries(track: &ExtTrackInput) -> Vec<String> {
    let bare = strip_featuring(&clean_title(&track.title));
    if bare.is_empty() {
        return Vec::new();
    }
    let main_artist = if !track.artist.trim().is_empty() {
        first_artist(&track.artist)
    } else {
        track
            .artists
            .first()
            .map(|a| first_artist(a))
            .unwrap_or_default()
    };
    let feat_artist = extract_featured_artist(&track.title);

    let mut out: Vec<String> = Vec::new();
    let mut push_unique = |cand: String| {
        let trimmed = cand.trim();
        if !trimmed.is_empty() && !out.iter().any(|x| x == trimmed) {
            out.push(trimmed.to_owned());
        }
    };

    if !main_artist.is_empty() {
        let primary = format!("{bare} {main_artist}");
        push_unique(primary.clone());
        let folded_title = norm(&bare);
        let folded_artist = norm(&main_artist);
        if !folded_title.is_empty() && !folded_artist.is_empty() {
            let folded_query = format!("{folded_title} {folded_artist}");
            if !folded_query.eq_ignore_ascii_case(&primary) {
                push_unique(folded_query);
            }
        }
    }
    if !feat_artist.is_empty() && !feat_artist.eq_ignore_ascii_case(&main_artist) {
        let feat_query = format!("{bare} {feat_artist}");
        push_unique(feat_query.clone());
        let folded_title = norm(&bare);
        let folded_feat = norm(&feat_artist);
        if !folded_title.is_empty() && !folded_feat.is_empty() {
            let folded_feat_q = format!("{folded_title} {folded_feat}");
            if !folded_feat_q.eq_ignore_ascii_case(&feat_query) {
                push_unique(folded_feat_q);
            }
        }
    }
    push_unique(bare.clone());
    let folded_bare = norm(&bare);
    if !folded_bare.is_empty() && !folded_bare.eq_ignore_ascii_case(&bare) {
        push_unique(folded_bare);
    }
    out
}

pub fn score_match(
    target: &ExtTrackInput,
    cand_title: &str,
    cand_artist: &str,
    cand_dur_sec: u64,
    cand_isrc: Option<&str>,
) -> f64 {
    let target_dur = target.duration_ms.unwrap_or(0) / 1000;
    let candidate_dur = normalize_duration_sec(cand_dur_sec);
    let duration_diff = (target_dur > 0 && candidate_dur > 0).then(|| target_dur.abs_diff(candidate_dur));
    if duration_diff.is_some_and(|diff| diff > 10) {
        return 0.0;
    }

    if let (Some(expected), Some(actual)) = (
        target.isrc.as_deref().and_then(recording_code),
        cand_isrc.and_then(recording_code),
    ) {
        return if expected == actual { 1.0 } else { 0.0 };
    }

    let primary = target.artists.first().map(String::as_str).unwrap_or(&target.artist);
    let artist = norm(&without_topic_suffix(primary.split([',', ';', '、']).next().unwrap_or_default()));
    let recording_title = |title: &str| {
        let title = match title.split_once(" - ") {
            Some((prefix, song)) if !artist.is_empty() && norm(&strip_featuring(&clean_title(prefix))) == artist => song,
            _ => title,
        };
        norm(&strip_featuring(&clean_title(title)))
    };
    let title = recording_title(&target.title);
    if title.is_empty() || title != recording_title(cand_title) {
        return 0.0;
    }
    if artist.is_empty() || !cand_artist.split([',', ';', '、']).any(|credit| norm(&without_topic_suffix(credit)) == artist) {
        return 0.0;
    }

    match duration_diff {
        None => 0.80,
        Some(0..=3) => 0.97,
        Some(_) => 0.90,
    }
}

fn split_all_artists(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    for part in raw.split([',', ';', '、', '&', '×', '/']) {
        for sub in part.split(" feat. ").flat_map(|s| s.split(" ft. ")).flat_map(|s| s.split(" x ")).flat_map(|s| s.split(" X ")).flat_map(|s| s.split(" và ")) {
            let clean = norm(&without_topic_suffix(sub));
            if !clean.is_empty() && !out.contains(&clean) {
                out.push(clean);
            }
        }
    }
    out
}

fn has_youtube_version_conflict(target_title: &str, cand_title: &str) -> bool {
    let t = format!(" {} ", norm(target_title));
    let c = format!(" {} ", norm(cand_title));
    const TAGS: &[&str] = &[
        " remix ", " slowed ", " slow ", " sped up ", " speed up ", " nightcore ", " 8d ",
        " karaoke ", " instrumental ", " beat ", " cover ", " acoustic ", " live ",
        " mashup ", " nonstop ", " 1 hour ", " 1 gio ", " 10 hours ",
    ];
    for tag in TAGS {
        let in_t = t.contains(tag);
        let in_c = c.contains(tag);
        if in_c && !in_t {
            return true;
        }
    }
    false
}

/// Build prioritized, clean YouTube Music search queries for a Spotify track
/// (avoids bloated multi-artist comma queries that break YTM search).
pub fn build_youtube_fallback_queries(target: &ExtTrackInput) -> Vec<String> {
    let bare = strip_featuring(&clean_title(&target.title));
    if bare.is_empty() {
        return Vec::new();
    }
    let artists: Vec<String> = if !target.artists.is_empty() {
        target.artists.iter().map(|a| a.trim().to_owned()).filter(|a| !a.is_empty()).collect()
    } else {
        target.artist.split([',', ';', '、']).map(|a| a.trim().to_owned()).filter(|a| !a.is_empty()).collect()
    };
    let mut out = Vec::new();
    let push_unique = |out: &mut Vec<String>, q: String| {
        let q = q.trim().to_owned();
        if !q.is_empty() && !out.iter().any(|x| x.eq_ignore_ascii_case(&q)) {
            out.push(q);
        }
    };
    if let Some(first) = artists.first() {
        push_unique(&mut out, format!("{bare} {first}"));
    }
    // If title itself has a "Song - Remix/Version" or "Song (OST ...)" suffix, also try the core title + first/second artist
    let core_opt = bare
        .split_once(" - ")
        .map(|(c, _)| c)
        .or_else(|| bare.split_once(" (").map(|(c, _)| c))
        .map(str::trim)
        .filter(|c| !c.is_empty());
    if let Some(core) = core_opt {
        if let Some(first) = artists.first() {
            push_unique(&mut out, format!("{core} {first}"));
        }
        if let Some(second) = artists.get(1) {
            push_unique(&mut out, format!("{core} {second}"));
        }
    } else if let Some(second) = artists.get(1) {
        push_unique(&mut out, format!("{bare} {second}"));
    }
    let distinctive = bare.split_whitespace().count() >= 3 || norm(&bare).len() >= 10;
    if distinctive || out.is_empty() {
        push_unique(&mut out, bare);
    }
    out.truncate(4);
    out
}

/// Safe YouTube Music / YouTube Video fallback matcher for Spotify tracks when Hi-Res
/// sources don't have the track (handles MVs with intros/outros, Vietnamese indie/remix
/// uploads, label/DJ channels, and "Artist1 x Artist2 - Song Title | Official MV" formats).
pub fn score_youtube_fallback(
    target: &ExtTrackInput,
    cand_title: &str,
    cand_artist: &str,
    cand_dur_sec: u64,
) -> f64 {
    if has_youtube_version_conflict(&target.title, cand_title) {
        return 0.0;
    }
    let target_dur = target.duration_ms.unwrap_or(0) / 1000;
    let cand_dur = normalize_duration_sec(cand_dur_sec);
    let dur_diff = (target_dur > 0 && cand_dur > 0).then(|| target_dur.abs_diff(cand_dur));
    // Reject inflated mixes / loops / wildly different durations.
    if target_dur >= 45 && cand_dur > 0 && (cand_dur > target_dur * 2 + 30 || cand_dur.saturating_sub(target_dur) > 90) {
        return 0.0;
    }
    if dur_diff.is_some_and(|d| d > 45) {
        return 0.0;
    }

    let mut target_artists: Vec<String> = Vec::new();
    for a in &target.artists {
        for sp in split_all_artists(a) {
            if !target_artists.contains(&sp) {
                target_artists.push(sp);
            }
        }
    }
    for sp in split_all_artists(&target.artist) {
        if !target_artists.contains(&sp) {
            target_artists.push(sp);
        }
    }
    let feat = extract_featured_artist(&target.title);
    for sp in split_all_artists(&feat) {
        if !target_artists.contains(&sp) {
            target_artists.push(sp);
        }
    }

    let cleaned_target = strip_featuring(&clean_title(&target.title));
    let t_target = norm(&cleaned_target);
    if t_target.is_empty() {
        return 0.0;
    }
    let t_core = cleaned_target
        .split_once(" - ")
        .map(|(core, _)| core)
        .unwrap_or(&cleaned_target)
        .split_once(" (")
        .map(|(core, _)| core)
        .map(norm)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| t_target.clone());

    let cleaned_cand = strip_featuring(&clean_title(cand_title));
    let t_cand_full = norm(&cleaned_cand);
    let padded_cand = format!(" {t_cand_full} ");
    let cand_segments: Vec<String> = cleaned_cand
        .split(" - ")
        .flat_map(|s| s.split(" | "))
        .flat_map(|s| s.split(" — "))
        .flat_map(|s| s.split(" – "))
        .map(norm)
        .filter(|s| !s.is_empty())
        .collect();

    let exact_title = t_cand_full == t_target || cand_segments.iter().any(|seg| seg == &t_target);
    let contained_full = !exact_title
        && (t_target.len() >= 6 || t_target.split_whitespace().count() >= 2)
        && padded_cand.contains(&format!(" {t_target} "));
    let contained_core = !exact_title
        && !contained_full
        && (t_core.len() >= 5 || t_core.split_whitespace().count() >= 2)
        && (cand_segments.iter().any(|seg| seg == &t_core) || padded_cand.contains(&format!(" {t_core} ")));

    let target_tokens: Vec<&str> = t_target.split_whitespace().filter(|w| w.len() >= 2 || t_target.split_whitespace().count() <= 3).collect();
    let cand_haystack = format!(" {} {} ", t_cand_full, norm(cand_artist));
    let token_cov = if target_tokens.is_empty() {
        0.0
    } else {
        let hit = target_tokens.iter().filter(|w| cand_haystack.contains(&format!(" {w} "))).count();
        hit as f64 / target_tokens.len() as f64
    };
    let core_tokens_ok = t_core.split_whitespace().all(|w| padded_cand.contains(&format!(" {w} ")));

    let title_ok = exact_title
        || contained_full
        || (contained_core && (token_cov >= 0.65 || t_target.contains("remix") || t_cand_full == t_core || cand_segments.iter().any(|seg| seg == &t_core)))
        || (target_tokens.len() >= 3 && token_cov >= 0.75 && core_tokens_ok);
    if !title_ok {
        return 0.0;
    }

    let cand_credits = split_all_artists(cand_artist);
    let artist_matches = target_artists.iter().any(|ta| {
        let compact: String = ta.chars().filter(|c| !c.is_whitespace()).collect();
        cand_credits.iter().any(|cc| {
            cc == ta || (compact.len() >= 4 && cc.chars().filter(|c| !c.is_whitespace()).collect::<String>() == compact)
        }) || padded_cand.contains(&format!(" {ta} "))
    });

    let penalty = dur_diff.unwrap_or(10) as f64 * 0.003;
    if artist_matches {
        let base = if exact_title { 0.74 } else if contained_full { 0.70 } else { 0.64 };
        return (base - penalty).max(0.50);
    }

    // Channel/alias upload without matching artist credit: require distinctive title + tighter duration.
    let distinctive = t_target.split_whitespace().count() >= 3 || t_target.len() >= 12;
    if !distinctive || dur_diff.is_some_and(|d| d > 30) {
        return 0.0;
    }
    if exact_title || contained_full || (token_cov >= 0.85 && core_tokens_ok) {
        let base = if exact_title { 0.62 } else if contained_full { 0.58 } else { 0.54 };
        return (base - penalty).max(0.45);
    }
    0.0
}

/// Tier-3 rescue ONLY when Tier 1 & Tier 2 find nothing: handles shortened/edited Spotify cuts
/// whose full original release on YouTube Music is longer (e.g. 2:25 cut vs 4:05 full song)
/// or titled with an official acronym (e.g. "OBGTLH" for "Ông Bà Già Tao Lo Hết").
pub fn score_youtube_full_version_fallback(
    target: &ExtTrackInput,
    cand_title: &str,
    cand_artist: &str,
    cand_dur_sec: u64,
) -> f64 {
    if has_youtube_version_conflict(&target.title, cand_title) {
        return 0.0;
    }
    let cand_dur = normalize_duration_sec(cand_dur_sec);
    if cand_dur > 0 && !(45..=420).contains(&cand_dur) {
        return 0.0;
    }
    let mut target_artists: Vec<String> = Vec::new();
    for a in &target.artists {
        for sp in split_all_artists(a) {
            if !target_artists.contains(&sp) {
                target_artists.push(sp);
            }
        }
    }
    for sp in split_all_artists(&target.artist) {
        if !target_artists.contains(&sp) {
            target_artists.push(sp);
        }
    }
    let t_target = norm(&strip_featuring(&clean_title(&target.title)));
    if t_target.is_empty() {
        return 0.0;
    }
    let t_cand_full = norm(&strip_featuring(&clean_title(cand_title)));
    let padded_cand = format!(" {t_cand_full} ");
    let cand_credits = split_all_artists(cand_artist);
    let artist_matches = target_artists.iter().any(|ta| {
        let compact: String = ta.chars().filter(|c| !c.is_whitespace()).collect();
        cand_credits.iter().any(|cc| {
            cc == ta || (compact.len() >= 4 && cc.chars().filter(|c| !c.is_whitespace()).collect::<String>() == compact)
        }) || padded_cand.contains(&format!(" {ta} "))
    });

    let words: Vec<&str> = t_target.split_whitespace().collect();
    if words.len() >= 4 && artist_matches {
        let initials: String = words.iter().filter_map(|w| w.chars().next()).collect();
        let cand_compact: String = t_cand_full.chars().filter(|c| !c.is_whitespace()).collect();
        if initials.len() >= 4 && cand_compact == initials {
            return 0.48;
        }
    }

    let distinctive = words.len() >= 3 || t_target.len() >= 12;
    if distinctive && (t_cand_full == t_target || padded_cand.contains(&format!(" {t_target} "))) {
        return if artist_matches { 0.46 } else { 0.42 };
    }

    // Core-title rescue for specific remixes/editions absent on YTM (e.g. "Lái Máy Bay - DJ AM x Phạm Tài Remix"
    // falling back to another "Lái Máy Bay Remix" single track within 45s..7m, never a nonstop mix).
    let cleaned_target = strip_featuring(&clean_title(&target.title));
    let core_base = cleaned_target.split_once(" - ").map_or(cleaned_target.as_str(), |(c, _)| c);
    let t_core = norm(core_base.split_once(" (").map_or(core_base, |(c, _)| c));
    let core_distinctive = t_core.split_whitespace().count() >= 3 || t_core.len() >= 10;
    if core_distinctive && (t_cand_full == t_core || padded_cand.contains(&format!(" {t_core} "))) {
        let target_dur = target.duration_ms.unwrap_or(0) / 1000;
        let diff_penalty = if target_dur > 0 && cand_dur > 0 {
            (target_dur.abs_diff(cand_dur) as f64 * 0.0005).min(0.08)
        } else {
            0.02
        };
        return (if artist_matches { 0.40 } else { 0.36 } - diff_penalty).max(0.30);
    }
    0.0
}

/// Tier 4 verified rescue (only used when Tiers 1-3 find zero candidates):
/// Allows official/labeled edition or remix differences (e.g. Spotify "Uỳnh Uỵch" by "Jamie Choi, WDM"
/// matching YTM "Uỳnh Uỵch (Tachi Remix)" by "Jamie Choi và WDM") and short 1-2 word titles,
/// while strictly requiring a core-title match and blocking karaoke/cover/parody/nonstop mixes.
pub fn score_youtube_edition_rescue(
    target: &ExtTrackInput,
    cand_title: &str,
    cand_artist: &str,
    cand_dur_sec: u64,
    is_song: bool,
) -> f64 {
    let cand_dur = normalize_duration_sec(cand_dur_sec);
    if cand_dur > 0 && !(45..=420).contains(&cand_dur) {
        return 0.0;
    }

    let target_lower = norm(&target.title);
    let cand_lower = norm(cand_title);
    let padded_cand_raw = format!(" {cand_lower} ");
    let padded_target_raw = format!(" {target_lower} ");
    const BLOCKED_TAGS: &[&str] = &[
        "karaoke", "instrumental", "beat", "cover", "parody", "nightcore", "8d",
        "nonstop", "mashup", "megamix", "lien khuc", "tuyen tap", "1 hour", "1 gio",
        "reaction", "piano", "guitar", "violin", "sped up", "speed up", "slowed",
    ];
    for tag in BLOCKED_TAGS {
        let needle = format!(" {tag} ");
        if padded_cand_raw.contains(&needle) && !padded_target_raw.contains(&needle) {
            return 0.0;
        }
    }

    let cleaned_target = strip_featuring(&clean_title(&target.title));
    let core_base = cleaned_target.split_once(" - ").map_or(cleaned_target.as_str(), |(c, _)| c);
    let t_core = norm(core_base.split_once(" (").map_or(core_base, |(c, _)| c));
    if t_core.len() < 3 {
        return 0.0;
    }

    let t_cand_full = norm(&strip_featuring(&clean_title(cand_title)));
    let padded_cand = format!(" {t_cand_full} ");
    if t_cand_full != t_core && !padded_cand.contains(&format!(" {t_core} ")) {
        return 0.0;
    }

    let mut target_artists: Vec<String> = Vec::new();
    for a in &target.artists {
        for sp in split_all_artists(a) {
            if !target_artists.contains(&sp) {
                target_artists.push(sp);
            }
        }
    }
    for sp in split_all_artists(&target.artist) {
        if !target_artists.contains(&sp) {
            target_artists.push(sp);
        }
    }
    let cand_credits = split_all_artists(cand_artist);
    let artist_matches = target_artists.iter().any(|ta| {
        let compact: String = ta.chars().filter(|c| !c.is_whitespace()).collect();
        cand_credits.iter().any(|cc| {
            cc == ta || (compact.len() >= 4 && cc.chars().filter(|c| !c.is_whitespace()).collect::<String>() == compact)
        }) || padded_cand.contains(&format!(" {ta} "))
    });

    let core_words = t_core.split_whitespace().count();
    if !artist_matches && !(core_words >= 2 && t_core.len() >= 7) {
        return 0.0;
    }

    let target_dur = target.duration_ms.unwrap_or(0) / 1000;
    let diff_penalty = if target_dur > 0 && cand_dur > 0 {
        (target_dur.abs_diff(cand_dur) as f64 * 0.0006).min(0.08)
    } else {
        0.02
    };
    let base = if artist_matches {
        if is_song { 0.46 } else { 0.40 }
    } else if is_song {
        0.28
    } else {
        0.24
    };
    (base - diff_penalty).max(0.18)
}

fn recording_code(value: &str) -> Option<String> {
    let compact: String = value.chars().filter(|c| !c.is_whitespace() && *c != '-').collect();
    let bytes = compact.as_bytes();
    (bytes.len() == 12
        && bytes[..2].iter().all(u8::is_ascii_alphabetic)
        && bytes[2..5].iter().all(u8::is_ascii_alphanumeric)
        && bytes[5..].iter().all(u8::is_ascii_digit))
        .then(|| compact.to_ascii_uppercase())
}

fn without_topic_suffix(credit: &str) -> String {
    let credit = credit.trim();
    if credit.to_ascii_lowercase().ends_with(" - topic") {
        credit[..credit.len() - " - topic".len()].trim_end().to_owned()
    } else {
        credit.to_owned()
    }
}

pub fn normalize_duration_sec(raw: u64) -> u64 {
    if raw > 5400 {
        (raw + 500) / 1000
    } else {
        raw
    }
}

pub fn clean_title(t: &str) -> String {
    strip_bracket_tags(
        t,
        &[
            "official music video", "official music audio", "official video", "official audio",
            "music video", "music audio", "official lyrics video", "official lyric video",
            "official lyrics", "official lyric", "official visualizer", "official mv",
            "lyrics video", "lyric video", "lyrics", "lyric", "visualizer", "video", "audio", "mv",
        ],
        true,
    ).0
}

pub fn strip_featuring(t: &str) -> String {
    let (mut stripped, _) = strip_bracket_tags(
        t,
        &["feat.", "feat", "ft.", "ft", "featuring", "with", "cùng với"],
        false,
    );
    let lower = stripped.to_lowercase();
    let mut cut_at: Option<usize> = None;
    for marker in [" feat. ", " ft. ", " feat ", " ft "] {
        if let Some(idx) = lower.find(marker) {
            cut_at = Some(cut_at.map_or(idx, |c| c.min(idx)));
        }
    }
    if let Some(idx) = cut_at {
        stripped.truncate(idx);
    }
    stripped.trim().to_owned()
}

pub fn extract_featured_artist(t: &str) -> String {
    let (_, inner) = strip_bracket_tags(
        t,
        &["feat.", "feat", "ft.", "ft", "featuring", "with", "cùng với"],
        false,
    );
    if inner.is_empty() {
        return String::new();
    }
    split_earliest(
        &inner,
        &[",", "&", " và ", " va "],
    )
}

fn strip_bracket_tags(s: &str, prefixes: &[&str], exact: bool) -> (String, String) {
    let mut out = String::with_capacity(s.len());
    let mut captured = String::new();
    let mut i = 0usize;
    let bytes = s.as_bytes();
    while i < bytes.len() {
        let open = bytes[i];
        if open == b'(' || open == b'[' {
            let close = if open == b'(' { b')' } else { b']' };
            if let Some(rel_end) = s[i + 1..].find(char::from(close)) {
                let inner_raw = s[i + 1..i + 1 + rel_end].trim();
                if let Some(rest) = match_prefix_word(inner_raw, prefixes).filter(|rest| !exact || rest.is_empty()) {
                    if captured.is_empty() && !rest.is_empty() {
                        captured = rest.trim().to_owned();
                    }
                    i = i + 1 + rel_end + 1;
                    continue;
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    let collapsed = out.split_whitespace().collect::<Vec<_>>().join(" ");
    (collapsed, captured)
}

fn match_prefix_word<'a>(inner: &'a str, prefixes: &[&str]) -> Option<&'a str> {
    let lower = inner.to_lowercase();
    for &p in prefixes {
        if lower.starts_with(p) {
            let plen = p.len();
            if lower.len() == plen {
                return Some("");
            }
            let next_ch = lower[plen..].chars().next()?;
            if p.ends_with('.') || next_ch.is_whitespace() || next_ch == ':' {
                return Some(inner[plen..].trim_start_matches([':', ' ']));
            }
        }
    }
    None
}

fn first_artist(a: &str) -> String {
    split_earliest(a, &[",", "&", "feat.", "ft.", " và "])
}

fn split_earliest(s: &str, seps: &[&str]) -> String {
    let lower = s.to_lowercase();
    let mut best: Option<usize> = None;
    for sep in seps {
        if let Some(idx) = lower.find(sep) {
            best = Some(best.map_or(idx, |b| b.min(idx)));
        }
    }
    let slice = match best {
        Some(idx) => &s[..idx],
        None => s,
    };
    slice.trim().to_owned()
}

pub fn norm(s: &str) -> String {
    let replaced = s.replace(['đ', 'Đ'], "d");
    let mut out = String::with_capacity(replaced.len());
    let mut prev_space = true;
    for ch in replaced.nfd() {
        if is_combining_mark(ch) {
            continue;
        }
        if ch.is_alphanumeric() {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
            prev_space = false;
        } else if !prev_space {
            out.push(' ');
            prev_space = true;
        }
    }
    out.trim().to_owned()
}

fn enc(s: &str) -> String {
    url::form_urlencoded::byte_serialize(s.as_bytes()).collect()
}

fn upgrade_https(url: &str) -> String {
    if url.len() >= 7 && url[..7].eq_ignore_ascii_case("http://") {
        format!("https://{}", &url[7..])
    } else {
        url.to_owned()
    }
}

fn json_str(v: Option<&Value>) -> Option<String> {
    let v = v?;
    match v {
        Value::String(s) => Some(s.trim().to_owned()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn json_u64(v: Option<&Value>) -> Option<u64> {
    let v = v?;
    v.as_u64()
        .or_else(|| v.as_str()?.trim().parse::<u64>().ok())
}

fn json_bool(v: Option<&Value>) -> Option<bool> {
    let v = v?;
    v.as_bool()
        .or_else(|| match v.as_str()?.trim().to_ascii_lowercase().as_str() {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => None,
        })
}

/// Pure-Rust FIPS 46-3 DES-ECB PKCS5/PKCS7 decryptor for JioSaavn's encrypted media URLs (`38346591`).
pub fn saavn_decrypt_url(encrypted_base64: &str) -> Option<String> {
    let trimmed = encrypted_base64.trim();
    if trimmed.is_empty() {
        return None;
    }
    let cipher = base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .ok()?;
    if cipher.is_empty() || !cipher.len().is_multiple_of(8) {
        return None;
    }
    let subkeys = des_key_schedule(u64::from_be_bytes(*b"38346591"));
    let mut plain = Vec::with_capacity(cipher.len());
    for chunk in cipher.chunks_exact(8) {
        let block = u64::from_be_bytes(chunk.try_into().ok()?);
        let dec = des_decrypt_block(block, &subkeys);
        plain.extend_from_slice(&dec.to_be_bytes());
    }
    let pad = *plain.last()? as usize;
    if pad == 0 || pad > 8 || pad > plain.len() {
        return None;
    }
    if !plain[plain.len() - pad..].iter().all(|&b| b as usize == pad) {
        return None;
    }
    plain.truncate(plain.len() - pad);
    let url = String::from_utf8(plain).ok()?.trim().to_owned();
    let lower = url.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") {
        Some(upgrade_https(&url))
    } else {
        None
    }
}

fn permute(val: u64, in_bits: u32, table: &[u8]) -> u64 {
    let mut out = 0u64;
    for &pos in table {
        let bit = (val >> (in_bits - u32::from(pos))) & 1;
        out = (out << 1) | bit;
    }
    out
}

fn rotl28(v: u32, n: u32) -> u32 {
    ((v << n) | (v >> (28 - n))) & 0x0FFF_FFFF
}

fn des_key_schedule(key: u64) -> [u64; 16] {
    #[rustfmt::skip]
    const PC1: [u8; 56] = [
        57,49,41,33,25,17, 9, 1,58,50,42,34,26,18,
        10, 2,59,51,43,35,27,19,11, 3,60,52,44,36,
        63,55,47,39,31,23,15, 7,62,54,46,38,30,22,
        14, 6,61,53,45,37,29,21,13, 5,28,20,12, 4,
    ];
    #[rustfmt::skip]
    const PC2: [u8; 48] = [
        14,17,11,24, 1, 5, 3,28,15, 6,21,10,
        23,19,12, 4,26, 8,16, 7,27,20,13, 2,
        41,52,31,37,47,55,30,40,51,45,33,48,
        44,49,39,56,34,53,46,42,50,36,29,32,
    ];
    const SHIFTS: [u32; 16] = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1];

    let cd = permute(key, 64, &PC1);
    let mut c = ((cd >> 28) & 0x0FFF_FFFF) as u32;
    let mut d = (cd & 0x0FFF_FFFF) as u32;
    let mut subkeys = [0u64; 16];
    for i in 0..16 {
        c = rotl28(c, SHIFTS[i]);
        d = rotl28(d, SHIFTS[i]);
        let joined = (u64::from(c) << 28) | u64::from(d);
        subkeys[i] = permute(joined, 56, &PC2);
    }
    subkeys
}

fn des_f(r: u32, k: u64) -> u32 {
    #[rustfmt::skip]
    const E: [u8; 48] = [
        32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
         8, 9,10,11,12,13,12,13,14,15,16,17,
        16,17,18,19,20,21,20,21,22,23,24,25,
        24,25,26,27,28,29,28,29,30,31,32, 1,
    ];
    #[rustfmt::skip]
    const P: [u8; 32] = [
        16, 7,20,21,29,12,28,17, 1,15,23,26, 5,18,31,10,
         2, 8,24,14,32,27, 3, 9,19,13,30, 6,22,11, 4,25,
    ];
    #[rustfmt::skip]
    const SBOX: [[[u8; 16]; 4]; 8] = [
        [
            [14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7],
            [0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8],
            [4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0],
            [15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13],
        ],
        [
            [15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10],
            [3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5],
            [0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15],
            [13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9],
        ],
        [
            [10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8],
            [13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1],
            [13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7],
            [1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12],
        ],
        [
            [7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15],
            [13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9],
            [10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4],
            [3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14],
        ],
        [
            [2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9],
            [14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6],
            [4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14],
            [11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3],
        ],
        [
            [12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11],
            [10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8],
            [9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6],
            [4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13],
        ],
        [
            [4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1],
            [13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6],
            [1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2],
            [6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12],
        ],
        [
            [13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7],
            [1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2],
            [7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8],
            [2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11],
        ],
    ];

    let x = permute(u64::from(r), 32, &E) ^ k;
    let mut s_out = 0u32;
    for (i, box_tbl) in SBOX.iter().enumerate() {
        let six = ((x >> (42 - i * 6)) & 0x3F) as usize;
        let row = ((six & 0x20) >> 4) | (six & 1);
        let col = (six >> 1) & 0x0F;
        s_out = (s_out << 4) | u32::from(box_tbl[row][col]);
    }
    permute(u64::from(s_out), 32, &P) as u32
}

fn des_decrypt_block(block: u64, subkeys: &[u64; 16]) -> u64 {
    #[rustfmt::skip]
    const IP: [u8; 64] = [
        58,50,42,34,26,18,10, 2,60,52,44,36,28,20,12, 4,
        62,54,46,38,30,22,14, 6,64,56,48,40,32,24,16, 8,
        57,49,41,33,25,17, 9, 1,59,51,43,35,27,19,11, 3,
        61,53,45,37,29,21,13, 5,63,55,47,39,31,23,15, 7,
    ];
    #[rustfmt::skip]
    const FP: [u8; 64] = [
        40, 8,48,16,56,24,64,32,39, 7,47,15,55,23,63,31,
        38, 6,46,14,54,22,62,30,37, 5,45,13,53,21,61,29,
        36, 4,44,12,52,20,60,28,35, 3,43,11,51,19,59,27,
        34, 2,42,10,50,18,58,26,33, 1,41, 9,49,17,57,25,
    ];

    let ip = permute(block, 64, &IP);
    let mut l = (ip >> 32) as u32;
    let mut r = ip as u32;
    for &sk in subkeys.iter().rev() {
        let next_r = l ^ des_f(r, sk);
        l = r;
        r = next_r;
    }
    let pre = (u64::from(r) << 32) | u64::from(l);
    permute(pre, 64, &FP)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_track(title: &str, artist: &str, dur_sec: u64, isrc: Option<&str>) -> ExtTrackInput {
        ExtTrackInput {
            id: "test-id".into(),
            title: title.into(),
            artist: artist.into(),
            artists: vec![artist.into()],
            album: None,
            duration_ms: Some(dur_sec * 1000),
            isrc: isrc.map(str::to_owned),
            explicit: None,
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        }
    }

    #[test]
    fn builds_diacritic_folded_and_featured_queries() {
        let t = mk_track("xương rồng (intro)", "Dangrangto", 245, None);
        let q = build_queries(&t);
        assert!(q.contains(&"xương rồng (intro) Dangrangto".to_owned()), "got {q:?}");
        assert!(q.contains(&"xuong rong intro dangrangto".to_owned()), "got {q:?}");

        let t2 = mk_track("REELING (feat. Dangrangto)", "Simple Tommy", 234, None);
        let q2 = build_queries(&t2);
        assert!(q2.contains(&"REELING Simple Tommy".to_owned()), "got {q2:?}");
        assert!(q2.contains(&"REELING Dangrangto".to_owned()), "got {q2:?}");
    }

    #[test]
    fn scores_exact_isrc_and_vietnamese_titles() {
        let t = mk_track("Chờ Anh Về (Official MV)", "B Ray", 228, Some("VNA0R2600001"));
        assert!((score_match(&t, "Different localized title", "Different translated credit", 228, Some("VNA0R2600001")) - 1.0).abs() < 1e-6);
        assert_eq!(score_match(&t, "CHỜ ANH VỀ", "B Other", 228, None), 0.0);
        assert_eq!(score_match(&t, "CHỜ ANH VỀ (Live)", "B Ray", 228, None), 0.0);
        assert_eq!(score_match(&t, "CHỜ ANH VỀ", "B Ray", 50, Some("VNA0R2600001")), 0.0);
        assert_eq!(score_match(&t, "CHỜ ANH VỀ", "B Ray", 228, Some("VNA0R2600002")), 0.0);
        let sc = score_match(&t, "B Ray - CHỜ ANH VỀ (Official Audio)", "B Ray - Topic", 228, None);
        assert!(sc > 0.95, "expected near-1.0 match score, got {sc}");
    }

    #[test]
    fn decrypts_jiosaavn_des_ecb_url() {
        let enc = "iPPGVzyogeiPwpro65A0eUaQggN+8+J4mELBR5ZydMKU+KewMUhPxQ==";
        let dec = saavn_decrypt_url(enc).expect("expected valid decrypted URL");
        assert_eq!(dec, "https://aac.saavncdn.com/123/test_96.mp4");
    }

    #[test]
    #[ignore = "live network test verifying PC native_lossless parity with mobile catalog"]
    fn live_pc_matches_mobile_vietnamese_catalog() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let http = crate::proxy::http();

        let cases = [
            (
                mk_track(
                    "SECRET (feat. Quang Hùng MasterD, CODYNAMVO, CONGB & Wren Evans)",
                    "TINH HÀ \"SAY HI\"",
                    281,
                    Some("VNA0R2602500"),
                ),
                Some(24u32),
            ),
            (
                mk_track(
                    "CHỜ ANH VỀ (feat. ANH TRAI \"SAY HI\", B Ray & AMEE)",
                    "B Ray, AMEE",
                    214,
                    None,
                ),
                None,
            ),
            (
                mk_track("REELING (feat. Dangrangto)", "Simple Tommy", 234, None),
                None,
            ),
            (
                mk_track("xương rồng (intro)", "Dangrangto", 245, None),
                None,
            ),
        ];

        for (track, min_bits) in cases {
            let (lossless, hq, trace) = rt.block_on(resolve_builtin_auto(&http, &track, &[], true));
            eprintln!(
                "TRACK '{}' -> lossless={:?} hq={:?} trace={trace:?}",
                track.title,
                lossless.as_ref().map(|s| (&s.ext_id, &s.provider, s.bit_depth, s.sample_rate)),
                hq.as_ref().map(|s| (&s.ext_id, &s.provider, &s.codec, s.bitrate_kbps)),
            );
            let stream = lossless.unwrap_or_else(|| {
                panic!("expected lossless FLAC for '{}', got trace={trace:?}", track.title)
            });
            assert!(stream.lossless);
            if let Some(mb) = min_bits {
                assert!(
                    stream.bit_depth.unwrap_or(16) >= mb,
                    "expected >= {mb}-bit FLAC for '{}', got {:?}",
                    track.title,
                    stream.bit_depth
                );
            }
        }
    }
}

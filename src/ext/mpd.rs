//! MPEG-DASH MPD manifest parsing and strict lossless FLAC stream validation.

use std::time::Duration;

use base64::Engine as _;

#[derive(Clone, Debug, PartialEq)]
pub struct ParsedMpd {
    pub init_url: Option<String>,
    pub segments: Vec<(f64, String)>,
    pub duration_ms: u64,
    pub codec: String,
    pub mime_type: String,
    pub sample_rate: Option<u32>,
    pub bit_depth: Option<u32>,
}

/// Decodes an MPD string supplied either as raw XML or as base64-encoded XML.
pub fn decode_manifest_xml(raw: &str) -> anyhow::Result<String> {
    let trimmed = raw.trim();
    anyhow::ensure!(!trimmed.is_empty(), "empty manifest");
    if trimmed.starts_with('<') {
        return Ok(trimmed.to_owned());
    }
    let compact: String = trimmed.chars().filter(|c| !c.is_whitespace()).collect();
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(&compact)
        .or_else(|_| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(compact.trim_end_matches('=')))
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(compact.trim_end_matches('=')))
        .map_err(|e| anyhow::anyhow!("manifest is neither XML nor valid base64: {e}"))?;
    let xml = String::from_utf8(bytes)?;
    anyhow::ensure!(xml.trim_start().starts_with('<'), "decoded manifest does not look like XML");
    Ok(xml)
}

/// Parses an MPEG-DASH MPD for a lossless FLAC audio representation.
pub fn parse_flac_mpd(raw_manifest: &str) -> anyhow::Result<ParsedMpd> {
    let xml = decode_manifest_xml(raw_manifest)?;
    let doc = roxmltree::Document::parse(&xml)?;
    let mpd = doc.root_element();
    anyhow::ensure!(mpd.tag_name().name() == "MPD", "manifest root is not <MPD>");

    let mpd_duration_ms = mpd
        .attribute("mediaPresentationDuration")
        .and_then(parse_iso_duration_ms)
        .unwrap_or(0);
    let mpd_base = child_text(mpd, "BaseURL");

    let period = mpd
        .children()
        .find(|n| n.is_element() && n.tag_name().name() == "Period")
        .unwrap_or(mpd);
    let period_base = child_text(period, "BaseURL").or(mpd_base);

    let mut chosen: Option<ParsedMpd> = None;
    for adapt in period
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == "AdaptationSet")
    {
        let adapt_base = child_text(adapt, "BaseURL").or_else(|| period_base.clone());
        let adapt_mime = adapt.attribute("mimeType").unwrap_or_default().to_ascii_lowercase();
        let adapt_codecs = adapt.attribute("codecs").unwrap_or_default().to_ascii_lowercase();
        let adapt_tmpl = adapt
            .children()
            .find(|n| n.is_element() && n.tag_name().name() == "SegmentTemplate");

        let reps: Vec<_> = adapt
            .children()
            .filter(|n| n.is_element() && n.tag_name().name() == "Representation")
            .collect();
        let candidates: Vec<(roxmltree::Node<'_, '_>, bool)> = if reps.is_empty() {
            vec![(adapt, false)]
        } else {
            reps.into_iter().map(|r| (r, true)).collect()
        };

        for (node, is_rep) in candidates {
            let mime = non_empty_attr(node, "mimeType").unwrap_or_else(|| adapt_mime.clone());
            let codecs = non_empty_attr(node, "codecs").unwrap_or_else(|| adapt_codecs.clone());
            let rep_id = node.attribute("id").unwrap_or_default();
            if !is_lossless_dash_rep(&mime, &codecs, adapt.attribute("contentType")) {
                continue;
            }
            let rep_base = if is_rep {
                child_text(node, "BaseURL").or_else(|| adapt_base.clone())
            } else {
                adapt_base.clone()
            };
            let sample_rate = node
                .attribute("audioSamplingRate")
                .or_else(|| adapt.attribute("audioSamplingRate"))
                .and_then(|s| s.parse::<u32>().ok());
            let bandwidth = node.attribute("bandwidth").and_then(|b| b.parse::<u64>().ok()).unwrap_or(0);

            let tmpl = node
                .children()
                .find(|n| n.is_element() && n.tag_name().name() == "SegmentTemplate")
                .or(adapt_tmpl);

            if let Some(tmpl) = tmpl {
                let (init_url, segments, computed_ms) =
                    expand_segment_template(tmpl, rep_base.as_deref(), rep_id, bandwidth, mpd_duration_ms)?;
                let duration_ms = mpd_duration_ms.max(computed_ms);
                let cand = ParsedMpd {
                    init_url,
                    segments,
                    duration_ms,
                    codec: if codecs.is_empty() { "flac".into() } else { codecs },
                    mime_type: if mime.is_empty() { "audio/mp4".into() } else { mime },
                    sample_rate,
                    bit_depth: None,
                };
                if chosen.as_ref().is_none_or(|c| {
                    cand.sample_rate.unwrap_or(0) > c.sample_rate.unwrap_or(0)
                }) {
                    chosen = Some(cand);
                }
            } else if let Some(base_url) = rep_base.filter(|u| is_http_url(u)) {
                let cand = ParsedMpd {
                    init_url: None,
                    segments: vec![(0.0, base_url)],
                    duration_ms: mpd_duration_ms,
                    codec: if codecs.is_empty() { "flac".into() } else { codecs },
                    mime_type: if mime.is_empty() { "audio/flac".into() } else { mime },
                    sample_rate,
                    bit_depth: None,
                };
                chosen.get_or_insert(cand);
            }
        }
    }

    chosen.ok_or_else(|| anyhow::anyhow!("MPD contains no lossless FLAC audio representation"))
}

fn non_empty_attr(node: roxmltree::Node<'_, '_>, name: &str) -> Option<String> {
    node.attribute(name)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.to_ascii_lowercase())
}

fn child_text(node: roxmltree::Node<'_, '_>, tag: &str) -> Option<String> {
    node.children()
        .find(|n| n.is_element() && n.tag_name().name() == tag)
        .and_then(|n| n.text())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn is_lossless_dash_rep(mime: &str, codecs: &str, content_type: Option<&str>) -> bool {
    if let Some(ct) = content_type
        && !ct.eq_ignore_ascii_case("audio")
    {
        return false;
    }
    if mime.starts_with("video/") {
        return false;
    }
    if codecs.contains("flac") || mime.contains("flac") {
        return true;
    }
    if codecs.is_empty() && (mime.is_empty() || mime.starts_with("audio/")) {
        return false; // Require explicit flac codec/mime unless known lossless
    }
    false
}

fn expand_segment_template(
    tmpl: roxmltree::Node<'_, '_>,
    base_url: Option<&str>,
    rep_id: &str,
    bandwidth: u64,
    mpd_duration_ms: u64,
) -> anyhow::Result<(Option<String>, Vec<(f64, String)>, u64)> {
    let timescale = tmpl
        .attribute("timescale")
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|&v| v > 0)
        .unwrap_or(1);
    let start_number = tmpl
        .attribute("startNumber")
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(1);

    let resolve_url = |tpl: &str, num: u64, time_ticks: u64| -> anyhow::Result<String> {
        let mut s = tpl
            .replace("$RepresentationID$", rep_id)
            .replace("$Bandwidth$", &bandwidth.to_string())
            .replace("$Time$", &time_ticks.to_string());
        s = replace_numbered_token(&s, num);
        if let Some(base) = base_url.filter(|b| !b.is_empty())
            && !is_http_url(&s)
        {
            let b = reqwest::Url::parse(base)?;
            return Ok(b.join(&s)?.to_string());
        }
        anyhow::ensure!(is_http_url(&s), "DASH segment URL is not HTTP(S)");
        Ok(s)
    };

    let init_url = tmpl
        .attribute("initialization")
        .map(|tpl| resolve_url(tpl, start_number, 0))
        .transpose()?;

    let media_tpl = tmpl
        .attribute("media")
        .ok_or_else(|| anyhow::anyhow!("DASH SegmentTemplate missing media attribute"))?;

    let mut segments = Vec::new();
    let mut cur_ticks: u64 = 0;
    let mut seg_num = start_number;

    if let Some(timeline) = tmpl
        .children()
        .find(|n| n.is_element() && n.tag_name().name() == "SegmentTimeline")
    {
        for s_node in timeline
            .children()
            .filter(|n| n.is_element() && n.tag_name().name() == "S")
        {
            if let Some(t) = s_node.attribute("t").and_then(|v| v.parse::<u64>().ok()) {
                cur_ticks = t;
            }
            let d = s_node
                .attribute("d")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&v| v > 0)
                .ok_or_else(|| anyhow::anyhow!("DASH SegmentTimeline <S> missing duration d"))?;
            let r = s_node
                .attribute("r")
                .and_then(|v| v.parse::<i64>().ok())
                .unwrap_or(0);
            let count: u64 = if r >= 0 {
                (r as u64) + 1
            } else if mpd_duration_ms > 0 {
                let total_ticks = (mpd_duration_ms as u128 * timescale as u128 / 1000) as u64;
                total_ticks.saturating_sub(cur_ticks).div_ceil(d).max(1)
            } else {
                anyhow::bail!("DASH unbounded SegmentTimeline without MPD duration");
            };
            for _ in 0..count {
                let start_s = cur_ticks as f64 / timescale as f64;
                let u = resolve_url(media_tpl, seg_num, cur_ticks)?;
                segments.push((start_s, u));
                cur_ticks = cur_ticks.saturating_add(d);
                seg_num += 1;
            }
        }
    } else if let Some(d) = tmpl
        .attribute("duration")
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&v| v > 0)
    {
        anyhow::ensure!(mpd_duration_ms > 0, "DASH fixed duration SegmentTemplate needs MPD duration");
        let total_ticks = (mpd_duration_ms as u128 * timescale as u128 / 1000) as u64;
        let count = total_ticks.div_ceil(d).max(1).min(4096);
        for _ in 0..count {
            let start_s = cur_ticks as f64 / timescale as f64;
            let u = resolve_url(media_tpl, seg_num, cur_ticks)?;
            segments.push((start_s, u));
            cur_ticks = cur_ticks.saturating_add(d);
            seg_num += 1;
        }
    } else {
        anyhow::bail!("DASH SegmentTemplate has neither SegmentTimeline nor duration");
    }

    anyhow::ensure!(!segments.is_empty(), "DASH manifest expanded to 0 segments");
    let computed_ms = ((cur_ticks as f64 / timescale as f64) * 1000.0).round() as u64;
    Ok((init_url, segments, computed_ms))
}

fn replace_numbered_token(tpl: &str, num: u64) -> String {
    let mut out = tpl.replace("$Number$", &num.to_string());
    while let Some(start) = out.find("$Number%0") {
        let rest = &out[start + 8..];
        if let Some(end) = rest.find('$') {
            let fmt = &rest[..end];
            if let Some(width_str) = fmt.strip_suffix('d')
                && let Ok(width) = width_str.parse::<usize>()
            {
                let formatted = format!("{num:0width$}");
                out.replace_range(start..start + 8 + end + 1, &formatted);
                continue;
            }
        }
        break;
    }
    out
}

fn is_http_url(u: &str) -> bool {
    let l = u.trim().to_ascii_lowercase();
    l.starts_with("http://") || l.starts_with("https://")
}

/// Parses ISO 8601 duration strings like `PT3M42.512S` or `PT222.5S`.
pub fn parse_iso_duration_ms(s: &str) -> Option<u64> {
    let rest = s.trim().strip_prefix("PT")?;
    let mut total_secs = 0.0f64;
    let mut cur = String::new();
    for ch in rest.chars() {
        if ch.is_ascii_digit() || ch == '.' {
            cur.push(ch);
        } else if !cur.is_empty() {
            let v: f64 = cur.parse().ok()?;
            cur.clear();
            match ch {
                'H' | 'h' => total_secs += v * 3600.0,
                'M' | 'm' => total_secs += v * 60.0,
                'S' | 's' => total_secs += v,
                _ => return None,
            }
        }
    }
    (total_secs > 0.0).then(|| Duration::from_secs_f64(total_secs).as_millis() as u64)
}

/// Rejects YouTube / lossy URLs and accepts only declared FLAC/DASH-FLAC or verified FLAC containers.
pub fn is_youtube_host(url: &str) -> bool {
    let Ok(parsed) = url::Url::parse(url) else { return false };
    let Some(host) = parsed.host_str() else { return false };
    let h = host.to_ascii_lowercase();
    h == "youtube.com"
        || h.ends_with(".youtube.com")
        || h == "youtu.be"
        || h == "googlevideo.com"
        || h.ends_with(".googlevideo.com")
}

/// Classification of an extension's audio response descriptor before probing bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AudioDescriptorClass {
    /// Lossless FLAC/ALAC or DASH FLAC manifest.
    Lossless,
    /// Non-YouTube high-quality lossy fallback (`AAC` or `MP3`).
    Lossy { codec: String },
    /// No explicit codec/mime/url-suffix signal; caller should probe header bytes.
    Ambiguous,
    /// Rejected (YouTube host, unsupported Opus/WebM/Ogg, or unknown lossy codec).
    Rejected,
}

/// Classifies an extension audio response into lossless, high-quality lossy fallback,
/// ambiguous (probe magic bytes), or rejected.
pub fn classify_audio_descriptor(
    url: Option<&str>,
    has_manifest: bool,
    mime_type: Option<&str>,
    codec: Option<&str>,
    format: Option<&str>,
    lossless_flag: Option<bool>,
) -> AudioDescriptorClass {
    if let Some(u) = url
        && is_youtube_host(u)
    {
        return AudioDescriptorClass::Rejected;
    }

    let mime = mime_type.unwrap_or_default().trim().to_ascii_lowercase();
    let codec_s = codec.unwrap_or_default().trim().to_ascii_lowercase();
    let fmt = format.unwrap_or_default().trim().to_ascii_lowercase();
    let url_path = url
        .map(|u| u.split(['?', '#']).next().unwrap_or(u).to_ascii_lowercase())
        .unwrap_or_default();

    // Never accept YouTube-equivalent Opus / WebM / Ogg streams via extensions.
    for blocked in ["opus", "vorbis", "ogg", "webm"] {
        if fmt == blocked
            || codec_s.contains(blocked)
            || mime.contains(blocked)
            || url_path.ends_with(&format!(".{blocked}"))
        {
            return AudioDescriptorClass::Rejected;
        }
    }

    if fmt == "mp3"
        || codec_s.contains("mp3")
        || mime.contains("audio/mpeg")
        || url_path.ends_with(".mp3")
    {
        return AudioDescriptorClass::Lossy { codec: "MP3".into() };
    }

    if fmt == "aac"
        || fmt == "m4a"
        || codec_s.contains("aac")
        || codec_s.contains("mp4a")
        || mime.contains("audio/aac")
        || url_path.ends_with(".aac")
        || url_path.ends_with(".m4a")
    {
        return AudioDescriptorClass::Lossy { codec: "AAC".into() };
    }

    if !codec_s.is_empty() && !codec_s.contains("flac") && !codec_s.contains("alac") {
        return AudioDescriptorClass::Rejected;
    }

    if lossless_flag == Some(false) {
        if mime.contains("mp4") {
            return AudioDescriptorClass::Lossy { codec: "AAC".into() };
        }
        return AudioDescriptorClass::Rejected;
    }

    if codec_s.contains("flac")
        || fmt.contains("flac")
        || mime.contains("flac")
        || has_manifest
        || url_path.ends_with(".flac")
    {
        return AudioDescriptorClass::Lossless;
    }

    AudioDescriptorClass::Ambiguous
}

#[cfg(test)]
pub fn classify_lossless_descriptor(
    url: Option<&str>,
    has_manifest: bool,
    mime_type: Option<&str>,
    codec: Option<&str>,
    format: Option<&str>,
) -> Option<bool> {
    match classify_audio_descriptor(url, has_manifest, mime_type, codec, format, None) {
        AudioDescriptorClass::Lossless => Some(true),
        AudioDescriptorClass::Ambiguous => None,
        AudioDescriptorClass::Lossy { .. } | AudioDescriptorClass::Rejected => Some(false),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_tidal_style_base64_dash_flac_manifest() {
        let mpd = r#"<?xml version="1.0" encoding="UTF-8"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT3M40.5S">
  <Period>
    <AdaptationSet contentType="audio" mimeType="audio/mp4">
      <Representation id="1" codecs="flac" audioSamplingRate="96000" bandwidth="2500000">
        <SegmentTemplate timescale="96000" initialization="https://audio.example/init.mp4" media="https://audio.example/seg_$Number%04d$.m4s" startNumber="1">
          <SegmentTimeline>
            <S t="0" d="192000" r="1"/>
            <S d="96000"/>
          </SegmentTimeline>
        </SegmentTemplate>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>"#;
        let b64 = base64::engine::general_purpose::STANDARD.encode(mpd);
        let parsed = parse_flac_mpd(&b64).unwrap();
        assert_eq!(parsed.init_url.as_deref(), Some("https://audio.example/init.mp4"));
        assert_eq!(parsed.sample_rate, Some(96000));
        assert_eq!(parsed.duration_ms, 220_500);
        assert_eq!(parsed.segments.len(), 3);
        assert_eq!(parsed.segments[0], (0.0, "https://audio.example/seg_0001$.m4s".replace("$.", ".")));
        assert!((parsed.segments[1].0 - 2.0).abs() < 1e-6);
        assert!((parsed.segments[2].0 - 4.0).abs() < 1e-6);
    }

    #[test]
    fn rejects_aac_and_youtube_in_strict_classifier() {
        assert_eq!(
            classify_lossless_descriptor(Some("https://rr1---sn.googlevideo.com/videoplayback"), false, Some("audio/flac"), Some("flac"), None),
            Some(false)
        );
        assert_eq!(
            classify_lossless_descriptor(Some("https://cdn.example/track.m4a"), false, Some("audio/mp4"), Some("mp4a.40.2"), Some("aac")),
            Some(false)
        );
        assert_eq!(
            classify_lossless_descriptor(Some("https://cdn.example/track.flac"), false, Some("audio/flac"), Some("flac"), None),
            Some(true)
        );
        assert_eq!(
            classify_lossless_descriptor(Some("https://cdn.example/stream?token=1"), false, None, None, None),
            None
        );
    }

    #[test]
    fn classifies_hq_lossy_and_still_rejects_youtube_and_opus() {
        assert_eq!(
            classify_audio_descriptor(
                Some("https://aac.saavncdn.com/123/abcd_320.mp4"),
                false,
                Some("audio/mp4"),
                Some("aac"),
                Some("m4a"),
                None
            ),
            AudioDescriptorClass::Lossy { codec: "AAC".into() }
        );
        assert_eq!(
            classify_audio_descriptor(
                Some("https://cdn.example/track.mp3"),
                false,
                Some("audio/mpeg"),
                Some("mp3"),
                None,
                Some(false)
            ),
            AudioDescriptorClass::Lossy { codec: "MP3".into() }
        );
        assert_eq!(
            classify_audio_descriptor(
                Some("https://rr1---sn.googlevideo.com/videoplayback"),
                false,
                Some("audio/mp4"),
                Some("aac"),
                None,
                None
            ),
            AudioDescriptorClass::Rejected
        );
        assert_eq!(
            classify_audio_descriptor(
                Some("https://cdn.example/audio.webm"),
                false,
                Some("audio/webm"),
                Some("opus"),
                Some("webm"),
                None
            ),
            AudioDescriptorClass::Rejected
        );
    }
}

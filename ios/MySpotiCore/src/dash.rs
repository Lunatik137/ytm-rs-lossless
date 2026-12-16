use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, ensure};
use futures_util::{StreamExt, TryStreamExt, stream};
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use url::Url;

use crate::ext::mpd::ParsedMpd;

const MAX_SEGMENT: usize = 8 * 1024 * 1024;
const MAX_TRACK: usize = 96 * 1024 * 1024;
static FILE_ID: AtomicU64 = AtomicU64::new(0);

pub async fn prepare(manifest: &ParsedMpd, headers: &[(String, String)]) -> Result<Url> {
    let init = manifest
        .init_url
        .as_ref()
        .context("FLAC stream has no init segment")?;
    let origin = https_url(init)?.origin();
    ensure!(
        !manifest.segments.is_empty() && manifest.segments.len() <= 1024,
        "invalid DASH segment count"
    );
    let mut request_headers = HeaderMap::new();
    for (name, value) in headers {
        request_headers.insert(
            HeaderName::from_bytes(name.as_bytes())?,
            HeaderValue::from_str(value)?,
        );
    }

    let init_bytes = download(init, &request_headers).await?;
    let metadata = flac_metadata(&init_bytes)?;
    let directory = std::env::temp_dir().join("spotube-myspoti-dash");
    std::fs::create_dir_all(&directory)?;
    for entry in std::fs::read_dir(&directory)?.flatten() {
        if entry
            .metadata()
            .and_then(|info| info.modified())
            .ok()
            .and_then(|modified| modified.elapsed().ok())
            .is_some_and(|age| age > Duration::from_secs(3600))
        {
            let _ = std::fs::remove_file(entry.path());
        }
    }
    let file_id = FILE_ID.fetch_add(1, Ordering::Relaxed);
    let timestamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis();
    let destination = directory.join(format!("{timestamp}-{file_id}.flac"));
    let partial = PartialFile(destination.with_extension("part"));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&partial.0)?;
    file.write_all(b"fLaC")?;
    file.write_all(metadata)?;
    let mut total = metadata.len() + 4;
    let mut segments = stream::iter(&manifest.segments)
        .map(|(_, raw)| {
            let origin = &origin;
            let request_headers = &request_headers;
            async move {
                let url = https_url(raw)?;
                ensure!(
                    request_headers.is_empty() || url.origin() == *origin,
                    "DASH request headers cross origins"
                );
                download(raw, request_headers).await
            }
        })
        .buffered(4);
    while let Some(segment) = segments.try_next().await? {
        let mut found_frames = false;
        for (kind, data) in boxes(&segment)? {
            if kind != b"mdat" {
                continue;
            }
            ensure!(
                data.first() == Some(&0xff) && matches!(data.get(1), Some(0xf8 | 0xf9)),
                "invalid FLAC frame"
            );
            total += data.len();
            ensure!(total <= MAX_TRACK, "DASH track exceeds cache limit");
            file.write_all(data)?;
            found_frames = true;
        }
        ensure!(found_frames, "DASH segment has no FLAC frames");
    }
    file.flush()?;
    drop(file);
    std::fs::rename(&partial.0, &destination)?;
    Url::from_file_path(destination).map_err(|_| anyhow::anyhow!("invalid DASH cache location"))
}

struct PartialFile(PathBuf);

impl Drop for PartialFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

pub fn https_url(raw: &str) -> Result<Url> {
    let url = Url::parse(raw)?;
    ensure!(
        url.scheme() == "https"
            && url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none(),
        "invalid extension HTTPS URL"
    );
    Ok(url)
}

async fn download(raw: &str, headers: &HeaderMap) -> Result<Vec<u8>> {
    // Disable redirects for authenticated segment requests to keep headers at
    // the origin declared by the extension.
    static AUTH_HTTP: std::sync::OnceLock<Result<reqwest::Client, reqwest::Error>> =
        std::sync::OnceLock::new();
    let client = if headers.is_empty() {
        crate::proxy::http()
    } else {
        AUTH_HTTP
            .get_or_init(|| {
                reqwest::Client::builder()
                    .https_only(true)
                    .redirect(reqwest::redirect::Policy::none())
                    .timeout(Duration::from_secs(10))
                    .build()
            })
            .as_ref()
            .map_err(|_| anyhow::anyhow!("DASH HTTPS client unavailable"))?
            .clone()
    };
    let mut response = client
        .get(https_url(raw)?)
        .headers(headers.clone())
        .send()
        .await?
        .error_for_status()?;
    ensure!(response.status().is_success(), "DASH segment redirect");
    ensure!(
        response
            .content_length()
            .is_none_or(|length| length <= MAX_SEGMENT as u64),
        "DASH segment too large"
    );
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        ensure!(
            bytes.len() + chunk.len() <= MAX_SEGMENT,
            "DASH segment too large"
        );
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

fn flac_metadata(init: &[u8]) -> Result<&[u8]> {
    let movie = child(init, b"moov")?;
    let tracks: Vec<_> = boxes(movie)?
        .into_iter()
        .filter(|(kind, _)| *kind == b"trak")
        .collect();
    ensure!(tracks.len() == 1, "DASH init must contain one audio track");
    let sample_table = child(child(child(tracks[0].1, b"mdia")?, b"minf")?, b"stbl")?;
    let description = child(sample_table, b"stsd")?;
    ensure!(
        description.get(4..8) == Some(&[0, 0, 0, 1]),
        "invalid DASH sample description"
    );
    let sample = child(&description[8..], b"fLaC")?;
    ensure!(
        sample.get(8..10) == Some(&[0, 0]),
        "unsupported FLAC audio sample entry version"
    );
    let config = child(
        sample.get(28..).context("truncated FLAC sample entry")?,
        b"dfLa",
    )?;
    let metadata = config.get(4..).context("truncated FLAC configuration")?;
    ensure!(
        metadata.len() >= 38 && metadata[0] & 0x7f == 0 && metadata[1..4] == [0, 0, 34],
        "missing FLAC STREAMINFO"
    );
    let mut remaining = metadata;
    loop {
        let header = remaining
            .get(..4)
            .context("truncated FLAC metadata block")?;
        let length = u32::from_be_bytes([0, header[1], header[2], header[3]]) as usize;
        remaining = remaining
            .get(4 + length..)
            .context("invalid FLAC metadata block size")?;
        if header[0] & 0x80 != 0 {
            ensure!(remaining.is_empty(), "unexpected data after FLAC metadata");
            return Ok(metadata);
        }
    }
}

fn child<'a>(data: &'a [u8], requested: &[u8; 4]) -> Result<&'a [u8]> {
    boxes(data)?
        .into_iter()
        .find(|(kind, _)| *kind == requested)
        .map(|(_, body)| body)
        .with_context(|| format!("missing MP4 box {}", String::from_utf8_lossy(requested)))
}

fn boxes(mut data: &[u8]) -> Result<Vec<(&[u8], &[u8])>> {
    let mut boxes = Vec::new();
    while !data.is_empty() {
        ensure!(data.len() >= 8, "truncated MP4 box");
        let kind = &data[4..8];
        let (size, header) = match u32::from_be_bytes(data[..4].try_into()?) {
            0 => (data.len(), 8),
            1 => {
                let size = data.get(8..16).context("truncated extended MP4 box")?;
                (usize::try_from(u64::from_be_bytes(size.try_into()?))?, 16)
            }
            size => (size as usize, 8),
        };
        ensure!(size >= header && size <= data.len(), "invalid MP4 box size");
        boxes.push((kind, &data[header..size]));
        data = &data[size..];
    }
    Ok(boxes)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn atom(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let length = ((8 + body.len()) as u32).to_be_bytes();
        [&length[..], kind, body].concat()
    }

    #[test]
    fn extracts_streaminfo_from_a_single_flac_audio_track() {
        let metadata = [&[0x80, 0, 0, 34][..], &[0; 34]].concat();
        let config = atom(b"dfLa", &[&[0; 4][..], &metadata].concat());
        let sample = atom(b"fLaC", &[&[0; 28][..], &config].concat());
        let mut payload = atom(b"stsd", &[&[0, 0, 0, 0, 0, 0, 0, 1][..], &sample].concat());
        for kind in [b"stbl", b"minf", b"mdia", b"trak", b"moov"] {
            payload = atom(kind, &payload);
        }
        assert_eq!(flac_metadata(&payload).unwrap(), metadata);
        payload.pop();
        assert!(flac_metadata(&payload).is_err());
    }
}

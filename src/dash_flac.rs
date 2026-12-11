//! Decodes fragmented MP4 (ISO-BMFF) FLAC segments from an MPEG-DASH manifest.
//!
//! `Shared::segmented` stores the DASH `init` segment at block `0` and media segments
//! `1..N` at blocks `1..N`, with `starts[0] == 0.0` and `starts[k]` holding each media
//! segment's start timestamp in seconds. Seeking jumps straight to the target segment
//! and skips only the sub-segment remainder.

use std::io::{self, Read, Seek, SeekFrom};
use std::num::NonZero;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{Decoder, DecoderOptions};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, FormatReader};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

use crate::stream::{Shared, StreamReader};

struct DashSegmentReader {
    reader: StreamReader,
    cur: Bytes,
    off: usize,
    next_seg: usize,
    total_segs: usize,
}

impl DashSegmentReader {
    fn new(shared: Arc<Shared>, init: Bytes, start_seg: usize, total_segs: usize, passive: bool) -> Self {
        let reader = if passive {
            StreamReader::new_passive(shared)
        } else {
            StreamReader::new(shared)
        };
        Self {
            reader,
            cur: init,
            off: 0,
            next_seg: start_seg,
            total_segs,
        }
    }
}

impl Read for DashSegmentReader {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        while self.off >= self.cur.len() {
            if self.next_seg >= self.total_segs {
                return Ok(0);
            }
            self.cur = self.reader.block_at(self.next_seg)?;
            self.off = 0;
            self.next_seg += 1;
        }
        let n = out.len().min(self.cur.len() - self.off);
        out[..n].copy_from_slice(&self.cur[self.off..self.off + n]);
        self.off += n;
        Ok(n)
    }
}

impl Seek for DashSegmentReader {
    fn seek(&mut self, _pos: SeekFrom) -> io::Result<u64> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "dash segments are sequential"))
    }
}

impl MediaSource for DashSegmentReader {
    fn is_seekable(&self) -> bool {
        false
    }
    fn byte_len(&self) -> Option<u64> {
        None
    }
}

pub struct DashFlacSource {
    shared: Arc<Shared>,
    starts: Arc<[f64]>,
    init: Bytes,
    format: Box<dyn FormatReader>,
    decoder: Box<dyn Decoder>,
    track_id: u32,
    rate: u32,
    channels: u16,
    samples: Option<SampleBuffer<f32>>,
    buf: Vec<f32>,
    pos: usize,
    skip: usize,
    duration: Option<Duration>,
    passive: bool,
}

impl DashFlacSource {
    pub fn open(shared: Arc<Shared>) -> anyhow::Result<Self> {
        Self::open_with_mode(shared, false)
    }

    pub fn open_passive(shared: Arc<Shared>) -> anyhow::Result<Self> {
        Self::open_with_mode(shared, true)
    }

    fn open_with_mode(shared: Arc<Shared>, passive: bool) -> anyhow::Result<Self> {
        let starts = shared
            .segments
            .clone()
            .ok_or_else(|| anyhow::anyhow!("not a segmented DASH stream"))?;
        anyhow::ensure!(starts.len() >= 2, "DASH stream needs init + at least 1 media segment");

        let init = StreamReader::new_passive(shared.clone())
            .block_at(0)
            .map_err(|e| anyhow::anyhow!("DASH init segment failed: {e}"))?;

        let (format, decoder, track_id, mut rate, mut channels) =
            open_pipeline(shared.clone(), init.clone(), 1, starts.len(), passive)?;

        let duration = (shared.duration_ms > 0).then(|| Duration::from_millis(shared.duration_ms));
        let mut src = Self {
            shared,
            starts,
            init,
            format,
            decoder,
            track_id,
            rate,
            channels,
            samples: None,
            buf: Vec::new(),
            pos: 0,
            skip: 0,
            duration,
            passive,
        };
        anyhow::ensure!(src.refill(), "DASH FLAC stream produced no audio");
        if src.rate == 0 || src.channels == 0 {
            rate = src.rate;
            channels = src.channels;
            anyhow::ensure!(rate > 0 && channels > 0, "unknown DASH FLAC audio format");
        }
        Ok(src)
    }

    fn refill(&mut self) -> bool {
        loop {
            let packet = match self.format.next_packet() {
                Ok(p) => p,
                Err(SymphoniaError::ResetRequired) => continue,
                Err(_) => return false,
            };
            if packet.track_id() != self.track_id {
                continue;
            }
            match self.decoder.decode(&packet) {
                Ok(decoded) => {
                    let spec = *decoded.spec();
                    self.rate = spec.rate.max(self.rate);
                    self.channels = (spec.channels.count() as u16).max(self.channels);
                    let cap = decoded.capacity();
                    let need = cap * spec.channels.count().max(1);
                    let sb = match &mut self.samples {
                        Some(sb) if sb.capacity() >= need => sb,
                        slot => slot.insert(SampleBuffer::new(cap as u64, spec)),
                    };
                    sb.copy_interleaved_ref(decoded);
                    self.buf.clear();
                    self.buf.extend_from_slice(sb.samples());
                    let drop = self.skip.min(self.buf.len());
                    self.skip -= drop;
                    self.pos = drop;
                    if self.pos < self.buf.len() {
                        return true;
                    }
                }
                Err(SymphoniaError::DecodeError(msg)) => {
                    log::debug!("dash flac decode error: {msg}");
                }
                Err(_) => return false,
            }
        }
    }
}

fn open_pipeline(
    shared: Arc<Shared>,
    init: Bytes,
    start_seg: usize,
    total_segs: usize,
    passive: bool,
) -> anyhow::Result<(Box<dyn FormatReader>, Box<dyn Decoder>, u32, u32, u16)> {
    let reader = DashSegmentReader::new(shared, init, start_seg, total_segs, passive);
    let mss = MediaSourceStream::new(Box::new(reader), Default::default());
    let mut hint = Hint::new();
    hint.with_extension("mp4");
    hint.mime_type("audio/mp4");

    let probed = symphonia::default::get_probe().format(
        &hint,
        mss,
        &FormatOptions {
            enable_gapless: true,
            ..Default::default()
        },
        &MetadataOptions::default(),
    )?;
    let track = probed
        .format
        .default_track()
        .or_else(|| probed.format.tracks().first())
        .ok_or_else(|| anyhow::anyhow!("DASH stream has no audio track"))?;
    let track_id = track.id;
    let params = track.codec_params.clone();
    let rate = params.sample_rate.unwrap_or(44_100);
    let channels = params.channels.map_or(2, |c| c.count() as u16);
    let decoder = symphonia::default::get_codecs().make(&params, &DecoderOptions::default())?;
    Ok((probed.format, decoder, track_id, rate, channels))
}

impl Iterator for DashFlacSource {
    type Item = rodio::Sample;

    fn next(&mut self) -> Option<rodio::Sample> {
        if self.pos >= self.buf.len() && !self.refill() {
            return None;
        }
        let sample = self.buf[self.pos];
        self.pos += 1;
        Some(sample)
    }
}

impl rodio::Source for DashFlacSource {
    fn current_span_len(&self) -> Option<usize> {
        Some((self.buf.len() - self.pos).max(self.channels as usize))
    }

    fn channels(&self) -> rodio::ChannelCount {
        NonZero::new(self.channels).unwrap_or(NonZero::<u16>::MIN)
    }

    fn sample_rate(&self) -> rodio::SampleRate {
        NonZero::new(self.rate).unwrap_or(NonZero::<u32>::MIN)
    }

    fn total_duration(&self) -> Option<Duration> {
        self.duration
    }

    fn try_seek(&mut self, pos: Duration) -> Result<(), rodio::source::SeekError> {
        let t = pos.as_secs_f64();
        let media_starts = &self.starts[1..];
        let rel = media_starts.partition_point(|&s| s <= t).saturating_sub(1);
        let seg_idx = 1 + rel;
        let seg_start = self.starts[seg_idx];

        let (format, decoder, track_id, rate, channels) =
            open_pipeline(self.shared.clone(), self.init.clone(), seg_idx, self.starts.len(), self.passive)
                .map_err(|e| rodio::source::SeekError::Other(Arc::new(io::Error::other(e.to_string()))))?;

        self.format = format;
        self.decoder = decoder;
        self.track_id = track_id;
        self.rate = rate.max(self.rate);
        self.channels = channels.max(self.channels);
        self.buf.clear();
        self.pos = 0;

        let ahead = (t - seg_start).max(0.0);
        let frames = (ahead * self.rate as f64).round() as usize;
        self.skip = frames * self.channels as usize;
        Ok(())
    }
}

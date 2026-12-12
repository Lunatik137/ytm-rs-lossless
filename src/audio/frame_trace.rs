use std::cell::Cell;
use std::io::{BufWriter, Write};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

const CAPACITY: usize = 32_768;

#[derive(Clone, Copy)]
pub(super) struct OutputFrame {
    pub stream: usize,
    pub index: u64,
    pub rate: u32,
    pub channels: u16,
}

#[derive(Clone, Copy, Default)]
pub(super) struct SourceFrame {
    pub clock: f64,
    pub previous: f64,
    pub selected: f64,
    pub overlap: f32,
    pub fractional: f64,
    pub tempo: f32,
}

thread_local! {
    pub(super) static OUTPUT: Cell<Option<OutputFrame>> = const { Cell::new(None) };
    pub(super) static SOURCE: Cell<Option<SourceFrame>> = const { Cell::new(None) };
}

#[derive(Clone, Copy)]
pub(super) struct Record {
    pub output: OutputFrame,
    pub generation: u64,
    pub source_rate: u32,
    pub source_channels: u16,
    pub source: SourceFrame,
    pub event: &'static str,
    pub gain: f32,
    pub stage: u16,
    pub raw: f32,
    pub eq: f32,
    pub filter: f32,
    pub rendered: f32,
}

pub(super) struct Trace {
    records: Box<[OnceLock<Record>]>,
    next: AtomicUsize,
    streams: AtomicUsize,
}

impl Trace {
    pub fn open() -> Option<Arc<Self>> {
        if !cfg!(windows) {
            return None;
        }
        let path = std::env::var_os("YTM_AUTOMIX_FRAME_TRACE")?;
        if path.is_empty() {
            return None;
        }
        let file = std::fs::File::create(path).ok()?;
        let trace = Arc::new(Self {
            records: (0..CAPACITY).map(|_| OnceLock::new()).collect(),
            next: AtomicUsize::new(0),
            streams: AtomicUsize::new(1),
        });
        let weak = Arc::downgrade(&trace);
        std::thread::Builder::new().name("automix-frame-trace".into()).spawn(move || {
            let mut file = BufWriter::new(file);
            let _ = writeln!(file, "stream,output_frame,output_rate,output_channels,generation,source_rate,source_channels,source_clock,wsola_previous,wsola_selected,wsola_weight,resampler_phase,tempo,event,gain,stage,raw,eq,filter,rendered");
            let mut read = 0;
            while let Some(trace) = weak.upgrade() {
                while let Some(record) = trace.records.get(read).and_then(OnceLock::get) {
                    let Record {output: o, generation, source_rate, source_channels, source: s, event, gain, stage, raw, eq, filter, rendered} = *record;
                    if writeln!(file, "{},{},{},{},{generation},{source_rate},{source_channels},{:.6},{:.6},{:.6},{:.6},{:.6},{:.7},{event},{gain:.7},{stage},{raw:.7},{eq:.7},{filter:.7},{rendered:.7}",
                        o.stream, o.index, o.rate, o.channels, s.clock, s.previous, s.selected, s.overlap, s.fractional, s.tempo).is_err() {
                        return;
                    }
                    read += 1;
                }
                if file.flush().is_err() || read == CAPACITY {
                    return;
                }
                drop(trace);
                std::thread::sleep(Duration::from_millis(100));
            }
        }).ok()?;
        Some(trace)
    }

    pub fn stream(&self, rate: u32, channels: u16) -> OutputFrame {
        OutputFrame { stream: self.streams.fetch_add(1, Relaxed), index: 0, rate, channels }
    }

    pub fn record(&self, record: Record) {
        if self.next.load(Relaxed) < CAPACITY {
            let index = self.next.fetch_add(1, Relaxed);
            if let Some(slot) = self.records.get(index) {
                // Unique writer for each slot. The reader only polls .get() and never waits.
                let _ = slot.set(record);
            }
        }
    }
}

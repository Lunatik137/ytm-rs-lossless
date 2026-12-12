use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use crate::mix::{BeatThisCache, LearnedBeatGrid};

const WORKER: &str = include_str!("../../tools/cache_onnx_rhythm.py");
const RATE: u32 = 22_050;
static INFERENCE: Mutex<()> = Mutex::new(());
static JOB_ID: AtomicU64 = AtomicU64::new(0);

pub(super) struct RhythmWorker {
    python: PathBuf,
    models: PathBuf,
}

impl RhythmWorker {
    pub(super) fn configured() -> Option<Self> {
        if !cfg!(windows) || std::env::var_os("YTM_AUTOMIX_V3_LIVE_GAIN").as_deref() != Some("1".as_ref()) {
            return None;
        }
        let python = PathBuf::from(std::env::var_os("YTM_BEAT_THIS_PYTHON")?);
        let models = PathBuf::from(std::env::var_os("YTM_BEAT_THIS_MODELS")?);
        (python.is_absolute() && python.is_file() && models.is_absolute() && models.is_dir())
            .then_some(Self { python, models })
    }

    pub(super) fn analyze(&self, mono: &[f32], rate: u32) -> Option<LearnedBeatGrid> {
        if mono.len() < rate as usize * 4 {
            return None;
        }
        let mut pcm = super::automation::resample_all(mono, rate, RATE, 1);
        // The shared resampler drains its filter with padding. Inference covers source frames only.
        pcm.truncate((mono.len() as u64 * u64::from(RATE) / u64::from(rate)) as usize);
        let cache = crate::data_dir().join("beat-this-desktop-v1");
        let schema = format!("{:x}", Sha256::digest(WORKER.as_bytes()));
        let key = BeatThisCache::key_for_pcm(&pcm, &schema, "native-mono-22050");
        let _guard = INFERENCE.lock().ok()?;
        if let Some(grid) = BeatThisCache::load(&cache, &key) {
            log::debug!("automix_beat_this event=cache_hit beats={} downbeats={}", grid.beats.len(), grid.downbeats.len());
            return Some(grid);
        }
        let started = Instant::now();
        let result = self.infer(&cache, &pcm);
        match result {
            Ok(grid) => {
                let _ = BeatThisCache::save(&cache, &key, &grid);
                log::debug!("automix_beat_this event=inference elapsed_ms={} samples={} beats={} downbeats={}",
                    started.elapsed().as_millis(), pcm.len(), grid.beats.len(), grid.downbeats.len());
                Some(grid)
            }
            Err(err) => {
                log::debug!("automix_beat_this event=unavailable elapsed_ms={} samples={} error={err}",
                    started.elapsed().as_millis(), pcm.len());
                None
            }
        }
    }

    fn infer(&self, cache: &Path, pcm: &[f32]) -> std::io::Result<LearnedBeatGrid> {
        std::fs::create_dir_all(cache)?;
        let job = cache.join(format!("worker-{}-{}", std::process::id(), JOB_ID.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir(&job)?;
        let input = job.join("input.f32");
        let output = job.join("grid.json");
        let trace = job.join("worker.log");
        let result = (|| {
            let bytes: Vec<u8> = pcm.iter().flat_map(|sample| sample.to_le_bytes()).collect();
            std::fs::write(&input, bytes)?;
            let mut command = Command::new(&self.python);
            command.args(["-I", "-c", WORKER, "--pcm-worker"])
                .arg(&self.models).arg(&input).arg(&output)
                .stdin(Stdio::null()).stdout(Stdio::null()).stderr(std::fs::File::create(&trace)?);
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                command.creation_flags(0x0800_0000 | 0x0000_4000);
            }
            let mut child = command.spawn()?;
            // Cold ORT startup on the RC host took over 11 seconds. This worker never holds playback.
            let deadline = Instant::now() + Duration::from_secs(25);
            loop {
                match child.try_wait()? {
                    Some(status) if status.success() => break,
                    Some(status) => return Err(std::io::Error::other(format!("Beat This worker exited with {status}"))),
                    None if Instant::now() >= deadline => {
                        let _ = child.kill();
                        let _ = child.wait();
                        return Err(std::io::Error::from(std::io::ErrorKind::TimedOut));
                    }
                    None => std::thread::sleep(Duration::from_millis(40)),
                }
            }
            serde_json::from_slice(&std::fs::read(&output)?).map_err(std::io::Error::other)
        })();
        if result.is_err() && let Ok(file) = std::fs::File::open(&trace) {
            let mut worker_log = String::new();
            let _ = file.take(2048).read_to_string(&mut worker_log);
            log::debug!("automix_beat_this worker_trace={worker_log:?}");
        }
        let _ = std::fs::remove_file(trace);
        let _ = std::fs::remove_file(input);
        let _ = std::fs::remove_file(output);
        let _ = std::fs::remove_dir(job);
        result
    }
}

#![allow(dead_code)]

use std::ffi::{CStr, CString, c_char};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};

mod auth;
#[path = "../../../src/catalog.rs"]
mod catalog;
mod dash;
#[path = "../../../src/ext/mod.rs"]
mod ext;

use ext::{ExtManager, ExtTrackInput, SourceMode};

// The shared core also builds on desktop, where these hooks belong to the
// GUI and audio buffer. AVPlayer owns buffering on iOS.
mod stream {
    pub fn set_head_blocks(_: usize) {}
}

mod update {
    pub fn bundle_of(_: &std::path::Path) -> Option<std::path::PathBuf> {
        None
    }
}

macro_rules! tr {
    ($key:literal) => {
        $key
    };
}
pub(crate) use tr;

mod proxy {
    use super::*;

    pub fn http() -> reqwest::Client {
        static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
        CLIENT
            .get_or_init(|| {
                reqwest::Client::builder()
                    .https_only(true)
                    .connect_timeout(Duration::from_secs(5))
                    .timeout(Duration::from_secs(15))
                    .build()
                    .expect("initialize extension HTTPS client")
            })
            .clone()
    }
}

fn unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum Request {
    Snapshot,
    AddRepo {
        url: String,
    },
    Refresh,
    RemoveRepo {
        url: String,
    },
    Install {
        id: String,
        repo: String,
    },
    Remove {
        id: String,
    },
    Enable {
        id: String,
        enabled: bool,
    },
    Move {
        id: String,
        delta: isize,
    },
    Setting {
        id: String,
        key: String,
        value: Value,
    },
    Button {
        id: String,
        key: String,
    },
    NctStatus,
    NctLogin { account: String, password: String },
    NctLogout,
    AuthPending,
    AuthFinish {
        id: String,
        extension: String,
        url: Option<String>,
    },
    Resolve {
        track: ExtTrackInput,
        #[serde(default)]
        lossless_only: bool,
        #[serde(default)]
        extension_id: Option<String>,
    },
}

struct Core {
    directory: PathBuf,
    runtime: tokio::runtime::Runtime,
    manager: Arc<ExtManager>,
    changes: Mutex<()>,
}

impl Core {
    fn new(directory: &Path) -> Result<Self> {
        std::fs::create_dir_all(directory)?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?;
        let http = proxy::http();
        let catalog = Arc::new(catalog::Client::new(http.clone(), directory));
        let manager = ExtManager::new(
            directory.to_path_buf(),
            runtime.handle().clone(),
            http,
            catalog,
            Arc::new(|| {}),
            Arc::new(|_, _| {}),
        );
        manager.set_builtin_lossless_enabled(false);
        Ok(Self {
            directory: directory.to_path_buf(),
            runtime,
            manager,
            changes: Mutex::new(()),
        })
    }

    fn execute(&self, request: Request) -> Result<Value> {
        let manager = &self.manager;
        match &request {
            Request::AuthPending => return Ok(json!(auth::current())),
            Request::AuthFinish { id, extension, url } => {
                auth::finish(id, extension, url.clone());
                return Ok(Value::Null);
            }
            _ => {}
        }
        if let Request::Resolve {
            mut track,
            lossless_only,
            extension_id,
        } = request
        {
            if matches!(manager.source_mode(), SourceMode::NativeOnly)
                || !manager.has_active_audio_source()
            {
                return Ok(Value::Null);
            }
            track.quality = Some("hi-res".into());
            return self.runtime.block_on(async {
                let resolve = async {
                    let mut excluded = Vec::new();
                    if let Some(id) = extension_id {
                        let installed = manager.snapshots();
                        if !installed.iter().any(|e| e.id == id && e.enabled) {
                            return Value::Null;
                        }
                        excluded.extend(installed.into_iter().filter(|e| e.id != id).map(|e| e.id));
                    }
                    loop {
                        let timeout = Duration::from_secs(8);
                        let (stream, _) = if lossless_only {
                            manager.resolve_lossless_excluding(track.clone(), timeout, &excluded).await
                        } else {
                            manager.resolve_audio_excluding(track.clone(), timeout, &excluded).await
                        };
                        let Some(stream) = stream else { return Value::Null };
                        let url = if let Some(manifest) = &stream.parsed_mpd {
                            dash::prepare(manifest, &stream.headers).await
                        } else if let Some(url) = stream.url.as_deref() {
                            dash::https_url(url)
                        } else {
                            Err(anyhow::anyhow!("extension stream has no URL"))
                        };
                        if let Ok(url) = url {
                            let headers = if url.scheme() == "file" { Vec::new() } else { stream.headers };
                            return json!({
                                "url": url.as_str(), "name": stream.ext_name, "id": stream.ext_id,
                                "codec": stream.codec, "lossless": stream.lossless,
                                "bitDepth": stream.bit_depth, "sampleRate": stream.sample_rate,
                                "bitrateKbps": stream.bitrate_kbps, "durationMs": stream.duration_ms,
                                "headers": headers,
                            });
                        }
                        excluded.push(stream.ext_id);
                    }
                };
                Ok(tokio::time::timeout(Duration::from_secs(18), resolve).await.unwrap_or(Value::Null))
            });
        }

        let _guard = self
            .changes
            .lock()
            .map_err(|_| anyhow::anyhow!("extension update interrupted"))?;
        match request {
            Request::NctStatus => return Ok(json!(manager.nct_connected())),
            Request::NctLogin { account, password } => {
                return Ok(json!(self.runtime.block_on(manager.nct_account(Some((account, password))))?));
            }
            Request::NctLogout => return Ok(json!(self.runtime.block_on(manager.nct_account(None))?)),
            Request::Snapshot => {}
            Request::AddRepo { url } => {
                self.runtime.block_on(manager.add_store_repo(&url))?;
            }
            Request::Refresh => self.runtime.block_on(manager.refresh_all_stores())?,
            Request::RemoveRepo { url } => manager.remove_store_repo(&url),
            Request::Install { id, repo } => {
                let (_, entries) = manager.store_snapshot();
                let entry = entries
                    .iter()
                    .find(|entry| entry.id == id && entry.repo_url == repo)
                    .context("extension is no longer in the store")?;
                self.runtime.block_on(manager.install_store_entry(entry))?;
            }
            Request::Remove { id } => manager.remove_extension(&id)?,
            Request::Enable { id, enabled } => manager.set_enabled(&id, enabled),
            Request::Move { id, delta } => manager.move_priority(&id, delta.clamp(-1, 1)),
            Request::Setting { id, key, value } => manager.set_setting(&id, &key, value),
            Request::Button { id, key } => manager.click_button(&id, &key),
            Request::Resolve { .. } | Request::AuthPending | Request::AuthFinish { .. } => {
                unreachable!()
            }
        }
        let (repos, entries) = manager.store_snapshot();
        let installed: Vec<_> = manager.snapshots().into_iter().map(|entry| json!({
            "id": entry.id, "name": entry.name, "version": entry.version,
            "description": entry.description, "enabled": entry.enabled, "status": entry.status_text,
            "settings": entry.settings_defs, "values": entry.settings_vals,
        })).collect();
        Ok(json!({ "repos": repos, "entries": entries, "installed": installed }))
    }
}

fn execute(directory: &Path, request: Request) -> Result<Value> {
    static CORE: Mutex<Option<Arc<Core>>> = Mutex::new(None);
    let core = {
        let mut guard = CORE
            .lock()
            .map_err(|_| anyhow::anyhow!("extension core unavailable"))?;
        if guard.is_none() {
            *guard = Some(Arc::new(Core::new(directory)?));
        }
        guard.as_ref().unwrap().clone()
    };
    ensure!(core.directory == directory, "extension directory changed");
    core.execute(request)
}

/// Both strings must be valid, NUL-terminated UTF-8. Free the result using
/// `spotube_myspoti_free`. Call off the UI thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn spotube_myspoti_execute(
    directory: *const c_char,
    request: *const c_char,
) -> *mut c_char {
    let result = std::panic::catch_unwind(|| -> Result<Value> {
        ensure!(
            !directory.is_null() && !request.is_null(),
            "missing extension request"
        );
        let directory = Path::new(unsafe { CStr::from_ptr(directory) }.to_str()?);
        let request = serde_json::from_slice(unsafe { CStr::from_ptr(request) }.to_bytes())?;
        execute(directory, request)
    });
    let payload = match result {
        Ok(Ok(value)) => json!({ "data": value }),
        Ok(Err(error)) => json!({ "error": error.to_string() }),
        Err(_) => json!({ "error": "Extension runtime stopped unexpectedly" }),
    };
    CString::new(payload.to_string())
        .expect("JSON escapes NUL")
        .into_raw()
}

/// The pointer must come from `spotube_myspoti_execute` and be freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn spotube_myspoti_free(pointer: *mut c_char) {
    if !pointer.is_null() {
        drop(unsafe { CString::from_raw(pointer) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nct_account_checks_provider_before_login() {
        let dir = std::env::temp_dir().join(format!("myspoti-nct-test-{}", std::process::id()));
        let ext = dir.join("extensions/nct.flow.lossless");
        std::fs::create_dir_all(&ext).unwrap();
        std::fs::write(ext.join("manifest.json"),
            r#"{"id":"nct.flow.lossless","name":"NCT","provides":["audio.source"]}"#).unwrap();
        std::fs::write(ext.join("main.js"), "myspoti.provide('message', function(){ return {ok:true,account:{loggedIn:true}}; });").unwrap();
        let core = Core::new(&dir).unwrap();
        assert_eq!(core.execute(Request::NctStatus).unwrap(), false);
        let request = serde_json::from_str(r#"{"action":"nct_login","account":"test","password":"mock"}"#).unwrap();
        assert!(core.execute(request).unwrap_err().to_string().contains("version mismatch"));
        // Exercise guest logout offline when the reviewed provider fixture is available.
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/nct-source.js");
        if fixture.exists() {
            std::fs::copy(fixture, ext.join("main.js")).unwrap();
            core.manager.reload_from_disk();
            assert_eq!(core.execute(Request::NctLogout).unwrap(), false);
        }
        drop(core);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn bridge_resolves_audio_from_installed_javascript_and_respects_disable() {
        let dir = std::env::temp_dir().join(format!("myspoti-bridge-test-{}", std::process::id()));
        let ext = dir.join("extensions/test.ios");
        std::fs::create_dir_all(&ext).unwrap();
        std::fs::write(
            ext.join("manifest.json"),
            r#"{"id":"test.ios","name":"iOS test","provides":["audio.source"]}"#,
        )
        .unwrap();
        std::fs::write(
            ext.join("main.js"),
            r#"
            myspoti.provide("audio.source", function(track) {
                return track.title === "Test track" ? {
                    url: "https://example.com/test.flac", codec: "FLAC", lossless: true,
                    bitDepth: 24, sampleRate: 96000, headers: {"X-Extension": "ios"}
                } : null;
            });
        "#,
        )
        .unwrap();

        let nct = dir.join("extensions/nct.flow.lossless");
        std::fs::create_dir_all(&nct).unwrap();
        std::fs::write(nct.join("manifest.json"),
            r#"{"id":"nct.flow.lossless","name":"Z NCT","provides":["audio.source"]}"#).unwrap();
        std::fs::write(nct.join("main.js"), r#"
            myspoti.provide("audio.source", function(track) {
                if (track.title !== "Test track" || track.allowLossyFallback) return null;
                return {url:"https://example.com/nct.flac", codec:"FLAC", lossless:true, bitDepth:16};
            });
        "#).unwrap();

        let core = Core::new(&dir).unwrap();
        let request = r#"{
            "action":"resolve","track":{
                "id":"track","title":"Test track","artist":"Test artist","artists":["Test artist"],
                "isrc":"USRC17607839","ahead":false,"again":false,"test":false
            }
        }"#;
        let first = core.execute(serde_json::from_str(request).unwrap()).unwrap();
        assert_eq!(first["id"], "nct.flow.lossless");
        let mut other: Value = serde_json::from_str(request).unwrap();
        other["extension_id"] = json!("test.ios");
        assert_eq!(core.execute(serde_json::from_value(other).unwrap()).unwrap()["id"], "test.ios");
        core.execute(Request::Enable { id: "nct.flow.lossless".into(), enabled: false }).unwrap();
        let stream = core
            .execute(serde_json::from_str(request).unwrap())
            .unwrap();
        assert_eq!(stream["url"], "https://example.com/test.flac");
        assert_eq!(stream["bitDepth"], 24);
        assert_eq!(stream["id"], "test.ios");
        let mut pinned: Value = serde_json::from_str(request).unwrap();
        pinned["extension_id"] = json!("nct.flow.lossless");
        assert!(core.execute(serde_json::from_value(pinned.clone()).unwrap()).unwrap().is_null());
        pinned["extension_id"] = json!("test.ios");
        assert_eq!(core.execute(serde_json::from_value(pinned).unwrap()).unwrap()["id"], "test.ios");
        assert_eq!(stream["headers"], json!([["X-Extension", "ios"]]));
        core.execute(Request::Enable {
            id: "test.ios".into(),
            enabled: false,
        })
        .unwrap();
        assert!(
            core.execute(serde_json::from_str(request).unwrap())
                .unwrap()
                .is_null()
        );
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
}

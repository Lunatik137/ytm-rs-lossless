//! MySpoti QuickJS extension host, priority cascade, lossless validation, and persistence.

pub mod health;
pub mod mpd;
pub mod native_lossless;
pub mod runtime;
pub mod store;

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use runtime::{AuthUiState, ExtLogEntry, ExtShared, ExtWorker};

pub const NCT: &str = "nct.flow.lossless";
pub const PLAY_EXT_WAIT: Duration = Duration::from_secs(20);
pub const PINNED_EXT_WAIT: Duration = Duration::from_secs(24);
pub const PREFETCH_EXT_WAIT: Duration = Duration::from_secs(22);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "kebab-case")]
pub enum SourceMode {
    Auto,
    Pinned { id: String },
    NativeOnly,
}

impl Default for SourceMode {
    fn default() -> Self {
        Self::Auto
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct SourcePrefs {
    #[serde(flatten)]
    pub mode: SourceMode,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct SavedExtEntry {
    pub id: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub settings: HashMap<String, serde_json::Value>,
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Deserialize)]
pub struct ManifestAction {
    pub name: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingDef {
    pub key: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub label: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub default: Option<serde_json::Value>,
    #[serde(default)]
    pub options: Vec<String>,
    #[serde(default)]
    #[allow(dead_code)]
    pub section: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtManifest {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub author: String,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_main")]
    pub main: String,
    #[serde(default)]
    pub provides: Vec<String>,
    #[serde(default)]
    pub actions: Vec<ManifestAction>,
    #[serde(default)]
    pub settings: Vec<SettingDef>,
}

fn default_main() -> String {
    "main.js".into()
}

impl ExtManifest {
    pub fn supports_hook(&self, hook: &str) -> bool {
        if self.provides.is_empty() && self.actions.is_empty() {
            return true;
        }
        let dot = hook;
        let dash = hook.replace('.', "-");
        self.provides.iter().any(|p| p == dot || p == &dash)
            || self.actions.iter().any(|a| a.name == dot || a.name == dash)
    }

    pub fn auth_button_key(&self) -> Option<&str> {
        let priority = [
            "pair_mornye",
            "verify_all",
            "verify_tidal",
            "force_verify",
            "pair_tidal",
            "login_tidal",
        ];
        for wanted in priority {
            if let Some(def) = self
                .settings
                .iter()
                .find(|s| s.kind == "button" && s.key == wanted)
            {
                return Some(def.key.as_str());
            }
        }
        self.settings
            .iter()
            .find(|s| {
                s.kind == "button"
                    && (s.key.contains("pair")
                        || s.key.contains("verify")
                        || s.key.contains("auth")
                        || s.key.contains("login"))
                    && !s.key.contains("link")
                    && !s.key.contains("forget")
            })
            .map(|s| s.key.as_str())
    }
}

#[derive(Clone, Debug)]
pub struct ExtSnapshot {
    pub id: String,
    pub name: String,
    pub version: String,
    pub author: String,
    pub description: String,
    pub enabled: bool,
    pub rank: usize,
    pub total: usize,
    pub status_text: String,
    pub auth_state: AuthUiState,
    pub auth_button_key: Option<String>,
    pub settings_defs: Vec<SettingDef>,
    pub settings_vals: HashMap<String, serde_json::Value>,
    pub ema_ms: Option<u64>,
    pub success_rate: Option<f32>,
    pub in_cooldown: bool,
    #[allow(dead_code)]
    pub logs: Vec<ExtLogEntry>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct ExtTrackInput {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub artists: Vec<String>,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
    pub isrc: Option<String>,
    pub explicit: Option<bool>,
    pub ahead: bool,
    pub again: bool,
    pub test: bool,
    pub quality: Option<String>,
}

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct ResolvedExtStream {
    pub ext_id: String,
    pub ext_name: String,
    pub provider: String,
    pub url: Option<String>,
    pub parsed_mpd: Option<mpd::ParsedMpd>,
    pub headers: Vec<(String, String)>,
    pub codec: String,
    pub bit_depth: Option<u32>,
    pub sample_rate: Option<u32>,
    pub bitrate_kbps: Option<u32>,
    pub duration_ms: Option<u64>,
    pub expires_in_ms: Option<u64>,
    pub lossless: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(dead_code)]
pub struct ResolveTraceStep {
    pub ext_id: String,
    pub ext_name: String,
    pub elapsed_ms: u64,
    pub outcome: String,
    pub matched: bool,
}

#[derive(Clone, Debug)]
pub struct TestTrackReport {
    pub track_label: String,
    pub isrc: Option<String>,
    pub resolved: Option<ResolvedExtStream>,
    pub trace: Vec<ResolveTraceStep>,
    pub elapsed_ms: u64,
}

struct LoadedExt {
    manifest: ExtManifest,
    enabled: bool,
    dir: PathBuf,
    worker: Arc<ExtWorker>,
}

pub struct ExtManager {
    exts_dir: PathBuf,
    exts_file: PathBuf,
    source_file: PathBuf,
    store_file: PathBuf,
    rt_handle: tokio::runtime::Handle,
    http: reqwest::Client,
    catalog: Arc<crate::catalog::Client>,
    wake: Arc<dyn Fn() + Send + Sync>,
    notify_cb: Arc<dyn Fn(String, String) + Send + Sync>,
    source_prefs: RwLock<SourcePrefs>,
    source_epoch: AtomicU64,
    builtin_lossless_enabled: AtomicBool,
    health: Arc<health::SourceHealthTracker>,
    extensions: Arc<RwLock<Vec<LoadedExt>>>,
    store_repos: RwLock<Vec<store::SavedStoreRepo>>,
    store_entries: RwLock<Vec<store::StoreEntry>>,
    global_logs: Arc<Mutex<VecDeque<ExtLogEntry>>>,
    save_guard: Arc<Mutex<()>>,
}

impl ExtManager {
    pub fn new(
        data_dir: PathBuf,
        rt_handle: tokio::runtime::Handle,
        http: reqwest::Client,
        catalog: Arc<crate::catalog::Client>,
        wake: Arc<dyn Fn() + Send + Sync>,
        notify_cb: Arc<dyn Fn(String, String) + Send + Sync>,
    ) -> Arc<Self> {
        let exts_dir = data_dir.join("extensions");
        let exts_file = data_dir.join("extensions.json");
        let source_file = data_dir.join("source.json");
        let health_file = data_dir.join("ext_health.json");
        let store_file = data_dir.join("ext_stores.json");
        let _ = std::fs::create_dir_all(&exts_dir);
        seed_starter_extensions(&exts_dir, &exts_file);

        let source_prefs = load_source_prefs(&source_file);
        let health = Arc::new(health::SourceHealthTracker::load(health_file));
        let (repos, entries) = store::load_store_state(&store_file);
        let mgr = Arc::new(Self {
            exts_dir,
            exts_file,
            source_file,
            store_file,
            rt_handle,
            http,
            catalog,
            wake,
            notify_cb,
            source_prefs: RwLock::new(source_prefs),
            source_epoch: AtomicU64::new(0),
            builtin_lossless_enabled: AtomicBool::new(true),
            health,
            extensions: Arc::new(RwLock::new(Vec::new())),
            store_repos: RwLock::new(repos),
            store_entries: RwLock::new(entries),
            global_logs: Arc::new(Mutex::new(VecDeque::new())),
            save_guard: Arc::new(Mutex::new(())),
        });
        mgr.reload_from_disk();
        mgr
    }

    pub fn source_epoch(&self) -> u64 {
        self.source_epoch.load(Ordering::Acquire)
    }

    #[allow(dead_code)]
    pub(crate) fn set_builtin_lossless_enabled(&self, enabled: bool) {
        self.builtin_lossless_enabled.store(enabled, Ordering::Release);
    }

    #[allow(dead_code)]
    pub(crate) fn has_active_audio_source(&self) -> bool {
        self.extensions.read().unwrap().iter()
            .any(|entry| entry.enabled && entry.manifest.supports_hook("audio.source"))
    }

    pub fn abort_ahead_jobs(&self) {
        let workers: Vec<Arc<ExtWorker>> = self
            .extensions
            .read()
            .unwrap()
            .iter()
            .map(|e| e.worker.clone())
            .collect();
        for w in workers {
            w.abort_ahead_jobs();
        }
    }

    pub fn abort_audio_jobs(&self) {
        let workers: Vec<Arc<ExtWorker>> = self
            .extensions
            .read()
            .unwrap()
            .iter()
            .map(|e| e.worker.clone())
            .collect();
        for w in workers {
            w.abort_audio_jobs();
        }
    }

    pub fn source_mode_label(&self) -> &'static str {
        let mode = self.source_mode();
        let prefs = self.health.prefs();
        match mode {
            SourceMode::Auto if prefs.smart_priority => "SmartAuto",
            SourceMode::Auto => "Auto",
            SourceMode::Pinned { .. } => "Pinned",
            SourceMode::NativeOnly => "YouTube",
        }
    }

    pub fn health(&self) -> &Arc<health::SourceHealthTracker> {
        &self.health
    }

    pub fn store_snapshot(&self) -> (Vec<store::SavedStoreRepo>, Vec<store::StoreEntry>) {
        (
            self.store_repos.read().unwrap().clone(),
            self.store_entries.read().unwrap().clone(),
        )
    }

    pub async fn add_store_repo(&self, raw_url: &str) -> anyhow::Result<usize> {
        let source = store::parse_repo_input(raw_url)?;
        let mut entries = store::fetch_repo_catalog(&self.http, &source).await?;
        let canonical = source.canonical_url();
        let kind = source.kind();
        let is_builtin = store::is_builtin_repo(&canonical);
        if is_builtin {
            // The upstream store no longer lists every supported extension.
            store::include_missing_builtins(&mut entries);
        }
        let count = entries.len();
        let label = if is_builtin {
            "Built-in Lossless Store".to_owned()
        } else {
            canonical
                .trim_start_matches("https://")
                .trim_start_matches("http://")
                .to_owned()
        };

        {
            let mut repos = self.store_repos.write().unwrap();
            repos.retain(|r| r.url != canonical && !(is_builtin && store::is_builtin_repo(&r.url)));
            repos.push(store::SavedStoreRepo {
                url: canonical.clone(),
                label,
                host_kind: kind,
                entry_count: count,
                hidden: is_builtin,
            });
        }
        {
            let mut cached = self.store_entries.write().unwrap();
            cached.retain(|e| e.repo_url != canonical && !entries.iter().any(|n| n.id == e.id));
            cached.extend(entries);
        }
        self.persist_store();
        (self.wake)();
        Ok(count)
    }

    pub async fn refresh_all_stores(&self) -> anyhow::Result<()> {
        let urls: Vec<String> = self
            .store_repos
            .read()
            .unwrap()
            .iter()
            .map(|r| r.url.clone())
            .collect();
        for u in urls {
            let _ = self.add_store_repo(&u).await;
        }
        Ok(())
    }

    pub fn remove_store_repo(&self, repo_url: &str) {
        if store::is_builtin_repo(repo_url) {
            return;
        }
        self.store_repos
            .write()
            .unwrap()
            .retain(|r| r.url != repo_url || r.hidden || store::is_builtin_repo(&r.url));
        self.store_entries
            .write()
            .unwrap()
            .retain(|e| e.repo_url != repo_url || store::is_builtin_repo(&e.repo_url));
        self.persist_store();
        (self.wake)();
    }

    pub fn nct_connected(&self) -> bool {
        self.extensions.read().unwrap().iter().any(|e| {
            e.manifest.id == NCT && e.worker.shared.storage.lock().unwrap().contains_key("nctflow_session_v1")
        })
    }

    pub async fn nct_account(self: &Arc<Self>, login: Option<(String, String)>) -> anyhow::Result<bool> {
        use sha2::{Digest, Sha256};
        let installed = self.extensions.read().unwrap().iter().any(|e| e.manifest.id == NCT);
        if !installed {
            if login.is_none() {
                return Ok(false);
            }
            let entry = store::builtin_catalog().into_iter().find(|e| e.id == NCT)
                .ok_or_else(|| anyhow::anyhow!("NCT Flow unavailable"))?;
            self.install_store_entry(&entry).await?;
        }
        let (worker, enabled) = self.extensions.read().unwrap().iter()
            .find(|e| e.manifest.id == NCT).map(|e| (e.worker.clone(), e.enabled))
            .ok_or_else(|| anyhow::anyhow!("NCT Flow missing"))?;
        // Only the reviewed provider may receive account input, even if a custom store reuses its ID.
        let digest = format!("{:x}", Sha256::digest(worker.shared.script.as_bytes()));
        anyhow::ensure!(digest == "d0bc33ffa5b335b1451d179f5d653eb82c27191a52267374f3ff8d393b67b918",
            "NCT Flow version mismatch");
        let signing_in = login.is_some();
        let payload = match login {
            Some((account, pwd)) => serde_json::json!({"kind":"nct_page_login","account":account,"pwd":pwd}),
            None => serde_json::json!({"kind":"nct_page_logout"}),
        };
        if !enabled {
            worker.start();
        }
        let response = worker.dispatch_with_options("message", payload.to_string(), Duration::from_secs(22), false).await;
        let ok = response.ok().flatten().and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
            .is_some_and(|v| v["ok"] == true && v["account"]["loggedIn"] == signing_in);
        if !enabled {
            if ok && signing_in {
                self.set_enabled(NCT, true);
            } else {
                worker.stop();
            }
        }
        anyhow::ensure!(ok, "NCT account request failed");
        self.source_epoch.fetch_add(1, Ordering::AcqRel);
        (self.wake)();
        Ok(signing_in)
    }

    pub async fn install_store_entry(self: &Arc<Self>, entry: &store::StoreEntry) -> anyhow::Result<String> {
        let id = store::download_and_install(&self.http, entry, &self.exts_dir).await?;
        self.reload_from_disk();
        Ok(id)
    }

    fn persist_store(&self) {
        let repos = self.store_repos.read().unwrap().clone();
        let entries = self.store_entries.read().unwrap().clone();
        store::save_store_state(&self.store_file, &repos, &entries);
    }

    pub fn reload_from_disk(self: &Arc<Self>) {
        // Stop existing workers cleanly first.
        {
            let guard = self.extensions.read().unwrap();
            for ext in guard.iter() {
                ext.worker.stop();
            }
        }

        let saved_list = load_saved_ext_entries(&self.exts_file);

        let mut discovered = HashMap::new();
        if let Ok(entries) = std::fs::read_dir(&self.exts_dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if !path.is_dir() {
                    continue;
                }
                if path.file_name().is_some_and(|n| n == "webview") {
                    continue;
                }
                if let Some((manifest, script)) = read_ext_dir(&path) {
                    discovered.insert(manifest.id.clone(), (path, manifest, script));
                }
            }
        }

        let mut loaded = Vec::new();
        let mut seen = HashSet::new();

        for saved in &saved_list {
            if let Some((dir, manifest, script)) = discovered.remove(&saved.id) {
                seen.insert(saved.id.clone());
                let ext = self.build_loaded_ext(dir, manifest, script, saved.enabled, saved.settings.clone());
                loaded.push(ext);
            }
        }
        let mut remaining: Vec<_> = discovered.into_values().collect();
        remaining.sort_by(|a, b| a.1.name.to_lowercase().cmp(&b.1.name.to_lowercase()));
        for (dir, manifest, script) in remaining {
            if seen.insert(manifest.id.clone()) {
                let ext = self.build_loaded_ext(dir, manifest, script, true, HashMap::new());
                loaded.push(ext);
            }
        }

        loaded.sort_by_key(|e| e.manifest.id != NCT);
        for ext in &loaded {
            if ext.enabled {
                ext.worker.start();
            }
        }

        *self.extensions.write().unwrap() = loaded;
        self.source_epoch.fetch_add(1, Ordering::AcqRel);
        self.save_extensions_index();
        (self.wake)();
    }

    fn build_loaded_ext(
        self: &Arc<Self>,
        dir: PathBuf,
        manifest: ExtManifest,
        script: String,
        enabled: bool,
        saved_settings: HashMap<String, serde_json::Value>,
    ) -> LoadedExt {
        let mut settings = HashMap::new();
        for def in &manifest.settings {
            if let Some(def_val) = &def.default {
                settings.insert(def.key.clone(), def_val.clone());
            }
        }
        for (k, v) in saved_settings {
            settings.insert(k, v);
        }

        let storage_path = dir.join("storage.json");
        let storage_map = std::fs::read_to_string(&storage_path)
            .ok()
            .and_then(|s| serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(&s).ok())
            .unwrap_or_default();

        let webview_profile = self.exts_dir.join("webview").join(safe_dir_segment(&manifest.id));
        let mgr_weak = Arc::downgrade(self);
        let save_settings_cb = Arc::new(move || {
            if let Some(mgr) = mgr_weak.upgrade() {
                mgr.save_extensions_index();
            }
        });
        let mgr_weak_auth = Arc::downgrade(self);
        let on_auth_verified: Arc<dyn Fn(&str) + Send + Sync> = Arc::new(move |ext_id| {
            if let Some(mgr) = mgr_weak_auth.upgrade() {
                mgr.health.clear_cooldown(ext_id);
                (mgr.wake)();
            }
        });

        let shared = Arc::new(ExtShared {
            id: manifest.id.clone(),
            name: manifest.name.clone(),
            version: manifest.version.clone(),
            script: Arc::new(script),
            storage_path,
            webview_profile,
            storage: Arc::new(Mutex::new(storage_map)),
            settings: Arc::new(RwLock::new(settings)),
            status_text: Arc::new(RwLock::new(String::new())),
            auth_state: Arc::new(Mutex::new(AuthUiState::default())),
            auth_seq: Default::default(),
            user_interactive: Default::default(),
            logs: Mutex::new(VecDeque::new()),
            global_logs: self.global_logs.clone(),
            rt_handle: self.rt_handle.clone(),
            http: self.http.clone(),
            catalog: self.catalog.clone(),
            wake: self.wake.clone(),
            notify_cb: self.notify_cb.clone(),
            save_settings_cb,
            on_auth_verified,
        });

        let worker = ExtWorker::new(shared);
        LoadedExt {
            manifest,
            enabled,
            dir,
            worker,
        }
    }

    pub fn save_extensions_index(&self) {
        let _guard = self.save_guard.lock().unwrap();
        let entries: Vec<SavedExtEntry> = {
            let guard = self.extensions.read().unwrap();
            guard
                .iter()
                .map(|ext| SavedExtEntry {
                    id: ext.manifest.id.clone(),
                    enabled: ext.enabled,
                    settings: ext.worker.shared.settings.read().unwrap().clone(),
                })
                .collect()
        };
        if let Ok(json) = serde_json::to_string_pretty(&entries) {
            let tmp = self.exts_file.with_extension("json.tmp");
            if std::fs::write(&tmp, &json).is_ok() {
                if std::fs::rename(&tmp, &self.exts_file).is_err() {
                    let _ = std::fs::write(&self.exts_file, json);
                }
            } else {
                let _ = std::fs::write(&self.exts_file, json);
            }
        }
    }

    pub fn source_mode(&self) -> SourceMode {
        self.source_prefs.read().unwrap().mode.clone()
    }

    pub fn set_source_mode(&self, mode: SourceMode) {
        *self.source_prefs.write().unwrap() = SourcePrefs { mode: mode.clone() };
        self.source_epoch.fetch_add(1, Ordering::AcqRel);
        self.abort_audio_jobs();
        if let Ok(json) = serde_json::to_string_pretty(&SourcePrefs { mode }) {
            let tmp = self.source_file.with_extension("json.tmp");
            if std::fs::write(&tmp, &json).is_ok() {
                if std::fs::rename(&tmp, &self.source_file).is_err() {
                    let _ = std::fs::write(&self.source_file, json);
                }
            } else {
                let _ = std::fs::write(&self.source_file, json);
            }
        }
        (self.wake)();
    }

    pub fn snapshots(&self) -> Vec<ExtSnapshot> {
        let now = crate::unix_secs();
        let metrics = self.health.all_telemetry();
        let guard = self.extensions.read().unwrap();
        let total = guard.len();
        guard
            .iter()
            .enumerate()
            .map(|(i, ext)| {
                let shared = &ext.worker.shared;
                let m = metrics.get(&ext.manifest.id);
                ExtSnapshot {
                    id: ext.manifest.id.clone(),
                    name: ext.manifest.name.clone(),
                    version: ext.manifest.version.clone(),
                    author: ext.manifest.author.clone(),
                    description: ext.manifest.description.clone(),
                    enabled: ext.enabled,
                    rank: i + 1,
                    total,
                    status_text: shared.status_text.read().unwrap().clone(),
                    auth_state: shared.auth_state.lock().unwrap().clone(),
                    auth_button_key: ext.manifest.auth_button_key().map(str::to_owned),
                    settings_defs: ext.manifest.settings.clone(),
                    settings_vals: shared.settings.read().unwrap().clone(),
                    ema_ms: m.filter(|t| t.ema_ms > 0.0).map(|t| t.ema_ms.round() as u64),
                    success_rate: m.and_then(|t| t.success_rate()),
                    in_cooldown: m.is_some_and(|t| t.in_cooldown(now).is_some()),
                    logs: shared.recent_logs(),
                }
            })
            .collect()
    }

    pub fn global_logs(&self) -> Vec<ExtLogEntry> {
        self.global_logs.lock().unwrap().iter().cloned().collect()
    }

    pub fn clear_global_logs(&self) {
        self.global_logs.lock().unwrap().clear();
        for ext in self.extensions.read().unwrap().iter() {
            ext.worker.shared.logs.lock().unwrap().clear();
        }
        (self.wake)();
    }

    pub fn record_cdn_failure(&self, ext_id: &str, elapsed_ms: u64, reason: &str) {
        self.health.record_failure(ext_id, elapsed_ms, reason, crate::unix_secs());
    }

    pub fn set_enabled(&self, id: &str, enabled: bool) {
        {
            let mut guard = self.extensions.write().unwrap();
            if let Some(ext) = guard.iter_mut().find(|e| e.manifest.id == id) {
                ext.enabled = enabled;
                if enabled {
                    ext.worker.start();
                    self.health.clear_cooldown(id);
                } else {
                    ext.worker.stop();
                }
            }
        }
        self.source_epoch.fetch_add(1, Ordering::AcqRel);
        self.abort_audio_jobs();
        self.save_extensions_index();
        (self.wake)();
    }

    pub fn move_priority(&self, id: &str, delta: isize) {
        {
            let mut guard = self.extensions.write().unwrap();
            if let Some(idx) = guard.iter().position(|e| e.manifest.id == id) {
                let target = idx as isize + delta;
                if target >= 0 && (target as usize) < guard.len() {
                    guard.swap(idx, target as usize);
                }
            }
        }
        self.source_epoch.fetch_add(1, Ordering::AcqRel);
        self.abort_ahead_jobs();
        self.save_extensions_index();
        (self.wake)();
    }

    pub fn set_setting(&self, id: &str, key: &str, val: serde_json::Value) {
        let worker = {
            let guard = self.extensions.read().unwrap();
            guard.iter().find(|e| e.manifest.id == id).map(|e| (e.enabled, e.worker.clone()))
        };
        if let Some((enabled, w)) = worker {
            w.shared.settings.write().unwrap().insert(key.to_owned(), val.clone());
            self.save_extensions_index();
            if enabled {
                let ev = serde_json::json!({ "key": key, "value": val, "pressed": false }).to_string();
                w.emit("setting", ev, Duration::from_secs(12));
            }
        }
        (self.wake)();
    }

    pub fn click_button(&self, id: &str, key: &str) {
        let worker = {
            let guard = self.extensions.read().unwrap();
            guard.iter().find(|e| e.manifest.id == id).map(|e| e.worker.clone())
        };
        if let Some(w) = worker {
            self.health.clear_cooldown(id);
            let current = w
                .shared
                .settings
                .read()
                .unwrap()
                .get(key)
                .cloned()
                .unwrap_or(serde_json::Value::Null);
            let ev = serde_json::json!({ "key": key, "value": current, "pressed": true }).to_string();
            w.shared.push_log(&format!("Action triggered: {key}"));
            w.emit("setting", ev, Duration::from_secs(20));
        }
        (self.wake)();
    }

    pub fn remove_extension(&self, id: &str) -> anyhow::Result<()> {
        let dir = {
            let mut guard = self.extensions.write().unwrap();
            let pos = guard
                .iter()
                .position(|e| e.manifest.id == id)
                .ok_or_else(|| anyhow::anyhow!("extension not found"))?;
            let ext = guard.remove(pos);
            ext.worker.stop();
            ext.dir
        };
        if let SourceMode::Pinned { id: pinned } = self.source_mode()
            && pinned == id
        {
            self.set_source_mode(SourceMode::Auto);
        }
        if dir.exists() {
            let _ = std::fs::remove_dir_all(&dir);
        }
        self.save_extensions_index();
        (self.wake)();
        Ok(())
    }

    pub fn install_path(self: &Arc<Self>, src: &Path) -> anyhow::Result<String> {
        let ext_id = if src.is_dir() {
            install_from_folder(src, &self.exts_dir)?
        } else {
            install_from_zip(src, &self.exts_dir)?
        };
        self.reload_from_disk();
        Ok(ext_id)
    }

    pub async fn test_track(&self, track: ExtTrackInput) -> TestTrackReport {
        let started = Instant::now();
        let label = if track.artist.is_empty() {
            track.title.clone()
        } else {
            format!("{} - {}", track.artist, track.title)
        };
        let mut enriched = track;
        enriched.test = true;
        enriched.again = false;
        let enriched_isrc = self.enrich_isrc(&mut enriched).await;
        let wait = if matches!(self.source_mode(), SourceMode::Pinned { .. }) {
            PINNED_EXT_WAIT
        } else {
            PLAY_EXT_WAIT
        };
        let allow_lossy = self.health.prefs().allow_lossy_fallback;
        let (resolved, trace) = self.resolve_audio_with_trace_excluding(&enriched, wait, &[], allow_lossy).await;
        TestTrackReport {
            track_label: label,
            isrc: enriched_isrc.or(enriched.isrc),
            resolved,
            trace,
            elapsed_ms: started.elapsed().as_millis() as u64,
        }
    }

    #[allow(dead_code)]
    pub async fn resolve_audio(&self, mut track: ExtTrackInput, timeout: Duration) -> Option<ResolvedExtStream> {
        let mode = self.source_mode();
        if matches!(mode, SourceMode::NativeOnly) {
            return None;
        }
        let _ = self.enrich_isrc(&mut track).await;
        let allow_lossy = self.health.prefs().allow_lossy_fallback;
        let (resolved, _) = self.resolve_audio_with_trace_excluding(&track, timeout, &[], allow_lossy).await;
        resolved
    }

    /// Resolves audio via active extensions while skipping any IDs in `exclude_ids`,
    /// returning both the winning stream and the accumulated per-extension trace.
    pub async fn resolve_audio_excluding(
        &self,
        mut track: ExtTrackInput,
        timeout: Duration,
        exclude_ids: &[String],
    ) -> (Option<ResolvedExtStream>, Vec<ResolveTraceStep>) {
        let mode = self.source_mode();
        if matches!(mode, SourceMode::NativeOnly) {
            return (None, Vec::new());
        }
        let _ = self.enrich_isrc(&mut track).await;
        let allow_lossy = self.health.prefs().allow_lossy_fallback;
        self.resolve_audio_with_trace_excluding(&track, timeout, exclude_ids, allow_lossy).await
    }

    /// Resolves strictly lossless FLAC streams via active extensions (used by `.flac` downloads).
    pub async fn resolve_lossless_excluding(
        &self,
        mut track: ExtTrackInput,
        timeout: Duration,
        exclude_ids: &[String],
    ) -> (Option<ResolvedExtStream>, Vec<ResolveTraceStep>) {
        let mode = self.source_mode();
        if matches!(mode, SourceMode::NativeOnly) {
            return (None, Vec::new());
        }
        let _ = self.enrich_isrc(&mut track).await;
        self.resolve_audio_with_trace_excluding(&track, timeout, exclude_ids, false).await
    }

    async fn enrich_isrc(&self, track: &mut ExtTrackInput) -> Option<String> {
        if track.isrc.as_ref().is_some_and(|s| !s.trim().is_empty()) {
            return track.isrc.clone();
        }
        let q = crate::catalog::TrackQuery {
            video_id: (!track.id.is_empty()).then(|| track.id.clone()),
            title: track.title.clone(),
            artists: track.artists.clone(),
            artist: (!track.artist.is_empty()).then(|| track.artist.clone()),
            album: track.album.clone(),
            duration_ms: track.duration_ms,
        };
        if let Ok(Some(meta)) = self.catalog.lookup(&q).await
            && let Some(isrc) = meta.isrc
        {
            track.isrc = Some(isrc.clone());
            return Some(isrc);
        }
        None
    }

    async fn resolve_audio_with_trace_excluding(
        &self,
        track: &ExtTrackInput,
        timeout: Duration,
        exclude_ids: &[String],
        allow_lossy: bool,
    ) -> (Option<ResolvedExtStream>, Vec<ResolveTraceStep>) {
        use futures_util::stream::{FuturesUnordered, StreamExt};

        let lossy_rank = |s: &ResolvedExtStream| -> (u32, u8) {
            let kbps = s.bitrate_kbps.unwrap_or(0);
            let codec_prio = match s.codec.as_str() {
                "AAC" | "M4A" => 2,
                "MP3" => 1,
                _ => 0,
            };
            (kbps, codec_prio)
        };
        let pick_best_lossy = |slot: &mut Option<(ResolvedExtStream, usize)>, cand: ResolvedExtStream, trace_idx: usize| {
            let replace = match slot {
                None => true,
                Some((cur, _)) => lossy_rank(&cand) > lossy_rank(cur),
            };
            if replace {
                *slot = Some((cand, trace_idx));
            }
        };

        let mode = self.source_mode();
        let is_excluded = |id: &str| exclude_ids.iter().any(|ex| ex == id);

        if let SourceMode::Pinned { ref id } = mode
            && native_lossless::is_builtin_source(id)
        {
            if is_excluded(id) {
                return (None, Vec::new());
            }
            let http = crate::proxy::http();
            let (stream_opt, mut step) = native_lossless::resolve_builtin_pinned(&http, track, id, allow_lossy).await;
            if let Some(ref stream) = stream_opt {
                step.matched = true;
                if stream.lossless {
                    self.health.record_flac_hit(&step.ext_id, step.elapsed_ms, &step.outcome);
                } else {
                    self.health.record_hq_hit(&step.ext_id, step.elapsed_ms, &step.outcome);
                }
            } else {
                self.health.record_miss(&step.ext_id, step.elapsed_ms, &step.outcome);
            }
            return (stream_opt, vec![step]);
        }

        let mut base_payload = serde_json::json!({
            "uri": format!("ytm:track:{}", track.id),
            "id": track.id,
            "videoId": track.id,
            "title": track.title,
            "artist": track.artist,
            "artists": track.artists,
            "album": track.album.as_deref().unwrap_or(""),
            "durationMs": track.duration_ms.unwrap_or(0),
            "duration_ms": track.duration_ms.unwrap_or(0),
            "isrc": track.isrc,
            "explicit": track.explicit,
            "ahead": track.ahead,
            "again": track.again,
            "test": track.test,
            "quality": track.quality.as_deref().unwrap_or("hi-res"),
            "allowLossyFallback": false,
        });
        let payload_strict = base_payload.to_string();
        base_payload["allowLossyFallback"] = serde_json::json!(true);
        let payload_lossy = base_payload.to_string();
        let payload_for = |ext_id: &str, version: &str| -> (String, bool) {
            let eff_lossy = effective_allow_lossy(ext_id, version, allow_lossy);
            let s = if eff_lossy { payload_lossy.clone() } else { payload_strict.clone() };
            (s, eff_lossy)
        };

        let mut initial_trace: Vec<ResolveTraceStep> = Vec::new();
        let mut initial_best_lossy: Option<(ResolvedExtStream, usize)> = None;

        // NCT gets one strict lossless attempt before built-ins and the hedged extension race.
        if matches!(mode, SourceMode::Auto) && !is_excluded(NCT) {
            let nct = self.extensions.read().unwrap().iter()
                .find(|e| e.enabled && e.manifest.id == NCT && e.manifest.supports_hook("audio.source"))
                .map(|e| (e.manifest.name.clone(), e.worker.clone()));
            if let Some((name, worker)) = nct {
                let (stream, step) = self.evaluate_candidate(
                    NCT.into(), name, worker, payload_strict.clone(), track,
                    timeout.min(Duration::from_millis(2600)), track.ahead, false,
                ).await;
                initial_trace.push(step);
                if let Some(audio) = stream.filter(|s| s.lossless) {
                    return (Some(audio), initial_trace);
                }
            }
        }

        if matches!(mode, SourceMode::Auto) && self.builtin_lossless_enabled.load(Ordering::Acquire) {
            let http = crate::proxy::http();
            let (builtin_lossless, builtin_hq, builtin_trace) =
                native_lossless::resolve_builtin_auto(&http, track, exclude_ids, allow_lossy).await;
            for step in &builtin_trace {
                if step.matched {
                    if builtin_lossless.as_ref().is_some_and(|s| s.ext_id == step.ext_id) {
                        self.health.record_flac_hit(&step.ext_id, step.elapsed_ms, &step.outcome);
                    } else if builtin_hq.as_ref().is_some_and(|s| s.ext_id == step.ext_id) {
                        self.health.record_hq_hit(&step.ext_id, step.elapsed_ms, &step.outcome);
                    }
                } else if step.outcome != "timeout" {
                    self.health.record_miss(&step.ext_id, step.elapsed_ms, &step.outcome);
                }
            }
            initial_trace.extend(builtin_trace);
            if let Some(stream) = builtin_lossless {
                return (Some(stream), initial_trace);
            }
            if let Some(hq) = builtin_hq {
                let idx = initial_trace
                    .iter()
                    .rposition(|s| s.ext_id == hq.ext_id)
                    .unwrap_or(0);
                initial_best_lossy = Some((hq, idx));
            }
        }

        let raw_candidates: Vec<(String, usize, (String, Arc<ExtWorker>))> = {
            let guard = self.extensions.read().unwrap();
            match &mode {
                SourceMode::NativeOnly => Vec::new(),
                SourceMode::Pinned { id } => guard
                    .iter()
                    .enumerate()
                    .filter(|(_, e)| e.enabled && e.manifest.id == *id && !is_excluded(&e.manifest.id))
                    .map(|(idx, e)| (e.manifest.id.clone(), idx, (e.manifest.name.clone(), e.worker.clone())))
                    .collect(),
                SourceMode::Auto => guard
                    .iter()
                    .enumerate()
                    .filter(|(_, e)| {
                        e.enabled && e.manifest.id != NCT && e.manifest.supports_hook("audio.source") && !is_excluded(&e.manifest.id)
                    })
                    .map(|(idx, e)| (e.manifest.id.clone(), idx, (e.manifest.name.clone(), e.worker.clone())))
                    .collect(),
            }
        };

        if raw_candidates.is_empty() {
            if let Some((lossy, idx)) = initial_best_lossy {
                if let Some(step) = initial_trace.get_mut(idx) {
                    step.matched = true;
                }
                return (Some(lossy), initial_trace);
            }
            return (None, initial_trace);
        }

        let candidates: Vec<(String, String, Arc<ExtWorker>)> = if matches!(mode, SourceMode::Auto) {
            self.health
                .rank_candidates(raw_candidates, crate::unix_secs())
                .into_iter()
                .map(|(id, (name, worker))| (id, name, worker))
                .collect()
        } else {
            raw_candidates
                .into_iter()
                .map(|(id, _, (name, worker))| (id, name, worker))
                .collect()
        };

        let prefs = self.health.prefs();
        let mode_label = match &mode {
            SourceMode::Auto if prefs.smart_priority => "SmartAuto",
            SourceMode::Auto => "Auto",
            SourceMode::Pinned { .. } => "Pinned",
            SourceMode::NativeOnly => "YouTube",
        };
        log::info!(
            "ext [{mode_label}]: asking {} audio extension(s) for \"{}\" (ahead={}, isrc={})",
            candidates.len(),
            track.title,
            track.ahead,
            track.isrc.as_deref().unwrap_or("-")
        );

        // Single candidate or non-hedged path runs straight through.
        if !prefs.hedged_lookup || candidates.len() <= 1 || !matches!(mode, SourceMode::Auto) {
            let mut trace = initial_trace;
            let mut best_lossy = initial_best_lossy;
            for (ext_id, ext_name, worker) in candidates {
                let (payload, eff_lossy) = payload_for(&ext_id, &worker.shared.version);
                let (stream_opt, step) = self
                    .evaluate_candidate(ext_id, ext_name, worker, payload, &track, timeout, track.ahead, eff_lossy)
                    .await;
                trace.push(step);
                if let Some(stream) = stream_opt {
                    if stream.lossless {
                        return (Some(stream), trace);
                    }
                    pick_best_lossy(&mut best_lossy, stream, trace.len() - 1);
                }
            }
            if let Some((lossy, idx)) = best_lossy {
                if let Some(step) = trace.get_mut(idx) {
                    step.matched = true;
                }
                return (Some(lossy), trace);
            }
            return (None, trace);
        }

        // Hedged concurrent waterfall: launch #1 immediately, then hedge next candidate every 800 ms
        // (or as soon as an in-flight attempt misses) up to 4 concurrent lanes.
        // Lossless FLAC returns immediately; HQ lossy fallback waits for remaining lossless lanes.
        const HEDGE_DELAY: Duration = Duration::from_millis(800);
        const MAX_IN_FLIGHT: usize = 4;

        let mut iter = candidates.into_iter();
        let mut inflight = FuturesUnordered::new();
        let mut trace = initial_trace;
        let mut best_lossy = initial_best_lossy;

        if let Some((ext_id, ext_name, worker)) = iter.next() {
            let (payload, eff_lossy) = payload_for(&ext_id, &worker.shared.version);
            inflight.push(self.evaluate_candidate(ext_id, ext_name, worker, payload, &track, timeout, track.ahead, eff_lossy));
        }

        let mut exhaust = false;
        while !inflight.is_empty() {
            let hedge_timer = tokio::time::sleep(HEDGE_DELAY);
            tokio::pin!(hedge_timer);
            tokio::select! {
                Some((stream_opt, step)) = inflight.next() => {
                    trace.push(step);
                    if let Some(stream) = stream_opt {
                        if stream.lossless {
                            return (Some(stream), trace);
                        }
                        pick_best_lossy(&mut best_lossy, stream, trace.len() - 1);
                    }
                    if !exhaust && inflight.len() < MAX_IN_FLIGHT {
                        if let Some((ext_id, ext_name, worker)) = iter.next() {
                            let (payload, eff_lossy) = payload_for(&ext_id, &worker.shared.version);
                            inflight.push(self.evaluate_candidate(ext_id, ext_name, worker, payload, &track, timeout, track.ahead, eff_lossy));
                        } else {
                            exhaust = true;
                        }
                    }
                }
                _ = &mut hedge_timer, if !exhaust && inflight.len() < MAX_IN_FLIGHT => {
                    if let Some((ext_id, ext_name, worker)) = iter.next() {
                        let (payload, eff_lossy) = payload_for(&ext_id, &worker.shared.version);
                        inflight.push(self.evaluate_candidate(ext_id, ext_name, worker, payload, &track, timeout, track.ahead, eff_lossy));
                    } else {
                        exhaust = true;
                    }
                }
            }
        }

        if let Some((lossy, idx)) = best_lossy {
            if let Some(step) = trace.get_mut(idx) {
                step.matched = true;
            }
            return (Some(lossy), trace);
        }
        (None, trace)
    }

    #[allow(clippy::too_many_arguments)]
    async fn evaluate_candidate(
        &self,
        ext_id: String,
        ext_name: String,
        worker: Arc<ExtWorker>,
        payload: String,
        track: &ExtTrackInput,
        timeout: Duration,
        ahead: bool,
        allow_lossy: bool,
    ) -> (Option<ResolvedExtStream>, ResolveTraceStep) {
        let t0 = Instant::now();
        let raw = match worker.dispatch_with_options("audio-source", payload, timeout, ahead).await {
            Ok(Some(json_str)) => json_str,
            Ok(None) => {
                let ms = t0.elapsed().as_millis() as u64;
                self.health.record_miss(&ext_id, ms, "no stream returned");
                return (
                    None,
                    ResolveTraceStep {
                        ext_id,
                        ext_name,
                        elapsed_ms: ms,
                        outcome: "no stream returned".into(),
                        matched: false,
                    },
                );
            }
            Err(e) => {
                let ms = t0.elapsed().as_millis() as u64;
                let msg = format!("{e:#}");
                if !msg.contains("cancelled") {
                    worker.shared.push_log(&format!("Resolve failed: {msg}"));
                    self.health.record_failure(&ext_id, ms, &msg, crate::unix_secs());
                }
                return (
                    None,
                    ResolveTraceStep {
                        ext_id,
                        ext_name,
                        elapsed_ms: ms,
                        outcome: msg,
                        matched: false,
                    },
                );
            }
        };

        let val: serde_json::Value = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(_) => {
                let ms = t0.elapsed().as_millis() as u64;
                self.health.record_miss(&ext_id, ms, "invalid JSON");
                return (
                    None,
                    ResolveTraceStep {
                        ext_id,
                        ext_name,
                        elapsed_ms: ms,
                        outcome: "invalid JSON response".into(),
                        matched: false,
                    },
                );
            }
        };

        if let Some(outcome) = val.get("outcome").and_then(|v| v.as_str()) {
            let ms = t0.elapsed().as_millis() as u64;
            let detail = val
                .get("detail")
                .and_then(|v| v.as_str())
                .map(str::to_owned)
                .unwrap_or_else(|| outcome.to_owned());
            if outcome == "sign-in" {
                worker.shared.push_log(&format!("Auth skipped (no-WebView mode): {detail}"));
                self.health.record_failure(&ext_id, ms, &detail, crate::unix_secs());
                (self.wake)();
            } else if outcome == "rate-limited" || outcome == "server-down" {
                worker.shared.push_log(&format!("{outcome}: {detail}"));
                self.health.record_failure(&ext_id, ms, &detail, crate::unix_secs());
            } else {
                self.health.record_miss(&ext_id, ms, &detail);
            }
            return (
                None,
                ResolveTraceStep {
                    ext_id,
                    ext_name,
                    elapsed_ms: ms,
                    outcome: format!("{outcome}: {detail}"),
                    matched: false,
                },
            );
        }

        let track_title = &track.title;
        match self.validate_audio_response(&ext_id, &ext_name, &val, allow_lossy, track).await {
            Ok(stream) => {
                let ms = t0.elapsed().as_millis() as u64;
                {
                    let mut st = worker.shared.auth_state.lock().unwrap();
                    st.needs_auth = None;
                }
                if stream.lossless {
                    let summary = format!(
                        "FLAC verified ({}{}) via {} in {}ms",
                        stream.bit_depth.map_or(String::new(), |b| format!("{b}-bit")),
                        stream.sample_rate.map_or(String::new(), |r| format!(" / {:.1} kHz", r as f64 / 1000.0)),
                        stream.provider,
                        ms
                    );
                    worker.shared.push_log(&format!("Playing {track_title}: {summary}"));
                    self.health.record_flac_hit(&ext_id, ms, &summary);
                    (
                        Some(stream),
                        ResolveTraceStep {
                            ext_id,
                            ext_name,
                            elapsed_ms: ms,
                            outcome: summary,
                            matched: true,
                        },
                    )
                } else {
                    let mut specs = vec![stream.codec.clone()];
                    if let Some(kbps) = stream.bitrate_kbps {
                        specs.push(format!("{kbps} kbps"));
                    }
                    if let Some(sr) = stream.sample_rate {
                        specs.push(format!("{:.1} kHz", sr as f64 / 1000.0));
                    }
                    let summary = format!(
                        "HQ fallback ({}) via {} in {}ms",
                        specs.join(" / "),
                        stream.provider,
                        ms
                    );
                    worker.shared.push_log(&format!("HQ fallback {track_title}: {summary}"));
                    self.health.record_hq_hit(&ext_id, ms, &summary);
                    (
                        Some(stream),
                        ResolveTraceStep {
                            ext_id,
                            ext_name,
                            elapsed_ms: ms,
                            outcome: summary,
                            matched: false,
                        },
                    )
                }
            }
            Err(reason) => {
                let ms = t0.elapsed().as_millis() as u64;
                let msg = format!("{reason:#}");
                worker.shared.push_log(&format!("Rejected stream: {msg}"));
                self.health.record_failure(&ext_id, ms, &msg, crate::unix_secs());
                (
                    None,
                    ResolveTraceStep {
                        ext_id,
                        ext_name,
                        elapsed_ms: ms,
                        outcome: format!("rejected: {msg}"),
                        matched: false,
                    },
                )
            }
        }
    }

    async fn validate_audio_response(
        &self,
        ext_id: &str,
        ext_name: &str,
        val: &serde_json::Value,
        allow_lossy: bool,
        track: &ExtTrackInput,
    ) -> anyhow::Result<ResolvedExtStream> {
        if let Some(recording) = val.get("matchedTrack").or_else(|| val.get("track")).filter(|v| v.is_object()) {
            let title = recording["title"].as_str().unwrap_or_default();
            let artist = recording["artist"].as_str().unwrap_or_default();
            let duration = recording["durationMs"].as_u64().unwrap_or(0) / 1000;
            let isrc = recording["isrc"].as_str();
            if (!title.is_empty() || !artist.is_empty() || isrc.is_some())
                && native_lossless::score_match(track, title, artist, duration, isrc) == 0.0
            {
                anyhow::bail!("extension returned metadata for a different recording");
            }
        }
        let url = val.get("url").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
        let manifest = val.get("manifest").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
        anyhow::ensure!(url.is_some() || manifest.is_some(), "missing url and manifest");

        let mime_type = val.get("mimeType").and_then(|v| v.as_str()).map(str::trim);
        let codec = val.get("codec").and_then(|v| v.as_str()).map(str::trim);
        let format = val.get("format").and_then(|v| v.as_str()).map(str::trim);
        let lossless_flag = val.get("lossless").and_then(|v| v.as_bool());

        let (mut is_lossless, mut resolved_codec) = match mpd::classify_audio_descriptor(
            url.as_deref(),
            manifest.is_some(),
            mime_type,
            codec,
            format,
            lossless_flag,
        ) {
            mpd::AudioDescriptorClass::Lossless => (true, "FLAC".to_owned()),
            mpd::AudioDescriptorClass::Lossy { codec: c } if allow_lossy => (false, c),
            mpd::AudioDescriptorClass::Lossy { .. } | mpd::AudioDescriptorClass::Rejected => {
                anyhow::bail!(
                    "non-lossless or YouTube stream rejected ({:?} / {:?} / {:?})",
                    format,
                    codec,
                    mime_type
                );
            }
            mpd::AudioDescriptorClass::Ambiguous => (true, "FLAC".to_owned()),
        };

        let headers = extract_headers(val.get("headers"));
        let mut parsed_mpd = None;
        let mut final_url = url;
        let mut sample_rate = val
            .get("sampleRate")
            .and_then(|v| v.as_u64())
            .filter(|&v| v > 0)
            .and_then(|v| u32::try_from(v).ok());
        let mut bit_depth = val
            .get("bitDepth")
            .and_then(|v| v.as_u64())
            .filter(|&v| v > 0)
            .and_then(|v| u32::try_from(v).ok());
        let mut duration_ms = val.get("durationMs").and_then(|v| v.as_u64()).filter(|&v| v > 0);
        let expires_in_ms = val.get("expiresInMs").and_then(|v| v.as_u64()).filter(|&v| v > 0);
        let bitrate_kbps = val
            .get("bitrateKbps")
            .and_then(|v| v.as_u64())
            .or_else(|| val.get("bitrate").and_then(|v| v.as_u64()).map(|b| if b > 10_000 { b / 1000 } else { b }))
            .or_else(|| val.get("source").and_then(|v| v.as_str()).and_then(parse_source_kbps))
            .and_then(|v| u32::try_from(v).ok());

        if let Some(raw_mpd) = manifest {
            let mpd_info = mpd::parse_flac_mpd(&raw_mpd)?;
            if sample_rate.is_none() {
                sample_rate = mpd_info.sample_rate;
            }
            if duration_ms.is_none() && mpd_info.duration_ms > 0 {
                duration_ms = Some(mpd_info.duration_ms);
            }
            if mpd_info.init_url.is_none() && mpd_info.segments.len() == 1 {
                final_url = Some(mpd_info.segments[0].1.clone());
            } else {
                parsed_mpd = Some(mpd_info);
                final_url = None;
            }
        } else if codec.is_none()
            && format.is_none()
            && mime_type.is_none()
            && lossless_flag.is_none()
            && let Some(u) = final_url.as_deref()
            && mpd::classify_audio_descriptor(Some(u), false, None, None, None, None) == mpd::AudioDescriptorClass::Ambiguous
        {
            // Ambiguous direct URL: inspect magic bytes before declaring lossless vs HQ lossy.
            let (hdr_lossless, hdr_codec, hdr_bits, hdr_sr) = self.verify_direct_audio_header(u, &headers, allow_lossy).await?;
            is_lossless = hdr_lossless;
            resolved_codec = hdr_codec;
            bit_depth = bit_depth.or(hdr_bits);
            sample_rate = sample_rate.or(hdr_sr);
        } else if is_lossless
            && parsed_mpd.is_none()
            && (bit_depth.is_none() || sample_rate.is_none())
            && let Some(u) = final_url.as_deref()
        {
            let is_mock_host = url::Url::parse(u)
                .ok()
                .and_then(|p| p.host_str().map(str::to_owned))
                .is_some_and(|h| h == "example.com" || h.ends_with(".example.com") || h == "localhost" || h == "127.0.0.1");
            if !is_mock_host
                && let Ok(Ok((true, _, hdr_bits, hdr_sr))) = tokio::time::timeout(
                    Duration::from_millis(2500),
                    self.verify_direct_audio_header(u, &headers, allow_lossy),
                )
                .await
            {
                bit_depth = bit_depth.or(hdr_bits);
                sample_rate = sample_rate.or(hdr_sr);
            }
        }

        if let (Some(expected), Some(actual)) = (track.duration_ms.filter(|d| *d > 0), duration_ms)
            && expected.abs_diff(actual) > 10_000
        {
            anyhow::bail!("extension stream duration differs from the requested recording");
        }

        if !is_lossless {
            bit_depth = None;
        }

        let provider = val
            .get("provider")
            .and_then(|v| v.as_str())
            .or_else(|| val.get("source").and_then(|v| v.as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(ext_name)
            .to_owned();

        Ok(ResolvedExtStream {
            ext_id: ext_id.to_owned(),
            ext_name: ext_name.to_owned(),
            provider,
            url: final_url,
            parsed_mpd,
            headers,
            codec: resolved_codec,
            bit_depth,
            sample_rate,
            bitrate_kbps,
            duration_ms,
            expires_in_ms,
            lossless: is_lossless,
        })
    }

    async fn verify_direct_audio_header(&self, url: &str, headers: &[(String, String)], allow_lossy: bool) -> anyhow::Result<(bool, String, Option<u32>, Option<u32>)> {
        let mut req = self
            .http
            .get(url)
            .header(reqwest::header::RANGE, "bytes=0-31")
            .timeout(Duration::from_secs(5));
        for (k, v) in headers {
            if let (Ok(hn), Ok(hv)) = (
                reqwest::header::HeaderName::from_bytes(k.as_bytes()),
                reqwest::header::HeaderValue::from_str(v),
            ) {
                req = req.header(hn, hv);
            }
        }
        let resp = req.send().await?.error_for_status()?;
        let ct = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default()
            .to_ascii_lowercase();
        anyhow::ensure!(!ct.contains("text/html"), "server returned HTML instead of audio");
        let bytes = resp.bytes().await?;
        let head = bytes.get(..32).unwrap_or(&bytes);
        let is_flac = head.starts_with(b"fLaC");
        let is_fmp4 = head.get(4..8) == Some(b"ftyp");
        if is_flac || (is_fmp4 && ct.contains("flac")) {
            let (bits, sr) = parse_flac_streaminfo(head)
                .map(|(b, r)| (Some(b), Some(r)))
                .unwrap_or((None, None));
            return Ok((true, "FLAC".into(), bits, sr));
        }
        if allow_lossy {
            let is_adts = head.len() >= 2 && head[0] == 0xFF && (head[1] & 0xF6) == 0xF0;
            let is_mp3 = head.starts_with(b"ID3")
                || (head.len() >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0 && !is_adts)
                || ct.contains("mpeg");
            if is_mp3 {
                return Ok((false, "MP3".into(), None, None));
            }
            if is_fmp4 || is_adts || ct.contains("mp4") || ct.contains("aac") {
                return Ok((false, "AAC".into(), None, None));
            }
        }
        anyhow::bail!("stream header is not lossless FLAC (content-type: {ct})")
    }
}

pub(crate) fn parse_flac_streaminfo(head: &[u8]) -> Option<(u32, u32)> {
    if head.len() < 22 || !head.starts_with(b"fLaC") {
        return None;
    }
    let b18 = u32::from(head[18]);
    let b19 = u32::from(head[19]);
    let b20 = u32::from(head[20]);
    let b21 = u32::from(head[21]);
    let sample_rate = (b18 << 12) | (b19 << 4) | (b20 >> 4);
    let bit_depth = (((b20 & 0x01) << 4) | (b21 >> 4)) + 1;
    ((8_000..=384_000).contains(&sample_rate) && (8..=32).contains(&bit_depth)).then_some((bit_depth, sample_rate))
}

fn seed_starter_extensions(exts_dir: &Path, exts_file: &Path) {
    let mut candidates = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            candidates.push(dir.join("starter_extensions"));
        }
        if let Some(app) = crate::update::bundle_of(&exe) {
            candidates.push(app.join("Contents/Resources/starter_extensions"));
        }
    }
    if cfg!(target_os = "linux") {
        candidates.push(PathBuf::from("/usr/lib/ytm-rs/starter_extensions"));
        candidates.push(PathBuf::from("/usr/share/ytm-rs/starter_extensions"));
    }
    for src in candidates {
        if src.is_dir() {
            seed_starter_extensions_from(&src, exts_dir, exts_file);
            break;
        }
    }
}

fn seed_starter_extensions_from(src: &Path, exts_dir: &Path, exts_file: &Path) {
    let marker = exts_dir.join(".starter_seeded");
    if marker.exists() {
        return;
    }
    let has_existing = std::fs::read_dir(exts_dir)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| {
            let p = e.path();
            p.is_dir() && p.join("manifest.json").is_file()
        });
    if has_existing {
        let _ = std::fs::write(&marker, b"1");
        return;
    }

    let mut copied_any = false;
    if let Ok(entries) = std::fs::read_dir(src) {
        for entry in entries.flatten() {
            let folder = entry.path();
            if !folder.is_dir() || !folder.join("manifest.json").is_file() {
                continue;
            }
            let Some(name) = folder.file_name() else { continue };
            let dst = exts_dir.join(name);
            if !dst.exists() && copy_dir_all(&folder, &dst).is_ok() {
                copied_any = true;
            }
        }
    }
    if !exts_file.exists() {
        let starter_cfg = src.join("extensions.json");
        if starter_cfg.is_file() {
            let _ = std::fs::copy(starter_cfg, exts_file);
        }
    }
    if copied_any {
        let _ = std::fs::write(marker, b"1");
    }
}

/// Guards legacy Aura Eclipse releases (`<= 6.0.8`) where `allowLossyFallback: true` caused
/// `strictLosslessStream` overrides into `COLIBRI` / `WHALE` modes that skipped Qobuz/Tidal FLAC.
fn effective_allow_lossy(ext_id: &str, ext_version: &str, allow_lossy: bool) -> bool {
    if !allow_lossy {
        return false;
    }
    if ext_id == "aura.eclipse.tigro" && version_lt(ext_version, (6, 0, 9)) {
        return false;
    }
    true
}

fn version_lt(raw: &str, target: (u32, u32, u32)) -> bool {
    let mut parts = raw
        .trim()
        .trim_start_matches('v')
        .split('.')
        .filter_map(|p| {
            let digits: String = p.chars().take_while(|c| c.is_ascii_digit()).collect();
            digits.parse::<u32>().ok()
        });
    let parsed = (
        parts.next().unwrap_or(0),
        parts.next().unwrap_or(0),
        parts.next().unwrap_or(0),
    );
    parsed < target
}

fn copy_dir_all(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let p = entry.path();
        let out = dst.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir_all(&p, &out)?;
        } else {
            std::fs::copy(&p, &out)?;
        }
    }
    Ok(())
}

fn parse_source_kbps(source: &str) -> Option<u64> {
    for tok in source.split(|c: char| !c.is_ascii_alphanumeric()) {
        let lower = tok.to_ascii_lowercase();
        if let Some(num) = lower.strip_suffix('k').or_else(|| lower.strip_suffix("kbps"))
            && let Ok(v) = num.parse::<u64>()
            && (32..=1500).contains(&v)
        {
            return Some(v);
        }
    }
    None
}

fn load_source_prefs(path: &Path) -> SourcePrefs {
    let Ok(raw) = std::fs::read_to_string(path) else {
        return SourcePrefs::default();
    };
    if let Ok(prefs) = serde_json::from_str::<SourcePrefs>(&raw) {
        return prefs;
    }
    // Upgrade legacy bare string files (e.g. `"audio.lossless.flac"` or `"youtube"`).
    if let Ok(legacy) = serde_json::from_str::<Option<String>>(&raw) {
        if let Some(s) = legacy
            && (s.eq_ignore_ascii_case("youtube") || s.eq_ignore_ascii_case("native"))
        {
            return SourcePrefs {
                mode: SourceMode::NativeOnly,
            };
        }
    }
    SourcePrefs {
        mode: SourceMode::Auto,
    }
}

fn load_saved_ext_entries(path: &Path) -> Vec<SavedExtEntry> {
    let Ok(raw) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    if let Ok(list) = serde_json::from_str::<Vec<SavedExtEntry>>(&raw) {
        return list;
    }
    #[derive(Deserialize)]
    struct LegacyExtIndex {
        #[serde(default)]
        enabled: HashMap<String, bool>,
        #[serde(default)]
        values: HashMap<String, HashMap<String, serde_json::Value>>,
        #[serde(default)]
        priority: HashMap<String, i64>,
    }
    let Ok(legacy) = serde_json::from_str::<LegacyExtIndex>(&raw) else {
        return Vec::new();
    };
    let mut ordered: Vec<(i64, String)> = legacy
        .priority
        .keys()
        .chain(legacy.enabled.keys())
        .chain(legacy.values.keys())
        .cloned()
        .collect::<HashSet<String>>()
        .into_iter()
        .map(|id| (legacy.priority.get(&id).copied().unwrap_or(i64::MAX), id))
        .collect();
    ordered.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    ordered
        .into_iter()
        .map(|(_, id)| SavedExtEntry {
            enabled: legacy.enabled.get(&id).copied().unwrap_or(true),
            settings: legacy.values.get(&id).cloned().unwrap_or_default(),
            id,
        })
        .collect()
}

fn read_ext_dir(dir: &Path) -> Option<(ExtManifest, String)> {
    let manifest_raw = std::fs::read_to_string(dir.join("manifest.json")).ok()?;
    let manifest: ExtManifest = serde_json::from_str(&manifest_raw).ok()?;
    anyhow_valid_id(&manifest.id).ok()?;
    let entry_path = extension_script(dir, &manifest.main).ok()?;
    let script = std::fs::read_to_string(entry_path).ok()?;
    Some((manifest, script))
}

fn extension_script(dir: &Path, main: &str) -> anyhow::Result<PathBuf> {
    let root = dir.canonicalize()?;
    let entry = root.join(main).canonicalize()?;
    anyhow::ensure!(entry.starts_with(root) && entry.is_file(), "entry script must be inside its extension");
    Ok(entry)
}

fn extract_headers(val: Option<&serde_json::Value>) -> Vec<(String, String)> {
    let Some(map) = val.and_then(|v| v.as_object()) else {
        return Vec::new();
    };
    map.iter()
        .filter_map(|(k, v)| match v {
            serde_json::Value::String(s) => Some((k.clone(), s.clone())),
            serde_json::Value::Number(n) => Some((k.clone(), n.to_string())),
            serde_json::Value::Bool(b) => Some((k.clone(), b.to_string())),
            _ => None,
        })
        .collect()
}

fn anyhow_valid_id(id: &str) -> anyhow::Result<()> {
    let t = id.trim();
    anyhow::ensure!(
        !t.is_empty()
            && !t.contains("..")
            && !t.contains('/')
            && !t.contains('\\')
            && t.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_')),
        "invalid extension id: {t}"
    );
    Ok(())
}

fn safe_dir_segment(id: &str) -> String {
    id.chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' })
        .collect()
}

fn install_from_folder(src: &Path, exts_dir: &Path) -> anyhow::Result<String> {
    let manifest_raw = std::fs::read_to_string(src.join("manifest.json"))?;
    let manifest: ExtManifest = serde_json::from_str(&manifest_raw)?;
    anyhow_valid_id(&manifest.id)?;
    extension_script(src, &manifest.main)?;

    let dest = exts_dir.join(&manifest.id);
    std::fs::create_dir_all(&dest)?;
    copy_dir_preserving_storage(src, &dest)?;
    Ok(manifest.id)
}

fn copy_dir_preserving_storage(src: &Path, dst: &Path) -> anyhow::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == "storage.json" {
            continue;
        }
        let target = dst.join(&name);
        if entry.path().is_dir() {
            copy_dir_preserving_storage(&entry.path(), &target)?;
        } else {
            std::fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

fn install_from_zip(zip_path: &Path, exts_dir: &Path) -> anyhow::Result<String> {
    let bytes = std::fs::read(zip_path)?;
    install_from_zip_bytes(&bytes, exts_dir, None)
}

pub(super) fn install_from_zip_bytes(
    bytes: &[u8],
    exts_dir: &Path,
    sub_hint: Option<&str>,
) -> anyhow::Result<String> {
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes))?;
    let hint_norm = sub_hint.map(|s| s.trim_matches('/').to_owned());

    let mut manifest_path: Option<PathBuf> = None;
    for i in 0..archive.len() {
        let file = archive.by_index(i)?;
        let Some(rel) = file.enclosed_name().map(PathBuf::from) else {
            continue;
        };
        if !rel.file_name().is_some_and(|n| n == "manifest.json") {
            continue;
        }
        let rel_slash = rel.to_string_lossy().replace('\\', "/");
        if let Some(h) = &hint_norm {
            if rel_slash == format!("{h}/manifest.json")
                || rel_slash.ends_with(&format!("/{h}/manifest.json"))
            {
                manifest_path = Some(rel);
                break;
            }
        } else if rel.components().count() <= 3
            && manifest_path
                .as_ref()
                .is_none_or(|p| rel.components().count() < p.components().count())
        {
            manifest_path = Some(rel);
        }
    }

    let m_rel = manifest_path.ok_or_else(|| anyhow::anyhow!("archive does not contain manifest.json"))?;
    let strip_prefix = m_rel.parent().filter(|p| !p.as_os_str().is_empty()).map(PathBuf::from);

    let m_str = m_rel.to_string_lossy().replace('\\', "/");
    let mut manifest_bytes = String::new();
    archive.by_name(&m_str)?.read_to_string(&mut manifest_bytes)?;
    let manifest: ExtManifest = serde_json::from_str(&manifest_bytes)?;
    anyhow_valid_id(&manifest.id)?;

    let dest = exts_dir.join(&manifest.id);
    std::fs::create_dir_all(&dest)?;

    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        let Some(rel) = entry.enclosed_name().map(PathBuf::from) else {
            continue;
        };
        let target_rel = match &strip_prefix {
            Some(prefix) => match rel.strip_prefix(prefix) {
                Ok(p) => p.to_path_buf(),
                Err(_) => continue,
            },
            None => rel,
        };
        if target_rel.as_os_str().is_empty() || target_rel.file_name().is_some_and(|n| n == "storage.json") {
            continue;
        }
        anyhow::ensure!(
            target_rel.components().all(|part| matches!(part, std::path::Component::Normal(_) | std::path::Component::CurDir)),
            "unsafe path in extension archive"
        );
        let out_path = dest.join(&target_rel);
        if entry.is_dir() {
            std::fs::create_dir_all(&out_path)?;
        } else {
            if let Some(parent) = out_path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            let mut out_file = std::fs::File::create(&out_path)?;
            std::io::copy(&mut entry, &mut out_file)?;
        }
    }

    extension_script(&dest, &manifest.main)?;
    Ok(manifest.id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loads_legacy_source_string_safely() {
        let tmp = std::env::temp_dir().join(format!("ytm-ext-src-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&tmp);
        let p = tmp.join("source.json");
        std::fs::write(&p, r#""community.spotiflacbridge""#).unwrap();
        assert_eq!(load_source_prefs(&p).mode, SourceMode::Auto);
        std::fs::write(&p, r#""youtube""#).unwrap();
        assert_eq!(load_source_prefs(&p).mode, SourceMode::NativeOnly);
        std::fs::write(&p, r#"{"mode":"pinned","id":"codeberg.kotazi_dev.lossless"}"#).unwrap();
        assert_eq!(
            load_source_prefs(&p).mode,
            SourceMode::Pinned {
                id: "codeberg.kotazi_dev.lossless".into()
            }
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn ext_manager_runs_js_waterfall_and_rejects_non_lossless() {
        let tmp = std::env::temp_dir().join(format!("ytm-ext-e2e-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let exts_dir = tmp.join("extensions");
        let ext_a = exts_dir.join("test.lossy");
        let ext_b = exts_dir.join("test.flac");
        std::fs::create_dir_all(&ext_a).unwrap();
        std::fs::create_dir_all(&ext_b).unwrap();

        std::fs::write(
            ext_a.join("manifest.json"),
            r#"{"id":"test.lossy","name":"Lossy First","version":"1.0","main":"main.js","provides":["audio.source"]}"#,
        )
        .unwrap();
        std::fs::write(
            ext_a.join("main.js"),
            r#"
myspoti.provide('audio.source', function(track) {
    return {
        url: 'https://cdn.example.invalid/track.mp3',
        codec: 'mp3',
        bitrateKbps: 320,
        lossless: false
    };
});
"#,
        )
        .unwrap();

        std::fs::write(
            ext_b.join("manifest.json"),
            r#"{"id":"test.flac","name":"FLAC Second","version":"1.0","main":"main.js","provides":["audio.source"]}"#,
        )
        .unwrap();
        std::fs::write(
            ext_b.join("main.js"),
            r#"
myspoti.provide('audio.source', function(track) {
    if (track && track.source === 'flac_lane') {
        var mpdXml = '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT3M0S">' +
            '<Period><AdaptationSet mimeType="audio/mp4" contentType="audio">' +
            '<Representation id="0" codecs="flac" audioSamplingRate="96000">' +
            '<SegmentTemplate initialization="https://flac.example.invalid/init.mp4" media="https://flac.example.invalid/$Number$.m4s" startNumber="1" timescale="1000">' +
            '<SegmentTimeline><S t="0" d="90000" r="1"/></SegmentTimeline>' +
            '</SegmentTemplate></Representation></AdaptationSet></Period></MPD>';
        return {
            provider: 'Mirror-B',
            codec: 'flac',
            bitDepth: 24,
            sampleRate: 96000,
            manifest: myspoti.util.base64Encode(mpdXml)
        };
    }
    var hasWebAuth = Array.isArray(myspoti.features) && myspoti.features.indexOf('webview.auth') >= 0;
    var hasRace = Array.isArray(myspoti.features) && myspoti.features.indexOf('sources.race') >= 0;
    var noTransform = Array.isArray(myspoti.features) && myspoti.features.indexOf('download.transform') < 0;
    var hmac = myspoti.util.hmacSha256('secret', 'msg');
    var md5 = myspoti.util.md5('abc');
    var token = myspoti.settings.get('token');
    if (!hasWebAuth || !hasRace || !noTransform || hmac.length !== 64 || md5 !== '900150983cd24fb0d6963f7d28e17f72' || token !== 'abc') {
        return { error: 'prelude-check-failed' };
    }
    return myspoti.sources.race('audio-source', track, ['flac_lane']);
});
"#,
        )
        .unwrap();

        // Exercise importing Aura's {enabled, values, priority} extensions.json format too.
        std::fs::write(
            tmp.join("extensions.json"),
            r#"{"enabled":{"test.lossy":true,"test.flac":true},"values":{"test.lossy":{},"test.flac":{"token":"abc"}},"priority":{"test.lossy":1,"test.flac":2}}"#,
        )
        .unwrap();

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let http = reqwest::Client::new();
        let catalog = Arc::new(crate::catalog::Client::new(http.clone(), &tmp));
        let wake: Arc<dyn Fn() + Send + Sync> = Arc::new(|| {});
        let notify: Arc<dyn Fn(String, String) + Send + Sync> = Arc::new(|_, _| {});
        let mgr = ExtManager::new(tmp.clone(), rt.handle().clone(), http, catalog, wake, notify);
        mgr.set_builtin_lossless_enabled(false);

        let track = ExtTrackInput {
            id: "dQw4w9WgXcQ".into(),
            title: "Test Song".into(),
            artist: "Test Artist".into(),
            artists: vec!["Test Artist".into()],
            album: Some("Test Album".into()),
            duration_ms: Some(180_000),
            isrc: Some("USRC17607839".into()),
            explicit: Some(false),
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        };

        // 1. Strict mode (allow_lossy_fallback = false): reject MP3, win via #2 FLAC.
        let mut strict_prefs = mgr.health().prefs();
        strict_prefs.allow_lossy_fallback = false;
        mgr.health().set_prefs(strict_prefs);

        let report = rt.block_on(mgr.test_track(track.clone()));
        assert_eq!(report.trace.len(), 2, "expected both #1 and #2 in trace: {:?}", report.trace);
        assert!(!report.trace[0].matched);
        assert!(report.trace[0].outcome.contains("rejected"), "expected lossy rejection, got {}", report.trace[0].outcome);
        assert!(report.trace[1].matched, "expected FLAC match: {:?}", report.trace[1]);
        let stream = report.resolved.expect("resolved FLAC stream");
        assert_eq!(stream.ext_id, "test.flac");
        assert_eq!(stream.codec.to_ascii_lowercase(), "flac");
        assert_eq!(stream.bit_depth, Some(24));
        assert_eq!(stream.sample_rate, Some(96_000));
        assert!(stream.lossless);
        assert!(stream.parsed_mpd.is_some());

        // Pinned to test.lossy in strict mode -> must NOT cascade to test.flac and must return None cleanly.
        mgr.set_source_mode(SourceMode::Pinned { id: "test.lossy".into() });
        assert!(rt.block_on(mgr.resolve_audio(track.clone(), Duration::from_secs(5))).is_none());

        // 2. HQ lossy fallback enabled: Auto must STILL prefer #2 FLAC over fast #1 MP3!
        let mut hq_prefs = mgr.health().prefs();
        hq_prefs.allow_lossy_fallback = true;
        mgr.health().set_prefs(hq_prefs);
        mgr.set_source_mode(SourceMode::Auto);
        let hq_report = rt.block_on(mgr.test_track(track.clone()));
        let hq_stream = hq_report.resolved.expect("expected FLAC to outrank lossy in Auto");
        assert_eq!(hq_stream.ext_id, "test.flac");
        assert!(hq_stream.lossless);

        // Pinned to test.lossy with HQ fallback enabled -> resolves MP3 320 kbps fallback before YT.
        mgr.set_source_mode(SourceMode::Pinned { id: "test.lossy".into() });
        let fallback = rt
            .block_on(mgr.resolve_audio(track.clone(), Duration::from_secs(5)))
            .expect("expected HQ lossy fallback when pinned and allow_lossy_fallback=true");
        assert!(!fallback.lossless);
        assert_eq!(fallback.codec, "MP3");
        assert_eq!(fallback.bitrate_kbps, Some(320));

        // NativeOnly -> bypasses all extensions cleanly.
        mgr.set_source_mode(SourceMode::NativeOnly);
        assert!(rt.block_on(mgr.resolve_audio(track, Duration::from_secs(5))).is_none());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn legacy_aura_eclipse_keeps_lossless_first_when_lossy_fallback_enabled() {
        assert!(!effective_allow_lossy("aura.eclipse.tigro", "6.0.8", true));
        assert!(!effective_allow_lossy("aura.eclipse.tigro", "6.0.7", true));
        assert!(effective_allow_lossy("aura.eclipse.tigro", "6.0.9", true));
        assert!(effective_allow_lossy("aura.eclipse.tigro", "6.1.0", true));
        assert!(!effective_allow_lossy("aura.eclipse.tigro", "6.0.9", false));
        assert!(effective_allow_lossy("audio.lossless.flac", "1.1.1", true));
    }

    #[test]
    fn test_track_and_pin_preserve_recent_pick_and_strict_pin() {
        let tmp = std::env::temp_dir().join(format!("ytm-ext-pin-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let exts_dir = tmp.join("extensions");
        let ext_a = exts_dir.join("test.stateful");
        let ext_b = exts_dir.join("test.backup");
        std::fs::create_dir_all(&ext_a).unwrap();
        std::fs::create_dir_all(&ext_b).unwrap();

        std::fs::write(
            ext_a.join("manifest.json"),
            r#"{"id":"test.stateful","name":"Stateful FLAC","version":"1.0","main":"main.js","provides":["audio.source"]}"#,
        )
        .unwrap();
        std::fs::write(
            ext_a.join("main.js"),
            r#"
var recentPick = {};
myspoti.provide("audio.source", function(track) {
    var key = track.id;
    var isTest = !!(track && track.test);
    var isRetry = !!(track && track.again === true);
    if (!track.ahead && !isTest && isRetry && recentPick[key] === "primary") {
        return {
            provider: "RetryMirror",
            codec: "flac",
            bitDepth: 16,
            sampleRate: 44100,
            lossless: true,
            url: "https://retry.example.invalid/song.flac"
        };
    }
    if (!track.ahead && !isTest && !isRetry && recentPick[key] === "primary") {
        // Simulates normal source-switch or re-pin: primary MUST still be returned!
    } else if (!isTest) {
        recentPick[key] = "primary";
    }
    return {
        provider: "PrimaryFLAC",
        codec: "flac",
        bitDepth: 16,
        sampleRate: 44100,
        lossless: true,
        url: "https://primary.example.invalid/" + (isTest ? "test" : "play") + ".flac"
    };
});
"#,
        )
        .unwrap();

        std::fs::write(
            ext_b.join("manifest.json"),
            r#"{"id":"test.backup","name":"Empty Mirror","version":"1.0","main":"main.js","provides":["audio.source"]}"#,
        )
        .unwrap();
        std::fs::write(
            ext_b.join("main.js"),
            r#"myspoti.provide("audio.source", function() { return null; });"#,
        )
        .unwrap();

        std::fs::write(
            tmp.join("extensions.json"),
            r#"{"enabled":{"test.stateful":true,"test.backup":true},"values":{"test.stateful":{},"test.backup":{}},"priority":{"test.stateful":1,"test.backup":2}}"#,
        )
        .unwrap();

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let http = reqwest::Client::new();
        let catalog = Arc::new(crate::catalog::Client::new(http.clone(), &tmp));
        let wake: Arc<dyn Fn() + Send + Sync> = Arc::new(|| {});
        let notify: Arc<dyn Fn(String, String) + Send + Sync> = Arc::new(|_, _| {});
        let mgr = ExtManager::new(tmp.clone(), rt.handle().clone(), http, catalog, wake, notify);
        mgr.set_builtin_lossless_enabled(false);

        let track = ExtTrackInput {
            id: "conmuacuoi".into(),
            title: "Con Mua Cuoi".into(),
            artist: "JustaTee".into(),
            artists: vec!["JustaTee".into()],
            album: None,
            duration_ms: Some(250_000),
            isrc: Some("VNA0M1900027".into()),
            explicit: Some(false),
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        };

        // 1. Run test on song (must isolate test flag)
        let rep = rt.block_on(mgr.test_track(track.clone()));
        assert_eq!(rep.resolved.as_ref().unwrap().url.as_deref(), Some("https://primary.example.invalid/test.flac"));

        // 2. Play in Auto (records recentPick)
        let auto_res = rt.block_on(mgr.resolve_audio(track.clone(), Duration::from_secs(5))).unwrap();
        assert_eq!(auto_res.provider, "PrimaryFLAC");

        // 3. Immediately switch to Pinned(#1 test.stateful) -> source_epoch bumps, MUST still hit PrimaryFLAC (no skip-retry!)
        let e0 = mgr.source_epoch();
        mgr.set_source_mode(SourceMode::Pinned { id: "test.stateful".into() });
        assert!(mgr.source_epoch() > e0);
        let pin_res = rt.block_on(mgr.resolve_audio(track.clone(), Duration::from_secs(5))).unwrap();
        assert_eq!(pin_res.provider, "PrimaryFLAC");

        // 4. Explicit CDN retry (again=true) triggers retry path
        let mut retry_track = track.clone();
        retry_track.again = true;
        let retry_res = rt.block_on(mgr.resolve_audio(retry_track, Duration::from_secs(5))).unwrap();
        assert_eq!(retry_res.provider, "RetryMirror");

        // 5. Pinning an extension that misses returns None instead of cascading to #1 test.stateful
        mgr.set_source_mode(SourceMode::Pinned { id: "test.backup".into() });
        assert!(rt.block_on(mgr.resolve_audio(track, Duration::from_secs(5))).is_none());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    #[ignore = "live network test against YTM_LIVE_DATA_DIR extension snapshot"]
    fn live_snapshot_pin_consistency() {
        let Ok(dir) = std::env::var("YTM_LIVE_DATA_DIR") else {
            return;
        };
        let root = PathBuf::from(dir);
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let http = reqwest::Client::new();
        let catalog = Arc::new(crate::catalog::Client::new(http.clone(), &root));
        let wake: Arc<dyn Fn() + Send + Sync> = Arc::new(|| {});
        let notify: Arc<dyn Fn(String, String) + Send + Sync> = Arc::new(|_, _| {});
        let mgr = ExtManager::new(root, rt.handle().clone(), http, catalog, wake, notify);

        let track = ExtTrackInput {
            id: "sp:6E3P4uOfKHYXJLK6Q3s0Tj".into(),
            title: "Cơn Mưa Cuối".into(),
            artist: "JustaTee, Binz".into(),
            artists: vec!["JustaTee".into(), "Binz".into()],
            album: Some("Cơn Mưa Cuối".into()),
            duration_ms: Some(324_000),
            isrc: Some("VNA0M1900027".into()),
            explicit: Some(false),
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        };

        eprintln!(
            "SNAPSHOTS: {:?}",
            mgr.snapshots()
                .iter()
                .map(|s| (&s.id, s.enabled, s.rank, &s.status_text))
                .collect::<Vec<_>>()
        );

        mgr.set_source_mode(SourceMode::Auto);
        let auto_hit = rt
            .block_on(mgr.resolve_audio(track.clone(), PLAY_EXT_WAIT))
            .expect("Auto should resolve Lossless FLAC");
        eprintln!("AUTO: {} -> {} ({})", auto_hit.ext_id, auto_hit.provider, auto_hit.codec);
        assert!(auto_hit.lossless);

        let report = rt.block_on(mgr.test_track(track.clone()));
        eprintln!("TEST: resolved={:?} trace={:?}", report.resolved.as_ref().map(|r| (&r.ext_id, &r.provider)), report.trace);
        assert!(report.resolved.is_some(), "Run test on song should resolve");

        mgr.set_source_mode(SourceMode::Pinned {
            id: "audio.lossless.flac".into(),
        });
        let (pin1_opt, pin1_trace) = rt.block_on(mgr.resolve_audio_excluding(track.clone(), PINNED_EXT_WAIT, &[]));
        eprintln!("PIN #1 TRACE: {pin1_trace:?}");
        eprintln!("LOGS SO FAR: {:#?}", mgr.global_logs().into_iter().map(|l| l.message).collect::<Vec<_>>());
        let pin1 = pin1_opt.expect("Pinned #1 Lossless FLAC after Auto+test MUST still resolve FLAC");
        eprintln!("PIN #1: {} -> {} ({:?}b/{:?}Hz)", pin1.ext_id, pin1.provider, pin1.bit_depth, pin1.sample_rate);
        assert_eq!(pin1.ext_id, "audio.lossless.flac");
        assert!(pin1.lossless);

        let pin1_again = rt
            .block_on(mgr.resolve_audio(track.clone(), PINNED_EXT_WAIT))
            .expect("Immediate re-pin #1 Lossless FLAC MUST still resolve FLAC");
        eprintln!("PIN #1 AGAIN: {} -> {}", pin1_again.ext_id, pin1_again.provider);
        assert_eq!(pin1_again.ext_id, "audio.lossless.flac");

        let logs: Vec<String> = mgr.global_logs().into_iter().map(|l| l.message).collect();
        eprintln!("LOGS: {logs:#?}");
        assert!(
            logs.iter().all(|m| !m.contains("skip-retry")),
            "unexpected skip-retry regression in logs: {logs:?}"
        );

        mgr.set_source_mode(SourceMode::Pinned {
            id: "community.spotiflacbridge".into(),
        });
        let (_, bridge_trace) = rt.block_on(mgr.resolve_audio_excluding(track, PINNED_EXT_WAIT, &[]));
        eprintln!("PIN BRIDGE TRACE: {bridge_trace:?}");
        assert!(
            bridge_trace.iter().all(|s| s.ext_id == "community.spotiflacbridge"),
            "Pinned mode must never cascade to another extension: {bridge_trace:?}"
        );
    }

    #[test]
    #[ignore = "live network check: JioSaavn 320 kbps AAC HQ fallback"]
    fn live_jiosaavn_hq_fallback() {
        let tmp = std::env::temp_dir().join(format!("ytm-ext-jiosaavn-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let src = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("ytm-rs-exp-win64")
            .join("data")
            .join("extensions")
            .join("audio.lossless.flac");
        let dst = tmp.join("extensions").join("audio.lossless.flac");
        std::fs::create_dir_all(&dst).unwrap();
        std::fs::copy(src.join("manifest.json"), dst.join("manifest.json")).unwrap();
        std::fs::copy(src.join("main.js"), dst.join("main.js")).unwrap();
        std::fs::write(
            tmp.join("extensions.json"),
            r#"[{"id":"audio.lossless.flac","enabled":true,"settings":{"strict_lossless_stream":true,"netease_enabled":false,"tidal_enabled":false,"qobuz_enabled":false,"deezer_enabled":false,"qobuz_backup_enabled":false,"qqmusic_enabled":false,"amazon_enabled":false,"jiosaavn_enabled":true,"youtube_enabled":true}}]"#,
        )
        .unwrap();

        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let http = reqwest::Client::new();
        let catalog = Arc::new(crate::catalog::Client::new(http.clone(), &tmp));
        let wake: Arc<dyn Fn() + Send + Sync> = Arc::new(|| {});
        let notify: Arc<dyn Fn(String, String) + Send + Sync> = Arc::new(|_, _| {});
        let mgr = ExtManager::new(tmp.clone(), rt.handle().clone(), http, catalog, wake, notify);

        let track = ExtTrackInput {
            id: "whatdoyoumean".into(),
            title: "What Do You Mean?".into(),
            artist: "Justin Bieber".into(),
            artists: vec!["Justin Bieber".into()],
            album: Some("Purpose".into()),
            duration_ms: Some(205_000),
            isrc: None,
            explicit: Some(false),
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        };

        let (resolved_opt, trace) = rt.block_on(mgr.resolve_audio_excluding(track.clone(), PLAY_EXT_WAIT, &[]));
        eprintln!("JIOSAAVN TRACE: {trace:?}");
        let resolved = resolved_opt.expect("expected JioSaavn AAC fallback when lossless misses");
        eprintln!(
            "JIOSAAVN HIT: provider={} codec={} kbps={:?} sr={:?} lossless={}",
            resolved.provider, resolved.codec, resolved.bitrate_kbps, resolved.sample_rate, resolved.lossless
        );
        assert!(!resolved.lossless);
        assert_eq!(resolved.codec, "AAC");
        assert_eq!(resolved.provider, "JioSaavn");
        assert!(resolved.bitrate_kbps.unwrap_or(0) >= 160);

        let (dl_opt, _) = rt.block_on(mgr.resolve_lossless_excluding(track, PLAY_EXT_WAIT, &[]));
        assert!(dl_opt.is_none(), "strict lossless download resolution must skip lossy JioSaavn");
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn seeds_starter_extensions_only_once() {
        let tmp = std::env::temp_dir().join(format!("ytm-ext-seed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let src = tmp.join("starter_extensions");
        let ext = src.join("demo.ext");
        let exts_dir = tmp.join("data/extensions");
        let exts_file = tmp.join("data/extensions.json");
        std::fs::create_dir_all(&ext).unwrap();
        std::fs::create_dir_all(&exts_dir).unwrap();
        std::fs::write(ext.join("manifest.json"), r#"{"id":"demo.ext","name":"Demo","version":"1.0","main":"main.js","provides":[]}"#).unwrap();
        std::fs::write(ext.join("main.js"), "// demo").unwrap();
        std::fs::write(src.join("extensions.json"), r#"[{"id":"demo.ext","enabled":true,"settings":{}}]"#).unwrap();

        super::seed_starter_extensions_from(&src, &exts_dir, &exts_file);
        assert!(exts_dir.join("demo.ext/manifest.json").is_file());
        assert!(exts_file.is_file());
        assert!(exts_dir.join(".starter_seeded").is_file());

        // Removing the extension afterwards must not cause it to re-seed on next startup.
        std::fs::remove_dir_all(exts_dir.join("demo.ext")).unwrap();
        super::seed_starter_extensions_from(&src, &exts_dir, &exts_file);
        assert!(!exts_dir.join("demo.ext").exists());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    #[ignore = "live network check: resolve 24-bit Hi-Res FLAC via installed extensions"]
    fn live_resolve_secret_24bit() {
        let live_data = std::env::var_os("APPDATA")
            .map(|a| PathBuf::from(a).join("ytm-rs").join("data"))
            .expect("APPDATA env missing");
        let tmp = std::env::temp_dir().join(format!("ytm-ext-live-secret-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(tmp.join("extensions")).unwrap();

        for fname in ["extensions.json", "ext_health.json", "ext_stores.json"] {
            let p = live_data.join(fname);
            if p.is_file() {
                let _ = std::fs::copy(&p, tmp.join(fname));
            }
        }
        for ext_id in [
            "aura.eclipse.tigro",
            "codeberg.kotazi_dev.lossless",
            "community.spotiflacbridge",
            "audio.lossless.flac",
        ] {
            let src = live_data.join("extensions").join(ext_id);
            let dst = tmp.join("extensions").join(ext_id);
            if src.is_dir() {
                std::fs::create_dir_all(&dst).unwrap();
                for f in ["manifest.json", "main.js", "storage.json"] {
                    let fp = src.join(f);
                    if fp.is_file() {
                        let _ = std::fs::copy(&fp, dst.join(f));
                    }
                }
            }
        }

        let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
        let http = crate::proxy::http();
        let catalog = Arc::new(crate::catalog::Client::new(http.clone(), &tmp));
        let wake: Arc<dyn Fn() + Send + Sync> = Arc::new(|| {});
        let notify: Arc<dyn Fn(String, String) + Send + Sync> = Arc::new(|_, _| {});
        let mgr = ExtManager::new(tmp.clone(), rt.handle().clone(), http.clone(), catalog, wake, notify);

        let track = ExtTrackInput {
            id: "sp:4TmcmTzr88j02kCDh19VNt".into(),
            title: "SECRET (feat. Quang Hùng MasterD, CODYNAMVO, CONGB & Wren Evans)".into(),
            artist: "TINH HÀ \"SAY HI\", Quang Hùng MasterD, CODYNAMVO, CONGB, Wren Evans".into(),
            artists: vec![
                "TINH HÀ \"SAY HI\"".into(),
                "Quang Hùng MasterD".into(),
                "CODYNAMVO".into(),
                "CONGB".into(),
                "Wren Evans".into(),
            ],
            album: Some("SECRET".into()),
            duration_ms: Some(281_000),
            isrc: Some("VNA0R2602500".into()),
            explicit: Some(false),
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        };

        let mut excluded: Vec<String> = Vec::new();
        let mut playable_24bit = None;
        for attempt in 0..4 {
            let (resolved_opt, trace) = rt.block_on(mgr.resolve_audio_excluding(track.clone(), PLAY_EXT_WAIT, &excluded));
            eprintln!("ATTEMPT {attempt} TRACE: {trace:#?}");
            let Some(resolved) = resolved_opt else {
                break;
            };
            eprintln!(
                "ATTEMPT {attempt} CANDIDATE: ext={} provider={} codec={} lossless={} bits={:?} sr={:?} mpd={}",
                resolved.ext_id,
                resolved.provider,
                resolved.codec,
                resolved.lossless,
                resolved.bit_depth,
                resolved.sample_rate,
                resolved.parsed_mpd.is_some()
            );
            if let Some(mpd) = &resolved.parsed_mpd {
                let first_seg = mpd.init_url.as_ref().or_else(|| mpd.segments.first().map(|(_, u)| u)).unwrap().clone();
                let resp = rt.block_on(async { http.get(&first_seg).send().await }).expect("DASH init GET");
                eprintln!("DASH init probe status={} len={:?}", resp.status(), resp.content_length());
                assert!(resp.status().is_success(), "DASH init failed: {}", resp.status());
                playable_24bit = Some(resolved);
                break;
            } else if let Some(url) = &resolved.url {
                let url = url.clone();
                let resp = rt.block_on(async {
                    match http.get(&url).header("Range", "bytes=0-15").send().await {
                        Ok(r) if r.status().is_success() || r.status().as_u16() == 206 => {
                            let bytes = r.bytes().await.unwrap_or_default();
                            Ok((true, bytes))
                        }
                        Ok(r) => Err(format!("status={}", r.status())),
                        Err(e) => Err(format!("{e:#}")),
                    }
                });
                match resp {
                    Ok((_, bytes)) => {
                        eprintln!("Direct CDN probe OK: head={:?}", bytes.get(..4));
                        playable_24bit = Some(resolved);
                        break;
                    }
                    Err(msg) => {
                        eprintln!("Direct CDN probe failed ({msg}) -> excluding {}", resolved.ext_id);
                        mgr.record_cdn_failure(&resolved.ext_id, 1200, &msg);
                        excluded.push(resolved.ext_id);
                    }
                }
            } else {
                excluded.push(resolved.ext_id);
            }
        }

        let res = playable_24bit.expect("expected playable lossless stream for SECRET (VNA0R2602500)");
        assert!(res.lossless, "expected lossless stream");
        assert_eq!(res.bit_depth, Some(24), "expected 24-bit Hi-Res FLAC, got {:?}", res);
        drop(mgr);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn no_webview_popup_does_not_lock_out_keyless_source() {
        let tmp = std::env::temp_dir().join(format!("ytm-ext-nowebview-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let ext_dir = tmp.join("extensions").join("test.multi");
        std::fs::create_dir_all(&ext_dir).unwrap();
        std::fs::write(
            ext_dir.join("manifest.json"),
            r#"{"id":"test.multi","name":"Multi","version":"1.0","main":"main.js","provides":["audio.source"]}"#,
        )
        .unwrap();
        std::fs::write(
            ext_dir.join("main.js"),
            r#"
            myspoti.on("button", function () {
                myspoti.auth.open({ url: "https://example.com/auth", callback: "spotiflac://ok", hidden: false });
                myspoti.notify("Una sorgente richiede una nuova verifica nelle impostazioni.");
            });
            myspoti.provide("audio.source", function (track) {
                myspoti.auth.open({ url: "https://example.com/auth", callback: "spotiflac://ok", hidden: true });
                myspoti.notify("Una sorgente richiede una nuova verifica nelle impostazioni.");
                return {
                    provider: "ArcodKeyless",
                    codec: "flac",
                    lossless: true,
                    bitDepth: 24,
                    sampleRate: 48000,
                    url: "https://example.com/" + track.id + ".flac"
                };
            });
            "#,
        )
        .unwrap();

        let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
        let http = reqwest::Client::new();
        let catalog = Arc::new(crate::catalog::Client::new(http.clone(), &tmp));
        let notify_hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let notify_hits_cb = notify_hits.clone();
        let mgr = ExtManager::new(
            tmp.clone(),
            rt.handle().clone(),
            http,
            catalog,
            Arc::new(|| {}),
            Arc::new(move |_, _| {
                notify_hits_cb.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            }),
        );
        mgr.set_builtin_lossless_enabled(false);

        mgr.click_button("test.multi", "verify_all");
        std::thread::sleep(Duration::from_millis(120));

        let snap = mgr
            .snapshots()
            .into_iter()
            .find(|s| s.id == "test.multi")
            .expect("extension loaded");
        assert!(snap.auth_state.needs_auth.is_none(), "needs_auth must stay None when WebView popups are disabled");
        assert!(!snap.auth_state.in_flight, "no WebView popup should run");
        assert_eq!(notify_hits.load(std::sync::atomic::Ordering::Relaxed), 0, "auth verification toast should be suppressed");

        let track = ExtTrackInput {
            id: "sp:test".into(),
            title: "SECRET".into(),
            artist: "TINH HA".into(),
            artists: vec!["TINH HA".into()],
            album: None,
            duration_ms: Some(281_000),
            isrc: None,
            explicit: None,
            ahead: false,
            again: false,
            test: false,
            quality: Some("hi-res".into()),
        };
        let (resolved, trace) = rt.block_on(mgr.resolve_audio_excluding(track, Duration::from_secs(4), &[]));
        let stream = resolved.unwrap_or_else(|| panic!("expected keyless FLAC stream, trace={trace:?}"));
        assert_eq!(stream.provider, "ArcodKeyless");
        assert_eq!(stream.bit_depth, Some(24));

        drop(mgr);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn parses_flac_streaminfo_24bit_48khz() {
        // Minimal 22-byte fLaC header with 48000 Hz, 2ch, 24-bit packed at bytes 18..22:
        // 48000 = 0x0BB80 -> b18=0x0B, b19=0xB8, b20=(0<<4)|(1<<1)|1 = 0x03, b21=(7<<4) = 0x70 -> (24-1=23 = 0x17 -> top bit 1 in b20, 0111 in b21)
        let mut head = [0u8; 22];
        head[..4].copy_from_slice(b"fLaC");
        head[18] = 0x0B;
        head[19] = 0xB8;
        head[20] = 0x03;
        head[21] = 0x70;
        assert_eq!(super::parse_flac_streaminfo(&head), Some((24, 48_000)));
        assert_eq!(super::parse_flac_streaminfo(b"ID3"), None);
    }
}

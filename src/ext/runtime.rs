//! QuickJS runtime worker and host bindings for an individual MySpoti extension.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock, Weak};
use std::time::{Duration, Instant};

use base64::Engine as _;
use crossbeam_channel::{Receiver, RecvTimeoutError, Sender, unbounded};
use hmac::{Hmac, Mac};
use md5::{Digest as _, Md5};
use rquickjs::{Context, Function, Runtime};
use sha1::Sha1;
use sha2::Sha256;
use tokio::sync::{Semaphore, oneshot, watch};

const PRELUDE: &str = include_str!("prelude.js");
const MAX_LOGS_PER_EXT: usize = 80;
const MAX_GLOBAL_LOGS: usize = 250;
const DEFAULT_HTTP_TIMEOUT_MS: u64 = 8_000;
const MAX_HTTP_TIMEOUT_MS: u64 = 30_000;
const BOOT_TIMEOUT: Duration = Duration::from_secs(6);
const RACE_LANE_TIMEOUT: Duration = Duration::from_secs(18);

fn zarz_dl_gate() -> &'static Semaphore {
    static GATE: OnceLock<Semaphore> = OnceLock::new();
    GATE.get_or_init(|| Semaphore::new(1))
}

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct ExtLogEntry {
    pub timestamp: String,
    pub ext_id: String,
    pub ext_name: String,
    pub message: String,
}

#[derive(Clone, Debug, Default)]
pub struct AuthUiState {
    pub in_flight: bool,
    pub active_url: Option<String>,
    pub needs_auth: Option<String>,
    pub last_error: Option<String>,
}

pub struct ExtShared {
    pub id: String,
    pub name: String,
    pub version: String,
    pub script: Arc<String>,
    pub storage_path: PathBuf,
    pub webview_profile: PathBuf,
    pub storage: Arc<Mutex<serde_json::Map<String, serde_json::Value>>>,
    pub settings: Arc<RwLock<HashMap<String, serde_json::Value>>>,
    pub status_text: Arc<RwLock<String>>,
    pub auth_state: Arc<Mutex<AuthUiState>>,
    pub auth_seq: AtomicU64,
    /// True only while executing an explicit user-triggered settings action (button/page command),
    /// so background playback/online hooks never pop up unsolicited verification windows.
    pub user_interactive: AtomicBool,
    pub logs: Mutex<VecDeque<ExtLogEntry>>,
    pub global_logs: Arc<Mutex<VecDeque<ExtLogEntry>>>,
    pub rt_handle: tokio::runtime::Handle,
    pub http: reqwest::Client,
    pub catalog: Arc<crate::catalog::Client>,
    pub wake: Arc<dyn Fn() + Send + Sync>,
    pub notify_cb: Arc<dyn Fn(String, String) + Send + Sync>,
    pub save_settings_cb: Arc<dyn Fn() + Send + Sync>,
    pub on_auth_verified: Arc<dyn Fn(&str) + Send + Sync>,
}

impl ExtShared {
    pub fn push_log(&self, message: &str) {
        let trimmed = message.trim();
        if trimmed.is_empty() {
            return;
        }
        log::info!("[ext:{}] {}", self.id, trimmed);
        let entry = ExtLogEntry {
            timestamp: now_hms(),
            ext_id: self.id.clone(),
            ext_name: self.name.clone(),
            message: trimmed.to_owned(),
        };
        {
            let mut logs = self.logs.lock().unwrap();
            if logs.len() >= MAX_LOGS_PER_EXT {
                logs.pop_front();
            }
            logs.push_back(entry.clone());
        }
        {
            let mut global = self.global_logs.lock().unwrap();
            if global.len() >= MAX_GLOBAL_LOGS {
                global.pop_front();
            }
            global.push_back(entry);
        }
        (self.wake)();
    }

    pub fn recent_logs(&self) -> Vec<ExtLogEntry> {
        self.logs.lock().unwrap().iter().cloned().collect()
    }

    pub fn persist_storage(&self) {
        let snapshot = {
            let map = self.storage.lock().unwrap();
            serde_json::to_string_pretty(&*map).ok()
        };
        if let Some(json) = snapshot {
            if let Some(parent) = self.storage_path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let tmp = self.storage_path.with_extension("json.tmp");
            if std::fs::write(&tmp, &json).is_ok() {
                if std::fs::rename(&tmp, &self.storage_path).is_err() {
                    let _ = std::fs::write(&self.storage_path, json);
                }
            } else {
                let _ = std::fs::write(&self.storage_path, json);
            }
        }
    }
}

#[derive(Clone)]
struct JobControl {
    id: u64,
    hook: String,
    ahead: bool,
    deadline: Instant,
    abort: Arc<AtomicBool>,
    cancel_tx: watch::Sender<bool>,
    parent: Option<Arc<JobControl>>,
}

impl JobControl {
    fn new(
        id: u64,
        hook: String,
        ahead: bool,
        deadline: Instant,
        parent: Option<Arc<JobControl>>,
    ) -> Arc<Self> {
        let (cancel_tx, _) = watch::channel(false);
        Arc::new(Self {
            id,
            hook,
            ahead,
            deadline,
            abort: Arc::new(AtomicBool::new(false)),
            cancel_tx,
            parent,
        })
    }

    fn is_cancelled(&self) -> bool {
        self.abort.load(Ordering::Acquire)
            || Instant::now() >= self.deadline
            || self.parent.as_ref().is_some_and(|p| p.is_cancelled())
    }

    fn cancel(&self) {
        if !self.abort.swap(true, Ordering::AcqRel) {
            let _ = self.cancel_tx.send(true);
        }
    }

    async fn cancelled(&self) {
        if self.is_cancelled() {
            return;
        }
        let mut rx = self.cancel_tx.subscribe();
        let left = self.deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return;
        }
        if let Some(parent) = &self.parent {
            tokio::select! {
                _ = rx.wait_for(|&v| v) => {}
                _ = Box::pin(parent.cancelled()) => {}
                _ = tokio::time::sleep(left) => {}
            }
        } else {
            tokio::select! {
                _ = rx.wait_for(|&v| v) => {}
                _ = tokio::time::sleep(left) => {}
            }
        }
    }
}

struct InflightGuard {
    id: u64,
    list: Arc<Mutex<Vec<Arc<JobControl>>>>,
}

impl Drop for InflightGuard {
    fn drop(&mut self) {
        self.list.lock().unwrap().retain(|c| c.id != self.id);
    }
}

enum VmJob {
    Boot,
    Dispatch {
        control: Arc<JobControl>,
        arg_json: String,
        reply: oneshot::Sender<anyhow::Result<Option<String>>>,
    },
    Emit {
        event: String,
        arg_json: String,
        timeout: Duration,
    },
}

pub struct ExtWorker {
    pub shared: Arc<ExtShared>,
    tx: Arc<Mutex<Option<Sender<VmJob>>>>,
    inflight: Arc<Mutex<Vec<Arc<JobControl>>>>,
    current_control: Arc<Mutex<Option<Arc<JobControl>>>>,
    next_job_id: AtomicU64,
}

impl ExtWorker {
    pub fn new(shared: Arc<ExtShared>) -> Arc<Self> {
        Arc::new(Self {
            shared,
            tx: Arc::new(Mutex::new(None)),
            inflight: Arc::new(Mutex::new(Vec::new())),
            current_control: Arc::new(Mutex::new(None)),
            next_job_id: AtomicU64::new(0),
        })
    }

    pub fn start(&self) {
        let _ = self.send_job(VmJob::Boot);
    }

    pub fn stop(&self) {
        let pending = self.inflight.lock().unwrap().clone();
        for ctrl in pending {
            ctrl.cancel();
        }
        *self.tx.lock().unwrap() = None;
    }

    /// Cancel queued or active speculative `ahead` jobs on this worker so a
    /// foreground playback/test request does not stall behind queue preloading.
    pub fn abort_ahead_jobs(&self) {
        let pending = self.inflight.lock().unwrap().clone();
        for ctrl in pending {
            if ctrl.ahead {
                ctrl.cancel();
            }
        }
    }

    /// Cancel stale `ahead` or in-flight `audio-source` jobs (e.g. after switching source modes).
    pub fn abort_audio_jobs(&self) {
        let pending = self.inflight.lock().unwrap().clone();
        for ctrl in pending {
            if ctrl.ahead || ctrl.hook == "audio-source" {
                ctrl.cancel();
            }
        }
    }

    pub async fn dispatch_with_options(
        &self,
        hook: &str,
        arg_json: String,
        timeout: Duration,
        ahead: bool,
    ) -> anyhow::Result<Option<String>> {
        if !ahead {
            self.abort_ahead_jobs();
        }
        let (tx, rx) = oneshot::channel();
        let deadline = Instant::now() + timeout;
        let id = self.next_job_id.fetch_add(1, Ordering::Relaxed) + 1;
        let control = JobControl::new(id, hook.to_owned(), ahead, deadline, None);
        self.inflight.lock().unwrap().push(control.clone());
        let _guard = InflightGuard {
            id,
            list: self.inflight.clone(),
        };
        self.send_job(VmJob::Dispatch {
            control: control.clone(),
            arg_json,
            reply: tx,
        })?;
        match tokio::time::timeout(timeout + Duration::from_millis(250), rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => anyhow::bail!("extension worker stopped unexpectedly"),
            Err(_) => {
                control.cancel();
                anyhow::bail!("extension {hook} timed out after {:?}", timeout);
            }
        }
    }

    pub fn emit(&self, event: &str, arg_json: String, timeout: Duration) {
        let _ = self.send_job(VmJob::Emit {
            event: event.to_owned(),
            arg_json,
            timeout,
        });
    }

    fn send_job(&self, mut job: VmJob) -> anyhow::Result<()> {
        let mut guard = self.tx.lock().unwrap();
        if let Some(tx) = guard.as_ref() {
            match tx.send(job) {
                Ok(()) => return Ok(()),
                Err(e) => job = e.0,
            }
        }
        let (tx, rx) = unbounded();
        let shared = self.shared.clone();
        let tx_weak = Arc::downgrade(&self.tx);
        let current_control = self.current_control.clone();
        std::thread::Builder::new()
            .name(format!("ext-{}", shared.id))
            .spawn(move || run_vm_loop(shared, tx_weak, current_control, rx))?;
        tx.send(job)
            .map_err(|_| anyhow::anyhow!("failed to queue job on extension thread"))?;
        *guard = Some(tx);
        Ok(())
    }
}

fn run_vm_loop(
    shared: Arc<ExtShared>,
    tx_weak: Weak<Mutex<Option<Sender<VmJob>>>>,
    current_control: Arc<Mutex<Option<Arc<JobControl>>>>,
    rx: Receiver<VmJob>,
) {
    let mut vm = match boot_context(&shared, &tx_weak, &current_control, true, true) {
        Ok(pair) => Some(pair),
        Err(e) => {
            shared.push_log(&format!("Failed to load extension script: {e:#}"));
            None
        }
    };

    while let Ok(job) = rx.recv() {
        if vm.is_none() {
            match boot_context(&shared, &tx_weak, &current_control, true, true) {
                Ok(pair) => vm = Some(pair),
                Err(e) => {
                    shared.push_log(&format!("Reload failed: {e:#}"));
                    if let VmJob::Dispatch { reply, .. } = job {
                        let _ = reply.send(Err(e));
                    }
                    continue;
                }
            }
        }
        let (rt, ctx) = vm.as_ref().unwrap();
        match job {
            VmJob::Boot => {}
            VmJob::Dispatch {
                control,
                arg_json,
                reply,
            } => {
                if control.is_cancelled() {
                    let _ = reply.send(Err(anyhow::anyhow!("extension {} cancelled", control.hook)));
                    continue;
                }
                struct ActiveReset(Arc<Mutex<Option<Arc<JobControl>>>>);
                impl Drop for ActiveReset {
                    fn drop(&mut self) {
                        *self.0.lock().unwrap() = None;
                    }
                }
                *current_control.lock().unwrap() = Some(control.clone());
                let _reset = ActiveReset(current_control.clone());
                let res = call_hook(rt, ctx, &control.hook, &arg_json, &control);
                drop(_reset);
                let _ = reply.send(res);
            }
            VmJob::Emit {
                event,
                arg_json,
                timeout,
            } => {
                struct InteractiveGuard(Arc<ExtShared>);
                impl Drop for InteractiveGuard {
                    fn drop(&mut self) {
                        self.0.user_interactive.store(false, Ordering::Relaxed);
                    }
                }
                let interactive = matches!(event.as_str(), "button" | "page:command" | "auth:manual");
                shared.user_interactive.store(interactive, Ordering::Relaxed);
                let _ig = InteractiveGuard(shared.clone());
                let ctrl = JobControl::new(0, event.clone(), false, Instant::now() + timeout, None);
                if let Err(e) = call_emit(rt, ctx, &event, &arg_json, &ctrl) {
                    shared.push_log(&format!("Event {event} error: {e:#}"));
                }
            }
        }
    }
}

fn boot_context(
    shared: &Arc<ExtShared>,
    tx_weak: &Weak<Mutex<Option<Sender<VmJob>>>>,
    current_control: &Arc<Mutex<Option<Arc<JobControl>>>>,
    has_race: bool,
    can_auth: bool,
) -> anyhow::Result<(Runtime, Context)> {
    let rt = Runtime::new()?;
    rt.set_max_stack_size(32 << 20);
    let ctx = Context::full(&rt)?;
    let boot_ctrl = JobControl::new(0, "boot".into(), false, Instant::now() + BOOT_TIMEOUT, None);
    set_watchdog(&rt, &boot_ctrl);

    let init_res = ctx.with(|ctx| -> anyhow::Result<()> {
        install_host_bindings(&ctx, shared, tx_weak, current_control, has_race, can_auth)
            .map_err(|e| js_err(&ctx, e))?;
        ctx.eval::<(), _>(PRELUDE).map_err(|e| js_err(&ctx, e))?;
        ctx.eval::<(), _>(shared.script.as_str()).map_err(|e| js_err(&ctx, e))?;
        Ok(())
    });

    clear_watchdog(&rt);
    init_res?;
    Ok((rt, ctx))
}

fn call_hook(
    rt: &Runtime,
    ctx: &Context,
    hook: &str,
    arg_json: &str,
    control: &Arc<JobControl>,
) -> anyhow::Result<Option<String>> {
    set_watchdog(rt, control);
    let res = ctx.with(|ctx| -> anyhow::Result<Option<String>> {
        let code = format!(
            "__myspotiDispatch({}, {})",
            serde_json::to_string(hook)?,
            serde_json::to_string(arg_json)?
        );
        let out: String = ctx.eval(code.as_str()).map_err(|e| js_err(&ctx, e))?;
        Ok((!out.is_empty()).then_some(out))
    });
    clear_watchdog(rt);
    res
}

fn call_emit(
    rt: &Runtime,
    ctx: &Context,
    event: &str,
    arg_json: &str,
    control: &Arc<JobControl>,
) -> anyhow::Result<()> {
    set_watchdog(rt, control);
    let res = ctx.with(|ctx| -> anyhow::Result<()> {
        let code = format!(
            "__myspotiEmit({}, {})",
            serde_json::to_string(event)?,
            serde_json::to_string(arg_json)?
        );
        ctx.eval::<(), _>(code.as_str()).map_err(|e| js_err(&ctx, e))?;
        Ok(())
    });
    clear_watchdog(rt);
    res
}

fn set_watchdog(rt: &Runtime, control: &Arc<JobControl>) {
    let c = control.clone();
    rt.set_interrupt_handler(Some(Box::new(move || c.is_cancelled())));
}

fn clear_watchdog(rt: &Runtime) {
    rt.set_interrupt_handler(None);
}

fn js_err(ctx: &rquickjs::Ctx<'_>, e: rquickjs::Error) -> anyhow::Error {
    if matches!(e, rquickjs::Error::Exception) {
        let ex = ctx.catch();
        let msg = ex
            .as_exception()
            .map(|x| x.to_string())
            .or_else(|| ex.as_string().and_then(|s| s.to_string().ok()));
        anyhow::anyhow!("js: {}", msg.unwrap_or_else(|| "exception".into()))
    } else {
        anyhow::anyhow!("js: {e}")
    }
}

fn install_host_bindings(
    ctx: &rquickjs::Ctx<'_>,
    shared: &Arc<ExtShared>,
    tx_weak: &Weak<Mutex<Option<Sender<VmJob>>>>,
    current_control: &Arc<Mutex<Option<Arc<JobControl>>>>,
    has_race: bool,
    can_auth: bool,
) -> rquickjs::Result<()> {
    let g = ctx.globals();

    let id = shared.id.clone();
    g.set("__extId", Function::new(ctx.clone(), move || id.clone())?)?;
    let name = shared.name.clone();
    g.set("__extName", Function::new(ctx.clone(), move || name.clone())?)?;
    let version = shared.version.clone();
    g.set("__extVersion", Function::new(ctx.clone(), move || version.clone())?)?;
    g.set("__hostHasRace", Function::new(ctx.clone(), move || has_race)?)?;
    g.set("__hostCanAuth", Function::new(ctx.clone(), move || can_auth)?)?;

    let s_log = shared.clone();
    g.set(
        "__hostLog",
        Function::new(ctx.clone(), move |msg: String| {
            s_log.push_log(&msg);
        })?,
    )?;

    let s_notify = shared.clone();
    g.set(
        "__hostNotify",
        Function::new(ctx.clone(), move |msg: String| {
            let trimmed = msg.trim().to_owned();
            if !trimmed.is_empty() {
                s_notify.push_log(&format!("Notice: {trimmed}"));
                if !s_notify.user_interactive.load(Ordering::Relaxed)
                    && is_auth_required_notice(&trimmed)
                {
                    let mut st = s_notify.auth_state.lock().unwrap();
                    if st.needs_auth.is_none() {
                        st.needs_auth = Some(trimmed.clone());
                    }
                }
                (s_notify.notify_cb)(s_notify.name.clone(), trimmed);
            }
        })?,
    )?;

    let s_sg = shared.clone();
    g.set(
        "__hostStorageGet",
        Function::new(ctx.clone(), move |key: String| -> String {
            s_sg.storage
                .lock()
                .unwrap()
                .get(&key)
                .and_then(|v| serde_json::to_string(v).ok())
                .unwrap_or_default()
        })?,
    )?;

    let s_ss = shared.clone();
    g.set(
        "__hostStorageSet",
        Function::new(ctx.clone(), move |key: String, json: String| {
            let val: serde_json::Value = serde_json::from_str(&json).unwrap_or(serde_json::Value::Null);
            s_ss.storage.lock().unwrap().insert(key, val);
            s_ss.persist_storage();
        })?,
    )?;

    let s_sr = shared.clone();
    g.set(
        "__hostStorageRemove",
        Function::new(ctx.clone(), move |key: String| {
            if s_sr.storage.lock().unwrap().remove(&key).is_some() {
                s_sr.persist_storage();
            }
        })?,
    )?;

    let s_sk = shared.clone();
    g.set(
        "__hostStorageKeys",
        Function::new(ctx.clone(), move || -> String {
            let keys: Vec<String> = s_sk.storage.lock().unwrap().keys().cloned().collect();
            serde_json::to_string(&keys).unwrap_or_else(|_| "[]".into())
        })?,
    )?;

    let s_stg = shared.clone();
    g.set(
        "__hostSettingsGet",
        Function::new(ctx.clone(), move |key: String| -> String {
            s_stg
                .settings
                .read()
                .unwrap()
                .get(&key)
                .and_then(|v| serde_json::to_string(v).ok())
                .unwrap_or_default()
        })?,
    )?;

    let s_sts = shared.clone();
    g.set(
        "__hostSettingsSet",
        Function::new(ctx.clone(), move |key: String, json: String| {
            let val: serde_json::Value = serde_json::from_str(&json).unwrap_or(serde_json::Value::Null);
            s_sts.settings.write().unwrap().insert(key, val);
            (s_sts.save_settings_cb)();
            (s_sts.wake)();
        })?,
    )?;

    let s_sta = shared.clone();
    g.set(
        "__hostSettingsAll",
        Function::new(ctx.clone(), move || -> String {
            serde_json::to_string(&*s_sta.settings.read().unwrap()).unwrap_or_else(|_| "{}".into())
        })?,
    )?;

    let s_st_set = shared.clone();
    g.set(
        "__hostStatusSet",
        Function::new(ctx.clone(), move |text: String| {
            *s_st_set.status_text.write().unwrap() = text.trim().to_owned();
            (s_st_set.wake)();
        })?,
    )?;

    let s_st_get = shared.clone();
    g.set(
        "__hostStatusGet",
        Function::new(ctx.clone(), move || -> String {
            s_st_get.status_text.read().unwrap().clone()
        })?,
    )?;

    let s_http = shared.clone();
    let c_http = current_control.clone();
    g.set(
        "__hostHttpRequest",
        Function::new(ctx.clone(), move |req_json: String| -> String {
            let req: HttpReqInput = match serde_json::from_str(&req_json) {
                Ok(r) => r,
                Err(e) => return serde_json::json!({ "error": e.to_string() }).to_string(),
            };
            let ctrl = c_http.lock().unwrap().clone();
            let reply = s_http
                .rt_handle
                .block_on(execute_http_cancelable(&s_http.http, req, ctrl.as_deref()));
            serde_json::to_string(&reply).unwrap_or_else(|e| serde_json::json!({ "error": e.to_string() }).to_string())
        })?,
    )?;

    let s_http_all = shared.clone();
    let c_http_all = current_control.clone();
    g.set(
        "__hostHttpAll",
        Function::new(ctx.clone(), move |reqs_json: String| -> String {
            let reqs: Vec<HttpReqInput> = match serde_json::from_str(&reqs_json) {
                Ok(r) => r,
                Err(_) => return "[]".into(),
            };
            let ctrl = c_http_all.lock().unwrap().clone();
            let replies = s_http_all
                .rt_handle
                .block_on(execute_http_all_cancelable(&s_http_all.http, reqs, ctrl.as_deref()));
            serde_json::to_string(&replies).unwrap_or_else(|_| "[]".into())
        })?,
    )?;

    let s_cat = shared.clone();
    let c_cat = current_control.clone();
    g.set(
        "__hostCatalogLookup",
        Function::new(ctx.clone(), move |query_json: String| -> String {
            let q: crate::catalog::TrackQuery = match serde_json::from_str(&query_json) {
                Ok(q) => q,
                Err(_) => return String::new(),
            };
            let ctrl = c_cat.lock().unwrap().clone();
            let out = s_cat.rt_handle.block_on(async {
                if let Some(ctrl) = ctrl {
                    tokio::select! {
                        biased;
                        _ = ctrl.cancelled() => Err(anyhow::anyhow!("aborted")),
                        res = s_cat.catalog.lookup(&q) => res,
                    }
                } else {
                    s_cat.catalog.lookup(&q).await
                }
            });
            match out {
                Ok(Some(meta)) => serde_json::to_string(&meta).unwrap_or_default(),
                _ => String::new(),
            }
        })?,
    )?;

    let s_auth = shared.clone();
    let tx_auth = tx_weak.clone();
    g.set(
        "__hostAuthOpen",
        Function::new(ctx.clone(), move |url: String, callback: String, hidden: bool| -> String {
            spawn_auth_window(&s_auth, &tx_auth, url, callback, hidden)
        })?,
    )?;

    let s_online = shared.clone();
    let tx_online = tx_weak.clone();
    g.set(
        "__hostWhenOnline",
        Function::new(ctx.clone(), move || {
            let tx_w = tx_online.clone();
            let wake_fn = s_online.wake.clone();
            let rt = s_online.rt_handle.clone();
            rt.spawn(async move {
                tokio::time::sleep(Duration::from_millis(250)).await;
                if let Some(arc) = tx_w.upgrade()
                    && let Some(sender) = arc.lock().unwrap().clone()
                {
                    let _ = sender.send(VmJob::Emit {
                        event: "online".into(),
                        arg_json: "{}".into(),
                        timeout: Duration::from_secs(30),
                    });
                    (wake_fn)();
                }
            });
        })?,
    )?;

    let s_race = shared.clone();
    let c_race = current_control.clone();
    g.set(
        "__hostRace",
        Function::new(ctx.clone(), move |hook: String, query_json: String, lanes_json: String| -> String {
            if !has_race {
                return String::new();
            }
            let lanes: Vec<String> = serde_json::from_str(&lanes_json).unwrap_or_default();
            let parent_ctrl = c_race.lock().unwrap().clone();
            run_source_lanes(&s_race, &hook, &query_json, &lanes, parent_ctrl).unwrap_or_default()
        })?,
    )?;

    let s_ui = shared.clone();
    g.set(
        "__hostUiRefresh",
        Function::new(ctx.clone(), move || {
            (s_ui.wake)();
        })?,
    )?;

    let s_page = shared.clone();
    g.set(
        "__hostPagePost",
        Function::new(ctx.clone(), move |payload_json: String| {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&payload_json)
                && let Some(msg) = v["message"].as_str().filter(|m| !m.trim().is_empty())
            {
                s_page.push_log(msg);
            }
        })?,
    )?;

    g.set(
        "__hostHash",
        Function::new(ctx.clone(), |alg: String, input: String| -> String {
            match alg.as_str() {
                "md5" => format!("{:x}", Md5::digest(input.as_bytes())),
                "sha1" => format!("{:x}", Sha1::digest(input.as_bytes())),
                "sha256" => format!("{:x}", Sha256::digest(input.as_bytes())),
                _ => String::new(),
            }
        })?,
    )?;

    g.set(
        "__hostHmacSha256",
        Function::new(ctx.clone(), |key: String, msg: String| -> String {
            type HmacSha256 = Hmac<Sha256>;
            let Ok(mut mac) = HmacSha256::new_from_slice(key.as_bytes()) else {
                return String::new();
            };
            mac.update(msg.as_bytes());
            let bytes = mac.finalize().into_bytes();
            bytes.iter().map(|b| format!("{b:02x}")).collect()
        })?,
    )?;

    g.set(
        "__hostBase64Encode",
        Function::new(ctx.clone(), |s: String| -> String {
            base64::engine::general_purpose::STANDARD.encode(s.as_bytes())
        })?,
    )?;

    g.set(
        "__hostBase64Decode",
        Function::new(ctx.clone(), |s: String| -> String {
            decode_b64_tolerant(&s)
                .map(|b| String::from_utf8_lossy(&b).into_owned())
                .unwrap_or_default()
        })?,
    )?;

    g.set(
        "__hostBase64EncodeRaw",
        Function::new(ctx.clone(), |s: String| -> String {
            let raw: Vec<u8> = s.chars().map(|c| c as u8).collect();
            base64::engine::general_purpose::STANDARD.encode(raw)
        })?,
    )?;

    g.set(
        "__hostBase64DecodeRaw",
        Function::new(ctx.clone(), |s: String| -> String {
            decode_b64_tolerant(&s)
                .map(|b| b.into_iter().map(char::from).collect())
                .unwrap_or_default()
        })?,
    )?;

    let s_sleep = shared.clone();
    let c_sleep = current_control.clone();
    g.set(
        "__hostSleep",
        Function::new(ctx.clone(), move |ms: f64| {
            let clamped = ms.clamp(0.0, 10_000.0) as u64;
            if clamped > 0 {
                if let Some(ctrl) = c_sleep.lock().unwrap().clone() {
                    s_sleep.rt_handle.block_on(async {
                        tokio::select! {
                            biased;
                            _ = ctrl.cancelled() => {}
                            _ = tokio::time::sleep(Duration::from_millis(clamped)) => {}
                        }
                    });
                } else {
                    std::thread::sleep(Duration::from_millis(clamped));
                }
            }
        })?,
    )?;

    Ok(())
}

/// Global lock ensuring only one extension opens a WebView2 verification popup at a time.
static GLOBAL_AUTH_OPEN: AtomicBool = AtomicBool::new(false);

/// Detects notices indicating an extension source needs verification / sign-in.
pub fn is_auth_required_notice(msg: &str) -> bool {
    let low = msg.to_ascii_lowercase();
    low.contains("nuova verifica")
        || low.contains("verifica")
        || low.contains("impossibile aprire la verifica")
        || low.contains("verify")
        || low.contains("verification")
        || low.contains("sign in")
        || low.contains("sign-in")
        || low.contains("connect mornye")
        || low.contains("re-authenticate")
}

/// Detects repetitive background extension notices (verification, WebView, rate-limit, network)
/// that should never interrupt music listening with toast popups outside Extensions settings.
pub fn is_noisy_auth_or_net_notice(msg: &str) -> bool {
    if is_auth_required_notice(msg) {
        return true;
    }
    let low = msg.to_ascii_lowercase();
    low.contains("webview")
        || low.contains("controlla rete")
        || low.contains("rate limit")
        || low.contains("rate-limit")
        || low.contains("http 429")
        || low.contains("http 403")
        || low.contains("http 401")
        || low.contains("session")
        || low.contains("sorgente")
}

fn emit_auth_error(tx_weak: &Weak<Mutex<Option<Sender<VmJob>>>>, auth_id: &str, err: &str) {
    if let Some(arc) = tx_weak.upgrade()
        && let Some(sender) = arc.lock().unwrap().clone()
    {
        let _ = sender.send(VmJob::Emit {
            event: "auth".into(),
            arg_json: serde_json::json!({ "id": auth_id, "error": err }).to_string(),
            timeout: Duration::from_secs(10),
        });
    }
}

fn spawn_auth_window(
    shared: &Arc<ExtShared>,
    tx_weak: &Weak<Mutex<Option<Sender<VmJob>>>>,
    url: String,
    callback: String,
    hidden: bool,
) -> String {
    let seq = shared.auth_seq.fetch_add(1, Ordering::Relaxed) + 1;
    let auth_id = format!("auth-{seq}");

    // Never interrupt playback or startup with unsolicited interactive verification windows.
    if !hidden && !shared.user_interactive.load(Ordering::Relaxed) {
        {
            let mut st = shared.auth_state.lock().unwrap();
            if st.needs_auth.is_none() {
                st.needs_auth = Some("Verification required in Extensions settings".into());
            }
        }
        shared.push_log("Deferred background verification popup so playback is not interrupted");
        emit_auth_error(tx_weak, &auth_id, "deferred");
        (shared.wake)();
        return auth_id;
    }

    if GLOBAL_AUTH_OPEN
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        shared.push_log("Another verification window is already open; skipping concurrent popup");
        emit_auth_error(tx_weak, &auth_id, "busy");
        return auth_id;
    }

    {
        let mut st = shared.auth_state.lock().unwrap();
        if st.in_flight {
            GLOBAL_AUTH_OPEN.store(false, Ordering::Release);
            shared.push_log("Authentication window is already open");
            return auth_id;
        }
        st.in_flight = true;
        st.active_url = Some(url.clone());
        st.last_error = None;
    }
    shared.push_log(&format!("Opening verification popup ({})", if hidden { "auto" } else { "interactive" }));
    (shared.wake)();

    let shared_bg = shared.clone();
    let tx_bg = tx_weak.clone();
    let id_bg = auth_id.clone();
    if std::thread::Builder::new()
        .name(format!("ext-auth-{}", shared.id))
        .spawn(move || {
            struct GlobalAuthRelease;
            impl Drop for GlobalAuthRelease {
                fn drop(&mut self) {
                    GLOBAL_AUTH_OPEN.store(false, Ordering::Release);
                }
            }
            let _release = GlobalAuthRelease;
            let outcome = crate::ext_auth::obtain(
                shared_bg.webview_profile.clone(),
                &url,
                &callback,
                hidden,
                &format!("{} — Verification", shared_bg.name),
            );
            let event_json = match outcome {
                Ok(crate::ext_auth::AuthOutcome::Callback(cb_url)) => {
                    let mut st = shared_bg.auth_state.lock().unwrap();
                    st.in_flight = false;
                    st.active_url = None;
                    st.needs_auth = None;
                    st.last_error = None;
                    drop(st);
                    (shared_bg.on_auth_verified)(&shared_bg.id);
                    shared_bg.push_log("Verification callback captured automatically");
                    serde_json::json!({ "id": id_bg, "url": cb_url }).to_string()
                }
                Ok(crate::ext_auth::AuthOutcome::Cancelled) => {
                    let mut st = shared_bg.auth_state.lock().unwrap();
                    st.in_flight = false;
                    st.active_url = None;
                    st.last_error = Some("cancelled".into());
                    drop(st);
                    shared_bg.push_log("Verification window closed before completion");
                    serde_json::json!({ "id": id_bg, "error": "cancelled" }).to_string()
                }
                Err(e) => {
                    let msg = format!("{e:#}");
                    let mut st = shared_bg.auth_state.lock().unwrap();
                    st.in_flight = false;
                    st.active_url = None;
                    st.last_error = Some(msg.clone());
                    drop(st);
                    shared_bg.push_log(&format!("Verification error: {msg}"));
                    serde_json::json!({ "id": id_bg, "error": msg }).to_string()
                }
            };
            if let Some(arc) = tx_bg.upgrade()
                && let Some(sender) = arc.lock().unwrap().clone()
            {
                let _ = sender.send(VmJob::Emit {
                    event: "auth".into(),
                    arg_json: event_json,
                    timeout: Duration::from_secs(25),
                });
            }
            (shared_bg.wake)();
        })
        .is_err()
    {
        GLOBAL_AUTH_OPEN.store(false, Ordering::Release);
        let mut st = shared.auth_state.lock().unwrap();
        st.in_flight = false;
        st.active_url = None;
    }

    auth_id
}

fn run_source_lanes(
    shared: &Arc<ExtShared>,
    hook: &str,
    query_json: &str,
    lanes: &[String],
    parent_ctrl: Option<Arc<JobControl>>,
) -> Option<String> {
    if lanes.is_empty() {
        return None;
    }
    let query_val: serde_json::Value = serde_json::from_str(query_json).unwrap_or(serde_json::Value::Object(Default::default()));
    let budget_ms = query_val
        .get("_sourceBudgetMs")
        .and_then(|v| v.as_u64())
        .filter(|&v| v > 0)
        .map(|v| Duration::from_millis(v.min(25_000)))
        .unwrap_or(RACE_LANE_TIMEOUT);

    let (tx, rx) = unbounded::<Option<String>>();
    let deadline = Instant::now() + budget_ms;
    let total = lanes.len();
    let ahead = parent_ctrl.as_ref().is_some_and(|p| p.ahead);
    let race_group = JobControl::new(0, hook.to_owned(), ahead, deadline, parent_ctrl);

    for lane in lanes {
        let mut lane_query = query_val.clone();
        if let Some(obj) = lane_query.as_object_mut() {
            obj.insert("source".into(), serde_json::Value::String(lane.clone()));
        }
        let payload = serde_json::to_string(&lane_query).unwrap_or_else(|_| "{}".into());
        let s = shared.clone();
        let h = hook.to_owned();
        let tx = tx.clone();
        let group_ctrl = race_group.clone();
        let _ = std::thread::Builder::new()
            .name(format!("race-{lane}"))
            .spawn(move || {
                let dummy_weak = Weak::new();
                let lane_slot = Arc::new(Mutex::new(Some(group_ctrl.clone())));
                let res = boot_context(&s, &dummy_weak, &lane_slot, false, false)
                    .and_then(|(rt, ctx)| call_hook(&rt, &ctx, &h, &payload, &group_ctrl));
                let _ = tx.send(res.ok().flatten());
            });
    }
    drop(tx);

    let recv_next = |rx: &Receiver<Option<String>>| -> Option<Option<String>> {
        loop {
            if race_group.is_cancelled() {
                return None;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return None;
            }
            match rx.recv_timeout(left.min(Duration::from_millis(50))) {
                Ok(v) => return Some(v),
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => return None,
            }
        }
    };

    if hook == "download-source" {
        let mut merged = Vec::new();
        for _ in 0..total {
            let Some(item) = recv_next(&rx) else { break };
            if let Some(json_str) = item
                && let Ok(v) = serde_json::from_str::<serde_json::Value>(&json_str)
            {
                if let Some(arr) = v.as_array() {
                    merged.extend(arr.iter().cloned());
                } else if v.is_object() {
                    merged.push(v);
                }
            }
        }
        race_group.cancel();
        serde_json::to_string(&merged).ok()
    } else {
        for _ in 0..total {
            let Some(item) = recv_next(&rx) else { break };
            if let Some(json_str) = item {
                let is_hit = serde_json::from_str::<serde_json::Value>(&json_str)
                    .ok()
                    .is_some_and(|v| v.is_object() && (v.get("url").is_some() || v.get("manifest").is_some()));
                if is_hit {
                    race_group.cancel();
                    return Some(json_str);
                }
            }
        }
        race_group.cancel();
        None
    }
}

#[derive(serde::Deserialize)]
struct HttpReqInput {
    url: String,
    #[serde(default)]
    method: Option<String>,
    #[serde(default)]
    headers: Option<HashMap<String, serde_json::Value>>,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    timeout: Option<u64>,
    #[serde(default, rename = "timeoutMs")]
    timeout_ms: Option<u64>,
}

#[derive(Clone, serde::Serialize)]
struct HttpReplyOut {
    status: u16,
    ok: bool,
    headers: HashMap<String, String>,
    body: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

impl HttpReplyOut {
    fn cancelled() -> Self {
        Self {
            status: 0,
            ok: false,
            headers: HashMap::new(),
            body: String::new(),
            error: Some("aborted".into()),
        }
    }
}

async fn execute_http_cancelable(
    http: &reqwest::Client,
    input: HttpReqInput,
    ctrl: Option<&JobControl>,
) -> HttpReplyOut {
    if let Some(ctrl) = ctrl {
        if ctrl.is_cancelled() {
            return HttpReplyOut::cancelled();
        }
        tokio::select! {
            biased;
            _ = ctrl.cancelled() => HttpReplyOut::cancelled(),
            reply = execute_http(http, input, Some(ctrl)) => reply,
        }
    } else {
        execute_http(http, input, None).await
    }
}

async fn execute_http_all_cancelable(
    http: &reqwest::Client,
    reqs: Vec<HttpReqInput>,
    ctrl: Option<&JobControl>,
) -> Vec<HttpReplyOut> {
    let count = reqs.len();
    if let Some(ctrl) = ctrl {
        if ctrl.is_cancelled() {
            return vec![HttpReplyOut::cancelled(); count];
        }
        tokio::select! {
            biased;
            _ = ctrl.cancelled() => vec![HttpReplyOut::cancelled(); count],
            replies = execute_http_all(http, reqs) => replies,
        }
    } else {
        execute_http_all(http, reqs).await
    }
}

async fn execute_http_all(http: &reqwest::Client, reqs: Vec<HttpReqInput>) -> Vec<HttpReplyOut> {
    let mut set = tokio::task::JoinSet::new();
    for (idx, req) in reqs.into_iter().enumerate() {
        let client = http.clone();
        set.spawn(async move { (idx, execute_http(&client, req, None).await) });
    }
    let mut indexed = Vec::new();
    while let Some(res) = set.join_next().await {
        if let Ok(pair) = res {
            indexed.push(pair);
        }
    }
    indexed.sort_by_key(|(idx, _)| *idx);
    indexed.into_iter().map(|(_, r)| r).collect()
}

async fn execute_http(http: &reqwest::Client, input: HttpReqInput, ctrl: Option<&JobControl>) -> HttpReplyOut {
    let Ok(parsed) = reqwest::Url::parse(&input.url) else {
        return HttpReplyOut {
            status: 0,
            ok: false,
            headers: HashMap::new(),
            body: String::new(),
            error: Some("invalid url".into()),
        };
    };
    if !matches!(parsed.scheme(), "http" | "https") {
        return HttpReplyOut {
            status: 0,
            ok: false,
            headers: HashMap::new(),
            body: String::new(),
            error: Some("unsupported scheme".into()),
        };
    }

    let method = input
        .method
        .as_deref()
        .unwrap_or("GET")
        .trim()
        .to_ascii_uppercase();
    let req_method = method.parse::<reqwest::Method>().unwrap_or(reqwest::Method::GET);
    let is_gateway_dl = req_method == reqwest::Method::POST && parsed.path().contains("/dl/");
    let is_zarz_dl = is_gateway_dl
        && parsed
            .host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("api.zarz.moe"));

    // Serialize concurrent `/dl/` gateway calls across extensions so hedged lookup
    // doesn't trigger `429 V2_BUSY` on api.zarz.moe for the same track.
    let _zarz_permit = if is_zarz_dl {
        Some(zarz_dl_gate().acquire().await.ok())
    } else {
        None
    };

    let mut timeout_ms = input
        .timeout_ms
        .or(input.timeout)
        .unwrap_or(DEFAULT_HTTP_TIMEOUT_MS)
        .clamp(400, MAX_HTTP_TIMEOUT_MS);
    if is_gateway_dl {
        // Hi-Res FLAC generation on `/dl/tid` & `/dl/qbz` routinely takes 7-11s;
        // enforce a 12s minimum floor (capped by remaining job budget) so connect+read
        // splitting inside JS doesn't abort the request right before it finishes.
        timeout_ms = timeout_ms.max(12_000).min(MAX_HTTP_TIMEOUT_MS);
        if let Some(c) = ctrl {
            let rem = c.deadline.saturating_duration_since(Instant::now()).as_millis() as u64;
            if rem < 400 {
                return HttpReplyOut::cancelled();
            }
            timeout_ms = timeout_ms.min(rem);
        }
    }

    // Always pull the live proxy-aware client (respects VPN/proxy resets made after startup).
    let active_http = crate::proxy::http();
    let can_retry = matches!(req_method, reqwest::Method::GET | reqwest::Method::HEAD);
    let headers_map = input.headers;
    let body_opt = input.body;

    let build_req = |client: &reqwest::Client, force_close: bool| {
        let mut req = client
            .request(req_method.clone(), parsed.clone())
            .timeout(Duration::from_millis(timeout_ms));
        let mut has_ua = false;
        if let Some(headers) = &headers_map {
            for (k, v) in headers {
                let val = match v {
                    serde_json::Value::String(s) => s.clone(),
                    serde_json::Value::Number(n) => n.to_string(),
                    serde_json::Value::Bool(b) => b.to_string(),
                    _ => continue,
                };
                if k.eq_ignore_ascii_case("user-agent") {
                    has_ua = true;
                }
                if force_close && k.eq_ignore_ascii_case("connection") {
                    continue;
                }
                if let (Ok(hn), Ok(hv)) = (
                    reqwest::header::HeaderName::from_bytes(k.as_bytes()),
                    reqwest::header::HeaderValue::from_str(&val),
                ) {
                    req = req.header(hn, hv);
                }
            }
        }
        if !has_ua {
            req = req.header(
                reqwest::header::USER_AGENT,
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36",
            );
        }
        if force_close {
            req = req.header(reqwest::header::CONNECTION, "close");
        }
        if let Some(body) = &body_opt {
            req = req.body(body.clone());
        }
        req
    };

    let _ = http;
    let mut result = build_req(&active_http, false).send().await;
    if result.is_err() && can_retry {
        // Retry once with a fresh connection to recover from stale pooled sockets or VPN/network switches.
        tokio::time::sleep(Duration::from_millis(150)).await;
        let fresh_http = crate::proxy::http();
        result = build_req(&fresh_http, true).send().await;
    }

    match result {
        Ok(resp) => {
            let status = resp.status().as_u16();
            let ok = resp.status().is_success();
            let mut headers = HashMap::new();
            for (k, v) in resp.headers() {
                if let Ok(s) = v.to_str() {
                    headers.insert(k.as_str().to_ascii_lowercase(), s.to_owned());
                }
            }
            let body = match resp.bytes().await {
                Ok(b) => String::from_utf8_lossy(&b).into_owned(),
                Err(e) => {
                    return HttpReplyOut {
                        status,
                        ok: false,
                        headers,
                        body: String::new(),
                        error: Some(format!("{:#}", anyhow::Error::new(e))),
                    };
                }
            };
            HttpReplyOut {
                status,
                ok,
                headers,
                body,
                error: None,
            }
        }
        Err(e) => HttpReplyOut {
            status: 0,
            ok: false,
            headers: HashMap::new(),
            body: String::new(),
            error: Some(format!("{:#}", anyhow::Error::new(e))),
        },
    }
}

fn decode_b64_tolerant(input: &str) -> Option<Vec<u8>> {
    let cleaned: String = input.chars().filter(|c| !c.is_whitespace()).collect();
    if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(&cleaned) {
        return Some(bytes);
    }
    let normalized = cleaned.replace('-', "+").replace('_', "/");
    base64::engine::general_purpose::STANDARD_NO_PAD
        .decode(normalized.trim_end_matches('='))
        .ok()
}

fn now_hms() -> String {
    let secs = crate::unix_secs() % 86400;
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    let s = secs % 60;
    format!("{h:02}:{m:02}:{s:02}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn foreground_dispatch_aborts_pending_ahead_job_immediately() {
        let dir = std::env::temp_dir().join(format!(
            "ytm-rt-cancel-{}-{}",
            std::process::id(),
            crate::unix_secs()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let catalog = Arc::new(crate::catalog::Client::new(reqwest::Client::new(), &dir));
        let shared = Arc::new(ExtShared {
            id: "test.cancel".into(),
            name: "Cancel Test".into(),
            version: "1.0.0".into(),
            script: Arc::new(
                r#"
                myspoti.provide("audio.source", function (track) {
                    if (track && track.ahead) {
                        __hostSleep(8000);
                        return null;
                    }
                    return {
                        provider: "CancelMirror",
                        codec: "flac",
                        lossless: true,
                        url: "https://example.com/" + track.id + ".flac"
                    };
                });
                "#
                .into(),
            ),
            storage_path: dir.join("storage.json"),
            webview_profile: dir.join("webview"),
            storage: Arc::new(Mutex::new(serde_json::Map::new())),
            settings: Arc::new(RwLock::new(HashMap::new())),
            status_text: Arc::new(RwLock::new(String::new())),
            auth_state: Arc::new(Mutex::new(AuthUiState::default())),
            auth_seq: AtomicU64::new(0),
            user_interactive: AtomicBool::new(false),
            logs: Mutex::new(VecDeque::new()),
            global_logs: Arc::new(Mutex::new(VecDeque::new())),
            rt_handle: rt.handle().clone(),
            http: reqwest::Client::new(),
            catalog,
            wake: Arc::new(|| {}),
            notify_cb: Arc::new(|_, _| {}),
            save_settings_cb: Arc::new(|| {}),
            on_auth_verified: Arc::new(|_| {}),
        });
        let worker = ExtWorker::new(shared);
        worker.start();

        rt.block_on(async {
            let bg_worker = worker.clone();
            let bg = tokio::spawn(async move {
                bg_worker
                    .dispatch_with_options(
                        "audio-source",
                        r#"{"id":"bg","ahead":true}"#.into(),
                        Duration::from_secs(10),
                        true,
                    )
                    .await
            });
            tokio::time::sleep(Duration::from_millis(80)).await;

            let started = Instant::now();
            let fg = worker
                .dispatch_with_options(
                    "audio-source",
                    r#"{"id":"fg","ahead":false}"#.into(),
                    Duration::from_secs(4),
                    false,
                )
                .await
                .unwrap();
            let elapsed = started.elapsed();
            assert!(
                elapsed < Duration::from_secs(2),
                "foreground dispatch waited too long ({elapsed:?}) for cancelled ahead job"
            );
            let fg_json: serde_json::Value = serde_json::from_str(fg.as_deref().unwrap()).unwrap();
            assert_eq!(fg_json["url"], "https://example.com/fg.flac");

            let _ = bg.await;
        });

        worker.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }
}

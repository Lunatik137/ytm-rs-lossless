//! Built-in WebView2 authentication and verification window for MySpoti extensions.
//!
//! Runs in a child process (`ytm-rs --ext-auth <profile-dir> <lang>`) because `tao` and
//! `winit` cannot share an event loop in the same process. Extensions invoke this via
//! `myspoti.auth.open({ url, callback, hidden })`, enabling interactive Cloudflare Turnstile
//! verification and custom-scheme OAuth callback capture (e.g. `spotiflac://...`) without
//! opening an external browser or requiring manual link copy-paste.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use tao::event::{Event, StartCause, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::platform::run_return::EventLoopExtRunReturn;
use tao::window::WindowBuilder;
use wry::{PageLoadEvent, WebContext, WebViewBuilder};

pub const FLAG: &str = "--ext-auth";

const ENV_URL: &str = "YTM_EXT_AUTH_URL";
const ENV_CALLBACK: &str = "YTM_EXT_AUTH_CALLBACK";
const ENV_HIDDEN: &str = "YTM_EXT_AUTH_HIDDEN";
const ENV_TITLE: &str = "YTM_EXT_AUTH_TITLE";

/// When `hidden` is requested, reveal the window if Turnstile requests interaction or if
/// nothing has completed automatically after this delay so the user can interact directly.
const SHOW_AFTER: Duration = Duration::from_secs(4);
const GIVE_UP_AFTER: Duration = Duration::from_secs(180);

const VISIBLE_SIZE: tao::dpi::LogicalSize<f64> = tao::dpi::LogicalSize::new(500.0, 680.0);
const HIDDEN_SIZE: tao::dpi::LogicalSize<f64> = tao::dpi::LogicalSize::new(420.0, 540.0);

const BRIDGE: &str = r#"
(function () {
  if (window.__ytmExtAuthInstalled) return;
  window.__ytmExtAuthInstalled = true;

  function notify(type, extra) {
    try {
      window.ipc.postMessage(JSON.stringify(Object.assign({ type: type }, extra || {})));
    } catch (_) {}
  }

  window.ytmExtAuthInteractive = function () {
    notify('interactive');
  };

  window.addEventListener('message', function (e) {
    if (e && e.data && typeof e.data.type === 'string') {
      if (e.data.type === 'turnstile-interactive') notify('interactive');
    }
  });

  function hookTurnstile() {
    document.querySelectorAll('.cf-turnstile').forEach(function (el) {
      if (!el.getAttribute('data-before-interactive-callback')) {
        el.setAttribute('data-before-interactive-callback', 'ytmExtAuthInteractive');
      }
      notify('interactive');
    });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', hookTurnstile);
  } else {
    hookTurnstile();
  }
})();
"#;

#[derive(Debug)]
enum AuthEvent {
    Callback(String),
    Navigate(String),
    Loaded,
    Interactive,
}

#[derive(Debug, PartialEq, Eq)]
pub enum AuthOutcome {
    Callback(String),
    Cancelled,
}

/// Spawns `--ext-auth` in a child process and returns the captured callback URL (or `Cancelled`).
#[allow(dead_code)]
pub fn obtain(
    profile_dir: PathBuf,
    url: &str,
    callback: &str,
    hidden: bool,
    title: &str,
) -> anyhow::Result<AuthOutcome> {
    let parsed = url::Url::parse(url).map_err(|e| anyhow::anyhow!("invalid auth URL: {e}"))?;
    anyhow::ensure!(
        matches!(parsed.scheme(), "http" | "https"),
        "unsupported auth URL scheme: {}",
        parsed.scheme()
    );
    let _ = std::fs::create_dir_all(&profile_dir);
    let exe = std::env::current_exe()?;
    let mut cmd = std::process::Command::new(exe);
    crate::proxy::pass_to(&mut cmd);
    crate::login::webkit_env(&mut cmd);
    cmd.env(ENV_URL, url)
        .env(ENV_CALLBACK, callback)
        .env(ENV_HIDDEN, if hidden { "1" } else { "0" })
        .env(ENV_TITLE, title);
    let out = cmd
        .arg(FLAG)
        .arg(&profile_dir)
        .arg(crate::i18n::current())
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()?;

    let text = String::from_utf8_lossy(&out.stdout);
    let line = text.lines().last().unwrap_or_default().trim();
    if let Some(cb) = line.strip_prefix("callback ") {
        Ok(AuthOutcome::Callback(cb.to_owned()))
    } else if line == "cancelled" {
        Ok(AuthOutcome::Cancelled)
    } else if let Some(err) = line.strip_prefix("failed ") {
        anyhow::bail!("extension auth failed: {err}");
    } else {
        anyhow::bail!("extension auth window exited ({})", out.status);
    }
}

/// Entry point inside the `--ext-auth` child process.
pub fn child_main(profile_dir: PathBuf) {
    let url = std::env::var(ENV_URL).unwrap_or_default();
    let callback = std::env::var(ENV_CALLBACK).unwrap_or_default();
    let hidden = std::env::var(ENV_HIDDEN).is_ok_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
    let title = std::env::var(ENV_TITLE).unwrap_or_else(|_| crate::tr!("ext-auth-window-title").to_owned());
    if url.trim().is_empty() {
        println!("failed missing auth url");
        return;
    }
    match run(profile_dir, &url, &callback, hidden, &title) {
        Ok(AuthOutcome::Callback(cb)) => println!("callback {cb}"),
        Ok(AuthOutcome::Cancelled) => println!("cancelled"),
        Err(e) => println!("failed {e:#}"),
    }
}

/// Checks whether a browser navigation `url` matches an extension's `callback` prefix.
pub fn matches_callback(url: &str, callback: &str) -> bool {
    let url_trimmed = url.trim();
    let cb_trimmed = callback.trim();
    if url_trimmed.is_empty() || cb_trimmed.is_empty() {
        return false;
    }
    // Tolerate case normalization on custom schemes/hosts and optional trailing slash before `?`.
    let norm = |s: &str| {
        if let Some((scheme, rest)) = s.split_once("://") {
            let head = rest.split_once(['/', '?', '#']).map_or(rest, |(h, _)| h);
            let tail = rest.strip_prefix(head).unwrap_or("");
            let norm_tail = tail.trim_start_matches('/');
            format!("{}://{}/{}", scheme.to_ascii_lowercase(), head.to_ascii_lowercase(), norm_tail)
        } else {
            s.to_owned()
        }
    };
    let u_norm = norm(url_trimmed);
    let cb_norm = norm(cb_trimmed);
    if cb_norm.ends_with('/') && u_norm.starts_with(&cb_norm) {
        return true;
    }
    u_norm.starts_with(&cb_norm)
        && u_norm[cb_norm.len()..]
            .chars()
            .next()
            .is_none_or(|ch| matches!(ch, '/' | '?' | '#' | '&'))
}

fn run(
    profile_dir: PathBuf,
    url: &str,
    callback: &str,
    hidden: bool,
    title: &str,
) -> anyhow::Result<AuthOutcome> {
    let size = if hidden { HIDDEN_SIZE } else { VISIBLE_SIZE };
    let mut event_loop = EventLoopBuilder::<AuthEvent>::with_user_event().build();
    #[cfg(target_os = "macos")]
    if hidden {
        use tao::platform::macos::{ActivationPolicy, EventLoopExtMacOS};
        event_loop.set_activation_policy(ActivationPolicy::Accessory);
        event_loop.set_activate_ignoring_other_apps(false);
    }

    let window = WindowBuilder::new()
        .with_title(title)
        .with_inner_size(size)
        .with_visible(!hidden)
        .build(&event_loop)?;

    if let Some(monitor) = window.current_monitor().or_else(|| window.primary_monitor()) {
        let m_pos = monitor.position();
        let m_size = monitor.size();
        let w_size = window.outer_size();
        let x = m_pos.x + (m_size.width as i32 - w_size.width as i32) / 2;
        let y = m_pos.y + (m_size.height as i32 - w_size.height as i32) / 2;
        window.set_outer_position(tao::dpi::PhysicalPosition::new(x, y));
    }

    let cb_nav = callback.to_owned();
    let cb_win = callback.to_owned();
    let cb_load = callback.to_owned();

    let proxy_nav = event_loop.create_proxy();
    let proxy_win = event_loop.create_proxy();
    let proxy_load = event_loop.create_proxy();
    let proxy_ipc = event_loop.create_proxy();

    #[cfg(target_os = "macos")]
    let store = crate::login::store_id(&profile_dir);
    let mut context = WebContext::new(Some(profile_dir));
    let builder = WebViewBuilder::new_with_web_context(&mut context);
    #[cfg(target_os = "macos")]
    let builder = {
        use wry::WebViewBuilderExtDarwin;
        builder.with_data_store_identifier(store)
    };
    let webview = crate::login::build_in(
        crate::proxy::webview(builder, false)
            .with_initialization_script(BRIDGE)
            .with_ipc_handler(move |msg| {
                let body = msg.body();
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(body)
                    && v["type"].as_str() == Some("interactive")
                {
                    let _ = proxy_ipc.send_event(AuthEvent::Interactive);
                }
            })
            .with_navigation_handler(move |nav_url| {
                if matches_callback(&nav_url, &cb_nav) {
                    let _ = proxy_nav.send_event(AuthEvent::Callback(nav_url));
                    return false;
                }
                true
            })
            .with_new_window_req_handler(move |new_url, _| {
                if matches_callback(&new_url, &cb_win) {
                    let _ = proxy_win.send_event(AuthEvent::Callback(new_url));
                } else {
                    let _ = proxy_win.send_event(AuthEvent::Navigate(new_url));
                }
                wry::NewWindowResponse::Deny
            })
            .with_on_page_load_handler(move |ev, page_url| {
                if matches_callback(&page_url, &cb_load) {
                    let _ = proxy_load.send_event(AuthEvent::Callback(page_url));
                    return;
                }
                if matches!(ev, PageLoadEvent::Finished) {
                    let _ = proxy_load.send_event(AuthEvent::Loaded);
                }
            })
            .with_url(url),
        &window,
    )?;

    let started = Instant::now();
    let mut loaded_at: Option<Instant> = None;
    let mut outcome = Ok(AuthOutcome::Cancelled);

    event_loop.run_return(|event, _, flow| {
        *flow = ControlFlow::WaitUntil(Instant::now() + Duration::from_millis(350));
        match event {
            Event::UserEvent(AuthEvent::Callback(cb_url)) => {
                outcome = Ok(AuthOutcome::Callback(cb_url));
                *flow = ControlFlow::Exit;
            }
            Event::UserEvent(AuthEvent::Navigate(next_url)) => {
                let _ = webview.load_url(&next_url);
            }
            Event::UserEvent(AuthEvent::Loaded) => {
                loaded_at.get_or_insert_with(Instant::now);
            }
            Event::UserEvent(AuthEvent::Interactive) => {
                reveal_window(&window);
            }
            Event::NewEvents(StartCause::ResumeTimeReached { .. }) => {
                if started.elapsed() > GIVE_UP_AFTER {
                    outcome = Err(anyhow::anyhow!("timed out waiting for authentication"));
                    *flow = ControlFlow::Exit;
                } else if hidden && loaded_at.is_some_and(|t| t.elapsed() >= SHOW_AFTER) {
                    reveal_window(&window);
                }
            }
            Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => {
                *flow = ControlFlow::Exit;
            }
            _ => {}
        }
    });

    drop(webview);
    outcome
}

fn reveal_window(window: &tao::window::Window) {
    if !window.is_visible() {
        window.set_focusable(false);
        window.set_visible(true);
        window.set_always_on_top(true);
        window.set_focusable(true);
    }
}

#[cfg(test)]
mod tests {
    use super::matches_callback;

    #[test]
    fn custom_scheme_callbacks_match_with_or_without_query_and_slash() {
        assert!(matches_callback(
            "spotiflac://session-grant?token=abc123",
            "spotiflac://session-grant"
        ));
        assert!(matches_callback(
            "spotiflac://session-grant/?token=abc123",
            "spotiflac://session-grant"
        ));
        assert!(matches_callback(
            "SpotiFLAC://Session-Grant?code=xyz",
            "spotiflac://session-grant"
        ));
        assert!(matches_callback(
            "http://127.0.0.1:41234/callback?code=1",
            "http://127.0.0.1:41234/callback"
        ));
        assert!(!matches_callback(
            "https://example.com/login",
            "spotiflac://session-grant"
        ));
        assert!(!matches_callback(
            "spotiflac://session-grant-evil?x=1",
            "spotiflac://session-grant"
        ));
    }
}

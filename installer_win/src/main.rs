#![windows_subsystem = "windows"]

use std::ffi::OsStr;
use std::io::Cursor;
use std::os::windows::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result};
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS, COLOR_WINDOW, CreateFontW, CreateSolidBrush, DEFAULT_CHARSET, DEFAULT_PITCH,
    DeleteObject, FF_SWISS, FW_BOLD, FW_NORMAL, GetSysColor, HBRUSH, HFONT, OUT_DEFAULT_PRECIS, SetBkMode, TRANSPARENT,
};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree, IPersistFile,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Registry::{
    HKEY_CURRENT_USER, REG_DWORD, REG_SZ, RRF_RT_REG_SZ, RegDeleteTreeW, RegGetValueW, RegSetKeyValueW,
};
use windows::Win32::UI::Controls::{
    ICC_PROGRESS_CLASS, ICC_STANDARD_CLASSES, INITCOMMONCONTROLSEX, InitCommonControlsEx, PBM_SETPOS, PBM_SETRANGE32,
    PBS_SMOOTH, PROGRESS_CLASSW,
};
use windows::Win32::UI::HiDpi::{AdjustWindowRectExForDpi, GetDpiForSystem, GetDpiForWindow};
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
use windows::Win32::UI::Shell::{
    FOLDERID_Desktop, FOLDERID_Programs, IShellLinkW, KF_FLAG_DEFAULT, SHCNE_ASSOCCHANGED, SHCNF_IDLIST,
    SHChangeNotify, SHGetKnownFolderPath, ShellLink,
};
use windows::Win32::UI::WindowsAndMessaging::{
    BM_GETCHECK, BM_SETCHECK, BS_AUTOCHECKBOX, BS_DEFPUSHBUTTON, BS_PUSHBUTTON, CS_HREDRAW, CS_VREDRAW,
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, ES_AUTOHSCROLL,
    GetMessageW, GetWindowTextLengthW, GetWindowTextW, IDC_ARROW, IDYES, IsDialogMessageW, LoadCursorW, LoadIconW,
    MB_ICONERROR, MB_ICONINFORMATION, MB_ICONQUESTION, MB_OK, MB_YESNO, MSG, MessageBoxW, PostMessageW, PostQuitMessage,
    RegisterClassExW, SPI_GETWORKAREA, SW_SHOW, SendMessageW, SetWindowTextW, ShowWindow,
    SystemParametersInfoW, TranslateMessage, WINDOW_EX_STYLE, WM_APP, WM_CLOSE, WM_COMMAND, WM_CREATE,
    WM_CTLCOLORSTATIC, WM_DESTROY, WM_SETFONT, WNDCLASSEXW, WS_BORDER, WS_CAPTION, WS_CHILD, WS_MINIMIZEBOX,
    WS_OVERLAPPED, WS_SYSMENU, WS_TABSTOP, WS_VISIBLE,
};
use windows::core::{GUID, HSTRING, Interface, PCWSTR, w};

#[cfg(has_payload_zip)]
static PAYLOAD_ZIP: &[u8] = include_bytes!("../payload.zip");
#[cfg(not(has_payload_zip))]
static PAYLOAD_ZIP: &[u8] = &[];

const APP_DISPLAY_NAME: &str = "Spotube";
const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
const UNINSTALL_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Uninstall\ytm-rs-exp";
const PROTOCOL_KEY: &str = r"Software\Classes\ytm-rs";
const SHORTCUT_NAME: &str = "Spotube.lnk";
const LEGACY_SHORTCUT_NAME: &str = "ytm-rs (Lossless).lnk";

const ID_PATH_EDIT: isize = 101;
const ID_BROWSE_BTN: isize = 102;
const ID_CHK_DESKTOP: isize = 103;
const ID_CHK_EXTENSIONS: isize = 104;
const ID_CHK_LAUNCH: isize = 105;
const ID_PROGRESS: isize = 106;
const ID_STATUS_LBL: isize = 107;
const ID_INSTALL_BTN: isize = 108;
const ID_CANCEL_BTN: isize = 109;

const WM_APP_PROGRESS: u32 = WM_APP + 1;
const WM_APP_DONE: u32 = WM_APP + 2;

#[derive(Clone, Debug, PartialEq, Eq)]
struct SetupArgs {
    uninstall: bool,
    silent: bool,
    dir: Option<PathBuf>,
    log: Option<PathBuf>,
    desktop: bool,
    extensions: bool,
    launch: bool,
}

impl Default for SetupArgs {
    fn default() -> Self {
        Self {
            uninstall: false,
            silent: false,
            dir: None,
            log: None,
            desktop: true,
            extensions: true,
            launch: true,
        }
    }
}

fn strip_prefix_ignore_ascii_case<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    if s.len() >= prefix.len() && s[..prefix.len()].eq_ignore_ascii_case(prefix) {
        Some(&s[prefix.len()..])
    } else {
        None
    }
}

fn parse_args<I: IntoIterator<Item = String>>(args: I) -> SetupArgs {
    let mut cfg = SetupArgs::default();
    for raw in args {
        let lower = raw.to_ascii_lowercase();
        if matches!(lower.as_str(), "--uninstall" | "/uninstall") {
            cfg.uninstall = true;
        } else if matches!(
            lower.as_str(),
            "--silent" | "/s" | "/silent" | "/verysilent" | "/suppressmsgboxes" | "/norestart"
        ) {
            cfg.silent = true;
        } else if matches!(lower.as_str(), "--no-desktop" | "/nodesktop") {
            cfg.desktop = false;
        } else if matches!(lower.as_str(), "--no-ext" | "/noext") {
            cfg.extensions = false;
        } else if matches!(lower.as_str(), "--no-launch" | "/nolaunch") {
            cfg.launch = false;
        } else if matches!(lower.as_str(), "/currentuser" | "/allusers") {
            // Accepted for backward compatibility with older updater callers.
        } else if let Some(val) = strip_prefix_ignore_ascii_case(&raw, "--dir=")
            .or_else(|| strip_prefix_ignore_ascii_case(&raw, "/d="))
            .or_else(|| strip_prefix_ignore_ascii_case(&raw, "/dir="))
        {
            let trimmed = val.trim_matches('"').trim();
            if !trimmed.is_empty() {
                cfg.dir = Some(PathBuf::from(trimmed));
            }
        } else if let Some(val) = strip_prefix_ignore_ascii_case(&raw, "--log=")
            .or_else(|| strip_prefix_ignore_ascii_case(&raw, "/log="))
        {
            let trimmed = val.trim_matches('"').trim();
            if !trimmed.is_empty() {
                cfg.log = Some(PathBuf::from(trimmed));
            }
        }
    }
    cfg
}

struct Strings {
    vi: bool,
}

impl Strings {
    fn detect() -> Self {
        let vi = sys_locale::get_locale()
            .unwrap_or_default()
            .to_ascii_lowercase()
            .starts_with("vi");
        Self { vi }
    }

    fn title(&self) -> &'static str {
        if self.vi {
            concat!("Cài đặt Spotube ", env!("CARGO_PKG_VERSION"))
        } else {
            concat!("Spotube ", env!("CARGO_PKG_VERSION"), " Setup")
        }
    }

    fn heading(&self) -> &'static str {
        concat!("Spotube (v", env!("CARGO_PKG_VERSION"), ")")
    }

    fn subtitle(&self) -> &'static str {
        if self.vi {
            "Trình phát nhạc YouTube Music & Spotify hỗ trợ nguồn FLAC Lossless."
        } else {
            "Native YouTube Music & Spotify client with Lossless FLAC extensions."
        }
    }

    fn dir_label(&self) -> &'static str {
        if self.vi { "Thư mục cài đặt:" } else { "Install location:" }
    }

    fn browse(&self) -> &'static str {
        if self.vi { "Chọn..." } else { "Browse..." }
    }

    fn opt_desktop(&self) -> &'static str {
        if self.vi { "Tạo biểu tượng trên màn hình Desktop" } else { "Create Desktop shortcut" }
    }

    fn opt_ext(&self) -> &'static str {
        if self.vi {
            "Cài sẵn các tiện ích Lossless (không ghi đè cấu hình cũ)"
        } else {
            "Install bundled Lossless extensions (keeps existing data)"
        }
    }

    fn opt_launch(&self) -> &'static str {
        if self.vi { "Mở ứng dụng ngay sau khi cài đặt" } else { "Launch Spotube when setup completes" }
    }

    fn ready(&self) -> &'static str {
        if self.vi { "Sẵn sàng cài đặt." } else { "Ready to install." }
    }

    fn btn_install(&self) -> &'static str {
        if self.vi { "Cài đặt" } else { "Install" }
    }

    fn btn_installing(&self) -> &'static str {
        if self.vi { "Đang cài..." } else { "Installing..." }
    }

    fn btn_finish(&self) -> &'static str {
        if self.vi { "Hoàn tất" } else { "Finish" }
    }

    fn btn_cancel(&self) -> &'static str {
        if self.vi { "Hủy" } else { "Cancel" }
    }

    fn done_status(&self) -> &'static str {
        if self.vi {
            "Cài đặt thành công! Bạn có thể đóng trình cài đặt."
        } else {
            "Installation completed successfully!"
        }
    }

    fn confirm_uninstall(&self, dir: &Path) -> String {
        if self.vi {
            format!(
                "Bạn có chắc muốn gỡ cài đặt Spotube khỏi:\n{}\n\n(Dữ liệu cá nhân, đăng nhập và playlist trong AppData sẽ được giữ nguyên.)",
                dir.display()
            )
        } else {
            format!(
                "Uninstall Spotube from:\n{}\n\n(Your AppData settings and logins will be preserved.)",
                dir.display()
            )
        }
    }

    fn uninstall_done(&self) -> &'static str {
        if self.vi { "Đã gỡ cài đặt Spotube thành công!" } else { "Spotube has been uninstalled." }
    }
}

fn default_install_dir() -> PathBuf {
    if let Some(base) = directories::BaseDirs::new() {
        return base.data_local_dir().join("ytm-rs-exp");
    }
    PathBuf::from(r"C:\ytm-rs-exp")
}

fn app_extensions_dir() -> Option<PathBuf> {
    directories::ProjectDirs::from("", "", "ytm-rs").map(|p| p.data_dir().join("extensions"))
}

fn safe_rel_path(name: &str) -> Option<PathBuf> {
    let normalized = name.replace('\\', "/");
    let mut out = PathBuf::new();
    for comp in Path::new(&normalized).components() {
        match comp {
            Component::Normal(seg) => out.push(seg),
            Component::CurDir => {}
            _ => return None,
        }
    }
    if out.as_os_str().is_empty() { None } else { Some(out) }
}

fn write_payload_file(dest: &Path, source: &mut impl std::io::Read) -> Result<()> {
    let name = dest.file_name().context("payload file without a name")?.to_string_lossy();
    let pending = dest.with_file_name(format!(".{name}.spotube-pending-{}", std::process::id()));
    let previous = dest.with_file_name(format!(".{name}.spotube-previous"));
    let result = (|| -> Result<()> {
        let mut out = std::fs::OpenOptions::new().create_new(true).write(true).open(&pending)?;
        std::io::copy(source, &mut out)?;
        drop(out);

        let had_previous = dest.exists();
        if had_previous {
            if previous.exists() {
                std::fs::remove_file(&previous)?;
            }
            // Legacy updater helpers load these DLLs from the installation folder.
            // The mapped files can be renamed even while Windows prevents writes.
            std::fs::rename(dest, &previous)?;
        }
        if let Err(err) = std::fs::rename(&pending, dest) {
            if had_previous {
                std::fs::rename(&previous, dest).with_context(|| {
                    format!("restore {} from {} after replacing it failed: {err}", dest.display(), previous.display())
                })?;
            }
            return Err(err.into());
        }
        if had_previous {
            let _ = std::fs::remove_file(&previous);
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&pending);
    }
    result.with_context(|| format!("replace {}", dest.display()))
}

fn install_all(
    install_dir: &Path,
    desktop: bool,
    install_exts: bool,
    mut on_progress: impl FnMut(u32, String),
) -> Result<()> {
    on_progress(5, "Preparing target directory...".into());
    std::fs::create_dir_all(install_dir).with_context(|| format!("create {}", install_dir.display()))?;

    // If an older ytm-rs.exe inside install_dir is running, try to stop it before overwriting binaries.
    if install_dir.join("ytm-rs.exe").exists() {
        let _ = std::process::Command::new("taskkill")
            .args(["/IM", "ytm-rs.exe", "/F"])
            .output();
    }

    if PAYLOAD_ZIP.is_empty() {
        anyhow::bail!("installer payload.zip is missing; build using scripts/package-win.ps1");
    }
    let cursor = Cursor::new(PAYLOAD_ZIP);
    let mut archive = zip::ZipArchive::new(cursor).context("open embedded payload")?;
    let total = archive.len().max(1);
    let ext_dest_root = if install_exts { app_extensions_dir() } else { None };
    if let Some(dir) = &ext_dest_root {
        let _ = std::fs::create_dir_all(dir);
    }

    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        let raw_name = entry.name()?.replace('\\', "/");
        let Some(rel) = safe_rel_path(&raw_name) else {
            continue;
        };
        let pct = 10 + ((i + 1) * 75 / total) as u32;

        if let Some(ext_rel) = rel.strip_prefix("starter_extensions").ok() {
            if let Some(root) = &ext_dest_root
                && !ext_rel.as_os_str().is_empty()
            {
                let dest = root.join(ext_rel);
                if entry.is_dir() {
                    let _ = std::fs::create_dir_all(&dest);
                } else {
                    if let Some(p) = dest.parent() {
                        let _ = std::fs::create_dir_all(p);
                    }
                    // Update starter extension scripts/manifests while preserving user storage & custom files.
                    let is_code_file = matches!(
                        dest.file_name().and_then(|n| n.to_str()),
                        Some("main.js" | "manifest.json")
                    );
                    if !dest.exists() || is_code_file {
                        let mut out = std::fs::File::create(&dest)?;
                        std::io::copy(&mut entry, &mut out)?;
                    }
                }
            }
            on_progress(pct, format!("Extensions: {}", ext_rel.display()));
            continue;
        }

        let dest = install_dir.join(&rel);
        if entry.is_dir() {
            std::fs::create_dir_all(&dest)?;
        } else {
            if let Some(p) = dest.parent() {
                std::fs::create_dir_all(p)?;
            }
            write_payload_file(&dest, &mut entry)?;
        }
        on_progress(pct, format!("{}", rel.display()));
    }

    on_progress(88, "Installing uninstaller...".into());
    if let Ok(self_exe) = std::env::current_exe() {
        let uninst = install_dir.join("uninstall.exe");
        if self_exe != uninst {
            let _ = std::fs::copy(&self_exe, &uninst);
        }
    }

    on_progress(92, "Creating shortcuts...".into());
    let exe_path = install_dir.join("ytm-rs.exe");
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
    }
    if let Some(programs) = known_folder(&FOLDERID_Programs) {
        let _ = std::fs::remove_file(programs.join(LEGACY_SHORTCUT_NAME));
        let lnk = programs.join(SHORTCUT_NAME);
        let _ = create_shortcut(&lnk, &exe_path, install_dir);
    }
    if desktop
        && let Some(desk) = known_folder(&FOLDERID_Desktop)
    {
        let _ = std::fs::remove_file(desk.join(LEGACY_SHORTCUT_NAME));
        let lnk = desk.join(SHORTCUT_NAME);
        let _ = create_shortcut(&lnk, &exe_path, install_dir);
    }

    on_progress(96, "Registering URL protocol & Uninstall entry...".into());
    register_protocol(&exe_path)?;
    register_uninstall(install_dir, &exe_path)?;

    unsafe {
        SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, None, None);
    }
    on_progress(100, "Done".into());
    Ok(())
}

fn run_uninstall(args: &SetupArgs, s: &Strings) -> Result<()> {
    let dir = args
        .dir
        .clone()
        .or_else(read_registered_install_dir)
        .or_else(|| std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)))
        .unwrap_or_else(default_install_dir);

    if !args.silent {
        let msg = HSTRING::from(s.confirm_uninstall(&dir));
        let title = HSTRING::from(s.title());
        let ans = unsafe { MessageBoxW(None, &msg, &title, MB_YESNO | MB_ICONQUESTION) };
        if ans != IDYES {
            return Ok(());
        }
    }

    let _ = std::process::Command::new("taskkill")
        .args(["/IM", "ytm-rs.exe", "/F"])
        .output();

    if let Some(programs) = known_folder(&FOLDERID_Programs) {
        let _ = std::fs::remove_file(programs.join(SHORTCUT_NAME));
        let _ = std::fs::remove_file(programs.join(LEGACY_SHORTCUT_NAME));
    }
    if let Some(desk) = known_folder(&FOLDERID_Desktop) {
        let _ = std::fs::remove_file(desk.join(SHORTCUT_NAME));
        let _ = std::fs::remove_file(desk.join(LEGACY_SHORTCUT_NAME));
    }
    unsafe {
        let _ = RegDeleteTreeW(HKEY_CURRENT_USER, &HSTRING::from(PROTOCOL_KEY));
        let _ = RegDeleteTreeW(HKEY_CURRENT_USER, &HSTRING::from(UNINSTALL_KEY));
        SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, None, None);
    }

    let self_exe = std::env::current_exe().ok();
    if dir.exists() {
        if let Ok(rd) = std::fs::read_dir(&dir) {
            for ent in rd.flatten() {
                let p = ent.path();
                if self_exe.as_ref().is_some_and(|me| same_path(me, &p)) {
                    continue;
                }
                if p.is_dir() {
                    let _ = std::fs::remove_dir_all(&p);
                } else {
                    let _ = std::fs::remove_file(&p);
                }
            }
        }
    }

    if !args.silent {
        let msg = HSTRING::from(s.uninstall_done());
        let title = HSTRING::from(s.title());
        unsafe {
            MessageBoxW(None, &msg, &title, MB_OK | MB_ICONINFORMATION);
        }
    }

    if dir.exists() {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let clean = dir.to_string_lossy();
        let clean = clean.strip_prefix(r"\\?\").unwrap_or(&clean);
        let raw = format!(
            "/C for /L %i in (1,1,15) do @(rmdir /s /q \"{clean}\" >nul 2>&1 & if not exist \"{clean}\" exit /b 0 & ping -n 2 127.0.0.1 >nul)"
        );
        let _ = std::process::Command::new("cmd.exe")
            .current_dir(std::env::temp_dir())
            .creation_flags(CREATE_NO_WINDOW)
            .raw_arg(raw)
            .spawn();
    }
    Ok(())
}

fn same_path(a: &Path, b: &Path) -> bool {
    let ca = std::fs::canonicalize(a).unwrap_or_else(|_| a.to_owned());
    let cb = std::fs::canonicalize(b).unwrap_or_else(|_| b.to_owned());
    ca.to_string_lossy().eq_ignore_ascii_case(&cb.to_string_lossy())
}

fn known_folder(id: &GUID) -> Option<PathBuf> {
    unsafe {
        let p = SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, None).ok()?;
        let path = PathBuf::from(p.to_string().ok()?);
        CoTaskMemFree(Some(p.0 as *const _));
        Some(path)
    }
}

fn create_shortcut(lnk: &Path, target: &Path, work_dir: &Path) -> Result<()> {
    if let Some(parent) = lnk.parent() {
        std::fs::create_dir_all(parent)?;
    }
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        link.SetPath(&HSTRING::from(target.as_os_str()))?;
        link.SetWorkingDirectory(&HSTRING::from(work_dir.as_os_str()))?;
        link.SetIconLocation(&HSTRING::from(target.as_os_str()), 0)?;
        link.SetDescription(&HSTRING::from(APP_DISPLAY_NAME))?;
        link.cast::<IPersistFile>()?
            .Save(&HSTRING::from(lnk.as_os_str()), true)?;
    }
    Ok(())
}

fn reg_set_sz(key: &str, name: &str, value: &str) -> windows::core::Result<()> {
    let data: Vec<u16> = value.encode_utf16().chain(Some(0)).collect();
    let name_h = HSTRING::from(name);
    unsafe {
        RegSetKeyValueW(
            HKEY_CURRENT_USER,
            &HSTRING::from(key),
            if name_h.is_empty() {
                PCWSTR::null()
            } else {
                PCWSTR(name_h.as_ptr())
            },
            REG_SZ.0,
            Some(data.as_ptr().cast()),
            (data.len() * 2) as u32,
        )
    }
    .ok()
}

fn reg_set_dword(key: &str, name: &str, val: u32) -> windows::core::Result<()> {
    unsafe {
        RegSetKeyValueW(
            HKEY_CURRENT_USER,
            &HSTRING::from(key),
            &HSTRING::from(name),
            REG_DWORD.0,
            Some((&val as *const u32).cast()),
            4,
        )
    }
    .ok()
}

fn register_protocol(exe: &Path) -> Result<()> {
    let exe_str = exe.to_string_lossy();
    reg_set_sz(PROTOCOL_KEY, "", "URL:ytm-rs Protocol")?;
    reg_set_sz(PROTOCOL_KEY, "URL Protocol", "")?;
    reg_set_sz(&format!(r"{PROTOCOL_KEY}\DefaultIcon"), "", &format!("\"{exe_str}\",0"))?;
    reg_set_sz(&format!(r"{PROTOCOL_KEY}\shell\open\command"), "", &format!("\"{exe_str}\" \"%1\""))?;
    Ok(())
}

fn register_uninstall(install_dir: &Path, exe: &Path) -> Result<()> {
    let uninst = install_dir.join("uninstall.exe");
    reg_set_sz(UNINSTALL_KEY, "DisplayName", APP_DISPLAY_NAME)?;
    reg_set_sz(UNINSTALL_KEY, "DisplayVersion", APP_VERSION)?;
    reg_set_sz(UNINSTALL_KEY, "Publisher", "Spotube")?;
    reg_set_sz(UNINSTALL_KEY, "DisplayIcon", &format!("\"{}\",0", exe.display()))?;
    reg_set_sz(UNINSTALL_KEY, "InstallLocation", &install_dir.to_string_lossy())?;
    reg_set_sz(UNINSTALL_KEY, "UninstallString", &format!("\"{}\" --uninstall", uninst.display()))?;
    reg_set_sz(UNINSTALL_KEY, "QuietUninstallString", &format!("\"{}\" --uninstall --silent", uninst.display()))?;
    reg_set_dword(UNINSTALL_KEY, "NoModify", 1)?;
    reg_set_dword(UNINSTALL_KEY, "NoRepair", 1)?;
    Ok(())
}

fn read_registered_install_dir() -> Option<PathBuf> {
    let mut buf = [0u16; 520];
    let mut size = (buf.len() * 2) as u32;
    let res = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            &HSTRING::from(UNINSTALL_KEY),
            w!("InstallLocation"),
            RRF_RT_REG_SZ,
            None,
            Some(buf.as_mut_ptr().cast()),
            Some(&mut size),
        )
    };
    if res.is_err() {
        return None;
    }
    let len = (size as usize / 2).saturating_sub(1);
    let s = String::from_utf16_lossy(&buf[..len]);
    (!s.trim().is_empty()).then(|| PathBuf::from(s))
}

struct UiState {
    strings: Strings,
    font_title: HFONT,
    font_body: HFONT,
    bg_brush: HBRUSH,
    h_edit: HWND,
    h_browse: HWND,
    h_desktop: HWND,
    h_ext: HWND,
    h_launch: HWND,
    h_prog: HWND,
    h_status: HWND,
    h_install: HWND,
    h_cancel: HWND,
    installing: bool,
    finished: bool,
    installed_dir: Option<PathBuf>,
    latest_status: Arc<Mutex<String>>,
    latest_error: Arc<Mutex<Option<String>>>,
}

fn to_wide(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(Some(0)).collect()
}

fn set_ctrl_text(hwnd: HWND, txt: &str) {
    let w = to_wide(txt);
    unsafe {
        let _ = SetWindowTextW(hwnd, PCWSTR(w.as_ptr()));
    }
}

fn get_ctrl_text(hwnd: HWND) -> String {
    unsafe {
        let len = GetWindowTextLengthW(hwnd);
        if len <= 0 {
            return String::new();
        }
        let mut buf = vec![0u16; (len + 1) as usize];
        let n = GetWindowTextW(hwnd, &mut buf);
        String::from_utf16_lossy(&buf[..n as usize])
    }
}

fn is_checked(hwnd: HWND) -> bool {
    unsafe { SendMessageW(hwnd, BM_GETCHECK, Some(WPARAM(0)), Some(LPARAM(0))).0 == 1 }
}

unsafe fn create_ctrl(
    parent: HWND,
    class: PCWSTR,
    text: &str,
    style: u32,
    ex_style: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    id: isize,
    font: HFONT,
) -> HWND {
    let t = to_wide(text);
    unsafe {
        let hwnd = CreateWindowExW(
            WINDOW_EX_STYLE(ex_style),
            class,
            PCWSTR(t.as_ptr()),
            windows::Win32::UI::WindowsAndMessaging::WINDOW_STYLE(style),
            x,
            y,
            w,
            h,
            Some(parent),
            Some(windows::Win32::UI::WindowsAndMessaging::HMENU(id as *mut _)),
            None,
            None,
        )
        .unwrap_or_default();
        if !hwnd.0.is_null() {
            let _ = SendMessageW(hwnd, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
        }
        hwnd
    }
}

unsafe extern "system" fn wnd_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    let state_ptr = unsafe {
        windows::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
            hwnd,
            windows::Win32::UI::WindowsAndMessaging::GWLP_USERDATA,
        ) as *mut UiState
    };

    match msg {
        WM_CREATE => {
            let icc = INITCOMMONCONTROLSEX {
                dwSize: std::mem::size_of::<INITCOMMONCONTROLSEX>() as u32,
                dwICC: ICC_PROGRESS_CLASS | ICC_STANDARD_CLASSES,
            };
            unsafe {
                let _ = InitCommonControlsEx(&icc);
            }

            let dpi = unsafe { GetDpiForWindow(hwnd) }.max(96) as i32;
            let sc = |v: i32| (v * dpi + 48) / 96;

            let font_title = unsafe {
                CreateFontW(
                    -sc(20), 0, 0, 0, FW_BOLD.0 as i32, 0, 0, 0, DEFAULT_CHARSET,
                    OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                    (DEFAULT_PITCH.0 | FF_SWISS.0) as u32, w!("Segoe UI"),
                )
            };
            let font_body = unsafe {
                CreateFontW(
                    -sc(14), 0, 0, 0, FW_NORMAL.0 as i32, 0, 0, 0, DEFAULT_CHARSET,
                    OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                    (DEFAULT_PITCH.0 | FF_SWISS.0) as u32, w!("Segoe UI"),
                )
            };
            let bg_brush = unsafe { CreateSolidBrush(windows::Win32::Foundation::COLORREF(GetSysColor(COLOR_WINDOW))) };
            let strings = Strings::detect();

            unsafe {
                let base_static = WS_CHILD.0 | WS_VISIBLE.0;
                let base_btn = WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0;

                create_ctrl(hwnd, w!("STATIC"), strings.heading(), base_static, 0, sc(24), sc(18), sc(480), sc(28), 0, font_title);
                create_ctrl(hwnd, w!("STATIC"), strings.subtitle(), base_static, 0, sc(24), sc(50), sc(480), sc(22), 0, font_body);
                create_ctrl(hwnd, w!("STATIC"), strings.dir_label(), base_static, 0, sc(24), sc(86), sc(480), sc(20), 0, font_body);

                let default_dir = default_install_dir().to_string_lossy().into_owned();
                let h_edit = create_ctrl(
                    hwnd,
                    w!("EDIT"),
                    &default_dir,
                    WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0 | WS_BORDER.0 | ES_AUTOHSCROLL as u32,
                    0,
                    sc(24), sc(110), sc(390), sc(26),
                    ID_PATH_EDIT, font_body,
                );
                let h_browse = create_ctrl(
                    hwnd, w!("BUTTON"), strings.browse(), base_btn | BS_PUSHBUTTON as u32, 0,
                    sc(422), sc(110), sc(86), sc(26), ID_BROWSE_BTN, font_body,
                );

                let chk = base_btn | BS_AUTOCHECKBOX as u32;
                let h_desktop = create_ctrl(hwnd, w!("BUTTON"), strings.opt_desktop(), chk, 0, sc(24), sc(150), sc(480), sc(22), ID_CHK_DESKTOP, font_body);
                let h_ext = create_ctrl(hwnd, w!("BUTTON"), strings.opt_ext(), chk, 0, sc(24), sc(178), sc(480), sc(22), ID_CHK_EXTENSIONS, font_body);
                let h_launch = create_ctrl(hwnd, w!("BUTTON"), strings.opt_launch(), chk, 0, sc(24), sc(206), sc(480), sc(22), ID_CHK_LAUNCH, font_body);
                let _ = SendMessageW(h_desktop, BM_SETCHECK, Some(WPARAM(1)), Some(LPARAM(0)));
                let _ = SendMessageW(h_ext, BM_SETCHECK, Some(WPARAM(1)), Some(LPARAM(0)));
                let _ = SendMessageW(h_launch, BM_SETCHECK, Some(WPARAM(1)), Some(LPARAM(0)));

                let h_prog = create_ctrl(
                    hwnd, PROGRESS_CLASSW, "", WS_CHILD.0 | WS_VISIBLE.0 | PBS_SMOOTH, 0,
                    sc(24), sc(246), sc(484), sc(18), ID_PROGRESS, font_body,
                );
                let _ = SendMessageW(h_prog, PBM_SETRANGE32, Some(WPARAM(0)), Some(LPARAM(100)));
                let h_status = create_ctrl(hwnd, w!("STATIC"), strings.ready(), base_static, 0, sc(24), sc(272), sc(484), sc(20), ID_STATUS_LBL, font_body);

                let h_install = create_ctrl(
                    hwnd, w!("BUTTON"), strings.btn_install(), base_btn | BS_DEFPUSHBUTTON as u32, 0,
                    sc(312), sc(312), sc(94), sc(30), ID_INSTALL_BTN, font_body,
                );
                let h_cancel = create_ctrl(
                    hwnd, w!("BUTTON"), strings.btn_cancel(), base_btn | BS_PUSHBUTTON as u32, 0,
                    sc(414), sc(312), sc(94), sc(30), ID_CANCEL_BTN, font_body,
                );

                let st = Box::new(UiState {
                    strings,
                    font_title,
                    font_body,
                    bg_brush,
                    h_edit,
                    h_browse,
                    h_desktop,
                    h_ext,
                    h_launch,
                    h_prog,
                    h_status,
                    h_install,
                    h_cancel,
                    installing: false,
                    finished: false,
                    installed_dir: None,
                    latest_status: Arc::new(Mutex::new(String::new())),
                    latest_error: Arc::new(Mutex::new(None)),
                });
                windows::Win32::UI::WindowsAndMessaging::SetWindowLongPtrW(
                    hwnd,
                    windows::Win32::UI::WindowsAndMessaging::GWLP_USERDATA,
                    Box::into_raw(st) as isize,
                );
            }
            LRESULT(0)
        }
        WM_CTLCOLORSTATIC => {
            if !state_ptr.is_null() {
                unsafe {
                    let hdc = windows::Win32::Graphics::Gdi::HDC(wparam.0 as *mut _);
                    SetBkMode(hdc, TRANSPARENT);
                    return LRESULT((*state_ptr).bg_brush.0 as isize);
                }
            }
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }
        WM_COMMAND => {
            let id = (wparam.0 & 0xFFFF) as isize;
            if state_ptr.is_null() {
                return unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) };
            }
            let st = unsafe { &mut *state_ptr };
            match id {
                ID_BROWSE_BTN if !st.installing && !st.finished => {
                    let cur = PathBuf::from(get_ctrl_text(st.h_edit));
                    let mut dlg = rfd::FileDialog::new();
                    if cur.exists() {
                        dlg = dlg.set_directory(&cur);
                    }
                    if let Some(chosen) = dlg.pick_folder() {
                        let target = if chosen.file_name().is_some_and(|n| n.eq_ignore_ascii_case("ytm-rs-exp")) {
                            chosen
                        } else {
                            chosen.join("ytm-rs-exp")
                        };
                        set_ctrl_text(st.h_edit, &target.to_string_lossy());
                    }
                }
                ID_INSTALL_BTN => {
                    if st.finished {
                        if is_checked(st.h_launch)
                            && let Some(dir) = &st.installed_dir
                        {
                            let _ = std::process::Command::new(dir.join("ytm-rs.exe")).spawn();
                        }
                        unsafe {
                            let _ = DestroyWindow(hwnd);
                        }
                        return LRESULT(0);
                    }
                    if st.installing {
                        return LRESULT(0);
                    }
                    let dir_str = get_ctrl_text(st.h_edit).trim().to_owned();
                    if dir_str.is_empty() {
                        return LRESULT(0);
                    }
                    let install_dir = PathBuf::from(dir_str);
                    let desktop = is_checked(st.h_desktop);
                    let exts = is_checked(st.h_ext);

                    st.installing = true;
                    st.installed_dir = Some(install_dir.clone());
                    set_ctrl_text(st.h_install, st.strings.btn_installing());
                    unsafe {
                        let _ = EnableWindow(st.h_edit, false);
                        let _ = EnableWindow(st.h_browse, false);
                        let _ = EnableWindow(st.h_desktop, false);
                        let _ = EnableWindow(st.h_ext, false);
                        let _ = EnableWindow(st.h_install, false);
                        let _ = EnableWindow(st.h_cancel, false);
                    }

                    let hwnd_val = hwnd.0 as usize;
                    let status_arc = st.latest_status.clone();
                    let err_arc = st.latest_error.clone();
                    std::thread::spawn(move || {
                        let h = HWND(hwnd_val as *mut _);
                        let res = install_all(&install_dir, desktop, exts, |pct, msg| {
                            *status_arc.lock().unwrap() = msg;
                            unsafe {
                                let _ = PostMessageW(Some(h), WM_APP_PROGRESS, WPARAM(pct as usize), LPARAM(0));
                            }
                        });
                        if let Err(e) = res {
                            *err_arc.lock().unwrap() = Some(format!("{e:#}"));
                            unsafe {
                                let _ = PostMessageW(Some(h), WM_APP_DONE, WPARAM(0), LPARAM(0));
                            }
                        } else {
                            unsafe {
                                let _ = PostMessageW(Some(h), WM_APP_DONE, WPARAM(1), LPARAM(0));
                            }
                        }
                    });
                }
                ID_CANCEL_BTN if !st.installing => unsafe {
                    let _ = DestroyWindow(hwnd);
                },
                _ => {}
            }
            LRESULT(0)
        }
        WM_APP_PROGRESS => {
            if !state_ptr.is_null() {
                let st = unsafe { &*state_ptr };
                unsafe {
                    let _ = SendMessageW(st.h_prog, PBM_SETPOS, Some(WPARAM(wparam.0)), Some(LPARAM(0)));
                }
                let txt = st.latest_status.lock().unwrap().clone();
                set_ctrl_text(st.h_status, &txt);
            }
            LRESULT(0)
        }
        WM_APP_DONE => {
            if !state_ptr.is_null() {
                let st = unsafe { &mut *state_ptr };
                st.installing = false;
                if wparam.0 == 1 {
                    st.finished = true;
                    unsafe {
                        let _ = SendMessageW(st.h_prog, PBM_SETPOS, Some(WPARAM(100)), Some(LPARAM(0)));
                        let _ = EnableWindow(st.h_install, true);
                    }
                    set_ctrl_text(st.h_status, st.strings.done_status());
                    set_ctrl_text(st.h_install, st.strings.btn_finish());
                } else {
                    let err = st.latest_error.lock().unwrap().take().unwrap_or_else(|| "Unknown error".into());
                    let msg = HSTRING::from(err.as_str());
                    let title = HSTRING::from(st.strings.title());
                    unsafe {
                        MessageBoxW(Some(hwnd), &msg, &title, MB_OK | MB_ICONERROR);
                        let _ = EnableWindow(st.h_edit, true);
                        let _ = EnableWindow(st.h_browse, true);
                        let _ = EnableWindow(st.h_desktop, true);
                        let _ = EnableWindow(st.h_ext, true);
                        let _ = EnableWindow(st.h_install, true);
                        let _ = EnableWindow(st.h_cancel, true);
                    }
                    set_ctrl_text(st.h_install, st.strings.btn_install());
                    set_ctrl_text(st.h_status, &err);
                }
            }
            LRESULT(0)
        }
        WM_CLOSE => {
            if !state_ptr.is_null() && unsafe { (*state_ptr).installing } {
                return LRESULT(0);
            }
            unsafe {
                let _ = DestroyWindow(hwnd);
            }
            LRESULT(0)
        }
        WM_DESTROY => {
            if !state_ptr.is_null() {
                let st = unsafe { Box::from_raw(state_ptr) };
                unsafe {
                    let _ = DeleteObject(st.font_title.into());
                    let _ = DeleteObject(st.font_body.into());
                    let _ = DeleteObject(st.bg_brush.into());
                }
            }
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

fn run_gui(s: Strings) -> Result<()> {
    let class_name = w!("YtmRsExpSetupWnd");
    let hinst: HINSTANCE = unsafe { GetModuleHandleW(None)? }.into();
    let wc = WNDCLASSEXW {
        cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
        style: CS_HREDRAW | CS_VREDRAW,
        lpfnWndProc: Some(wnd_proc),
        hInstance: hinst,
        hIcon: unsafe { LoadIconW(Some(hinst), windows::core::PCWSTR(1 as *const u16)) }.ok().unwrap_or_default(),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW)? },
        hbrBackground: windows::Win32::Graphics::Gdi::HBRUSH((COLOR_WINDOW.0 + 1) as *mut _),
        lpszClassName: class_name,
        ..Default::default()
    };
    unsafe { RegisterClassExW(&wc) };

    let mut work = RECT::default();
    unsafe {
        let _ = SystemParametersInfoW(SPI_GETWORKAREA, 0, Some(&mut work as *mut _ as *mut _), Default::default());
    }
    let dpi = unsafe { GetDpiForSystem() }.max(96);
    let style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;
    let mut rc = RECT {
        left: 0,
        top: 0,
        right: (532 * dpi as i32 + 48) / 96,
        bottom: (362 * dpi as i32 + 48) / 96,
    };
    unsafe {
        let _ = AdjustWindowRectExForDpi(&mut rc, style, false, WINDOW_EX_STYLE(0), dpi);
    }
    let w = rc.right - rc.left;
    let h = rc.bottom - rc.top;
    let x = work.left + ((work.right - work.left) - w) / 2;
    let y = work.top + ((work.bottom - work.top) - h) / 2;

    let title = HSTRING::from(s.title());
    let hwnd = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            class_name,
            &title,
            style,
            x,
            y,
            w,
            h,
            None,
            None,
            Some(hinst),
            None,
        )?
    };
    unsafe {
        let _ = ShowWindow(hwnd, SW_SHOW);
    }

    let mut msg = MSG::default();
    while unsafe { GetMessageW(&mut msg, None, 0, 0) }.as_bool() {
        if !unsafe { IsDialogMessageW(hwnd, &msg) }.as_bool() {
            unsafe {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }
    Ok(())
}

fn is_uninstall_binary_path(exe: &Path) -> bool {
    exe.file_stem().is_some_and(|s| s.eq_ignore_ascii_case("uninstall"))
}

fn main() {
    let mut args = parse_args(std::env::args().skip(1));
    if !args.uninstall
        && std::env::current_exe().ok().as_deref().is_some_and(is_uninstall_binary_path)
    {
        args.uninstall = true;
    }
    let strings = Strings::detect();

    if args.uninstall {
        if let Err(e) = run_uninstall(&args, &strings) && !args.silent {
            let msg = HSTRING::from(format!("{e:#}"));
            let title = HSTRING::from(strings.title());
            unsafe {
                MessageBoxW(None, &msg, &title, MB_OK | MB_ICONERROR);
            }
            std::process::exit(1);
        }
        return;
    }

    if args.silent {
        use std::io::Write;
        let dir = args.dir.unwrap_or_else(default_install_dir);
        let mut log_file = args.log.as_ref().and_then(|p| {
            if let Some(parent) = p.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            std::fs::File::create(p).ok()
        });
        let res = install_all(&dir, args.desktop, args.extensions, |pct, msg| {
            if let Some(f) = &mut log_file {
                let _ = writeln!(f, "[{pct}%] {msg}");
            }
        });
        if let Err(e) = res {
            if let Some(f) = &mut log_file {
                let _ = writeln!(f, "ERROR: {e:#}");
            }
            std::process::exit(1);
        }
        if args.launch {
            let _ = std::process::Command::new(dir.join("ytm-rs.exe")).spawn();
        }
        return;
    }

    if let Err(e) = run_gui(strings) {
        let msg = HSTRING::from(format!("{e:#}"));
        unsafe {
            MessageBoxW(None, &msg, w!("Setup Error"), MB_OK | MB_ICONERROR);
        }
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cli_flags_and_custom_dir() {
        let parsed = parse_args([
            "--silent".into(),
            "--no-desktop".into(),
            "--no-launch".into(),
            "--dir=\"D:\\Apps\\ytm-rs\"".into(),
            "--log=\"D:\\Logs\\install.log\"".into(),
        ]);
        assert!(parsed.silent);
        assert!(!parsed.desktop);
        assert!(parsed.extensions);
        assert!(!parsed.launch);
        assert_eq!(parsed.dir, Some(PathBuf::from(r"D:\Apps\ytm-rs")));
        assert_eq!(parsed.log, Some(PathBuf::from(r"D:\Logs\install.log")));

        let compat = parse_args([
            "/VERYSILENT".into(),
            "/SUPPRESSMSGBOXES".into(),
            "/NORESTART".into(),
            "/CURRENTUSER".into(),
            "/DIR=\"C:\\Users\\Test\\AppData\\Local\\ytm-rs-exp\"".into(),
            "/LOG=\"C:\\Users\\Test\\install.log\"".into(),
        ]);
        assert!(compat.silent);
        assert_eq!(
            compat.dir,
            Some(PathBuf::from(r"C:\Users\Test\AppData\Local\ytm-rs-exp"))
        );
        assert_eq!(compat.log, Some(PathBuf::from(r"C:\Users\Test\install.log")));
    }

    #[test]
    fn blocks_zip_slip_paths() {
        assert!(safe_rel_path("../evil.dll").is_none());
        assert!(safe_rel_path("C:\\Windows\\system32.dll").is_none());
        assert_eq!(safe_rel_path("starter_extensions/a/index.js"), Some(PathBuf::from("starter_extensions/a/index.js")));
    }

    #[test]
    fn detects_uninstall_exe_name() {
        assert!(is_uninstall_binary_path(Path::new(r"C:\Apps\ytm-rs-exp\uninstall.exe")));
        assert!(is_uninstall_binary_path(Path::new("Uninstall.EXE")));
        assert!(!is_uninstall_binary_path(Path::new("ytm-rs-exp-setup-0.4.2-win64.exe")));
    }

    #[test]
    fn upgrade_identity_and_version_stay_consistent() {
        assert_eq!(APP_VERSION, env!("CARGO_PKG_VERSION"));
        for vi in [true, false] {
            let strings = Strings { vi };
            assert!(strings.title().contains(APP_VERSION));
            assert!(strings.heading().contains(APP_VERSION));
        }
        assert_eq!(UNINSTALL_KEY, r"Software\Microsoft\Windows\CurrentVersion\Uninstall\ytm-rs-exp");
        assert_eq!(PROTOCOL_KEY, r"Software\Classes\ytm-rs");
        assert!(default_install_dir().ends_with("ytm-rs-exp"));
        if let Some(ext_dir) = app_extensions_dir() {
            assert!(ext_dir.ends_with("extensions"));
            assert!(ext_dir.to_string_lossy().contains("ytm-rs"));
        }
    }
}

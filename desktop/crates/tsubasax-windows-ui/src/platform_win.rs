use std::os::windows::process::CommandExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;

use tray_icon::menu::{
    CheckMenuItem, Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem, Submenu,
};
use tray_icon::{Icon, MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};
use tsubasax_ipc::Endpoint;
use winreg::RegKey;
use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WRITE};

use crate::model::{GROUP_DEFAULT, UiInboundMode, UiOutboundMode};
use crate::runtime::{RuntimeSnapshot, discover_sibling_binary};
use crate::storage::AppPaths;

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const RUN_SUBKEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_VALUE_NAME: &str = "TsubasaX";
const SERVICE_NAME: &str = "TsubasaXHelper";

const ID_TOGGLE_PROXY: &str = "tray.toggle_proxy";
const ID_INBOUND_SYS: &str = "tray.inbound.system_proxy";
const ID_INBOUND_TUN: &str = "tray.inbound.tun";
const ID_OUTBOUND_RULE: &str = "tray.outbound.rule";
const ID_OUTBOUND_GLOBAL: &str = "tray.outbound.global";
const ID_OUTBOUND_DIRECT: &str = "tray.outbound.direct";
const ID_REFRESH_SUBS: &str = "tray.refresh_subs";
const ID_REPAIR_NET: &str = "tray.repair_net";
const ID_SHOW_WINDOW: &str = "tray.show_window";
const ID_QUIT: &str = "tray.quit";
const PREFIX_SELECT_NODE: &str = "tray.select_node:";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HelperServiceState {
    NotInstalled,
    Stopped,
    Running,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrayAction {
    ShowWindow,
    ToggleProxy,
    SetInboundMode(UiInboundMode),
    SetOutboundMode(UiOutboundMode),
    SelectDefaultNode(String),
    RefreshSubscriptions,
    RepairNetwork,
    Quit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TrayVisualState {
    Disconnected,
    Connected,
    Error,
}

#[must_use]
pub(crate) fn system32_binary(rel_path: &str) -> PathBuf {
    let root =
        std::env::var_os("SystemRoot").map_or_else(|| PathBuf::from(r"C:\Windows"), PathBuf::from);
    root.join("System32").join(rel_path)
}

#[must_use]
pub fn service_state_dir() -> PathBuf {
    std::env::var_os("PROGRAMDATA")
        .map_or_else(|| PathBuf::from(r"C:\ProgramData"), PathBuf::from)
        .join("TsubasaX")
        .join("state")
}

#[must_use]
pub fn service_profiles_dir() -> PathBuf {
    std::env::var_os("PROGRAMDATA")
        .map_or_else(|| PathBuf::from(r"C:\ProgramData"), PathBuf::from)
        .join("TsubasaX")
        .join("profiles")
}

#[must_use]
pub fn is_launch_at_startup_enabled() -> bool {
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let Ok(run_key) = hkcu.open_subkey_with_flags(RUN_SUBKEY, KEY_READ) else {
        return false;
    };
    run_key
        .get_value::<String, _>(RUN_VALUE_NAME)
        .is_ok_and(|v| !v.trim().is_empty())
}

pub fn set_launch_at_startup(enabled: bool, silent: bool) -> Result<(), String> {
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let (run_key, _) = hkcu
        .create_subkey_with_flags(RUN_SUBKEY, KEY_WRITE)
        .map_err(|err| format!("无法打开 Windows 自启注册表项: {err}"))?;

    if !enabled {
        let _ = run_key.delete_value(RUN_VALUE_NAME);
        return Ok(());
    }

    let exe = std::env::current_exe().map_err(|err| format!("无法获取当前程序路径: {err}"))?;
    let value = if silent {
        format!("\"{}\" --minimized", exe.display())
    } else {
        format!("\"{}\"", exe.display())
    };
    run_key
        .set_value(RUN_VALUE_NAME, &value)
        .map_err(|err| format!("写入开机自启项失败: {err}"))?;
    Ok(())
}

/// Refreshes an existing `HKCU\...\Run\TsubasaX` auto-start entry to point to `app_exe`
/// while preserving any `--minimized` flag (no-op if auto-start was not enabled).
pub(crate) fn update_launch_at_startup_target(app_exe: &Path) -> Result<(), String> {
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let Ok(run_key) = hkcu.open_subkey_with_flags(RUN_SUBKEY, KEY_READ | KEY_WRITE) else {
        return Ok(());
    };
    let Ok(existing) = run_key.get_value::<String, _>(RUN_VALUE_NAME) else {
        return Ok(());
    };
    let trimmed = existing.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    let keep_minimized = trimmed.contains("--minimized");
    let updated = if keep_minimized {
        format!("\"{}\" --minimized", app_exe.display())
    } else {
        format!("\"{}\"", app_exe.display())
    };
    run_key
        .set_value(RUN_VALUE_NAME, &updated)
        .map_err(|err| format!("更新开机自启目标路径失败: {err}"))?;
    Ok(())
}

#[must_use]
pub fn query_helper_service_state() -> HelperServiceState {
    let sc_exe = system32_binary("sc.exe");
    let Ok(output) = Command::new(sc_exe)
        .args(["query", SERVICE_NAME])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
    else {
        return HelperServiceState::NotInstalled;
    };
    if !output.status.success() {
        return HelperServiceState::NotInstalled;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    if stdout.contains("RUNNING") {
        HelperServiceState::Running
    } else {
        HelperServiceState::Stopped
    }
}

/// Returns `true` only when `TsubasaXHelper` is completely `STOPPED` or not installed,
/// distinguishing `STOP_PENDING` / `START_PENDING` from a settled stopped state.
#[must_use]
pub(crate) fn is_helper_service_stopped_or_absent() -> bool {
    let sc_exe = system32_binary("sc.exe");
    let Ok(output) = Command::new(sc_exe)
        .args(["query", SERVICE_NAME])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
    else {
        return true;
    };
    if !output.status.success() {
        return true;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    stdout.contains("STOPPED")
}

#[must_use]
pub fn is_helper_service_running() -> bool {
    query_helper_service_state() == HelperServiceState::Running
}

/// Checks whether a binary path sits inside an administrator-controlled Program Files directory
/// so standard users cannot abuse `LocalSystem` service registration for local privilege escalation.
#[must_use]
pub(crate) fn is_in_admin_controlled_dir(path: &Path) -> bool {
    let canonical = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let norm = canonical.to_string_lossy().to_ascii_lowercase();
    let stripped = norm.strip_prefix(r"\\?\").unwrap_or(&norm);

    for env_var in ["ProgramFiles", "ProgramFiles(x86)"] {
        if let Ok(pf) = std::env::var(env_var) {
            let mut prefix = pf.trim_end_matches('\\').to_ascii_lowercase();
            prefix.push('\\');
            if stripped.starts_with(&prefix) {
                return true;
            }
        }
    }
    false
}

pub fn elevate_install_helper_service(endpoint: &Endpoint, paths: &AppPaths) -> Result<(), String> {
    if paths.portable {
        return Err(
            "便携版不支持注册 LocalSystem 特权服务（防止普通用户可写目录提权风险）。请使用安装版以启用 TUN，或继续在便携模式下使用系统代理。"
                .to_string(),
        );
    }

    let Some(helper_bin) = discover_sibling_binary("tsubasax-helper") else {
        return Err("未在程序目录中找到 tsubasax-helper.exe，无法注册系统服务".to_string());
    };
    if !is_in_admin_controlled_dir(&helper_bin) {
        return Err(format!(
            "拒绝从非受保护目录注册 LocalSystem 服务（{}）。请安装至 Program Files 后再启用 TUN。",
            helper_bin.display()
        ));
    }

    let state_dir = service_state_dir();
    let profiles_dir = service_profiles_dir();
    let mut args = vec![
        "--install-service".to_string(),
        "--endpoint".to_string(),
        endpoint.to_string(),
        "--state-dir".to_string(),
        state_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        state_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        profiles_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        paths.data_dir.to_string_lossy().into_owned(),
        "--ui-crash-policy".to_string(),
        "rollback:5".to_string(),
    ];
    if let Some(core_bin) = discover_sibling_binary("tsubasax-core") {
        if !is_in_admin_controlled_dir(&core_bin) {
            return Err(format!(
                "拒绝注册指向非受保护 tsubasax-core 二进制的服务（{}）",
                core_bin.display()
            ));
        }
        args.push("--core-binary".to_string());
        args.push(core_bin.to_string_lossy().into_owned());
    }
    run_elevated_process(&helper_bin, &args)
}

pub fn elevate_uninstall_helper_service() -> Result<(), String> {
    let helper_bin = discover_sibling_binary("tsubasax-helper");
    elevate_uninstall_helper_service_at(helper_bin.as_deref())
}

pub(crate) fn elevate_uninstall_helper_service_at(helper_bin: Option<&Path>) -> Result<(), String> {
    if let Some(bin) = helper_bin
        && bin.is_file()
    {
        return run_maybe_elevated_process(bin, &["--uninstall-service".to_string()]);
    }
    let sc_exe = system32_binary("sc.exe");
    let _ = run_maybe_elevated_process(&sc_exe, &["stop".to_string(), SERVICE_NAME.to_string()]);
    run_maybe_elevated_process(&sc_exe, &["delete".to_string(), SERVICE_NAME.to_string()])
}

#[must_use]
pub(crate) fn is_process_elevated() -> bool {
    RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey_with_flags(
            r"Software\Microsoft\Windows\CurrentVersion\Uninstall",
            KEY_WRITE,
        )
        .is_ok()
}

pub(crate) fn run_maybe_elevated_process(exe: &Path, args: &[String]) -> Result<(), String> {
    if is_process_elevated() {
        let output = Command::new(exe)
            .args(args)
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            .map_err(|err| format!("执行管理员操作失败 ({}): {err}", exe.display()))?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(format!(
                "管理员操作未完成（退出码 {:?}）{}",
                output.status.code(),
                if stderr.trim().is_empty() {
                    String::new()
                } else {
                    format!(": {}", stderr.trim())
                }
            ));
        }
        return Ok(());
    }
    run_elevated_process(exe, args)
}

pub(crate) fn spawn_elevated_process_detached(exe: &Path, args: &[String]) -> Result<(), String> {
    let ps_exe = system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
    let arg_line = build_win32_arg_line(args);
    let script = r"
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrEmpty($env:TSUBASAX_ELEVATE_ARG_LINE)) {
    $null = Start-Process -FilePath $env:TSUBASAX_ELEVATE_EXE -Verb RunAs -PassThru
} else {
    $null = Start-Process -FilePath $env:TSUBASAX_ELEVATE_EXE -ArgumentList $env:TSUBASAX_ELEVATE_ARG_LINE -Verb RunAs -PassThru
}
";
    let output = Command::new(ps_exe)
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-WindowStyle",
            "Hidden",
            "-Command",
            script,
        ])
        .env("TSUBASAX_ELEVATE_EXE", exe)
        .env("TSUBASAX_ELEVATE_ARG_LINE", arg_line)
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|err| format!("启动 UAC 提权流程失败: {err}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "管理员提权授权未通过（退出码 {:?}）{}",
            output.status.code(),
            if stderr.trim().is_empty() {
                String::new()
            } else {
                format!(": {}", stderr.trim())
            }
        ));
    }
    Ok(())
}

pub(crate) fn launch_de_elevated(app_exe: &Path) -> Result<(), String> {
    if is_process_elevated() {
        let root = std::env::var_os("SystemRoot")
            .map_or_else(|| PathBuf::from(r"C:\Windows"), PathBuf::from);
        let explorer = root.join("explorer.exe");
        if explorer.is_file() {
            return Command::new(explorer)
                .arg(app_exe)
                .spawn()
                .map(|_| ())
                .map_err(|err| {
                    format!(
                        "无法通过 Explorer 降权启动 TsubasaX ({}): {err}",
                        app_exe.display()
                    )
                });
        }
    }
    let mut cmd = Command::new(app_exe);
    if let Some(parent) = app_exe.parent() {
        cmd.current_dir(parent);
    }
    cmd.spawn()
        .map(|_| ())
        .map_err(|err| format!("无法启动 TsubasaX ({}): {err}", app_exe.display()))
}

/// Quotes a single Windows command-line argument according to Win32 `CommandLineToArgvW` rules.
#[must_use]
pub fn quote_win32_arg(arg: &str) -> String {
    if !arg.is_empty()
        && !arg
            .chars()
            .any(|c| matches!(c, ' ' | '\t' | '\n' | '\r' | '"'))
    {
        return arg.to_string();
    }
    let mut out = String::with_capacity(arg.len() + 2);
    out.push('"');
    let mut backslashes = 0_usize;
    for ch in arg.chars() {
        match ch {
            '\\' => backslashes += 1,
            '"' => {
                for _ in 0..=(backslashes * 2) {
                    out.push('\\');
                }
                out.push('"');
                backslashes = 0;
            }
            _ => {
                for _ in 0..backslashes {
                    out.push('\\');
                }
                out.push(ch);
                backslashes = 0;
            }
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push('\\');
    }
    out.push('"');
    out
}

#[must_use]
pub fn build_win32_arg_line(args: &[String]) -> String {
    args.iter()
        .map(|a| quote_win32_arg(a))
        .collect::<Vec<_>>()
        .join(" ")
}

/// Runs an executable with UAC elevation via `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`
/// passing the executable path and a single Win32-quoted argument line via environment variables.
pub(crate) fn run_elevated_process(exe: &Path, args: &[String]) -> Result<(), String> {
    let ps_exe = system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
    let arg_line = build_win32_arg_line(args);
    let script = r"
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrEmpty($env:TSUBASAX_ELEVATE_ARG_LINE)) {
    $proc = Start-Process -FilePath $env:TSUBASAX_ELEVATE_EXE -Verb RunAs -PassThru -Wait
} else {
    $proc = Start-Process -FilePath $env:TSUBASAX_ELEVATE_EXE -ArgumentList $env:TSUBASAX_ELEVATE_ARG_LINE -Verb RunAs -PassThru -Wait
}
exit $proc.ExitCode
";
    let output = Command::new(ps_exe)
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-WindowStyle",
            "Hidden",
            "-Command",
            script,
        ])
        .env("TSUBASAX_ELEVATE_EXE", exe)
        .env("TSUBASAX_ELEVATE_ARG_LINE", arg_line)
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|err| format!("启动 UAC 提权流程失败: {err}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "管理员提权操作未完成（退出码 {:?}）{}",
            output.status.code(),
            if stderr.trim().is_empty() {
                String::new()
            } else {
                format!(": {}", stderr.trim())
            }
        ));
    }
    Ok(())
}

pub struct WindowsTray {
    tray: TrayIcon,
    last_visual: TrayVisualState,
    last_menu_signature: String,
    last_tooltip: String,
}

impl WindowsTray {
    pub fn create(snap: &RuntimeSnapshot) -> Result<Self, String> {
        let visual = visual_state_from_snapshot(snap);
        let icon = build_tray_icon(visual)?;
        let sig = compute_menu_signature(snap);
        let menu = build_tray_menu(snap)?;
        let tooltip = build_tooltip(snap);
        let tray = TrayIconBuilder::new()
            .with_tooltip(&tooltip)
            .with_icon(icon)
            .with_menu(Box::new(menu))
            .with_menu_on_left_click(false)
            .build()
            .map_err(|err| format!("创建 Windows 系统托盘失败: {err}"))?;

        Ok(Self {
            tray,
            last_visual: visual,
            last_menu_signature: sig,
            last_tooltip: tooltip,
        })
    }

    pub fn sync(&mut self, snap: &RuntimeSnapshot) {
        let visual = visual_state_from_snapshot(snap);
        if visual != self.last_visual
            && let Ok(icon) = build_tray_icon(visual)
        {
            let _ = self.tray.set_icon(Some(icon));
            self.last_visual = visual;
        }

        let tooltip = build_tooltip(snap);
        if tooltip != self.last_tooltip {
            let _ = self.tray.set_tooltip(Some(&tooltip));
            self.last_tooltip = tooltip;
        }

        let sig = compute_menu_signature(snap);
        if sig != self.last_menu_signature
            && let Ok(menu) = build_tray_menu(snap)
        {
            self.tray.set_menu(Some(Box::new(menu)));
            self.last_menu_signature = sig;
        }
    }

    #[must_use]
    pub fn poll_actions() -> Vec<TrayAction> {
        let mut actions = Vec::new();
        while let Ok(evt) = TrayIconEvent::receiver().try_recv() {
            match evt {
                TrayIconEvent::Click {
                    button: MouseButton::Left,
                    button_state: MouseButtonState::Up,
                    ..
                }
                | TrayIconEvent::DoubleClick {
                    button: MouseButton::Left,
                    ..
                } => {
                    actions.push(TrayAction::ShowWindow);
                }
                _ => {}
            }
        }

        while let Ok(evt) = MenuEvent::receiver().try_recv() {
            let id = evt.id.0.as_str();
            let action = match id {
                ID_TOGGLE_PROXY => Some(TrayAction::ToggleProxy),
                ID_INBOUND_SYS => Some(TrayAction::SetInboundMode(UiInboundMode::SystemProxy)),
                ID_INBOUND_TUN => Some(TrayAction::SetInboundMode(UiInboundMode::Tun)),
                ID_OUTBOUND_RULE => Some(TrayAction::SetOutboundMode(UiOutboundMode::Rule)),
                ID_OUTBOUND_GLOBAL => Some(TrayAction::SetOutboundMode(UiOutboundMode::Global)),
                ID_OUTBOUND_DIRECT => Some(TrayAction::SetOutboundMode(UiOutboundMode::Direct)),
                ID_REFRESH_SUBS => Some(TrayAction::RefreshSubscriptions),
                ID_REPAIR_NET => Some(TrayAction::RepairNetwork),
                ID_SHOW_WINDOW => Some(TrayAction::ShowWindow),
                ID_QUIT => Some(TrayAction::Quit),
                other => other
                    .strip_prefix(PREFIX_SELECT_NODE)
                    .map(|name| TrayAction::SelectDefaultNode(name.to_string())),
            };
            if let Some(act) = action {
                actions.push(act);
            }
        }
        actions
    }
}

fn visual_state_from_snapshot(snap: &RuntimeSnapshot) -> TrayVisualState {
    if snap.proxy_running {
        TrayVisualState::Connected
    } else if matches!(
        snap.helper_state,
        crate::ipc_bridge::UiConnectionState::Error(_)
    ) {
        TrayVisualState::Error
    } else {
        TrayVisualState::Disconnected
    }
}

fn build_tooltip(snap: &RuntimeSnapshot) -> String {
    let state_text = if snap.proxy_running {
        "已连接"
    } else {
        "未连接"
    };
    let mode_text = match snap.config.settings.inbound_mode {
        UiInboundMode::SystemProxy => "系统代理",
        UiInboundMode::Tun => "TUN",
    };
    format!(
        "TsubasaX - {state_text} ({mode_text} / {})",
        snap.config.settings.outbound_mode.as_clash_mode()
    )
}

fn default_tray_members(snap: &RuntimeSnapshot) -> Vec<String> {
    snap.groups
        .iter()
        .find(|g| g.tag == GROUP_DEFAULT)
        .map_or_else(
            || {
                snap.config
                    .active_nodes()
                    .into_iter()
                    .map(|n| n.name.clone())
                    .collect()
            },
            |g| g.all.clone(),
        )
}

fn compute_menu_signature(snap: &RuntimeSnapshot) -> String {
    let current_now = snap.default_group_now();
    let mut sig_nodes = String::new();
    for member in default_tray_members(snap).into_iter().take(20) {
        let checked = member == current_now;
        sig_nodes.push_str(&member);
        sig_nodes.push(if checked { '*' } else { ',' });
    }
    format!(
        "{}|{:?}|{:?}|{current_now}|{sig_nodes}",
        snap.proxy_running, snap.config.settings.inbound_mode, snap.config.settings.outbound_mode
    )
}

#[allow(clippy::too_many_lines)]
fn build_tray_menu(snap: &RuntimeSnapshot) -> Result<Menu, String> {
    let menu = Menu::new();
    let status_label = if snap.proxy_running {
        format!("状态：已连接（{}）", snap.default_group_now())
    } else {
        "状态：未连接".to_string()
    };
    let toggle_label = if snap.proxy_running {
        "停止代理"
    } else {
        "开启代理"
    };

    let status_item = MenuItem::with_id(MenuId::new("tray.status"), &status_label, false, None);
    let toggle_item = MenuItem::with_id(MenuId::new(ID_TOGGLE_PROXY), toggle_label, true, None);

    let inbound_sub = Submenu::new("入站模式", true);
    let sys_item = CheckMenuItem::with_id(
        MenuId::new(ID_INBOUND_SYS),
        "系统代理",
        true,
        snap.config.settings.inbound_mode == UiInboundMode::SystemProxy,
        None,
    );
    let tun_item = CheckMenuItem::with_id(
        MenuId::new(ID_INBOUND_TUN),
        "TUN 接管",
        true,
        snap.config.settings.inbound_mode == UiInboundMode::Tun,
        None,
    );
    inbound_sub
        .append_items(&[&sys_item, &tun_item])
        .map_err(|err| err.to_string())?;

    let outbound_sub = Submenu::new("出站策略", true);
    let rule_item = CheckMenuItem::with_id(
        MenuId::new(ID_OUTBOUND_RULE),
        "规则分流 (Rule)",
        true,
        snap.config.settings.outbound_mode == UiOutboundMode::Rule,
        None,
    );
    let global_item = CheckMenuItem::with_id(
        MenuId::new(ID_OUTBOUND_GLOBAL),
        "全局代理 (Global)",
        true,
        snap.config.settings.outbound_mode == UiOutboundMode::Global,
        None,
    );
    let direct_item = CheckMenuItem::with_id(
        MenuId::new(ID_OUTBOUND_DIRECT),
        "全部直连 (Direct)",
        true,
        snap.config.settings.outbound_mode == UiOutboundMode::Direct,
        None,
    );
    outbound_sub
        .append_items(&[&rule_item, &global_item, &direct_item])
        .map_err(|err| err.to_string())?;

    let nodes_sub = Submenu::new("默认出口切换", true);
    let current_now = snap.default_group_now();
    let default_members = default_tray_members(snap);
    for member in default_members.iter().take(20) {
        let checked = *member == current_now;
        let item = CheckMenuItem::with_id(
            MenuId::new(format!("{PREFIX_SELECT_NODE}{member}")),
            member,
            true,
            checked,
            None,
        );
        nodes_sub.append(&item).map_err(|err| err.to_string())?;
    }
    if default_members.is_empty() {
        let empty_item =
            MenuItem::with_id(MenuId::new("tray.no_nodes"), "暂无可用节点", false, None);
        nodes_sub
            .append(&empty_item)
            .map_err(|err| err.to_string())?;
    }

    let refresh_item = MenuItem::with_id(MenuId::new(ID_REFRESH_SUBS), "刷新全部订阅", true, None);
    let repair_item = MenuItem::with_id(MenuId::new(ID_REPAIR_NET), "一键修复网络", true, None);
    let show_item = MenuItem::with_id(MenuId::new(ID_SHOW_WINDOW), "显示主窗口", true, None);
    let quit_item = MenuItem::with_id(MenuId::new(ID_QUIT), "退出 TsubasaX", true, None);

    menu.append_items(&[
        &status_item,
        &toggle_item,
        &PredefinedMenuItem::separator(),
        &inbound_sub,
        &outbound_sub,
        &nodes_sub,
        &PredefinedMenuItem::separator(),
        &refresh_item,
        &repair_item,
        &PredefinedMenuItem::separator(),
        &show_item,
        &quit_item,
    ])
    .map_err(|err| err.to_string())?;

    Ok(menu)
}

const TRAY_ICON_CONNECTED_RGBA: &[u8] = include_bytes!("../assets/tray-connected-32.rgba");
const TRAY_ICON_IDLE_RGBA: &[u8] = include_bytes!("../assets/tray-idle-32.rgba");
const TRAY_ICON_ERROR_RGBA: &[u8] = include_bytes!("../assets/tray-error-32.rgba");

fn build_tray_icon(state: TrayVisualState) -> Result<Icon, String> {
    let rgba = match state {
        TrayVisualState::Connected => TRAY_ICON_CONNECTED_RGBA,
        TrayVisualState::Disconnected => TRAY_ICON_IDLE_RGBA,
        TrayVisualState::Error => TRAY_ICON_ERROR_RGBA,
    };
    Icon::from_rgba(rgba.to_vec(), 32, 32).map_err(|err| format!("构造托盘图标失败: {err}"))
}

const MAX_DEEP_LINK_BYTES: usize = 8192;
const MAX_QUEUED_DEEP_LINKS: usize = 16;

static DEEP_LINK_QUEUE: std::sync::OnceLock<std::sync::Mutex<std::collections::VecDeque<String>>> =
    std::sync::OnceLock::new();
static DEEP_LINK_LISTENER_STARTED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn deep_link_pipe_name() -> String {
    let user = std::env::var("USERNAME").unwrap_or_else(|_| "user".to_string());
    let sanitized: String = user
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
        .collect();
    let suffix = if sanitized.is_empty() {
        "user"
    } else {
        sanitized.as_str()
    };
    format!(r"\\.\pipe\tsubasax-ui-deeplink-{suffix}")
}

/// Attempts to forward an incoming `tsubasa://` or `tsubasax://` URL to an already running
/// `tsubasax-windows-ui` instance over the per-user deep-link named pipe.
#[must_use]
pub fn try_forward_deep_link(url: &str) -> bool {
    let trimmed = url.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_DEEP_LINK_BYTES {
        return false;
    }
    let pipe_name = deep_link_pipe_name();
    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return false;
    };
    rt.block_on(async move {
        use tokio::io::AsyncWriteExt as _;
        let Ok(mut client) = tokio::net::windows::named_pipe::ClientOptions::new().open(&pipe_name)
        else {
            return false;
        };
        let payload = format!("{trimmed}\n");
        if client.write_all(payload.as_bytes()).await.is_err() {
            return false;
        }
        client.flush().await.is_ok()
    })
}

/// Starts the background named-pipe listener accepting deep-link URLs forwarded from newly
/// launched protocol-handler invocations.
pub fn start_deep_link_listener() {
    if DEEP_LINK_LISTENER_STARTED
        .compare_exchange(
            false,
            true,
            std::sync::atomic::Ordering::AcqRel,
            std::sync::atomic::Ordering::Acquire,
        )
        .is_err()
    {
        return;
    }
    let pipe_name = deep_link_pipe_name();
    let _ = std::thread::Builder::new()
        .name("tsubasax-deeplink-listener".to_string())
        .spawn(move || {
            let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                return;
            };
            rt.block_on(async move {
                use tokio::io::AsyncReadExt as _;
                let mut first = true;
                loop {
                    let server = if let Ok(s) =
                        tokio::net::windows::named_pipe::ServerOptions::new()
                            .first_pipe_instance(first)
                            .reject_remote_clients(true)
                            .create(&pipe_name)
                    {
                        first = false;
                        s
                    } else {
                        first = false;
                        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                        continue;
                    };
                    if server.connect().await.is_err() {
                        continue;
                    }
                    let mut buf = Vec::new();
                    let read_res = tokio::time::timeout(
                        std::time::Duration::from_secs(3),
                        server
                            .take(MAX_DEEP_LINK_BYTES as u64)
                            .read_to_end(&mut buf),
                    )
                    .await;
                    if read_res.is_err() {
                        continue;
                    }
                    let raw = String::from_utf8_lossy(&buf);
                    let trimmed = raw.trim();
                    if !trimmed.is_empty() {
                        let queue = DEEP_LINK_QUEUE.get_or_init(|| {
                            std::sync::Mutex::new(std::collections::VecDeque::new())
                        });
                        if let Ok(mut guard) = queue.lock() {
                            if guard.len() >= MAX_QUEUED_DEEP_LINKS {
                                let _ = guard.pop_front();
                            }
                            guard.push_back(trimmed.to_string());
                        }
                    }
                }
            });
        });
}

#[must_use]
pub fn poll_deep_links() -> Vec<String> {
    let Some(queue) = DEEP_LINK_QUEUE.get() else {
        return Vec::new();
    };
    let Ok(mut guard) = queue.lock() else {
        return Vec::new();
    };
    guard.drain(..).collect()
}

#[cfg(test)]
mod tests {
    use super::{build_win32_arg_line, quote_win32_arg};

    #[test]
    fn win32_arg_quoting_handles_spaces_quotes_and_trailing_backslashes() {
        assert_eq!(quote_win32_arg("--install-service"), "--install-service");
        assert_eq!(
            quote_win32_arg(r"C:\Program Files\TsubasaX\tsubasax-core.exe"),
            r#""C:\Program Files\TsubasaX\tsubasax-core.exe""#
        );
        assert_eq!(
            quote_win32_arg(r"C:\Program Files\TsubasaX\"),
            r#""C:\Program Files\TsubasaX\\""#
        );
        assert_eq!(quote_win32_arg(r#"evil" --flag"#), r#""evil\" --flag""#);
        let line = build_win32_arg_line(&[
            "--core-binary".to_string(),
            r"C:\Program Files\TsubasaX\tsubasax-core.exe".to_string(),
        ]);
        assert_eq!(
            line,
            r#"--core-binary "C:\Program Files\TsubasaX\tsubasax-core.exe""#
        );
    }
}

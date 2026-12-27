use std::path::{Path, PathBuf};

use crate::model::AppConfig;

const WINDIVERT_DLL: &str = "WinDivert.dll";
const WINDIVERT_SYS: &str = "WinDivert64.sys";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WinDivertStatus {
    pub dll_found: Option<PathBuf>,
    pub sys_found: Option<PathBuf>,
    pub helper_privileged: bool,
}

impl WinDivertStatus {
    #[must_use]
    pub const fn is_driver_installed(&self) -> bool {
        self.dll_found.is_some() && self.sys_found.is_some()
    }

    #[must_use]
    pub const fn is_ready_for_faketcp(&self) -> bool {
        self.is_driver_installed() && self.helper_privileged
    }

    #[must_use]
    pub fn missing_reason(&self) -> Option<String> {
        let mut missing = Vec::new();
        if self.dll_found.is_none() {
            missing.push(WINDIVERT_DLL);
        }
        if self.sys_found.is_none() {
            missing.push(WINDIVERT_SYS);
        }
        match (missing.is_empty(), self.helper_privileged) {
            (true, true) => None,
            (false, false) => Some(format!(
                "缺少 {}，且未运行在 TsubasaXHelper 特权服务模式",
                missing.join("、")
            )),
            (false, true) => Some(format!("未检测到驱动文件：{}", missing.join("、"))),
            (true, false) => {
                Some("WinDivert 驱动已就绪，但未运行在 TsubasaXHelper 特权服务模式".to_string())
            }
        }
    }

    #[must_use]
    pub fn guidance_summary(&self) -> String {
        if self.is_ready_for_faketcp() {
            return "WinDivert 驱动与特权服务均已就绪，可运行 FakeTCP 传输。".to_string();
        }
        let mut steps = Vec::new();
        if !self.is_driver_installed() {
            steps.push(
                "1. 从 WinDivert 2.2 官方发布包获取 WinDivert.dll 与 WinDivert64.sys，放入程序目录（或 System32\\drivers）",
            );
        }
        if !self.helper_privileged {
            steps.push("2. 在「设置 -> 特权服务与修复」中安装并启用 TsubasaXHelper 后台特权服务");
        }
        steps.push("若无需内核抓包，建议将节点传输改为免驱动的 auto（UDP + AnyTLS 自动回退）");
        steps.join("；")
    }
}

#[must_use]
pub fn node_uses_faketcp(transport: &str) -> bool {
    let normalized = transport.trim();
    normalized.eq_ignore_ascii_case("faketcp") || normalized.eq_ignore_ascii_case("faketcp-auto")
}

#[must_use]
pub fn config_uses_faketcp(cfg: &AppConfig) -> bool {
    cfg.active_nodes()
        .iter()
        .any(|node| node_uses_faketcp(&node.transport))
}

fn find_file_case_insensitive(dir: &Path, target_name: &str) -> Option<PathBuf> {
    let exact = dir.join(target_name);
    if exact.is_file() {
        return Some(exact);
    }
    let entries = std::fs::read_dir(dir).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file()
            && let Some(name) = path.file_name().and_then(|n| n.to_str())
            && name.eq_ignore_ascii_case(target_name)
        {
            return Some(path);
        }
    }
    None
}

#[must_use]
pub fn inspect_windivert_in_dirs(
    search_dirs: &[PathBuf],
    helper_privileged: bool,
) -> WinDivertStatus {
    let mut dll_found = None;
    let mut sys_found = None;
    for dir in search_dirs {
        if dll_found.is_none() {
            dll_found = find_file_case_insensitive(dir, WINDIVERT_DLL);
        }
        if sys_found.is_none() {
            sys_found = find_file_case_insensitive(dir, WINDIVERT_SYS);
        }
        if dll_found.is_some() && sys_found.is_some() {
            break;
        }
    }
    WinDivertStatus {
        dll_found,
        sys_found,
        helper_privileged,
    }
}

#[must_use]
pub fn detect_windivert_status(app_dir: &Path, helper_privileged: bool) -> WinDivertStatus {
    let mut dirs = Vec::new();
    if let Ok(exe) = std::env::current_exe()
        && let Some(parent) = exe.parent()
    {
        dirs.push(parent.to_path_buf());
    }
    if !app_dir.as_os_str().is_empty() {
        dirs.push(app_dir.to_path_buf());
        dirs.push(app_dir.join("core"));
    }
    if cfg!(target_os = "windows") {
        let sys_root = std::env::var_os("SystemRoot")
            .map_or_else(|| PathBuf::from(r"C:\Windows"), PathBuf::from);
        dirs.push(sys_root.join("System32").join("drivers"));
        dirs.push(sys_root.join("System32"));
    }
    let status = inspect_windivert_in_dirs(&dirs, helper_privileged);
    tracing::info!(
        component = "windivert",
        event = "windivert_check_completed",
        dll_found = status.dll_found.is_some(),
        sys_found = status.sys_found.is_some(),
        helper_privileged = status.helper_privileged,
        ready = status.is_ready_for_faketcp(),
        "completed windivert driver availability check"
    );
    status
}

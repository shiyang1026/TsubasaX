use std::fmt::Write as _;
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use uuid::Uuid;

pub const APP_DISPLAY_NAME: &str = "TsubasaX";
pub const APP_PUBLISHER: &str = "TsubasaX";
pub const APP_VERSION: &str = match option_env!("TSUBASAX_APP_VERSION") {
    Some(v) if !v.is_empty() => v,
    _ => env!("CARGO_PKG_VERSION"),
};
pub const APP_UI_EXE: &str = "tsubasax-windows-ui.exe";
pub const APP_HELPER_EXE: &str = "tsubasax-helper.exe";
pub const APP_CORE_EXE: &str = "tsubasax-core.exe";
pub const APP_ICON_FILE: &str = "tsubasax.ico";

const REQUIRED_PAYLOAD_FILES: &[&str] = &[APP_UI_EXE, APP_HELPER_EXE, APP_CORE_EXE];
const OPTIONAL_PAYLOAD_FILES: &[&str] = &[
    APP_ICON_FILE,
    "NOTICE.txt",
    "LICENSE-TSUBASA.txt",
    "THIRD-PARTY-LICENSES.txt",
];
const DISK_HEADROOM_BYTES: u64 = 64 * 1024 * 1024;
const MAX_INSTALL_PATH_CHARS: usize = 180;

#[cfg(target_os = "windows")]
const UNINSTALL_SUBKEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Uninstall\TsubasaX";
#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WizardMode {
    Install,
    Uninstall,
}

#[derive(Debug, Clone)]
pub struct InstallProgress {
    pub percent: u8,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct InstallOptions {
    pub payload_dir: PathBuf,
    pub target_dir: PathBuf,
    pub create_desktop_shortcut: bool,
    pub install_helper_service: bool,
    pub sandbox_mode: bool,
}

#[derive(Debug, Clone)]
pub struct InstallReceipt {
    pub install_dir: PathBuf,
    pub app_exe: PathBuf,
    pub upgraded: bool,
    pub files_installed: usize,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct InstallError {
    pub summary: String,
    pub detail: String,
    pub backup_dir: Option<PathBuf>,
}

impl InstallError {
    #[must_use]
    pub fn format_report(&self) -> String {
        let ts = OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_else(|_| "unknown".to_string());
        let mut out = format!(
            "TsubasaX 安装错误报告\n时间: {ts}\n版本: {}\n摘要: {}\n详情:\n{}\n",
            APP_VERSION, self.summary, self.detail
        );
        if let Some(backup) = &self.backup_dir {
            let _ = writeln!(out, "保留备份目录: {}", backup.display());
        }
        out
    }
}

#[derive(Debug, Clone)]
pub struct UninstallOptions {
    pub install_dir: PathBuf,
    pub remove_user_data: bool,
    pub sandbox_mode: bool,
    pub user_data_dirs_override: Option<Vec<PathBuf>>,
}

#[derive(Debug, Clone, Default)]
pub struct UninstallReport {
    pub install_dir: PathBuf,
    pub completed: bool,
    pub removed_items: Vec<String>,
    pub blocked_files: Vec<PathBuf>,
    pub warnings: Vec<String>,
}

impl UninstallReport {
    #[must_use]
    pub fn format_report(&self) -> String {
        let ts = OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_else(|_| "unknown".to_string());
        let mut out = format!(
            "TsubasaX 卸载清理报告\n时间: {ts}\n版本: {}\n目标目录: {}\n结果: {}\n\n已清理项 ({}):\n",
            APP_VERSION,
            self.install_dir.display(),
            if self.completed && self.blocked_files.is_empty() && self.warnings.is_empty() {
                "已完成（无残留告警）"
            } else if self.completed {
                "已完成（存在部分跳过项）"
            } else {
                "未完成（存在阻塞项）"
            },
            self.removed_items.len(),
        );
        for item in &self.removed_items {
            let _ = writeln!(out, "  - {item}");
        }
        if !self.blocked_files.is_empty() {
            let _ = writeln!(out, "\n被占用文件 ({}):", self.blocked_files.len());
            for path in &self.blocked_files {
                let _ = writeln!(out, "  - {}", path.display());
            }
        }
        if !self.warnings.is_empty() {
            let _ = writeln!(out, "\n警告/跳过 ({}):", self.warnings.len());
            for warn in &self.warnings {
                let _ = writeln!(out, "  - {warn}");
            }
        }
        out
    }
}

#[must_use]
pub fn default_per_user_install_dir() -> PathBuf {
    if let Some(local) = std::env::var_os("LOCALAPPDATA") {
        return PathBuf::from(local).join("Programs").join("TsubasaX");
    }
    if let Some(home) = std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")) {
        return PathBuf::from(home).join("TsubasaX");
    }
    PathBuf::from("TsubasaX")
}

#[must_use]
pub fn discover_default_payload_dir() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    if dir.join(APP_UI_EXE).is_file() {
        return Some(dir.to_path_buf());
    }
    None
}

#[must_use]
pub fn read_registered_install_location() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        use winreg::RegKey;
        use winreg::enums::{HKEY_CURRENT_USER, KEY_READ};

        let hkcu = RegKey::predef(HKEY_CURRENT_USER);
        let key = hkcu
            .open_subkey_with_flags(UNINSTALL_SUBKEY, KEY_READ)
            .ok()?;
        let raw: String = key.get_value("InstallLocation").ok()?;
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(PathBuf::from(trimmed))
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        None
    }
}

#[must_use]
pub fn target_supports_privileged_service(target: &Path) -> bool {
    #[cfg(target_os = "windows")]
    {
        crate::platform_win::is_in_admin_controlled_dir(target)
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = target;
        false
    }
}

/// Validates an installation directory path following `DeepSeek` Harness Windows safety rules:
/// strictly checks raw path segments (rejecting consecutive separators, `.`, `..`, control chars,
/// drive roots, excessive length, invalid chars, Windows reserved device names, trailing dots/spaces,
/// protected system/user root directories, and reparse points/symlinks) and rebuilds a canonical `PathBuf`.
pub fn validate_install_path(raw: &str) -> Result<PathBuf, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("请选择本地磁盘上的完整文件夹路径。".to_string());
    }
    if trimmed.chars().count() > MAX_INSTALL_PATH_CHARS {
        return Err(format!(
            "安装路径过长（不能超过 {MAX_INSTALL_PATH_CHARS} 个字符）。"
        ));
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || matches!(c, '*' | '?' | '"' | '<' | '>' | '|'))
    {
        return Err("安装路径不能包含控制字符或特殊字符 (* ? \" < > | 等)。".to_string());
    }

    let path = rebuild_validated_path(trimmed)?;

    if is_protected_system_path(&path) {
        return Err("不能使用系统目录或用户根目录作为安装位置。".to_string());
    }
    if has_reparse_point_in_chain(&path) {
        return Err("安装路径或其上级目录包含符号链接/重解析点，请改选本地实体目录。".to_string());
    }

    Ok(path)
}

/// Non-writing interactive validation (for live input editing without creating disk probe files):
/// validates syntax, protected directories, reparse points, and target ownership / portable protection.
pub fn validate_install_path_and_ownership(
    raw: &str,
    registered_location: Option<&Path>,
) -> Result<PathBuf, String> {
    let target = validate_install_path(raw)?;

    if target.exists() {
        let meta =
            fs::symlink_metadata(&target).map_err(|err| format!("无法访问目标目录: {err}"))?;
        if is_reparse_or_symlink(&meta) || !meta.is_dir() {
            return Err("目标路径已存在且不是普通文件夹。".to_string());
        }
        if is_portable_directory(&target) {
            return Err(
                "检测到便携版数据目录（.portable），请改选其他目录以免覆盖便携配置与订阅。"
                    .to_string(),
            );
        }
        let is_empty = fs::read_dir(&target)
            .map_err(|err| format!("无法读取目标目录: {err}"))?
            .next()
            .is_none();
        if !is_empty {
            let owned_by_registration = registered_location
                .is_some_and(|reg| paths_equivalent(reg, &target))
                && target.join(APP_UI_EXE).is_file();
            let owned_by_existing_app =
                target.join(APP_UI_EXE).is_file() && target.join(APP_HELPER_EXE).is_file();
            if !owned_by_registration && !owned_by_existing_app {
                return Err("请选择空文件夹，或 TsubasaX 原来的安装目录。".to_string());
            }
        }
    }

    Ok(target)
}

/// Performs full preflight verification right before writing any files:
/// syntax + ownership + disk writability probe (`create_new`) + free disk space check.
pub fn preflight_install_dir(
    raw: &str,
    registered_location: Option<&Path>,
    payload_bytes: u64,
    check_disk_space: bool,
) -> Result<PathBuf, String> {
    let target = validate_install_path_and_ownership(raw, registered_location)?;
    let anchor = nearest_existing_ancestor(&target)
        .ok_or_else(|| "无法定位有效的磁盘上级目录。".to_string())?;
    verify_directory_writable(&anchor)?;

    if check_disk_space {
        let needed = payload_bytes.saturating_add(DISK_HEADROOM_BYTES);
        if let Some(free) = query_free_disk_bytes(&anchor)
            && free < needed
        {
            return Err("此磁盘的可用空间不足，请选择其他安装位置。".to_string());
        }
    }

    Ok(target)
}

#[must_use]
pub fn calculate_payload_bytes(payload_dir: &Path) -> u64 {
    REQUIRED_PAYLOAD_FILES
        .iter()
        .chain(OPTIONAL_PAYLOAD_FILES.iter())
        .filter_map(|name| fs::metadata(payload_dir.join(name)).ok())
        .map(|m| m.len())
        .sum()
}

/// Executes transactional stage-and-swap installation modeled on `DeepSeek` Harness
/// (`installer-directories.nsh`):
/// 1) validates payload & target preflight (rejecting parent/child nesting & portable dirs),
/// 2) stages files into a UUID-suffixed sibling directory on the same volume,
/// 3) gracefully stops core/network before moving any existing installation to a UUID backup sibling,
/// 4) atomically renames the staged directory into place with Win32 transient lock retries (5/32/33),
///    restoring the backup automatically on failure,
/// 5) registers Uninstall entry, shortcuts, and admin-dir-guarded helper service (unless sandboxed).
#[allow(clippy::too_many_lines)]
pub fn run_transactional_install(
    opts: &InstallOptions,
    on_progress: impl Fn(InstallProgress),
) -> Result<InstallReceipt, InstallError> {
    let emit = |percent: u8, msg: &str| {
        on_progress(InstallProgress {
            percent,
            message: msg.to_string(),
        });
    };

    emit(5, "正在准备安装并校验目标目录…");
    let registered = if opts.sandbox_mode {
        None
    } else {
        read_registered_install_location()
    };
    for req in REQUIRED_PAYLOAD_FILES {
        let src = opts.payload_dir.join(req);
        if !src.is_file() {
            return Err(InstallError {
                summary: "安装包缺少必要程序文件。".to_string(),
                detail: format!("未找到载荷文件: {}", src.display()),
                backup_dir: None,
            });
        }
    }

    let payload_bytes = calculate_payload_bytes(&opts.payload_dir);
    let target = preflight_install_dir(
        &opts.target_dir.to_string_lossy(),
        registered.as_deref(),
        payload_bytes,
        cfg!(windows),
    )
    .map_err(|msg| InstallError {
        summary: msg.clone(),
        detail: format!("目标路径预检失败: {} -> {msg}", opts.target_dir.display()),
        backup_dir: None,
    })?;

    if is_path_within(&opts.payload_dir, &target) || is_path_within(&target, &opts.payload_dir) {
        return Err(InstallError {
            summary: "安装目录不能与安装包载荷目录重叠或嵌套。".to_string(),
            detail: format!(
                "载荷目录 {} 与目标目录 {} 存在包含关系",
                opts.payload_dir.display(),
                target.display()
            ),
            backup_dir: None,
        });
    }

    let parent = target.parent().ok_or_else(|| InstallError {
        summary: "无法解析安装目录的上级路径。".to_string(),
        detail: target.display().to_string(),
        backup_dir: None,
    })?;
    fs::create_dir_all(parent).map_err(|err| InstallError {
        summary: "无法创建上级目录。".to_string(),
        detail: format!("{}: {err}", parent.display()),
        backup_dir: None,
    })?;

    let tx_id = Uuid::new_v4().simple().to_string();
    let base_name = target.file_name().map_or_else(
        || "TsubasaX".to_string(),
        |s| s.to_string_lossy().into_owned(),
    );
    let stage_dir = parent.join(format!("{base_name}.tsubasax-new-{tx_id}"));
    let backup_dir = parent.join(format!("{base_name}.tsubasax-old-{tx_id}"));

    emit(18, "正在暂存程序文件…");
    fs::create_dir_all(&stage_dir).map_err(|err| InstallError {
        summary: "无法创建安装暂存目录。".to_string(),
        detail: format!("{}: {err}", stage_dir.display()),
        backup_dir: None,
    })?;

    let mut copied_count = 0usize;
    let all_files: Vec<&str> = REQUIRED_PAYLOAD_FILES
        .iter()
        .chain(OPTIONAL_PAYLOAD_FILES.iter())
        .copied()
        .collect();
    for (idx, file_name) in all_files.iter().enumerate() {
        let src = opts.payload_dir.join(file_name);
        if !src.is_file() {
            continue;
        }
        let dst = stage_dir.join(file_name);
        if let Err(err) = fs::copy(&src, &dst) {
            let _ = remove_dir_safe(&stage_dir);
            return Err(InstallError {
                summary: "无法写入应用程序文件。".to_string(),
                detail: format!("复制 {} -> {} 失败: {err}", src.display(), dst.display()),
                backup_dir: None,
            });
        }
        copied_count += 1;
        let pct = 20u8
            .saturating_add(u8::try_from(((idx + 1) * 35) / all_files.len().max(1)).unwrap_or(35));
        emit(pct, &format!("正在写入文件 ({file_name})…"));
    }

    emit(60, "正在替换安装目录…");
    let mut warnings = Vec::new();
    let target_exists = target.exists();
    let upgraded = target.join(APP_UI_EXE).is_file();
    if target_exists {
        if upgraded {
            if !opts.sandbox_mode {
                graceful_stop_core_via_ipc();
            }
            stop_processes_in_dir(&target);
        }
        if let Err(err) = rename_with_windows_retry(&target, &backup_dir) {
            let _ = remove_dir_safe(&stage_dir);
            return Err(InstallError {
                summary: "无法替换原安装目录，可能有程序正在占用。".to_string(),
                detail: format!(
                    "将原目录 {} 移至备份 {} 失败: {err}。请先退出正在运行的 TsubasaX 后重试。",
                    target.display(),
                    backup_dir.display()
                ),
                backup_dir: None,
            });
        }
    }

    if let Err(err) = rename_with_windows_retry(&stage_dir, &target) {
        let _ = remove_dir_safe(&stage_dir);
        let mut retained_backup = None;
        if target_exists && rename_with_windows_retry(&backup_dir, &target).is_err() {
            retained_backup = Some(backup_dir.clone());
        }
        return Err(InstallError {
            summary: if retained_backup.is_some() {
                "无法替换安装目录，且原目录恢复失败，已保留备份目录。".to_string()
            } else {
                "无法替换安装目录，已自动恢复原版本。".to_string()
            },
            detail: format!(
                "将暂存目录 {} 切换至 {} 失败: {err}",
                stage_dir.display(),
                target.display()
            ),
            backup_dir: retained_backup,
        });
    }

    emit(78, "正在注册系统入口与快捷方式…");
    if !opts.sandbox_mode {
        #[cfg(target_os = "windows")]
        {
            if let Err(err) = register_windows_uninstall_entry(&target, payload_bytes) {
                warnings.push(format!("写入系统已安装应用登记失败: {err}"));
            }
            if let Err(err) = create_windows_shortcuts(&target, opts.create_desktop_shortcut) {
                warnings.push(format!("创建快捷方式失败: {err}"));
            }
            if opts.install_helper_service {
                emit(86, "正在通过管理员授权注册 TsubasaXHelper 特权服务…");
                if let Err(err) = install_helper_service_from_dir(&target) {
                    warnings.push(format!("特权服务未注册（可稍后在应用设置内安装）: {err}"));
                }
            }
        }
    }

    emit(94, "正在清理临时文件…");
    if target_exists && let Err(blocked) = remove_dir_safe(&backup_dir) {
        warnings.push(format!(
            "旧版本备份目录暂未完全清理（{} 个文件被占用）: {}",
            blocked.len(),
            backup_dir.display()
        ));
    }

    emit(100, "安装已完成");
    Ok(InstallReceipt {
        app_exe: target.join(APP_UI_EXE),
        install_dir: target,
        upgraded,
        files_installed: copied_count,
        warnings,
    })
}

/// Validates whether a target directory is safe to uninstall (refuses drive roots,
/// system directories, user profile root, and reparse points).
pub fn validate_uninstall_target(target: &Path) -> Result<PathBuf, String> {
    let raw = target.to_string_lossy();
    validate_install_path(&raw)
}

/// Runs safe uninstallation modeled on `DeepSeek` Harness (`uninstall.nsh` + `uninstall-data.h`):
/// 1) validates target safety,
/// 2) gracefully stops core & restores system network via IPC before killing processes,
/// 3) uninstalls `TsubasaXHelper` service (even if Stopped) using the target binary before file removal,
/// 4) removes payload without descending into symlinks/reparse points and reports locked files for Retry,
/// 5) respects multi-install ownership (`directory_only` skips shared user data & foreign registration),
/// 6) never deletes real host user data when `sandbox_mode && user_data_dirs_override.is_none()`.
#[allow(clippy::too_many_lines)]
pub fn run_safe_uninstall(
    opts: &UninstallOptions,
    on_progress: impl Fn(InstallProgress),
) -> UninstallReport {
    let emit = |percent: u8, msg: &str| {
        on_progress(InstallProgress {
            percent,
            message: msg.to_string(),
        });
    };

    let mut report = UninstallReport {
        install_dir: opts.install_dir.clone(),
        completed: false,
        removed_items: Vec::new(),
        blocked_files: Vec::new(),
        warnings: Vec::new(),
    };

    emit(8, "正在校验卸载范围…");
    let target = match validate_uninstall_target(&opts.install_dir) {
        Ok(valid) => valid,
        Err(err) => {
            report
                .warnings
                .push(format!("无法确认安全删除范围，未开始删除: {err}"));
            return report;
        }
    };
    report.install_dir.clone_from(&target);

    let registered = if opts.sandbox_mode {
        None
    } else {
        read_registered_install_location()
    };
    let directory_only = registered
        .as_deref()
        .is_some_and(|reg| !paths_equivalent(reg, &target));

    emit(20, "正在优雅停止代理核心并恢复系统网络…");
    if !opts.sandbox_mode {
        graceful_stop_core_via_ipc();
    }

    if !opts.sandbox_mode && !directory_only {
        #[cfg(target_os = "windows")]
        {
            let svc_state = crate::platform_win::query_helper_service_state();
            if svc_state != crate::platform_win::HelperServiceState::NotInstalled {
                emit(36, "正在停止并卸载 TsubasaXHelper 特权服务…");
                let helper_in_target = target.join(APP_HELPER_EXE);
                let res = crate::platform_win::elevate_uninstall_helper_service_at(Some(
                    helper_in_target.as_path(),
                ));
                match res {
                    Ok(()) => report
                        .removed_items
                        .push("Windows 特权服务: TsubasaXHelper".to_string()),
                    Err(err) => report.warnings.push(format!("卸载特权服务未完成: {err}")),
                }
            }
        }
    }

    emit(46, "正在结束残留进程…");
    stop_processes_in_dir(&target);

    emit(58, "正在移除应用程序文件…");
    if target.exists() {
        match remove_dir_safe(&target) {
            Ok(()) => {
                report
                    .removed_items
                    .push(format!("程序目录: {}", target.display()));
            }
            Err(blocked) => {
                report.blocked_files.extend(blocked);
                return report;
            }
        }
    }

    emit(76, "正在清理快捷方式与系统登记…");
    if !opts.sandbox_mode {
        #[cfg(target_os = "windows")]
        {
            if !directory_only {
                remove_windows_shortcuts(&mut report);
                let _ = crate::platform_win::set_launch_at_startup(false, false);
                remove_windows_uninstall_entry(&mut report);
            } else if let Some(reg) = &registered {
                report.warnings.push(format!(
                    "系统登记的安装目录为 {}，本次仅清理目标目录，已保留另一安装位置的快捷方式与系统登记。",
                    reg.display()
                ));
            }
        }
    }

    if opts.remove_user_data {
        if directory_only {
            report
                .warnings
                .push("检测到其他已登记安装位置，已跳过删除共享用户数据目录。".to_string());
        } else if opts.sandbox_mode && opts.user_data_dirs_override.is_none() {
            report
                .warnings
                .push("沙箱自测模式已跳过清理宿主机真实用户数据目录。".to_string());
        } else {
            emit(88, "正在彻底清理用户配置、订阅与日志…");
            let data_dirs = opts
                .user_data_dirs_override
                .clone()
                .unwrap_or_else(default_user_data_dirs);
            for dir in data_dirs {
                if !dir.exists() {
                    continue;
                }
                if validate_install_path(&dir.to_string_lossy()).is_err() {
                    report
                        .warnings
                        .push(format!("跳过不安全的数据目录路径: {}", dir.display()));
                    continue;
                }
                match remove_dir_safe(&dir) {
                    Ok(()) => report
                        .removed_items
                        .push(format!("用户数据目录: {}", dir.display())),
                    Err(blocked) => {
                        report.warnings.push(format!(
                            "部分用户数据未能清理（{} 个文件被占用）: {}",
                            blocked.len(),
                            dir.display()
                        ));
                    }
                }
            }
        }
    }

    emit(100, "卸载已完成");
    report.completed = true;
    report
}

/// If the current executable resides inside `install_dir`, copies itself to `%TEMP%`
/// and spawns the temporary copy so `install_dir` can be deleted without self-locking.
#[cfg(target_os = "windows")]
pub fn relaunch_uninstaller_from_temp_if_needed(
    install_dir: &Path,
    sandbox_mode: bool,
    theme_arg: Option<&str>,
) -> Result<bool, String> {
    let current_exe =
        std::env::current_exe().map_err(|err| format!("无法获取当前程序路径: {err}"))?;
    if !is_path_within(&current_exe, install_dir) {
        return Ok(false);
    }

    let temp_exe =
        std::env::temp_dir().join(format!("tsubasax-uninstall-{}.exe", std::process::id()));
    fs::copy(&current_exe, &temp_exe)
        .map_err(|err| format!("无法复制临时卸载程序至 {}: {err}", temp_exe.display()))?;

    let mut cmd = std::process::Command::new(&temp_exe);
    cmd.arg("--uninstall-wizard")
        .arg("--install-dir")
        .arg(install_dir)
        .arg("--cleanup-self");
    if sandbox_mode {
        cmd.arg("--sandbox");
    }
    if let Some(theme) = theme_arg {
        cmd.arg("--theme").arg(theme);
    }
    cmd.spawn()
        .map_err(|err| format!("启动临时卸载向导失败: {err}"))?;
    Ok(true)
}

#[cfg(target_os = "windows")]
pub fn schedule_temp_self_delete() {
    use std::os::windows::process::CommandExt as _;

    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let Some(name) = exe.file_name().and_then(|s| s.to_str()) else {
        return;
    };
    if !name.starts_with("tsubasax-uninstall-") || !is_path_within(&exe, &std::env::temp_dir()) {
        return;
    }
    let cmd_exe = crate::platform_win::system32_binary("cmd.exe");
    let _ = std::process::Command::new(cmd_exe)
        .args([
            "/C",
            "ping -n 3 127.0.0.1 >nul & del /f /q \"%TSUBASAX_SELF_DEL%\"",
        ])
        .env("TSUBASAX_SELF_DEL", &exe)
        .creation_flags(CREATE_NO_WINDOW)
        .spawn();
}

pub fn launch_installed_app(app_exe: &Path) -> Result<(), String> {
    let mut cmd = std::process::Command::new(app_exe);
    if let Some(parent) = app_exe.parent() {
        cmd.current_dir(parent);
    }
    cmd.spawn()
        .map(|_| ())
        .map_err(|err| format!("无法启动 TsubasaX ({}): {err}", app_exe.display()))
}

#[must_use]
pub fn paths_equivalent(a: &Path, b: &Path) -> bool {
    let norm = |p: &Path| canonical_comparable_string(&p.to_string_lossy());
    norm(a) == norm(b)
}

fn is_portable_directory(dir: &Path) -> bool {
    dir.join(".portable").exists()
        || dir.join("portable.flag").exists()
        || dir
            .join("data")
            .join("config")
            .join("config.json")
            .is_file()
}

fn default_user_data_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    for env_key in ["APPDATA", "LOCALAPPDATA", "PROGRAMDATA"] {
        if let Some(val) = std::env::var_os(env_key) {
            dirs.push(PathBuf::from(val).join("TsubasaX"));
        }
    }
    dirs
}

fn canonical_comparable_string(raw: &str) -> String {
    let trimmed = raw.trim();
    let replaced = if cfg!(windows) {
        trimmed.replace('/', "\\")
    } else {
        trimmed.to_string()
    };
    let sep = if cfg!(windows) { '\\' } else { '/' };
    let mut parts: Vec<&str> = Vec::new();
    let (prefix, rest) = if cfg!(windows)
        && replaced.len() >= 3
        && replaced.as_bytes()[0].is_ascii_alphabetic()
        && replaced.as_bytes()[1] == b':'
        && replaced.as_bytes()[2] == b'\\'
    {
        (&replaced[..3], &replaced[3..])
    } else if !cfg!(windows) && replaced.starts_with('/') {
        ("/", &replaced[1..])
    } else {
        ("", replaced.as_str())
    };
    for seg in rest.split(sep) {
        if seg.is_empty() || seg == "." {
            continue;
        }
        parts.push(seg);
    }
    let joined = format!("{prefix}{}", parts.join(&sep.to_string()));
    if cfg!(windows) {
        joined.to_ascii_lowercase()
    } else {
        joined
    }
}

fn rebuild_validated_path(trimmed: &str) -> Result<PathBuf, String> {
    let sep = if cfg!(windows) { '\\' } else { '/' };
    let unified = if cfg!(windows) {
        trimmed.replace('/', "\\")
    } else {
        trimmed.to_string()
    };

    // Strip a single optional trailing separator (never repeated trailing separators)
    let min_root_len = if cfg!(windows) { 3 } else { 1 };
    let candidate = if unified.len() > min_root_len && unified.ends_with(sep) {
        &unified[..unified.len() - 1]
    } else {
        unified.as_str()
    };

    let (mut rebuilt, remainder) = if cfg!(windows) {
        let bytes = candidate.as_bytes();
        if bytes.len() < 4
            || !bytes[0].is_ascii_alphabetic()
            || bytes[1] != b':'
            || bytes[2] != b'\\'
        {
            return Err(
                "请选择本地磁盘上的完整文件夹路径（例如 C:\\Users\\...\\TsubasaX）。".to_string(),
            );
        }
        let drive = format!("{}:\\", (bytes[0] as char).to_ascii_uppercase());
        (PathBuf::from(drive), &candidate[3..])
    } else {
        if !candidate.starts_with('/') || candidate.len() <= 1 {
            return Err("请选择完整绝对路径且不能使用根目录。".to_string());
        }
        (PathBuf::from("/"), &candidate[1..])
    };

    let mut depth = 0usize;
    for seg in remainder.split(sep) {
        if seg.is_empty() {
            return Err("安装路径不能包含连续的路径分隔符。".to_string());
        }
        if seg == "." || seg == ".." {
            return Err("安装路径不能包含相对段 (. 或 ..)。".to_string());
        }
        if seg.ends_with('.') || seg.ends_with(' ') || seg.contains(':') {
            return Err("安装路径段不能以空格或点号结尾，且不能包含冒号。".to_string());
        }
        if is_windows_reserved_device_name(seg) {
            return Err(format!("安装路径不能使用 Windows 保留设备名 ({seg})。"));
        }
        rebuilt.push(seg);
        depth += 1;
    }

    if depth == 0 {
        return Err("不能使用磁盘根目录作为安装位置。".to_string());
    }
    // Sanity check parsed components contain no relative segments
    for comp in rebuilt.components() {
        if matches!(comp, Component::CurDir | Component::ParentDir) {
            return Err("安装路径不能包含相对段 (. 或 ..)。".to_string());
        }
    }
    Ok(rebuilt)
}

fn is_windows_reserved_device_name(segment: &str) -> bool {
    let stem = segment
        .split('.')
        .next()
        .unwrap_or(segment)
        .trim_end_matches(' ');
    let upper = stem.to_ascii_uppercase();
    if matches!(upper.as_str(), "CON" | "PRN" | "AUX" | "NUL") {
        return true;
    }
    if upper.len() == 4
        && (upper.starts_with("COM") || upper.starts_with("LPT"))
        && upper.as_bytes()[3].is_ascii_digit()
        && upper.as_bytes()[3] != b'0'
    {
        return true;
    }
    false
}

fn is_protected_system_path(path: &Path) -> bool {
    let exact_forbidden = ["USERPROFILE", "LOCALAPPDATA", "APPDATA", "PROGRAMDATA"];
    for key in exact_forbidden {
        if let Some(val) = std::env::var_os(key)
            && paths_equivalent(path, Path::new(&val))
        {
            return true;
        }
    }
    let prefix_forbidden = ["WINDIR", "SystemRoot"];
    for key in prefix_forbidden {
        if let Some(val) = std::env::var_os(key)
            && is_path_within(path, Path::new(&val))
        {
            return true;
        }
    }
    for key in ["ProgramFiles", "ProgramFiles(x86)"] {
        if let Some(val) = std::env::var_os(key)
            && paths_equivalent(path, Path::new(&val))
        {
            return true;
        }
    }
    false
}

fn is_reparse_or_symlink(meta: &fs::Metadata) -> bool {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::fs::MetadataExt as _;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
        meta.file_type().is_symlink()
            || (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0)
    }
    #[cfg(not(target_os = "windows"))]
    {
        meta.file_type().is_symlink()
    }
}

fn has_reparse_point_in_chain(path: &Path) -> bool {
    for ancestor in path.ancestors() {
        if ancestor.as_os_str().is_empty() || ancestor.parent().is_none() {
            continue;
        }
        if let Ok(meta) = fs::symlink_metadata(ancestor)
            && is_reparse_or_symlink(&meta)
        {
            return true;
        }
    }
    false
}

fn nearest_existing_ancestor(path: &Path) -> Option<PathBuf> {
    for ancestor in path.ancestors() {
        if ancestor.exists() && ancestor.is_dir() {
            return Some(ancestor.to_path_buf());
        }
    }
    None
}

fn verify_directory_writable(dir: &Path) -> Result<(), String> {
    let probe = dir.join(format!(".tsubasax-write-probe-{}", Uuid::new_v4().simple()));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)
        .map_err(|_| "无法写入此位置，请选择当前用户具有写权限的文件夹。".to_string())?;
    let write_res = file.write_all(b"tsubasax");
    drop(file);
    let _ = fs::remove_file(&probe);
    write_res.map_err(|_| "无法写入此位置，请选择当前用户具有写权限的文件夹。".to_string())
}

fn query_free_disk_bytes(dir: &Path) -> Option<u64> {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt as _;

        let raw = dir.to_string_lossy();
        let drive_letter = raw.chars().next()?;
        if !drive_letter.is_ascii_alphabetic() {
            return None;
        }
        let ps_exe = crate::platform_win::system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
        let output = std::process::Command::new(ps_exe)
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "(Get-PSDrive -Name $env:TSUBASAX_DRIVE -ErrorAction Stop).Free",
            ])
            .env("TSUBASAX_DRIVE", drive_letter.to_string())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            .ok()?;
        if !output.status.success() {
            return None;
        }
        String::from_utf8_lossy(&output.stdout)
            .trim()
            .parse::<u64>()
            .ok()
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = dir;
        None
    }
}

fn is_path_within(candidate: &Path, root: &Path) -> bool {
    let c = canonical_comparable_string(&candidate.to_string_lossy());
    let r = canonical_comparable_string(&root.to_string_lossy());
    if c == r {
        return true;
    }
    let sep = if cfg!(windows) { '\\' } else { '/' };
    c.starts_with(&format!("{r}{sep}"))
}

/// Retries directory rename on Windows transient sharing/AV errors (5, 32, 33)
/// mirroring `DeepSeek` Harness `dshDirectoryOperation`.
fn rename_with_windows_retry(src: &Path, dst: &Path) -> std::io::Result<()> {
    let mut attempt = 0u64;
    loop {
        match fs::rename(src, dst) {
            Ok(()) => return Ok(()),
            Err(err) => {
                let transient = matches!(err.raw_os_error(), Some(5 | 32 | 33));
                attempt += 1;
                if !transient || attempt >= 6 {
                    return Err(err);
                }
                std::thread::sleep(Duration::from_millis(attempt * 200));
            }
        }
    }
}

/// Recursively deletes `dir` without ever descending into symlinks/reparse points,
/// clearing read-only attributes on files before deletion (matching `uninstall-data.h`),
/// visiting every sibling, and returning all locked/blocked paths if any deletion fails.
pub fn remove_dir_safe(dir: &Path) -> Result<(), Vec<PathBuf>> {
    if !dir.exists() {
        return Ok(());
    }
    let mut blocked = Vec::new();
    remove_dir_recursive_inner(dir, &mut blocked);
    if blocked.is_empty() {
        Ok(())
    } else {
        Err(blocked)
    }
}

fn remove_dir_recursive_inner(path: &Path, blocked: &mut Vec<PathBuf>) {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return;
    };
    if is_reparse_or_symlink(&meta) {
        if fs::remove_dir(path).is_err() && fs::remove_file(path).is_err() {
            blocked.push(path.to_path_buf());
        }
        return;
    }
    if meta.is_file() {
        if fs::remove_file(path).is_err() {
            #[cfg(windows)]
            {
                let mut perms = meta.permissions();
                if perms.readonly() {
                    // Win32 DeleteFile fails with ERROR_ACCESS_DENIED on FILE_ATTRIBUTE_READONLY
                    // files; clear the attribute immediately before retrying unlink.
                    #[allow(clippy::permissions_set_readonly_false)]
                    perms.set_readonly(false);
                    let _ = fs::set_permissions(path, perms);
                    if fs::remove_file(path).is_ok() {
                        return;
                    }
                }
            }
            blocked.push(path.to_path_buf());
        }
        return;
    }
    if let Ok(entries) = fs::read_dir(path) {
        for entry in entries.flatten() {
            remove_dir_recursive_inner(&entry.path(), blocked);
        }
    }
    if fs::remove_dir(path).is_err() && path.exists() {
        blocked.push(path.to_path_buf());
    }
}

/// Gracefully requests `tsubasax-helper` via local IPC to stop `tsubasax-core` and restore Windows
/// system proxy / TUN routes before terminating processes or uninstalling files.
fn graceful_stop_core_via_ipc() {
    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return;
    };
    rt.block_on(async {
        let cfg = tsubasax_ipc::ClientConfig::new(tsubasax_ipc::Endpoint::default_local())
            .with_io_timeout(Duration::from_secs(2));
        let Ok(Ok(mut client)) = tokio::time::timeout(
            Duration::from_secs(2),
            tsubasax_ipc::IpcClient::connect(&cfg),
        )
        .await
        else {
            return;
        };
        let _ = client.handshake("tsubasax-setup", APP_VERSION).await;
        let _ = client.stop_core(3_000).await;
        let _ = client.recover_network(false).await;
    });
}

fn stop_processes_in_dir(target_dir: &Path) {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt as _;

        let current_pid = std::process::id().to_string();
        let ps_exe = crate::platform_win::system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
        let script = r#"
$dir = [System.IO.Path]::GetFullPath($env:TSUBASAX_TARGET_DIR).TrimEnd('\') + '\'
$selfPid = [int]$env:TSUBASAX_SELF_PID
Get-CimInstance Win32_Process -Filter "Name='tsubasax-windows-ui.exe' OR Name='tsubasax-helper.exe' OR Name='tsubasax-core.exe'" -ErrorAction SilentlyContinue |
    Where-Object {
        $_.ProcessId -ne $selfPid -and
        $_.ExecutablePath -and
        $_.ExecutablePath.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase)
    } |
    ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
"#;
        let _ = std::process::Command::new(ps_exe)
            .args(["-NoProfile", "-NonInteractive", "-Command", script])
            .env("TSUBASAX_TARGET_DIR", target_dir)
            .env("TSUBASAX_SELF_PID", current_pid)
            .creation_flags(CREATE_NO_WINDOW)
            .status();
        std::thread::sleep(Duration::from_millis(300));
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = target_dir;
    }
}

#[cfg(target_os = "windows")]
fn register_windows_uninstall_entry(target_dir: &Path, payload_bytes: u64) -> Result<(), String> {
    use winreg::RegKey;
    use winreg::enums::{HKEY_CURRENT_USER, KEY_WRITE};

    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let (key, _) = hkcu
        .create_subkey_with_flags(UNINSTALL_SUBKEY, KEY_WRITE)
        .map_err(|err| err.to_string())?;
    let exe_path = target_dir.join(APP_UI_EXE);
    let icon_path = if target_dir.join(APP_ICON_FILE).is_file() {
        target_dir.join(APP_ICON_FILE)
    } else {
        exe_path.clone()
    };
    let uninstall_cmd = format!(
        "\"{}\" --uninstall-wizard --install-dir \"{}\"",
        exe_path.display(),
        target_dir.display()
    );
    let est_kb = u32::try_from((payload_bytes / 1024).max(1)).unwrap_or(u32::MAX);

    key.set_value("DisplayName", &APP_DISPLAY_NAME)
        .map_err(|err| err.to_string())?;
    key.set_value("DisplayVersion", &APP_VERSION)
        .map_err(|err| err.to_string())?;
    key.set_value("Publisher", &APP_PUBLISHER)
        .map_err(|err| err.to_string())?;
    key.set_value("InstallLocation", &target_dir.to_string_lossy().as_ref())
        .map_err(|err| err.to_string())?;
    key.set_value("DisplayIcon", &icon_path.to_string_lossy().as_ref())
        .map_err(|err| err.to_string())?;
    key.set_value("UninstallString", &uninstall_cmd)
        .map_err(|err| err.to_string())?;
    key.set_value("EstimatedSize", &est_kb)
        .map_err(|err| err.to_string())?;
    key.set_value("NoModify", &1u32)
        .map_err(|err| err.to_string())?;
    key.set_value("NoRepair", &1u32)
        .map_err(|err| err.to_string())?;
    Ok(())
}

#[cfg(target_os = "windows")]
fn remove_windows_uninstall_entry(report: &mut UninstallReport) {
    use winreg::RegKey;
    use winreg::enums::HKEY_CURRENT_USER;

    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    if hkcu.delete_subkey_all(UNINSTALL_SUBKEY).is_ok() {
        report
            .removed_items
            .push("系统已安装应用登记项 (HKCU\\...\\Uninstall\\TsubasaX)".to_string());
    }
}

#[cfg(target_os = "windows")]
fn create_windows_shortcuts(target_dir: &Path, create_desktop: bool) -> Result<(), String> {
    use std::os::windows::process::CommandExt as _;

    let exe_path = target_dir.join(APP_UI_EXE);
    let icon_path = if target_dir.join(APP_ICON_FILE).is_file() {
        target_dir.join(APP_ICON_FILE)
    } else {
        exe_path.clone()
    };
    let ps_exe = crate::platform_win::system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
    let script = r"
$ws = New-Object -ComObject WScript.Shell
$programs = [Environment]::GetFolderPath('Programs')
$startDir = Join-Path $programs 'TsubasaX'
New-Item -ItemType Directory -Force -Path $startDir | Out-Null
$startLnk = $ws.CreateShortcut((Join-Path $startDir 'TsubasaX.lnk'))
$startLnk.TargetPath = $env:TSUBASAX_EXE
$startLnk.WorkingDirectory = $env:TSUBASAX_DIR
$startLnk.IconLocation = $env:TSUBASAX_ICON
$startLnk.Description = 'TsubasaX'
$startLnk.Save()

if ($env:TSUBASAX_DESKTOP -eq '1') {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $deskLnk = $ws.CreateShortcut((Join-Path $desktop 'TsubasaX.lnk'))
    $deskLnk.TargetPath = $env:TSUBASAX_EXE
    $deskLnk.WorkingDirectory = $env:TSUBASAX_DIR
    $deskLnk.IconLocation = $env:TSUBASAX_ICON
    $deskLnk.Description = 'TsubasaX'
    $deskLnk.Save()
}
";
    let output = std::process::Command::new(ps_exe)
        .args(["-NoProfile", "-NonInteractive", "-Command", script])
        .env("TSUBASAX_EXE", &exe_path)
        .env("TSUBASAX_DIR", target_dir)
        .env("TSUBASAX_ICON", &icon_path)
        .env("TSUBASAX_DESKTOP", if create_desktop { "1" } else { "0" })
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|err| err.to_string())?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).trim().to_string());
    }
    Ok(())
}

#[cfg(target_os = "windows")]
fn remove_windows_shortcuts(report: &mut UninstallReport) {
    use std::os::windows::process::CommandExt as _;

    // Resolve real Known Folders (handles OneDrive-redirected Desktop cleanly).
    let ps_exe = crate::platform_win::system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
    let output = std::process::Command::new(ps_exe)
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "Write-Output ([Environment]::GetFolderPath('Programs')); Write-Output ([Environment]::GetFolderPath('Desktop'))",
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .output();

    let (programs_dir, desktop_dir) = if let Ok(out) = output
        && out.status.success()
    {
        let text = String::from_utf8_lossy(&out.stdout);
        let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
        (
            lines.next().map(PathBuf::from),
            lines.next().map(PathBuf::from),
        )
    } else {
        (
            std::env::var_os("APPDATA").map(|a| {
                PathBuf::from(a)
                    .join("Microsoft")
                    .join("Windows")
                    .join("Start Menu")
                    .join("Programs")
            }),
            std::env::var_os("USERPROFILE").map(|p| PathBuf::from(p).join("Desktop")),
        )
    };

    if let Some(programs) = programs_dir {
        let start_dir = programs.join("TsubasaX");
        if start_dir.exists() && remove_dir_safe(&start_dir).is_ok() {
            report
                .removed_items
                .push(format!("开始菜单快捷方式: {}", start_dir.display()));
        }
    }
    if let Some(desktop) = desktop_dir {
        let desktop_lnk = desktop.join("TsubasaX.lnk");
        if desktop_lnk.is_file() && fs::remove_file(&desktop_lnk).is_ok() {
            report
                .removed_items
                .push(format!("桌面快捷方式: {}", desktop_lnk.display()));
        }
    }
}

#[cfg(target_os = "windows")]
fn install_helper_service_from_dir(target_dir: &Path) -> Result<(), String> {
    let helper_exe = target_dir.join(APP_HELPER_EXE);
    let core_exe = target_dir.join(APP_CORE_EXE);
    if !helper_exe.is_file() || !core_exe.is_file() {
        return Err("缺少 tsubasax-helper.exe 或 tsubasax-core.exe".to_string());
    }
    if !crate::platform_win::is_in_admin_controlled_dir(&helper_exe)
        || !crate::platform_win::is_in_admin_controlled_dir(&core_exe)
    {
        return Err(
            "拒绝从普通用户可写目录注册 LocalSystem 特权服务（防止本地提权风险）。请安装至 Program Files 后启用。"
                .to_string(),
        );
    }
    let state_dir = crate::platform_win::service_state_dir();
    let profiles_dir = crate::platform_win::service_profiles_dir();
    let _ = fs::create_dir_all(&state_dir);
    let _ = fs::create_dir_all(&profiles_dir);
    let args = vec![
        "--install-service".to_string(),
        "--core-binary".to_string(),
        core_exe.to_string_lossy().into_owned(),
        "--state-dir".to_string(),
        state_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        state_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        profiles_dir.to_string_lossy().into_owned(),
        "--ui-crash-policy".to_string(),
        "rollback:5".to_string(),
    ];
    crate::platform_win::run_elevated_process(&helper_exe, &args)
}

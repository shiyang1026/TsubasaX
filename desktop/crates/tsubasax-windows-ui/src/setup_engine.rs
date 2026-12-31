use std::fmt::Write as _;
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use serde::{Deserialize, Serialize};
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
const URL_SCHEMES: &[&str] = &["tsubasa", "tsubasax"];
#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const WAIT_PID_TIMEOUT: Duration = Duration::from_secs(10);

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

#[allow(clippy::struct_excessive_bools)]
#[derive(Debug, Clone)]
pub struct InstallOptions {
    pub payload_dir: PathBuf,
    pub target_dir: PathBuf,
    pub create_desktop_shortcut: bool,
    pub install_helper_service: bool,
    pub sandbox_mode: bool,
    pub skip_user_shell_registration: bool,
    pub legacy_install_dir: Option<PathBuf>,
    pub user_data_dir: Option<PathBuf>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstallReceipt {
    pub install_dir: PathBuf,
    pub app_exe: PathBuf,
    pub upgraded: bool,
    pub files_installed: usize,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum ElevatedInstallOutcome {
    Ok(InstallReceipt),
    Err(InstallError),
}

#[derive(Debug, Clone)]
pub struct InPlaceUpdateOptions {
    pub payload_dir: PathBuf,
    pub target_dir: PathBuf,
    pub wait_pid: Option<u32>,
    pub new_version: Option<String>,
    pub relaunch: bool,
    pub sandbox_mode: bool,
}

#[must_use]
pub fn update_staging_dir(version: &str) -> PathBuf {
    let sanitized: String = version
        .trim()
        .trim_start_matches('v')
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let folder = if sanitized.is_empty() {
        format!("v-{}", Uuid::new_v4().simple())
    } else {
        format!("v{sanitized}")
    };
    std::env::temp_dir().join("tsubasax-updates").join(folder)
}

#[derive(Debug, Clone)]
pub struct InPlaceUpdateReceipt {
    pub target_dir: PathBuf,
    pub app_exe: PathBuf,
    pub files_updated: usize,
    pub portable_preserved: bool,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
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
pub fn default_program_files_install_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Some(pf) = std::env::var_os("ProgramFiles") {
            return PathBuf::from(pf).join("TsubasaX");
        }
        PathBuf::from(r"C:\Program Files\TsubasaX")
    }
    #[cfg(not(target_os = "windows"))]
    {
        default_per_user_install_dir()
    }
}

#[must_use]
pub fn default_install_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        default_program_files_install_dir()
    }
    #[cfg(not(target_os = "windows"))]
    {
        default_per_user_install_dir()
    }
}

#[must_use]
pub fn resolve_initial_install_dir(explicit: Option<&Path>, registered: Option<&Path>) -> PathBuf {
    resolve_initial_install_dir_with(
        explicit,
        registered,
        target_supports_privileged_service,
        default_install_dir,
    )
}

fn resolve_initial_install_dir_with(
    explicit: Option<&Path>,
    registered: Option<&Path>,
    supports_service: impl Fn(&Path) -> bool,
    fallback_default: impl FnOnce() -> PathBuf,
) -> PathBuf {
    if let Some(dir) = explicit {
        return dir.to_path_buf();
    }
    if let Some(dir) = registered
        && supports_service(dir)
    {
        return dir.to_path_buf();
    }
    fallback_default()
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
        use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ};

        for hive in [HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER] {
            let root = RegKey::predef(hive);
            let Ok(key) = root.open_subkey_with_flags(UNINSTALL_SUBKEY, KEY_READ) else {
                continue;
            };
            let Ok(raw) = key.get_value::<String, _>("InstallLocation") else {
                continue;
            };
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                return Some(PathBuf::from(trimmed));
            }
        }
        None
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
    let legacy_dir = opts
        .legacy_install_dir
        .as_deref()
        .or(registered.as_deref())
        .filter(|old| {
            validate_install_path(&old.to_string_lossy()).is_ok()
                && !paths_equivalent(old, &target)
                && !is_path_within(&opts.payload_dir, old)
                && !is_path_within(old, &target)
                && !is_path_within(&target, old)
                && old.join(APP_UI_EXE).is_file()
                && old.join(APP_HELPER_EXE).is_file()
                && !is_portable_directory(old)
        })
        .map(Path::to_path_buf);

    let target_exists = target.exists();
    let upgraded = target.join(APP_UI_EXE).is_file() || legacy_dir.is_some();
    let mut helper_service_stopped = false;
    if !opts.sandbox_mode {
        if target.join(APP_UI_EXE).is_file() || legacy_dir.is_some() {
            graceful_stop_core_via_ipc();
        }
        if target_exists && target_supports_privileged_service(&target) {
            helper_service_stopped = stop_helper_service_if_running(&mut warnings);
        }
        if target_exists {
            stop_processes_in_dir(&target);
        }
        if let Some(old) = &legacy_dir {
            stop_processes_in_dir(old);
        }
    }
    if target_exists && let Err(err) = rename_with_windows_retry(&target, &backup_dir) {
        let _ = remove_dir_safe(&stage_dir);
        if helper_service_stopped {
            restart_helper_service(&mut warnings);
        }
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

    if let Err(err) = rename_with_windows_retry(&stage_dir, &target) {
        let _ = remove_dir_safe(&stage_dir);
        let mut retained_backup = None;
        if target_exists && rename_with_windows_retry(&backup_dir, &target).is_err() {
            retained_backup = Some(backup_dir.clone());
        }
        if helper_service_stopped {
            restart_helper_service(&mut warnings);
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
            if !opts.skip_user_shell_registration {
                warnings.extend(register_current_user_shell_entries(
                    &target,
                    opts.create_desktop_shortcut,
                ));
            }
            if opts.install_helper_service {
                emit(86, "正在通过管理员授权注册 TsubasaXHelper 特权服务…");
                if let Err(err) =
                    install_helper_service_from_dir(&target, opts.user_data_dir.as_deref())
                {
                    warnings.push(format!("特权服务未注册（可稍后在应用设置内安装）: {err}"));
                }
            } else if helper_service_stopped {
                restart_helper_service(&mut warnings);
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
    if !opts.sandbox_mode
        && let Some(old) = &legacy_dir
        && let Err(blocked) = remove_dir_safe(old)
    {
        warnings.push(format!(
            "旧版用户目录安装残留暂未完全清理（{} 个文件被占用）: {}",
            blocked.len(),
            old.display()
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
                report.removed_items.extend(unregister_url_schemes());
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

pub fn register_url_schemes(exe_path: &Path) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        use winreg::RegKey;
        use winreg::enums::{HKEY_CURRENT_USER, KEY_WRITE};

        let hkcu = RegKey::predef(HKEY_CURRENT_USER);
        let icon_value = format!("\"{}\",0", exe_path.display());
        let command_value = format!("\"{}\" --open-url \"%1\"", exe_path.display());

        for scheme in URL_SCHEMES {
            let base_subkey = format!(r"Software\Classes\{scheme}");
            let (scheme_key, _) = hkcu
                .create_subkey_with_flags(&base_subkey, KEY_WRITE)
                .map_err(|err| format!("创建注册表键 HKCU\\{base_subkey} 失败: {err}"))?;
            scheme_key
                .set_value("", &"URL:TsubasaX Protocol")
                .map_err(|err| format!("写入 {scheme} 协议描述失败: {err}"))?;
            scheme_key
                .set_value("URL Protocol", &"")
                .map_err(|err| format!("写入 {scheme} URL Protocol 标记失败: {err}"))?;

            let (icon_key, _) = scheme_key
                .create_subkey_with_flags("DefaultIcon", KEY_WRITE)
                .map_err(|err| format!("创建 {scheme} DefaultIcon 键失败: {err}"))?;
            icon_key
                .set_value("", &icon_value)
                .map_err(|err| format!("写入 {scheme} DefaultIcon 值失败: {err}"))?;

            let (cmd_key, _) = scheme_key
                .create_subkey_with_flags(r"shell\open\command", KEY_WRITE)
                .map_err(|err| format!("创建 {scheme} 打开命令键失败: {err}"))?;
            cmd_key
                .set_value("", &command_value)
                .map_err(|err| format!("写入 {scheme} 打开命令失败: {err}"))?;
        }
        Ok(())
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = exe_path;
        Ok(())
    }
}

#[must_use]
pub fn unregister_url_schemes() -> Vec<String> {
    #[cfg(target_os = "windows")]
    {
        use winreg::RegKey;
        use winreg::enums::HKEY_CURRENT_USER;

        let hkcu = RegKey::predef(HKEY_CURRENT_USER);
        let mut removed = Vec::new();
        for scheme in URL_SCHEMES {
            let subkey = format!(r"Software\Classes\{scheme}");
            if hkcu.delete_subkey_all(&subkey).is_ok() {
                removed.push(format!("URL 协议处理程序 (HKCU\\{subkey})"));
            }
        }
        removed
    }
    #[cfg(not(target_os = "windows"))]
    {
        Vec::new()
    }
}

pub fn run_in_place_update(
    opts: &InPlaceUpdateOptions,
    on_progress: impl Fn(InstallProgress),
) -> Result<InPlaceUpdateReceipt, InstallError> {
    let emit = |percent: u8, msg: &str| {
        on_progress(InstallProgress {
            percent,
            message: msg.to_string(),
        });
    };

    emit(5, "正在校验更新载荷与目标目录…");
    let (target, files_to_update, portable_preserved) = validate_in_place_update_preflight(opts)?;
    let app_exe = target.join(APP_UI_EXE);
    let mut warnings = Vec::new();
    let mut helper_service_stopped = false;

    if let Some(pid) = opts.wait_pid
        && pid != 0
        && pid != std::process::id()
    {
        emit(14, "正在等待当前 TsubasaX 进程退出…");
        wait_for_process_exit(pid, WAIT_PID_TIMEOUT);
    }

    if !opts.sandbox_mode {
        emit(20, "正在停止代理核心与残留进程…");
        graceful_stop_core_via_ipc();
        if !portable_preserved {
            helper_service_stopped = stop_helper_service_if_running(&mut warnings);
        }
        stop_processes_in_dir(&target);
    }

    let tx_id = Uuid::new_v4().simple().to_string();
    let backup_dir = target.join(format!(".tsubasax-update-backup-{tx_id}"));

    emit(32, "正在备份现有程序文件…");
    let backup_plan = match backup_existing_whitelist_files(&target, &backup_dir, &files_to_update)
    {
        Ok(plan) => plan,
        Err(err) => {
            recover_after_update_failure(helper_service_stopped, opts.relaunch, &app_exe);
            return Err(err);
        }
    };

    let files_updated = match replace_whitelist_files_with_rollback(
        &opts.payload_dir,
        &target,
        &backup_dir,
        &backup_plan,
        &tx_id,
        &emit,
    ) {
        Ok(count) => count,
        Err(err) => {
            recover_after_update_failure(helper_service_stopped, opts.relaunch, &app_exe);
            return Err(err);
        }
    };

    emit(84, "正在清理更新备份与暂存目录…");
    if let Err(blocked) = remove_dir_safe(&backup_dir) {
        warnings.push(format!(
            "更新备份目录暂未完全清理（{} 个文件被占用）: {}",
            blocked.len(),
            backup_dir.display()
        ));
    }
    cleanup_temp_update_staging(&opts.payload_dir, &mut warnings);

    if helper_service_stopped {
        emit(88, "正在重新启动 TsubasaXHelper 特权服务…");
        restart_helper_service(&mut warnings);
    }

    if !portable_preserved && !opts.sandbox_mode {
        emit(92, "正在刷新系统登记与 URL 协议指向…");
        #[cfg(target_os = "windows")]
        {
            let payload_bytes = calculate_payload_bytes(&target);
            if let Err(err) = update_windows_uninstall_metadata(
                &target,
                payload_bytes,
                opts.new_version.as_deref(),
            ) {
                warnings.push(format!("刷新已安装应用登记信息失败: {err}"));
            }
            if let Err(err) = register_url_schemes(&app_exe) {
                warnings.push(format!(
                    "刷新 URL 协议 (tsubasa:// / tsubasax://) 失败: {err}"
                ));
            }
        }
    }

    if opts.relaunch {
        emit(96, "正在启动更新后的 TsubasaX…");
        if let Err(err) = launch_installed_app(&app_exe) {
            warnings.push(format!("更新已完成但自动重启失败: {err}"));
        }
    }

    emit(100, "更新已完成");
    Ok(InPlaceUpdateReceipt {
        target_dir: target,
        app_exe,
        files_updated,
        portable_preserved,
        warnings,
    })
}

fn recover_after_update_failure(helper_service_stopped: bool, relaunch: bool, app_exe: &Path) {
    if helper_service_stopped {
        let mut ignored = Vec::new();
        restart_helper_service(&mut ignored);
    }
    if relaunch {
        let _ = launch_installed_app(app_exe);
    }
}

fn is_windows_temp_dir_chain(dir: &Path) -> bool {
    let lower = dir
        .to_string_lossy()
        .replace('/', "\\")
        .to_ascii_lowercase();
    lower.contains(r"\appdata\local\temp\") || lower.ends_with(r"\appdata\local\temp")
}

fn cleanup_temp_update_staging(payload_dir: &Path, warnings: &mut Vec<String>) {
    let staging_root = std::env::temp_dir().join("tsubasax-updates");
    let dir_to_remove = if is_path_within(payload_dir, &staging_root) {
        payload_dir
            .parent()
            .filter(|p| !paths_equivalent(p, &staging_root) && is_path_within(p, &staging_root))
            .unwrap_or(payload_dir)
    } else if let Some(version_dir) = payload_dir.parent()
        && let Some(updates_root) = version_dir.parent()
        && updates_root
            .file_name()
            .is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case("tsubasax-updates"))
        && is_windows_temp_dir_chain(updates_root)
    {
        // Support over-the-shoulder UAC where the invoking user's %TEMP% differs from admin's %TEMP%.
        version_dir
    } else {
        return;
    };
    if let Err(blocked) = remove_dir_safe(dir_to_remove) {
        warnings.push(format!(
            "更新暂存目录未完全清理（{} 个文件被占用）: {}",
            blocked.len(),
            dir_to_remove.display()
        ));
    }
}

fn stop_helper_service_if_running(warnings: &mut Vec<String>) -> bool {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt as _;

        if crate::platform_win::is_helper_service_stopped_or_absent() {
            return false;
        }
        let sc_exe = crate::platform_win::system32_binary("sc.exe");
        let direct_ok = std::process::Command::new(&sc_exe)
            .args(["stop", "TsubasaXHelper"])
            .creation_flags(CREATE_NO_WINDOW)
            .status()
            .is_ok_and(|s| s.success());
        if !direct_ok {
            if crate::platform_win::is_process_elevated() {
                warnings.push("停止 TsubasaXHelper 特权服务失败".to_string());
                return false;
            }
            let args = vec!["stop".to_string(), "TsubasaXHelper".to_string()];
            if let Err(err) = crate::platform_win::run_elevated_process(&sc_exe, &args) {
                warnings.push(format!("停止 TsubasaXHelper 特权服务失败: {err}"));
                return false;
            }
        }
        for _ in 0..50 {
            if crate::platform_win::is_helper_service_stopped_or_absent() {
                break;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        true
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = warnings;
        false
    }
}

fn restart_helper_service(warnings: &mut Vec<String>) {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt as _;

        let sc_exe = crate::platform_win::system32_binary("sc.exe");
        let direct_ok = std::process::Command::new(&sc_exe)
            .args(["start", "TsubasaXHelper"])
            .creation_flags(CREATE_NO_WINDOW)
            .status()
            .is_ok_and(|s| s.success());
        if !direct_ok {
            if crate::platform_win::is_process_elevated() {
                warnings.push("重启 TsubasaXHelper 特权服务失败".to_string());
                return;
            }
            let args = vec!["start".to_string(), "TsubasaXHelper".to_string()];
            if let Err(err) = crate::platform_win::run_elevated_process(&sc_exe, &args) {
                warnings.push(format!("重启 TsubasaXHelper 特权服务失败: {err}"));
            }
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = warnings;
    }
}

#[cfg(target_os = "windows")]
pub fn relaunch_updater_from_temp(
    payload_dir: &Path,
    target_dir: &Path,
    new_version: Option<&str>,
) -> Result<(), String> {
    let current_exe =
        std::env::current_exe().map_err(|err| format!("无法获取当前程序路径: {err}"))?;
    let current_pid = std::process::id();
    let temp_exe = std::env::temp_dir().join(format!("tsubasax-updater-{current_pid}.exe"));
    fs::copy(&current_exe, &temp_exe)
        .map_err(|err| format!("无法复制临时更新程序至 {}: {err}", temp_exe.display()))?;

    let mut args = vec![
        "--apply-update".to_string(),
        "--payload-dir".to_string(),
        payload_dir.to_string_lossy().into_owned(),
        "--install-dir".to_string(),
        target_dir.to_string_lossy().into_owned(),
        "--wait-pid".to_string(),
        current_pid.to_string(),
        "--cleanup-self".to_string(),
    ];
    if let Some(version) = new_version.map(str::trim).filter(|v| !v.is_empty()) {
        args.push("--new-version".to_string());
        args.push(version.to_string());
    }

    let spawn_res = if target_supports_privileged_service(target_dir)
        && !crate::platform_win::is_process_elevated()
    {
        crate::platform_win::spawn_elevated_process_detached(&temp_exe, &args)
    } else {
        std::process::Command::new(&temp_exe)
            .args(&args)
            .spawn()
            .map(|_| ())
            .map_err(|err| format!("启动临时更新进程失败: {err}"))
    };
    if spawn_res.is_err() {
        let _ = fs::remove_file(&temp_exe);
    }
    spawn_res
}

/// Launches an elevated headless `--apply-install` worker so an unelevated GPUI setup
/// wizard can install into `Program Files` with a single UAC prompt while preserving
/// current-user shortcuts, URL schemes, and non-elevated app launch afterwards.
#[cfg(target_os = "windows")]
pub fn run_elevated_install_via_worker(
    opts: &InstallOptions,
    on_progress: impl Fn(InstallProgress),
) -> Result<InstallReceipt, InstallError> {
    let emit = |percent: u8, msg: &str| {
        on_progress(InstallProgress {
            percent,
            message: msg.to_string(),
        });
    };

    emit(10, "正在请求管理员权限以安装至受保护目录…");
    let current_exe = std::env::current_exe().map_err(|err| InstallError {
        summary: "无法定位安装程序路径。".to_string(),
        detail: err.to_string(),
        backup_dir: None,
    })?;
    let result_file = std::env::temp_dir().join(format!(
        "tsubasax-install-result-{}.json",
        Uuid::new_v4().simple()
    ));
    // Pre-create with the invoking standard user's ownership so over-the-shoulder UAC
    // still lets the unelevated wizard read and remove the file afterwards.
    let _ = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&result_file);

    let mut args = vec![
        "--apply-install".to_string(),
        "--payload-dir".to_string(),
        opts.payload_dir.to_string_lossy().into_owned(),
        "--install-dir".to_string(),
        opts.target_dir.to_string_lossy().into_owned(),
        "--skip-user-shell-registration".to_string(),
        "--result-file".to_string(),
        result_file.to_string_lossy().into_owned(),
    ];
    if opts.install_helper_service {
        args.push("--install-helper-service".to_string());
    }
    if !opts.create_desktop_shortcut {
        args.push("--no-desktop-shortcut".to_string());
    }
    if let Some(legacy) = &opts.legacy_install_dir {
        args.push("--legacy-dir".to_string());
        args.push(legacy.to_string_lossy().into_owned());
    }
    if let Some(data_dir) = &opts.user_data_dir {
        args.push("--user-data-dir".to_string());
        args.push(data_dir.to_string_lossy().into_owned());
    }

    emit(35, "等待管理员授权并写入 Program Files…");
    let run_res = crate::platform_win::run_elevated_process(&current_exe, &args);
    let parsed = fs::read_to_string(&result_file)
        .ok()
        .and_then(|raw| serde_json::from_str::<ElevatedInstallOutcome>(&raw).ok());
    let _ = fs::remove_file(&result_file);

    match (run_res, parsed) {
        (_, Some(ElevatedInstallOutcome::Ok(mut receipt))) => {
            emit(92, "正在创建当前用户快捷方式与协议关联…");
            receipt.warnings.extend(register_current_user_shell_entries(
                &receipt.install_dir,
                opts.create_desktop_shortcut,
            ));
            emit(100, "安装已完成");
            Ok(receipt)
        }
        (_, Some(ElevatedInstallOutcome::Err(err))) => Err(err),
        (Ok(()), None) => Err(InstallError {
            summary: "提权安装子进程未返回安装结果。".to_string(),
            detail: format!("未找到或无法解析结果文件: {}", result_file.display()),
            backup_dir: None,
        }),
        (Err(err), None) => Err(InstallError {
            summary: "需要管理员授权才能安装到 Program Files。".to_string(),
            detail: err,
            backup_dir: None,
        }),
    }
}

/// If the current executable resides inside `install_dir`, or if uninstalling from a
/// protected `Program Files` directory requires UAC elevation, copies itself to `%TEMP%`
/// and spawns the temporary copy (elevated when needed) so `install_dir` can be removed
/// cleanly without self-locking or permission failures.
#[cfg(target_os = "windows")]
pub fn relaunch_uninstaller_from_temp_if_needed(
    install_dir: &Path,
    sandbox_mode: bool,
    theme_arg: Option<&str>,
) -> Result<bool, String> {
    let current_exe =
        std::env::current_exe().map_err(|err| format!("无法获取当前程序路径: {err}"))?;
    let needs_elevation = !sandbox_mode
        && target_supports_privileged_service(install_dir)
        && !crate::platform_win::is_process_elevated();
    if !is_path_within(&current_exe, install_dir) && !needs_elevation {
        return Ok(false);
    }

    let temp_exe =
        std::env::temp_dir().join(format!("tsubasax-uninstall-{}.exe", std::process::id()));
    fs::copy(&current_exe, &temp_exe)
        .map_err(|err| format!("无法复制临时卸载程序至 {}: {err}", temp_exe.display()))?;

    let mut args = vec![
        "--uninstall-wizard".to_string(),
        "--install-dir".to_string(),
        install_dir.to_string_lossy().into_owned(),
        "--cleanup-self".to_string(),
    ];
    if sandbox_mode {
        args.push("--sandbox".to_string());
    }
    if let Some(theme) = theme_arg {
        args.push("--theme".to_string());
        args.push(theme.to_string());
    }

    let spawn_res = if needs_elevation {
        crate::platform_win::spawn_elevated_process_detached(&temp_exe, &args)
    } else {
        std::process::Command::new(&temp_exe)
            .args(&args)
            .spawn()
            .map(|_| ())
            .map_err(|err| format!("启动临时卸载向导失败: {err}"))
    };
    if spawn_res.is_err() {
        let _ = fs::remove_file(&temp_exe);
    }
    spawn_res.map(|()| true)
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
    let allowed_prefix =
        name.starts_with("tsubasax-uninstall-") || name.starts_with("tsubasax-updater-");
    let in_temp_dir = is_path_within(&exe, &std::env::temp_dir())
        || exe.parent().is_some_and(is_windows_temp_dir_chain);
    if !allowed_prefix || !in_temp_dir {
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
    #[cfg(target_os = "windows")]
    {
        crate::platform_win::launch_de_elevated(app_exe)
    }
    #[cfg(not(target_os = "windows"))]
    {
        let mut cmd = std::process::Command::new(app_exe);
        if let Some(parent) = app_exe.parent() {
            cmd.current_dir(parent);
        }
        cmd.spawn()
            .map(|_| ())
            .map_err(|err| format!("无法启动 TsubasaX ({}): {err}", app_exe.display()))
    }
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
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_WRITE};

    let machine_wide = target_supports_privileged_service(target_dir);
    let root = RegKey::predef(if machine_wide {
        HKEY_LOCAL_MACHINE
    } else {
        HKEY_CURRENT_USER
    });
    let (key, _) = root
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

    if machine_wide {
        let _ = RegKey::predef(HKEY_CURRENT_USER).delete_subkey_all(UNINSTALL_SUBKEY);
    }
    Ok(())
}

#[cfg(target_os = "windows")]
#[must_use]
pub fn register_current_user_shell_entries(
    target_dir: &Path,
    create_desktop_shortcut: bool,
) -> Vec<String> {
    use winreg::RegKey;
    use winreg::enums::HKEY_CURRENT_USER;

    let mut warnings = Vec::new();
    let app_exe = target_dir.join(APP_UI_EXE);
    if let Err(err) = register_url_schemes(&app_exe) {
        warnings.push(format!(
            "注册 URL 协议 (tsubasa:// / tsubasax://) 失败: {err}"
        ));
    }
    if let Err(err) = create_windows_shortcuts(target_dir, create_desktop_shortcut) {
        warnings.push(format!("创建快捷方式失败: {err}"));
    }
    if let Err(err) = crate::platform_win::update_launch_at_startup_target(&app_exe) {
        warnings.push(format!("刷新开机自启路径失败: {err}"));
    }
    if target_supports_privileged_service(target_dir) {
        let _ = RegKey::predef(HKEY_CURRENT_USER).delete_subkey_all(UNINSTALL_SUBKEY);
    }
    warnings
}

#[cfg(target_os = "windows")]
fn remove_windows_uninstall_entry(report: &mut UninstallReport) {
    use winreg::RegKey;
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};

    if RegKey::predef(HKEY_LOCAL_MACHINE)
        .delete_subkey_all(UNINSTALL_SUBKEY)
        .is_ok()
    {
        report
            .removed_items
            .push("系统已安装应用登记项 (HKLM\\...\\Uninstall\\TsubasaX)".to_string());
    }
    if RegKey::predef(HKEY_CURRENT_USER)
        .delete_subkey_all(UNINSTALL_SUBKEY)
        .is_ok()
    {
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
fn install_helper_service_from_dir(
    target_dir: &Path,
    invoking_user_data_dir: Option<&Path>,
) -> Result<(), String> {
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
    let mut args = vec![
        "--install-service".to_string(),
        "--endpoint".to_string(),
        tsubasax_ipc::Endpoint::default_local().to_string(),
        "--core-binary".to_string(),
        core_exe.to_string_lossy().into_owned(),
        "--state-dir".to_string(),
        state_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        state_dir.to_string_lossy().into_owned(),
        "--allowed-root".to_string(),
        profiles_dir.to_string_lossy().into_owned(),
    ];
    let resolved_user_data = invoking_user_data_dir.map(Path::to_path_buf).or_else(|| {
        crate::storage::AppPaths::resolve_default()
            .ok()
            .filter(|p| !p.portable)
            .map(|p| p.data_dir)
    });
    if let Some(data_dir) = resolved_user_data {
        args.push("--allowed-root".to_string());
        args.push(data_dir.to_string_lossy().into_owned());
    }
    args.push("--ui-crash-policy".to_string());
    args.push("rollback:5".to_string());
    crate::platform_win::run_maybe_elevated_process(&helper_exe, &args)
}

fn validate_in_place_update_preflight(
    opts: &InPlaceUpdateOptions,
) -> Result<(PathBuf, Vec<&'static str>, bool), InstallError> {
    for req in REQUIRED_PAYLOAD_FILES {
        let src = opts.payload_dir.join(req);
        if !src.is_file() {
            return Err(InstallError {
                summary: "更新包缺少必要程序文件。".to_string(),
                detail: format!("未找到更新载荷文件: {}", src.display()),
                backup_dir: None,
            });
        }
    }

    // In-place updates must preserve portable installations, so validate path safety
    // without calling validate_install_path_and_ownership (which rejects .portable).
    let target =
        validate_install_path(&opts.target_dir.to_string_lossy()).map_err(|msg| InstallError {
            summary: msg.clone(),
            detail: format!(
                "更新目标路径校验失败: {} -> {msg}",
                opts.target_dir.display()
            ),
            backup_dir: None,
        })?;

    let meta = fs::symlink_metadata(&target).map_err(|err| InstallError {
        summary: "目标程序目录不存在或无法访问。".to_string(),
        detail: format!("{}: {err}", target.display()),
        backup_dir: None,
    })?;
    if is_reparse_or_symlink(&meta) || !meta.is_dir() {
        return Err(InstallError {
            summary: "目标路径不是普通文件夹。".to_string(),
            detail: target.display().to_string(),
            backup_dir: None,
        });
    }
    if !target.join(APP_UI_EXE).is_file() {
        return Err(InstallError {
            summary: "目标目录未包含 TsubasaX 主程序，拒绝执行原地更新。".to_string(),
            detail: format!("缺少 {}", target.join(APP_UI_EXE).display()),
            backup_dir: None,
        });
    }
    if is_path_within(&opts.payload_dir, &target) || is_path_within(&target, &opts.payload_dir) {
        return Err(InstallError {
            summary: "更新载荷目录不能与目标程序目录重叠或嵌套。".to_string(),
            detail: format!(
                "载荷目录 {} 与目标目录 {} 存在包含关系",
                opts.payload_dir.display(),
                target.display()
            ),
            backup_dir: None,
        });
    }
    verify_directory_writable(&target).map_err(|msg| InstallError {
        summary: msg.clone(),
        detail: format!("目标目录不可写: {} -> {msg}", target.display()),
        backup_dir: None,
    })?;

    let files_to_update: Vec<&'static str> = REQUIRED_PAYLOAD_FILES
        .iter()
        .chain(OPTIONAL_PAYLOAD_FILES.iter())
        .copied()
        .filter(|name| opts.payload_dir.join(name).is_file())
        .collect();
    let portable_preserved = is_portable_directory(&target);

    Ok((target, files_to_update, portable_preserved))
}

fn backup_existing_whitelist_files(
    target: &Path,
    backup_dir: &Path,
    files_to_update: &[&'static str],
) -> Result<Vec<(&'static str, bool)>, InstallError> {
    fs::create_dir_all(backup_dir).map_err(|err| InstallError {
        summary: "无法创建更新备份目录。".to_string(),
        detail: format!("{}: {err}", backup_dir.display()),
        backup_dir: None,
    })?;

    let mut plan = Vec::with_capacity(files_to_update.len());
    for &file_name in files_to_update {
        let dst = target.join(file_name);
        if dst.exists() {
            let meta = fs::symlink_metadata(&dst).map_err(|err| {
                let _ = remove_dir_safe(backup_dir);
                InstallError {
                    summary: "无法读取现有程序文件元数据。".to_string(),
                    detail: format!("{}: {err}", dst.display()),
                    backup_dir: None,
                }
            })?;
            if is_reparse_or_symlink(&meta) || !meta.is_file() {
                let _ = remove_dir_safe(backup_dir);
                return Err(InstallError {
                    summary: "目标目录中存在非普通文件项，已中止更新。".to_string(),
                    detail: dst.display().to_string(),
                    backup_dir: None,
                });
            }
            let backup_path = backup_dir.join(file_name);
            if let Err(err) = fs::copy(&dst, &backup_path) {
                let _ = remove_dir_safe(backup_dir);
                return Err(InstallError {
                    summary: "备份旧版本程序文件失败，未修改任何现有文件。".to_string(),
                    detail: format!(
                        "备份 {} -> {} 失败: {err}",
                        dst.display(),
                        backup_path.display()
                    ),
                    backup_dir: None,
                });
            }
            plan.push((file_name, true));
        } else {
            plan.push((file_name, false));
        }
    }
    Ok(plan)
}

fn replace_whitelist_files_with_rollback(
    payload_dir: &Path,
    target: &Path,
    backup_dir: &Path,
    backup_plan: &[(&'static str, bool)],
    tx_id: &str,
    emit: &impl Fn(u8, &str),
) -> Result<usize, InstallError> {
    let mut replaced: Vec<(&'static str, bool)> = Vec::with_capacity(backup_plan.len());
    let total = backup_plan.len().max(1);

    for (idx, &(file_name, existed_before)) in backup_plan.iter().enumerate() {
        let src = payload_dir.join(file_name);
        let staged_tmp = target.join(format!(".tsubasax-update-tmp-{tx_id}-{file_name}"));
        let dst = target.join(file_name);

        let step_err = match fs::copy(&src, &staged_tmp) {
            Ok(_) => match rename_with_windows_retry(&staged_tmp, &dst) {
                Ok(()) => None,
                Err(err) => {
                    let _ = fs::remove_file(&staged_tmp);
                    Some(format!(
                        "替换 {} 失败: {err}（可能有进程正在占用该文件）",
                        dst.display()
                    ))
                }
            },
            Err(err) => {
                let _ = fs::remove_file(&staged_tmp);
                Some(format!("写入暂存文件 {} 失败: {err}", staged_tmp.display()))
            }
        };

        if let Some(detail) = step_err {
            let rollback_ok = rollback_in_place_update(target, backup_dir, &replaced);
            let retained_backup = if rollback_ok {
                let _ = remove_dir_safe(backup_dir);
                None
            } else {
                Some(backup_dir.to_path_buf())
            };
            return Err(InstallError {
                summary: if retained_backup.is_some() {
                    "原地更新失败且部分文件回滚未完成，已保留备份目录。".to_string()
                } else {
                    "原地更新失败，已自动回滚至原版本文件。".to_string()
                },
                detail,
                backup_dir: retained_backup,
            });
        }

        replaced.push((file_name, existed_before));
        let pct = 38u8.saturating_add(u8::try_from(((idx + 1) * 42) / total).unwrap_or(42));
        emit(pct, &format!("正在更新文件 ({file_name})…"));
    }

    Ok(replaced.len())
}

fn rollback_in_place_update(
    target: &Path,
    backup_dir: &Path,
    replaced: &[(&'static str, bool)],
) -> bool {
    let mut all_ok = true;
    for &(file_name, existed_before) in replaced.iter().rev() {
        let dst = target.join(file_name);
        if existed_before {
            let backup_file = backup_dir.join(file_name);
            if rename_with_windows_retry(&backup_file, &dst).is_err()
                && fs::copy(&backup_file, &dst).is_err()
            {
                all_ok = false;
            }
        } else if dst.exists() && fs::remove_file(&dst).is_err() {
            all_ok = false;
        }
    }
    all_ok
}

fn wait_for_process_exit(pid: u32, timeout: Duration) {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt as _;

        let timeout_ms = u32::try_from(timeout.as_millis()).unwrap_or(10_000);
        let ps_exe = crate::platform_win::system32_binary(r"WindowsPowerShell\v1.0\powershell.exe");
        let script = r"
$p = Get-Process -Id ([int]$env:TSUBASAX_WAIT_PID) -ErrorAction SilentlyContinue
if ($p) {
    $null = $p.WaitForExit([int]$env:TSUBASAX_WAIT_MS)
}
";
        let _ = std::process::Command::new(ps_exe)
            .args(["-NoProfile", "-NonInteractive", "-Command", script])
            .env("TSUBASAX_WAIT_PID", pid.to_string())
            .env("TSUBASAX_WAIT_MS", timeout_ms.to_string())
            .creation_flags(CREATE_NO_WINDOW)
            .status();
    }
    #[cfg(not(target_os = "windows"))]
    {
        let start = std::time::Instant::now();
        let proc_dir = PathBuf::from(format!("/proc/{pid}"));
        while proc_dir.exists() && start.elapsed() < timeout {
            std::thread::sleep(Duration::from_millis(100));
        }
    }
}

#[cfg(target_os = "windows")]
fn update_windows_uninstall_metadata(
    target_dir: &Path,
    payload_bytes: u64,
    new_version: Option<&str>,
) -> Result<(), String> {
    use winreg::RegKey;
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WRITE};

    let est_kb = u32::try_from((payload_bytes / 1024).max(1)).unwrap_or(u32::MAX);
    let display_version = new_version
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .unwrap_or(APP_VERSION);

    for hive in [HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER] {
        let root = RegKey::predef(hive);
        let Ok(key) = root.open_subkey_with_flags(UNINSTALL_SUBKEY, KEY_READ | KEY_WRITE) else {
            continue;
        };
        if let Ok(registered_loc) = key.get_value::<String, _>("InstallLocation")
            && !registered_loc.trim().is_empty()
            && !paths_equivalent(Path::new(registered_loc.trim()), target_dir)
        {
            continue;
        }
        key.set_value("DisplayVersion", &display_version)
            .map_err(|err| err.to_string())?;
        key.set_value("EstimatedSize", &est_kb)
            .map_err(|err| err.to_string())?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn must_ok<T, E: std::fmt::Debug>(res: Result<T, E>, ctx: &str) -> T {
        match res {
            Ok(v) => v,
            Err(err) => panic!("{ctx}: {err:?}"),
        }
    }

    fn setup_test_tempdir() -> tempfile::TempDir {
        // Windows CI service accounts map %TEMP% under C:\Windows\ServiceProfiles,
        // which validate_install_path intentionally rejects as WINDIR.
        let workspace_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .and_then(Path::parent)
            .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")));
        let base = workspace_dir.join("target").join("tmp");
        must_ok(fs::create_dir_all(&base), "create target/tmp");
        must_ok(tempfile::tempdir_in(&base), "tempdir_in target/tmp")
    }

    fn write_payload_files(dir: &Path, suffix: &str) {
        must_ok(fs::create_dir_all(dir), "create dir");
        must_ok(
            fs::write(dir.join(APP_UI_EXE), format!("ui-{suffix}")),
            "write ui",
        );
        must_ok(
            fs::write(dir.join(APP_HELPER_EXE), format!("helper-{suffix}")),
            "write helper",
        );
        must_ok(
            fs::write(dir.join(APP_CORE_EXE), format!("core-{suffix}")),
            "write core",
        );
        must_ok(
            fs::write(dir.join("NOTICE.txt"), format!("notice-{suffix}")),
            "write notice",
        );
    }

    #[test]
    fn in_place_update_replaces_whitelist_and_preserves_portable_data() {
        let root = setup_test_tempdir();
        let target = root.path().join("TsubasaX-Portable");
        let payload = root.path().join("update-payload");

        write_payload_files(&target, "v1");
        must_ok(fs::write(target.join(".portable"), b"1"), "write .portable");
        let data_cfg_dir = target.join("data").join("config");
        must_ok(fs::create_dir_all(&data_cfg_dir), "create data dir");
        must_ok(
            fs::write(data_cfg_dir.join("config.json"), br#"{"profile":"keep"}"#),
            "write user config",
        );

        write_payload_files(&payload, "v2");
        must_ok(
            fs::write(payload.join("THIRD-PARTY-LICENSES.txt"), b"licenses-v2"),
            "write new optional file",
        );
        must_ok(
            fs::write(payload.join(".portable"), b"should-not-overwrite"),
            "write decoy portable",
        );

        let opts = InPlaceUpdateOptions {
            payload_dir: payload,
            target_dir: target.clone(),
            wait_pid: None,
            new_version: Some("1.2.3".to_string()),
            relaunch: false,
            sandbox_mode: true,
        };
        let receipt = must_ok(run_in_place_update(&opts, |_| {}), "run in-place update");

        assert!(receipt.portable_preserved);
        assert_eq!(receipt.files_updated, 5);
        assert_eq!(receipt.app_exe, target.join(APP_UI_EXE));
        assert_eq!(
            must_ok(fs::read_to_string(target.join(APP_UI_EXE)), "read ui"),
            "ui-v2"
        );
        assert_eq!(
            must_ok(
                fs::read_to_string(target.join(APP_HELPER_EXE)),
                "read helper"
            ),
            "helper-v2"
        );
        assert_eq!(
            must_ok(fs::read_to_string(target.join(APP_CORE_EXE)), "read core"),
            "core-v2"
        );
        assert_eq!(
            must_ok(
                fs::read_to_string(target.join("THIRD-PARTY-LICENSES.txt")),
                "read optional"
            ),
            "licenses-v2"
        );
        assert_eq!(
            must_ok(fs::read(target.join(".portable")), "read .portable"),
            b"1"
        );
        assert_eq!(
            must_ok(
                fs::read(data_cfg_dir.join("config.json")),
                "read portable config"
            ),
            br#"{"profile":"keep"}"#
        );

        let leftover_backups: Vec<_> = must_ok(fs::read_dir(&target), "read target dir")
            .filter_map(Result::ok)
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with(".tsubasax-update-")
            })
            .collect();
        assert!(leftover_backups.is_empty());
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn in_place_update_rolls_back_all_files_when_replace_is_blocked() {
        use std::os::windows::fs::OpenOptionsExt as _;

        let root = setup_test_tempdir();
        let target = root.path().join("TsubasaX-Locked");
        let payload = root.path().join("payload-v2");

        write_payload_files(&target, "v1");
        must_ok(fs::write(target.join(".portable"), b"1"), "write .portable");
        write_payload_files(&payload, "v2");
        must_ok(
            fs::write(payload.join("THIRD-PARTY-LICENSES.txt"), b"added-v2"),
            "write added optional",
        );

        // Hold FILE_SHARE_READ only on core exe (mirrors a running executable on Windows):
        // backup copy succeeds, UI & helper get replaced first, then core rename fails and triggers rollback.
        let lock_guard = must_ok(
            OpenOptions::new()
                .read(true)
                .share_mode(1)
                .open(target.join(APP_CORE_EXE)),
            "lock core exe",
        );

        let opts = InPlaceUpdateOptions {
            payload_dir: payload,
            target_dir: target.clone(),
            wait_pid: None,
            new_version: Some("1.2.3".to_string()),
            relaunch: false,
            sandbox_mode: true,
        };
        let Err(err) = run_in_place_update(&opts, |_| {}) else {
            panic!("expected update failure when core exe is locked");
        };
        assert!(err.backup_dir.is_none());

        drop(lock_guard);

        // Already-replaced files MUST be rolled back to v1; newly added optional file MUST not linger.
        assert_eq!(
            must_ok(fs::read_to_string(target.join(APP_UI_EXE)), "read ui"),
            "ui-v1"
        );
        assert_eq!(
            must_ok(
                fs::read_to_string(target.join(APP_HELPER_EXE)),
                "read helper"
            ),
            "helper-v1"
        );
        assert_eq!(
            must_ok(fs::read_to_string(target.join(APP_CORE_EXE)), "read core"),
            "core-v1"
        );
        assert!(!target.join("THIRD-PARTY-LICENSES.txt").exists());
        assert_eq!(
            must_ok(fs::read(target.join(".portable")), "read .portable"),
            b"1"
        );
    }

    #[test]
    fn in_place_update_rejects_missing_app_and_nested_payload() {
        let root = setup_test_tempdir();
        let empty_target = root.path().join("EmptyDir");
        must_ok(fs::create_dir_all(&empty_target), "create empty target");
        let payload = root.path().join("payload");
        write_payload_files(&payload, "v2");

        // Target missing tsubasax-windows-ui.exe
        let opts = InPlaceUpdateOptions {
            payload_dir: payload,
            target_dir: empty_target,
            wait_pid: None,
            new_version: None,
            relaunch: false,
            sandbox_mode: true,
        };
        assert!(run_in_place_update(&opts, |_| {}).is_err());

        // Payload nested inside target
        let target = root.path().join("AppDir");
        write_payload_files(&target, "v1");
        let nested_payload = target.join("nested-payload");
        write_payload_files(&nested_payload, "v2");
        let nested_opts = InPlaceUpdateOptions {
            payload_dir: nested_payload,
            target_dir: target,
            wait_pid: None,
            new_version: None,
            relaunch: false,
            sandbox_mode: true,
        };
        assert!(run_in_place_update(&nested_opts, |_| {}).is_err());
    }

    #[test]
    fn update_staging_dir_sits_in_temp_outside_portable_target_and_cleans_up() {
        let root = setup_test_tempdir();
        let target = root.path().join("TsubasaX-Portable");
        write_payload_files(&target, "v1");
        must_ok(fs::write(target.join(".portable"), b"1"), "write .portable");

        let unique_ver = format!("9.9.9-test-{}", Uuid::new_v4().simple());
        let staging = update_staging_dir(&unique_ver);
        assert!(is_path_within(
            &staging,
            &std::env::temp_dir().join("tsubasax-updates")
        ));
        assert!(!is_path_within(&staging, &target));

        let payload = staging.join("payload");
        write_payload_files(&payload, "v2");

        let opts = InPlaceUpdateOptions {
            payload_dir: payload,
            target_dir: target.clone(),
            wait_pid: None,
            new_version: Some(unique_ver),
            relaunch: false,
            sandbox_mode: true,
        };
        let receipt = must_ok(
            run_in_place_update(&opts, |_| {}),
            "portable update from temp staging dir must succeed",
        );
        assert!(receipt.portable_preserved);
        assert_eq!(
            must_ok(fs::read_to_string(target.join(APP_UI_EXE)), "read ui"),
            "ui-v2"
        );
        assert!(!staging.exists());
    }

    #[test]
    fn resolve_initial_install_dir_migrates_legacy_per_user_and_preserves_program_files() {
        let default_pf = PathBuf::from(r"C:\Program Files\TsubasaX");
        let custom_pf = PathBuf::from(r"D:\Program Files\TsubasaX");
        let legacy_user = PathBuf::from(r"C:\Users\alice\AppData\Local\Programs\TsubasaX");
        let explicit = PathBuf::from(r"E:\Custom\TsubasaX");
        let is_pf = |p: &Path| p.to_string_lossy().contains("Program Files");

        // Explicit CLI --install-dir always wins.
        assert_eq!(
            resolve_initial_install_dir_with(Some(&explicit), Some(&legacy_user), is_pf, || {
                default_pf.clone()
            }),
            explicit
        );
        // Already registered in Program Files is preserved.
        assert_eq!(
            resolve_initial_install_dir_with(None, Some(&custom_pf), is_pf, || default_pf.clone()),
            custom_pf
        );
        // Legacy per-user registration migrates to Program Files default.
        assert_eq!(
            resolve_initial_install_dir_with(None, Some(&legacy_user), is_pf, || default_pf
                .clone()),
            default_pf
        );
        // Fresh installation defaults to Program Files.
        assert_eq!(
            resolve_initial_install_dir_with(None, None, is_pf, || default_pf.clone()),
            default_pf
        );
    }

    #[test]
    fn elevated_install_outcome_json_round_trips_receipt_and_error() {
        let ok_outcome = ElevatedInstallOutcome::Ok(InstallReceipt {
            install_dir: PathBuf::from(r"C:\Program Files\TsubasaX"),
            app_exe: PathBuf::from(r"C:\Program Files\TsubasaX\tsubasax-windows-ui.exe"),
            upgraded: true,
            files_installed: 4,
            warnings: vec!["sample warning".to_string()],
        });
        let raw_ok = must_ok(serde_json::to_string(&ok_outcome), "serialize ok outcome");
        let parsed_ok: ElevatedInstallOutcome =
            must_ok(serde_json::from_str(&raw_ok), "deserialize ok outcome");
        match parsed_ok {
            ElevatedInstallOutcome::Ok(receipt) => {
                assert!(receipt.upgraded);
                assert_eq!(receipt.files_installed, 4);
                assert_eq!(receipt.warnings, vec!["sample warning".to_string()]);
            }
            ElevatedInstallOutcome::Err(err) => panic!("unexpected err: {err:?}"),
        }

        let err_outcome = ElevatedInstallOutcome::Err(InstallError {
            summary: "安装失败".to_string(),
            detail: "access denied".to_string(),
            backup_dir: Some(PathBuf::from(r"C:\Program Files\TsubasaX.old")),
        });
        let raw_err = must_ok(serde_json::to_string(&err_outcome), "serialize err outcome");
        let parsed_err: ElevatedInstallOutcome =
            must_ok(serde_json::from_str(&raw_err), "deserialize err outcome");
        match parsed_err {
            ElevatedInstallOutcome::Err(err) => {
                assert_eq!(err.summary, "安装失败");
                assert_eq!(err.detail, "access denied");
                assert_eq!(
                    err.backup_dir,
                    Some(PathBuf::from(r"C:\Program Files\TsubasaX.old"))
                );
            }
            ElevatedInstallOutcome::Ok(receipt) => panic!("unexpected ok: {receipt:?}"),
        }
    }
}

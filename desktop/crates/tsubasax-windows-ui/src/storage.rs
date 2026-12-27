use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use tempfile::NamedTempFile;
use thiserror::Error;

use crate::model::{AppConfig, DEFAULT_RULESET_CACHE_BUDGET_BYTES};

pub const CONFIG_FILE_NAME: &str = "config.json";
pub const LAST_GOOD_CONFIG_FILE_NAME: &str = "config.last-good.json";
pub const CORE_PROFILE_FILE_NAME: &str = "tsubasax-core.profile.json";
pub const PORTABLE_MARKER_FILE: &str = ".portable";

#[derive(Debug, Error)]
pub enum StorageError {
    #[error("无法确定应用数据目录")]
    MissingBaseDir,
    #[error("文件系统读写失败: {0}")]
    Io(#[from] std::io::Error),
    #[error("配置文件 JSON 解析失败: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppPaths {
    pub portable: bool,
    pub config_dir: PathBuf,
    pub data_dir: PathBuf,
    pub cache_dir: PathBuf,
    pub ruleset_dir: PathBuf,
    pub log_dir: PathBuf,
}

impl AppPaths {
    #[must_use]
    pub fn from_root_dir(root: &Path, portable: bool) -> Self {
        let config_dir = root.join("config");
        let data_dir = root.join("data");
        let cache_dir = root.join("cache");
        let ruleset_dir = cache_dir.join("rulesets");
        let log_dir = root.join("logs");
        Self {
            portable,
            config_dir,
            data_dir,
            cache_dir,
            ruleset_dir,
            log_dir,
        }
    }

    pub fn resolve_default() -> Result<Self, StorageError> {
        if let Ok(exe_path) = std::env::current_exe()
            && let Some(exe_dir) = exe_path.parent()
            && (exe_dir.join(PORTABLE_MARKER_FILE).exists()
                || exe_dir.join("portable.flag").exists())
        {
            return Ok(Self::from_root_dir(&exe_dir.join("data"), true));
        }

        if cfg!(windows) {
            let roaming = std::env::var_os("APPDATA")
                .map(PathBuf::from)
                .ok_or(StorageError::MissingBaseDir)?;
            let local =
                std::env::var_os("LOCALAPPDATA").map_or_else(|| roaming.clone(), PathBuf::from);
            let config_dir = roaming.join("TsubasaX");
            let local_root = local.join("TsubasaX");
            let cache_dir = local_root.join("cache");
            return Ok(Self {
                portable: false,
                config_dir,
                data_dir: local_root.join("data"),
                ruleset_dir: cache_dir.join("rulesets"),
                cache_dir,
                log_dir: local_root.join("logs"),
            });
        }

        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .ok_or(StorageError::MissingBaseDir)?;
        let config_dir = std::env::var_os("XDG_CONFIG_HOME")
            .map_or_else(|| home.join(".config"), PathBuf::from)
            .join("tsubasax");
        let cache_dir = std::env::var_os("XDG_CACHE_HOME")
            .map_or_else(|| home.join(".cache"), PathBuf::from)
            .join("tsubasax");
        let data_dir = std::env::var_os("XDG_DATA_HOME")
            .map_or_else(|| home.join(".local").join("share"), PathBuf::from)
            .join("tsubasax");
        Ok(Self {
            portable: false,
            config_dir,
            ruleset_dir: cache_dir.join("rulesets"),
            log_dir: data_dir.join("logs"),
            data_dir,
            cache_dir,
        })
    }

    pub fn ensure_dirs(&self) -> Result<(), StorageError> {
        for dir in [
            &self.config_dir,
            &self.data_dir,
            &self.cache_dir,
            &self.ruleset_dir,
            &self.log_dir,
        ] {
            fs::create_dir_all(dir)?;
        }
        Ok(())
    }

    #[must_use]
    pub fn config_path(&self) -> PathBuf {
        self.config_dir.join(CONFIG_FILE_NAME)
    }

    #[must_use]
    pub fn last_good_config_path(&self) -> PathBuf {
        self.config_dir.join(LAST_GOOD_CONFIG_FILE_NAME)
    }

    #[must_use]
    pub fn core_profile_path(&self) -> PathBuf {
        self.data_dir.join(CORE_PROFILE_FILE_NAME)
    }

    #[must_use]
    pub fn core_cache_db_path(&self) -> PathBuf {
        self.cache_dir.join("cache.db")
    }

    #[must_use]
    pub fn diagnostics_dir(&self) -> PathBuf {
        self.cache_dir.join("diagnostics")
    }

    #[must_use]
    pub fn mesh_state_dir(&self) -> PathBuf {
        self.data_dir.join("mesh")
    }

    /// Returns the shared `%PROGRAMDATA%\TsubasaX\profiles` profile path when installed on Windows
    /// and writable by the current user, so `TsubasaXHelper` Service can read profiles regardless of
    /// which admin account performed installation.
    #[must_use]
    pub fn resolve_core_profile_path(&self, use_service_shared_dir: bool) -> PathBuf {
        if use_service_shared_dir
            && !self.portable
            && cfg!(windows)
            && let Some(program_data) = std::env::var_os("PROGRAMDATA")
        {
            let shared_profiles = PathBuf::from(program_data)
                .join("TsubasaX")
                .join("profiles");
            if shared_profiles.is_dir() {
                let user_tag = std::env::var("USERNAME")
                    .unwrap_or_else(|_| "user".to_string())
                    .chars()
                    .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
                    .collect::<String>();
                return shared_profiles.join(format!("tsubasax-core-{user_tag}.profile.json"));
            }
        }
        self.core_profile_path()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct LoadedConfig {
    pub config: AppConfig,
    pub recovered_from_backup: bool,
    pub warning: Option<String>,
}

pub fn load_config(paths: &AppPaths) -> Result<LoadedConfig, StorageError> {
    let primary = paths.config_path();
    let backup = paths.last_good_config_path();

    if !primary.exists() && !backup.exists() {
        return Ok(LoadedConfig {
            config: AppConfig::default(),
            recovered_from_backup: false,
            warning: None,
        });
    }

    if primary.exists() {
        match read_and_parse_config(&primary) {
            Ok(config) => {
                return Ok(LoadedConfig {
                    config,
                    recovered_from_backup: false,
                    warning: None,
                });
            }
            Err(primary_err) => {
                tracing::warn!(
                    event = "config_primary_corrupted",
                    path = %primary.display(),
                    err = %primary_err,
                    "primary config failed to parse; attempting last-good fallback"
                );
                if backup.exists()
                    && let Ok(config) = read_and_parse_config(&backup)
                {
                    let _ = save_config_atomic(&primary, &config);
                    return Ok(LoadedConfig {
                        config,
                        recovered_from_backup: true,
                        warning: Some(format!(
                            "主配置文件损坏（{primary_err}），已自动回退至最近可用配置"
                        )),
                    });
                }
                return Ok(LoadedConfig {
                    config: AppConfig::default(),
                    recovered_from_backup: false,
                    warning: Some(format!(
                        "主配置文件损坏且无可用备份（{primary_err}），已重置为默认配置"
                    )),
                });
            }
        }
    }

    if let Ok(config) = read_and_parse_config(&backup) {
        let _ = save_config_atomic(&primary, &config);
        return Ok(LoadedConfig {
            config,
            recovered_from_backup: true,
            warning: Some("主配置文件缺失，已从最近可用备份恢复".to_string()),
        });
    }

    Ok(LoadedConfig {
        config: AppConfig::default(),
        recovered_from_backup: false,
        warning: Some("配置备份损坏，已重置为默认配置".to_string()),
    })
}

pub fn save_config(paths: &AppPaths, config: &AppConfig) -> Result<(), StorageError> {
    paths.ensure_dirs()?;
    let primary = paths.config_path();
    let backup = paths.last_good_config_path();
    save_config_atomic(&primary, config)?;
    save_config_atomic(&backup, config)?;
    Ok(())
}

pub fn write_text_atomic(path: &Path, content: &str) -> Result<(), StorageError> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let parent = path
        .parent()
        .map_or_else(|| PathBuf::from("."), Path::to_path_buf);
    let mut temp = NamedTempFile::new_in(&parent)?;
    temp.write_all(content.as_bytes())?;
    temp.as_file().sync_all()?;
    temp.persist(path).map_err(|err| err.error)?;
    Ok(())
}

fn save_config_atomic(path: &Path, config: &AppConfig) -> Result<(), StorageError> {
    let serialized = serde_json::to_string_pretty(config)?;
    write_text_atomic(path, &serialized)
}

fn read_and_parse_config(path: &Path) -> Result<AppConfig, StorageError> {
    let raw = fs::read_to_string(path)?;
    let mut parsed: AppConfig = serde_json::from_str(&raw)?;
    if parsed.migrate() {
        tracing::info!(
            event = "config_schema_migrated",
            path = %path.display(),
            schema_version = parsed.schema_version,
            "upgraded config schema written by an older client"
        );
    }
    Ok(parsed)
}

/// Computes total disk usage (in bytes) of regular files inside `dir`.
#[must_use]
pub fn dir_size_bytes(dir: &Path) -> u64 {
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    let mut total = 0_u64;
    for entry in entries.flatten() {
        if let Ok(meta) = entry.metadata()
            && meta.is_file()
        {
            total = total.saturating_add(meta.len());
        }
    }
    total
}

/// Enforces disk budget and retention age on a directory by pruning oldest files first.
pub fn enforce_dir_budget(
    dir: &Path,
    max_bytes: u64,
    max_age: Option<Duration>,
    protected_names: &[&str],
) -> Result<usize, StorageError> {
    if !dir.exists() {
        return Ok(0);
    }
    let now = SystemTime::now();
    let mut files: Vec<(PathBuf, u64, SystemTime)> = Vec::new();
    let mut removed = 0_usize;

    for entry in fs::read_dir(dir)? {
        let Ok(entry) = entry else { continue };
        let path = entry.path();
        let Ok(meta) = entry.metadata() else { continue };
        if !meta.is_file() {
            continue;
        }
        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();
        if protected_names.iter().any(|&p| p == name_str) {
            continue;
        }
        let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
        if let Some(limit) = max_age
            && let Ok(age) = now.duration_since(modified)
            && age > limit
        {
            if fs::remove_file(&path).is_ok() {
                removed += 1;
            }
            continue;
        }
        files.push((path, meta.len(), modified));
    }

    // Oldest files pruned first when total exceeds max_bytes.
    files.sort_by_key(|(_, _, modified)| *modified);
    let mut total: u64 = files.iter().map(|(_, len, _)| *len).sum();
    for (path, len, _) in files {
        if total <= max_bytes {
            break;
        }
        if fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
            removed += 1;
        }
    }

    Ok(removed)
}

pub fn enforce_ruleset_cache_budget(paths: &AppPaths) -> Result<usize, StorageError> {
    enforce_dir_budget(
        &paths.ruleset_dir,
        DEFAULT_RULESET_CACHE_BUDGET_BYTES,
        None,
        &[
            "manifest.json",
            "geosite-cn.srs",
            "geoip-cn.srs",
            "geosite-ai.srs",
        ],
    )
}

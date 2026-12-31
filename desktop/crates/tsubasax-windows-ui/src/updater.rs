use std::cmp::Ordering;
use std::collections::HashSet;
use std::fmt;
use std::fs::{self, File};
use std::io::{self, Write as _};
use std::path::{Component, Path, PathBuf};
use std::str::FromStr;
use std::time::Duration;

use reqwest::header::{ACCEPT, HeaderValue};
use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};
use thiserror::Error;
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use tokio::io::AsyncWriteExt as _;
use url::Url;
use uuid::Uuid;

use crate::setup_engine::{
    APP_CORE_EXE, APP_HELPER_EXE, APP_ICON_FILE, APP_UI_EXE, APP_VERSION, remove_dir_safe,
};

pub const DEFAULT_GITHUB_RELEASES_URL: &str =
    "https://api.github.com/repos/shiyang1026/TsubasaX/releases?per_page=30";
pub const UPDATE_MANIFEST_ASSET_NAME: &str = "tsubasax-windows-update.json";
pub const UNIFIED_RELEASE_TAG_PREFIX: &str = "v";
pub const RELEASE_TAG_PREFIX: &str = "windows-v";
pub const UPDATE_PRODUCT_NAME: &str = "tsubasax-windows";
pub const UPDATE_MANIFEST_SCHEMA_VERSION: u32 = 1;

#[must_use]
pub fn strip_release_tag_prefix(tag_name: &str) -> Option<&str> {
    tag_name
        .strip_prefix(UNIFIED_RELEASE_TAG_PREFIX)
        .or_else(|| tag_name.strip_prefix(RELEASE_TAG_PREFIX))
}

pub const UPDATE_PAYLOAD_WHITELIST: &[&str] = &[
    APP_UI_EXE,
    APP_HELPER_EXE,
    APP_CORE_EXE,
    APP_ICON_FILE,
    "NOTICE.txt",
    "LICENSE-TSUBASA.txt",
    "THIRD-PARTY-LICENSES.txt",
];

const REQUIRED_PAYLOAD_FILES: &[&str] = &[APP_UI_EXE, APP_HELPER_EXE, APP_CORE_EXE];
const MAX_RELEASES_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_MANIFEST_BODY_BYTES: usize = 256 * 1024;
const MAX_ARCHIVE_BYTES: u64 = 256 * 1024 * 1024;
const MAX_EXTRACTED_BYTES: u64 = 512 * 1024 * 1024;
const HTTP_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const HTTP_METADATA_TIMEOUT: Duration = Duration::from_secs(30);
const HTTP_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(300);
const MAX_REDIRECTS: usize = 8;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreReleaseId {
    Numeric(u128),
    Alpha(String),
}

impl Ord for PreReleaseId {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Self::Numeric(a), Self::Numeric(b)) => a.cmp(b),
            (Self::Numeric(_), Self::Alpha(_)) => Ordering::Less,
            (Self::Alpha(_), Self::Numeric(_)) => Ordering::Greater,
            (Self::Alpha(a), Self::Alpha(b)) => a.cmp(b),
        }
    }
}

impl PartialOrd for PreReleaseId {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl fmt::Display for PreReleaseId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Numeric(n) => write!(f, "{n}"),
            Self::Alpha(s) => f.write_str(s),
        }
    }
}

#[derive(Debug, Clone)]
pub struct SemVer {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    prerelease: Vec<PreReleaseId>,
    build: Option<String>,
}

impl SemVer {
    pub fn parse(input: &str) -> Result<Self, UpdateError> {
        if input.is_empty() || input.trim() != input {
            return Err(UpdateError::InvalidSemVer {
                input: input.to_string(),
                reason: "版本号为空或包含首尾空白".to_string(),
            });
        }

        let (without_build, build) = match input.split_once('+') {
            Some((left, build_raw)) => {
                validate_build_metadata(input, build_raw)?;
                (left, Some(build_raw.to_string()))
            }
            None => (input, None),
        };

        let (core_raw, prerelease) = match without_build.split_once('-') {
            Some((left, pre_raw)) => (left, parse_prerelease_identifiers(input, pre_raw)?),
            None => (without_build, Vec::new()),
        };

        let mut parts = core_raw.split('.');
        let (Some(maj_s), Some(min_s), Some(pat_s), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return Err(UpdateError::InvalidSemVer {
                input: input.to_string(),
                reason: "主版本号必须为 major.minor.patch 三段格式".to_string(),
            });
        };

        let major = parse_semver_u64(input, maj_s)?;
        let minor = parse_semver_u64(input, min_s)?;
        let patch = parse_semver_u64(input, pat_s)?;

        Ok(Self {
            major,
            minor,
            patch,
            prerelease,
            build,
        })
    }

    #[must_use]
    pub fn is_prerelease(&self) -> bool {
        !self.prerelease.is_empty()
    }

    #[must_use]
    pub fn prerelease(&self) -> &[PreReleaseId] {
        &self.prerelease
    }

    #[must_use]
    pub fn build_metadata(&self) -> Option<&str> {
        self.build.as_deref()
    }
}

// SemVer 2.0 Section 11: build metadata MUST be ignored for precedence equality and ordering.
impl PartialEq for SemVer {
    fn eq(&self, other: &Self) -> bool {
        self.major == other.major
            && self.minor == other.minor
            && self.patch == other.patch
            && self.prerelease == other.prerelease
    }
}

impl Eq for SemVer {}

impl Ord for SemVer {
    fn cmp(&self, other: &Self) -> Ordering {
        self.major
            .cmp(&other.major)
            .then_with(|| self.minor.cmp(&other.minor))
            .then_with(|| self.patch.cmp(&other.patch))
            .then_with(
                || match (self.prerelease.is_empty(), other.prerelease.is_empty()) {
                    (true, true) => Ordering::Equal,
                    (true, false) => Ordering::Greater,
                    (false, true) => Ordering::Less,
                    (false, false) => self.prerelease.cmp(&other.prerelease),
                },
            )
    }
}

impl PartialOrd for SemVer {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl FromStr for SemVer {
    type Err = UpdateError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::parse(s)
    }
}

impl fmt::Display for SemVer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)?;
        if !self.prerelease.is_empty() {
            f.write_str("-")?;
            for (idx, id) in self.prerelease.iter().enumerate() {
                if idx > 0 {
                    f.write_str(".")?;
                }
                write!(f, "{id}")?;
            }
        }
        if let Some(build) = &self.build {
            write!(f, "+{build}")?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateManifestAsset {
    pub kind: String,
    pub name: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateManifest {
    pub schema_version: u32,
    pub product: String,
    pub version: String,
    pub tag_name: String,
    pub prerelease: bool,
    pub published_at: String,
    pub minimum_source_version: String,
    pub assets: Vec<UpdateManifestAsset>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateReleaseInfo {
    pub version: String,
    pub tag_name: String,
    pub prerelease: bool,
    pub published_at: String,
    pub release_notes: String,
    pub minimum_source_version: String,
    pub asset_name: String,
    pub asset_url: String,
    pub asset_size: u64,
    pub asset_sha256: String,
    pub html_url: String,
    pub can_auto_apply: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpdateCheckOutcome {
    UpToDate { current_version: String },
    Available(Box<UpdateReleaseInfo>),
}

#[derive(Debug, Error)]
pub enum UpdateError {
    #[error("当前应用版本号无效（{version}）: {reason}")]
    InvalidCurrentVersion { version: String, reason: String },

    #[error("版本号不符合 SemVer 2.0 规范（{input}）: {reason}")]
    InvalidSemVer { input: String, reason: String },

    #[error("无效的更新接口地址（{url}）: {reason}")]
    InvalidUrl { url: String, reason: String },

    #[error("初始化更新网络客户端失败: {0}")]
    HttpClientBuild(String),

    #[error("更新网络请求失败: {0}")]
    Network(String),

    #[error("更新服务器返回异常状态码 HTTP {status}（{url}）")]
    HttpStatus { url: String, status: u16 },

    #[error("更新响应体积超出安全上限（{resource}，上限 {limit_bytes} 字节）")]
    ResponseTooLarge { resource: String, limit_bytes: u64 },

    #[error("解析更新响应 JSON 失败（{resource}）: {reason}")]
    InvalidResponseJson { resource: String, reason: String },

    #[error("发布版本 {tag_name} 缺少更新清单文件 {UPDATE_MANIFEST_ASSET_NAME}")]
    ManifestMissing { tag_name: String },

    #[error("更新清单校验失败: {reason}")]
    InvalidManifest { reason: String },

    #[error("发布版本 {tag_name} 中未找到清单声明的资产 {asset_name}")]
    AssetNotFoundInRelease {
        tag_name: String,
        asset_name: String,
    },

    #[error("更新包大小校验失败：期望 {expected} 字节，实际 {actual} 字节")]
    SizeMismatch { expected: u64, actual: u64 },

    #[error("更新包 SHA-256 校验失败：期望 {expected}，实际 {actual}")]
    ChecksumMismatch { expected: String, actual: String },

    #[error("更新压缩包损坏或无法解析: {reason}")]
    InvalidArchive { reason: String },

    #[error("更新压缩包包含不安全条目（{entry}）: {reason}")]
    UnsafeArchiveEntry { entry: String, reason: String },

    #[error("更新压缩包缺少必要程序文件: {file_name}")]
    MissingPayloadFile { file_name: String },

    #[error("文件读写失败（{context}）: {source}")]
    Io {
        context: String,
        #[source]
        source: io::Error,
    },
}

#[derive(Debug, Deserialize)]
struct GitHubRelease {
    tag_name: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    assets: Vec<GitHubReleaseAsset>,
}

#[derive(Debug, Deserialize)]
struct GitHubReleaseAsset {
    name: String,
    browser_download_url: String,
    #[serde(default)]
    size: u64,
}

#[derive(Debug, Clone)]
pub struct ValidatedManifest {
    pub version: SemVer,
    pub portable_asset: UpdateManifestAsset,
    pub can_auto_apply: bool,
}

pub fn validate_manifest(
    manifest: &UpdateManifest,
    expected_tag: &str,
    current_version: &SemVer,
) -> Result<ValidatedManifest, UpdateError> {
    if manifest.schema_version != UPDATE_MANIFEST_SCHEMA_VERSION {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "不支持的清单 schema_version={}（仅支持 {UPDATE_MANIFEST_SCHEMA_VERSION}）",
                manifest.schema_version
            ),
        });
    }
    if manifest.product != UPDATE_PRODUCT_NAME {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "产品标识不匹配：期望 {UPDATE_PRODUCT_NAME}，实际 {}",
                manifest.product
            ),
        });
    }
    if manifest.tag_name != expected_tag {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "清单 tag_name（{}）与发布标签（{expected_tag}）不一致",
                manifest.tag_name
            ),
        });
    }
    let Some(tag_version) = strip_release_tag_prefix(expected_tag) else {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "发布标签缺少 {UNIFIED_RELEASE_TAG_PREFIX} 或 {RELEASE_TAG_PREFIX} 前缀: {expected_tag}"
            ),
        });
    };
    if manifest.version != tag_version {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "清单 version（{}）与发布标签版本（{tag_version}）不一致",
                manifest.version
            ),
        });
    }

    let parsed_version =
        SemVer::parse(&manifest.version).map_err(|err| UpdateError::InvalidManifest {
            reason: format!("清单 version 无效: {err}"),
        })?;

    if manifest.prerelease != manifest.version.contains('-') {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "清单 prerelease（{}）与版本号（{}）是否含预发布段不一致",
                manifest.prerelease, manifest.version
            ),
        });
    }

    if manifest.published_at.trim().is_empty()
        || OffsetDateTime::parse(&manifest.published_at, &Rfc3339).is_err()
    {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "清单 published_at 不是有效的 RFC 3339 时间: {}",
                manifest.published_at
            ),
        });
    }

    let can_auto_apply = if manifest.minimum_source_version.is_empty() {
        true
    } else {
        let min_ver = SemVer::parse(&manifest.minimum_source_version).map_err(|err| {
            UpdateError::InvalidManifest {
                reason: format!("清单 minimum_source_version 无效: {err}"),
            }
        })?;
        *current_version >= min_ver
    };

    let portable = validate_portable_asset(&manifest.assets)?;

    Ok(ValidatedManifest {
        version: parsed_version,
        portable_asset: portable,
        can_auto_apply,
    })
}

fn validate_portable_asset(
    assets: &[UpdateManifestAsset],
) -> Result<UpdateManifestAsset, UpdateError> {
    let mut portable_assets = assets.iter().filter(|asset| asset.kind == "portable_zip");
    let Some(portable) = portable_assets.next() else {
        return Err(UpdateError::InvalidManifest {
            reason: "清单 assets 缺少 kind=\"portable_zip\" 项".to_string(),
        });
    };
    if portable_assets.next().is_some() {
        return Err(UpdateError::InvalidManifest {
            reason: "清单 assets 包含重复的 kind=\"portable_zip\" 项".to_string(),
        });
    }
    if portable.name.trim().is_empty() {
        return Err(UpdateError::InvalidManifest {
            reason: "portable_zip 资产名称为空".to_string(),
        });
    }
    if portable.size == 0 || portable.size > MAX_ARCHIVE_BYTES {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "portable_zip 资产大小无效（{} 字节，允许范围 1..={MAX_ARCHIVE_BYTES}）",
                portable.size
            ),
        });
    }
    if !is_valid_sha256_hex(&portable.sha256) {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "portable_zip SHA-256 必须为 64 位小写十六进制: {}",
                portable.sha256
            ),
        });
    }
    Ok(portable.clone())
}

pub async fn check_for_updates(
    current_version: &str,
    include_prerelease: bool,
) -> Result<UpdateCheckOutcome, UpdateError> {
    check_for_updates_from_url(
        DEFAULT_GITHUB_RELEASES_URL,
        current_version,
        include_prerelease,
    )
    .await
}

pub async fn check_for_updates_from_url(
    releases_api_url: &str,
    current_version: &str,
    include_prerelease: bool,
) -> Result<UpdateCheckOutcome, UpdateError> {
    let current_semver =
        SemVer::parse(current_version).map_err(|err| UpdateError::InvalidCurrentVersion {
            version: current_version.to_string(),
            reason: err.to_string(),
        })?;
    let parsed_releases_url = validate_http_url(releases_api_url)?;
    let allow_prerelease = include_prerelease || current_semver.is_prerelease();

    tracing::info!(
        event = "update_check_started",
        current_version,
        include_prerelease,
        allow_prerelease,
        url = %parsed_releases_url,
        "starting update check"
    );

    let client = build_http_client(HTTP_METADATA_TIMEOUT)?;
    let releases_body = fetch_bounded_bytes(
        &client,
        &parsed_releases_url,
        "releases",
        MAX_RELEASES_BODY_BYTES,
        Some("application/vnd.github+json"),
    )
    .await?;

    let releases: Vec<GitHubRelease> =
        serde_json::from_slice(&releases_body).map_err(|err| UpdateError::InvalidResponseJson {
            resource: "GitHub Releases 列表".to_string(),
            reason: err.to_string(),
        })?;

    let Some((best_semver, best_release)) = select_latest_release(releases, allow_prerelease)
    else {
        tracing::info!(
            event = "update_check_up_to_date",
            current_version,
            reason = "no_matching_release",
            "no newer release found"
        );
        return Ok(UpdateCheckOutcome::UpToDate {
            current_version: current_version.to_string(),
        });
    };

    if best_semver <= current_semver {
        tracing::info!(
            event = "update_check_up_to_date",
            current_version,
            latest_version = %best_semver,
            "current version is already up to date"
        );
        return Ok(UpdateCheckOutcome::UpToDate {
            current_version: current_version.to_string(),
        });
    }

    let info = fetch_and_validate_release_info(&client, best_release, &current_semver).await?;

    tracing::info!(
        event = "update_check_available",
        current_version,
        new_version = %info.version,
        tag_name = %info.tag_name,
        can_auto_apply = info.can_auto_apply,
        asset_size = info.asset_size,
        "newer update release validated"
    );

    Ok(UpdateCheckOutcome::Available(Box::new(info)))
}

async fn fetch_and_validate_release_info(
    client: &reqwest::Client,
    release: GitHubRelease,
    current_semver: &SemVer,
) -> Result<UpdateReleaseInfo, UpdateError> {
    let manifest_asset = release
        .assets
        .iter()
        .find(|asset| asset.name == UPDATE_MANIFEST_ASSET_NAME)
        .ok_or_else(|| UpdateError::ManifestMissing {
            tag_name: release.tag_name.clone(),
        })?;

    let manifest_url = validate_http_url(&manifest_asset.browser_download_url)?;
    let manifest_body = fetch_bounded_bytes(
        client,
        &manifest_url,
        UPDATE_MANIFEST_ASSET_NAME,
        MAX_MANIFEST_BODY_BYTES,
        Some("application/json"),
    )
    .await?;

    let manifest: UpdateManifest =
        serde_json::from_slice(&manifest_body).map_err(|err| UpdateError::InvalidResponseJson {
            resource: UPDATE_MANIFEST_ASSET_NAME.to_string(),
            reason: err.to_string(),
        })?;

    let validated = validate_manifest(&manifest, &release.tag_name, current_semver)?;
    let release_zip_asset = release
        .assets
        .iter()
        .find(|asset| asset.name == validated.portable_asset.name)
        .ok_or_else(|| UpdateError::AssetNotFoundInRelease {
            tag_name: release.tag_name.clone(),
            asset_name: validated.portable_asset.name.clone(),
        })?;

    if release_zip_asset.size > 0 && release_zip_asset.size != validated.portable_asset.size {
        return Err(UpdateError::InvalidManifest {
            reason: format!(
                "清单中 portable_zip 大小（{}）与 Release 资产大小（{}）不一致",
                validated.portable_asset.size, release_zip_asset.size
            ),
        });
    }
    let asset_url = validate_http_url(&release_zip_asset.browser_download_url)?;

    Ok(UpdateReleaseInfo {
        version: manifest.version,
        tag_name: manifest.tag_name,
        prerelease: manifest.prerelease,
        published_at: manifest.published_at,
        release_notes: release.body.unwrap_or_default(),
        minimum_source_version: manifest.minimum_source_version,
        asset_name: validated.portable_asset.name,
        asset_url: asset_url.to_string(),
        asset_size: validated.portable_asset.size,
        asset_sha256: validated.portable_asset.sha256,
        html_url: release.html_url,
        can_auto_apply: validated.can_auto_apply,
    })
}

fn select_latest_release(
    releases: Vec<GitHubRelease>,
    allow_prerelease: bool,
) -> Option<(SemVer, GitHubRelease)> {
    let mut best: Option<(SemVer, GitHubRelease)> = None;
    for release in releases {
        if release.draft {
            continue;
        }
        let Some(raw_ver) = strip_release_tag_prefix(&release.tag_name) else {
            continue;
        };
        let Ok(semver) = SemVer::parse(raw_ver) else {
            tracing::warn!(
                event = "update_release_tag_ignored",
                tag_name = %release.tag_name,
                "ignoring release with non-SemVer tag"
            );
            continue;
        };
        let is_pre = release.prerelease || semver.is_prerelease();
        if !allow_prerelease && is_pre {
            continue;
        }
        let is_unified = release.tag_name.starts_with(UNIFIED_RELEASE_TAG_PREFIX);
        let should_replace = match best.as_ref() {
            None => true,
            Some((cur, cur_release)) => match semver.cmp(cur) {
                Ordering::Greater => true,
                Ordering::Equal => {
                    is_unified && !cur_release.tag_name.starts_with(UNIFIED_RELEASE_TAG_PREFIX)
                }
                Ordering::Less => false,
            },
        };
        if should_replace {
            best = Some((semver, release));
        }
    }
    best
}

pub async fn download_and_extract_update<F>(
    release: &UpdateReleaseInfo,
    work_dir: &Path,
    on_progress: F,
) -> Result<PathBuf, UpdateError>
where
    F: Fn(u64, u64) + Send + Sync + 'static,
{
    if release.asset_size == 0 || release.asset_size > MAX_ARCHIVE_BYTES {
        return Err(UpdateError::InvalidManifest {
            reason: format!("更新包声明大小无效: {} 字节", release.asset_size),
        });
    }
    if !is_valid_sha256_hex(&release.asset_sha256) {
        return Err(UpdateError::InvalidManifest {
            reason: format!("更新包声明的 SHA-256 格式无效: {}", release.asset_sha256),
        });
    }
    let download_url = validate_http_url(&release.asset_url)?;

    tokio::fs::create_dir_all(work_dir)
        .await
        .map_err(|source| UpdateError::Io {
            context: format!("创建更新工作目录 {}", work_dir.display()),
            source,
        })?;

    let temp_zip = work_dir.join(format!("update-{}.zip.part", Uuid::new_v4().simple()));
    let payload_dir = work_dir.join("payload");

    tracing::info!(
        event = "update_download_started",
        version = %release.version,
        asset_name = %release.asset_name,
        expected_size = release.asset_size,
        "downloading update package"
    );

    let download_result = download_and_verify_zip(
        &download_url,
        &temp_zip,
        release.asset_size,
        &release.asset_sha256,
        &on_progress,
    )
    .await;

    if let Err(err) = download_result {
        let _ = tokio::fs::remove_file(&temp_zip).await;
        tracing::error!(
            event = "update_download_failed",
            version = %release.version,
            error = %err,
            "update download or checksum verification failed; temporary file removed"
        );
        return Err(err);
    }

    let zip_for_extract = temp_zip.clone();
    let payload_for_extract = payload_dir.clone();
    let extract_join = tokio::task::spawn_blocking(move || {
        extract_whitelisted_payload(&zip_for_extract, &payload_for_extract)
    })
    .await;

    let _ = tokio::fs::remove_file(&temp_zip).await;

    match extract_join {
        Ok(Ok(())) => {
            tracing::info!(
                event = "update_extract_completed",
                version = %release.version,
                payload_dir = %payload_dir.display(),
                "update archive verified and extracted"
            );
            Ok(payload_dir)
        }
        Ok(Err(err)) => {
            let _ = remove_dir_safe(&payload_dir);
            tracing::error!(
                event = "update_extract_failed",
                version = %release.version,
                error = %err,
                "update archive extraction failed"
            );
            Err(err)
        }
        Err(join_err) => {
            let _ = remove_dir_safe(&payload_dir);
            Err(UpdateError::InvalidArchive {
                reason: format!("解压任务异常中止: {join_err}"),
            })
        }
    }
}

async fn download_and_verify_zip<F>(
    url: &Url,
    dest_path: &Path,
    expected_size: u64,
    expected_sha256: &str,
    on_progress: &F,
) -> Result<(), UpdateError>
where
    F: Fn(u64, u64),
{
    let client = build_http_client(HTTP_DOWNLOAD_TIMEOUT)?;
    let mut response = client
        .get(url.clone())
        .send()
        .await
        .map_err(|err| UpdateError::Network(err.to_string()))?;

    if !response.status().is_success() {
        return Err(UpdateError::HttpStatus {
            url: url.to_string(),
            status: response.status().as_u16(),
        });
    }

    if let Some(content_len) = response.content_length()
        && content_len > MAX_ARCHIVE_BYTES
    {
        return Err(UpdateError::ResponseTooLarge {
            resource: "portable_zip".to_string(),
            limit_bytes: MAX_ARCHIVE_BYTES,
        });
    }

    let mut file = tokio::fs::File::create(dest_path)
        .await
        .map_err(|source| UpdateError::Io {
            context: format!("创建临时下载文件 {}", dest_path.display()),
            source,
        })?;

    let mut hasher = Sha256::new();
    let mut downloaded = 0u64;

    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|err| UpdateError::Network(err.to_string()))?
    {
        let chunk_len = u64::try_from(chunk.len()).unwrap_or(u64::MAX);
        downloaded = downloaded.saturating_add(chunk_len);
        if downloaded > MAX_ARCHIVE_BYTES {
            return Err(UpdateError::ResponseTooLarge {
                resource: "portable_zip".to_string(),
                limit_bytes: MAX_ARCHIVE_BYTES,
            });
        }
        if downloaded > expected_size {
            return Err(UpdateError::SizeMismatch {
                expected: expected_size,
                actual: downloaded,
            });
        }

        file.write_all(&chunk)
            .await
            .map_err(|source| UpdateError::Io {
                context: format!("写入临时下载文件 {}", dest_path.display()),
                source,
            })?;
        hasher.update(&chunk);
        on_progress(downloaded, expected_size);
    }

    file.flush().await.map_err(|source| UpdateError::Io {
        context: format!("刷新临时下载文件 {}", dest_path.display()),
        source,
    })?;
    drop(file);

    if downloaded != expected_size {
        return Err(UpdateError::SizeMismatch {
            expected: expected_size,
            actual: downloaded,
        });
    }

    let actual_sha256 = hex::encode(hasher.finalize());
    if actual_sha256 != expected_sha256 {
        return Err(UpdateError::ChecksumMismatch {
            expected: expected_sha256.to_string(),
            actual: actual_sha256,
        });
    }

    Ok(())
}

pub fn extract_whitelisted_payload(zip_path: &Path, payload_dir: &Path) -> Result<(), UpdateError> {
    if payload_dir.exists() {
        let _ = remove_dir_safe(payload_dir);
    }
    fs::create_dir_all(payload_dir).map_err(|source| UpdateError::Io {
        context: format!("创建解压目录 {}", payload_dir.display()),
        source,
    })?;

    let file = File::open(zip_path).map_err(|source| UpdateError::Io {
        context: format!("打开更新压缩包 {}", zip_path.display()),
        source,
    })?;
    let mut archive = zip::ZipArchive::new(file).map_err(|err| UpdateError::InvalidArchive {
        reason: err.to_string(),
    })?;

    let mut extracted_names = HashSet::new();
    let mut total_extracted = 0u64;

    for idx in 0..archive.len() {
        let entry = archive
            .by_index(idx)
            .map_err(|err| UpdateError::InvalidArchive {
                reason: err.to_string(),
            })?;
        let raw_name = entry.name().to_string();

        if entry.is_symlink() {
            return Err(UpdateError::UnsafeArchiveEntry {
                entry: raw_name,
                reason: "归档包含符号链接".to_string(),
            });
        }
        validate_zip_entry_name(&raw_name)?;
        let Some(enclosed) = entry.enclosed_name() else {
            return Err(UpdateError::UnsafeArchiveEntry {
                entry: raw_name,
                reason: "归档条目存在目录穿越或非法路径".to_string(),
            });
        };

        if entry.is_dir() {
            continue;
        }

        let Some(file_name) = single_root_file_name(&enclosed) else {
            continue;
        };
        if !UPDATE_PAYLOAD_WHITELIST.contains(&file_name) {
            continue;
        }
        if !extracted_names.insert(file_name.to_string()) {
            return Err(UpdateError::UnsafeArchiveEntry {
                entry: raw_name,
                reason: "归档包含重复的白名单文件条目".to_string(),
            });
        }

        let remaining = MAX_EXTRACTED_BYTES.saturating_sub(total_extracted);
        let dst_path = payload_dir.join(file_name);
        let written = copy_bounded_entry(entry, &dst_path, remaining)?;
        total_extracted = total_extracted.saturating_add(written);
    }

    for required in REQUIRED_PAYLOAD_FILES {
        if !payload_dir.join(required).is_file() {
            return Err(UpdateError::MissingPayloadFile {
                file_name: (*required).to_string(),
            });
        }
    }

    Ok(())
}

fn copy_bounded_entry<R: io::Read>(
    reader: R,
    dst_path: &Path,
    max_bytes: u64,
) -> Result<u64, UpdateError> {
    let mut out = File::create(dst_path).map_err(|source| UpdateError::Io {
        context: format!("创建解压目标文件 {}", dst_path.display()),
        source,
    })?;
    let mut limited = reader.take(max_bytes.saturating_add(1));
    let copied = io::copy(&mut limited, &mut out).map_err(|source| UpdateError::Io {
        context: format!("解压写入文件 {}", dst_path.display()),
        source,
    })?;
    if copied > max_bytes {
        return Err(UpdateError::ResponseTooLarge {
            resource: "解压后文件总大小".to_string(),
            limit_bytes: MAX_EXTRACTED_BYTES,
        });
    }
    out.flush().map_err(|source| UpdateError::Io {
        context: format!("刷新解压文件 {}", dst_path.display()),
        source,
    })?;
    Ok(copied)
}

fn validate_zip_entry_name(raw_name: &str) -> Result<(), UpdateError> {
    if raw_name.is_empty() || raw_name.contains('\0') {
        return Err(UpdateError::UnsafeArchiveEntry {
            entry: raw_name.to_string(),
            reason: "归档条目名称为空或含空字符".to_string(),
        });
    }
    if raw_name.starts_with('/') || raw_name.starts_with('\\') {
        return Err(UpdateError::UnsafeArchiveEntry {
            entry: raw_name.to_string(),
            reason: "归档条目不能使用绝对路径".to_string(),
        });
    }
    let bytes = raw_name.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        return Err(UpdateError::UnsafeArchiveEntry {
            entry: raw_name.to_string(),
            reason: "归档条目不能包含磁盘盘符前缀".to_string(),
        });
    }
    if raw_name.split(['/', '\\']).any(|seg| seg == "..") {
        return Err(UpdateError::UnsafeArchiveEntry {
            entry: raw_name.to_string(),
            reason: "归档条目包含上级目录穿越段 (..)".to_string(),
        });
    }
    Ok(())
}

fn single_root_file_name(enclosed: &Path) -> Option<&str> {
    let mut comps = enclosed.components();
    let first = comps.next()?;
    if comps.next().is_some() {
        return None;
    }
    match first {
        Component::Normal(name) => name.to_str(),
        _ => None,
    }
}

fn build_http_client(timeout: Duration) -> Result<reqwest::Client, UpdateError> {
    let redirect_policy = reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= MAX_REDIRECTS {
            return attempt.error("重定向次数超过安全上限");
        }
        let was_https = attempt
            .previous()
            .iter()
            .any(|prev| prev.scheme().eq_ignore_ascii_case("https"));
        if was_https && !attempt.url().scheme().eq_ignore_ascii_case("https") {
            return attempt.error("拒绝从 HTTPS 降级重定向至非加密协议");
        }
        if !matches!(attempt.url().scheme(), "http" | "https") {
            return attempt.error("拒绝重定向至不支持的协议");
        }
        attempt.follow()
    });

    reqwest::Client::builder()
        .user_agent(format!("TsubasaX-Windows/{APP_VERSION}"))
        .connect_timeout(HTTP_CONNECT_TIMEOUT)
        .timeout(timeout)
        .redirect(redirect_policy)
        .build()
        .map_err(|err| UpdateError::HttpClientBuild(err.to_string()))
}

async fn fetch_bounded_bytes(
    client: &reqwest::Client,
    url: &Url,
    resource: &str,
    max_bytes: usize,
    accept: Option<&str>,
) -> Result<Vec<u8>, UpdateError> {
    let mut req = client.get(url.clone());
    if let Some(media_type) = accept
        && let Ok(val) = HeaderValue::from_str(media_type)
    {
        req = req.header(ACCEPT, val);
    }

    let mut response = req
        .send()
        .await
        .map_err(|err| UpdateError::Network(err.to_string()))?;

    if !response.status().is_success() {
        return Err(UpdateError::HttpStatus {
            url: url.to_string(),
            status: response.status().as_u16(),
        });
    }

    let limit_u64 = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    if let Some(content_len) = response.content_length()
        && content_len > limit_u64
    {
        return Err(UpdateError::ResponseTooLarge {
            resource: resource.to_string(),
            limit_bytes: limit_u64,
        });
    }

    let mut buf = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|err| UpdateError::Network(err.to_string()))?
    {
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return Err(UpdateError::ResponseTooLarge {
                resource: resource.to_string(),
                limit_bytes: limit_u64,
            });
        }
        buf.extend_from_slice(&chunk);
    }

    Ok(buf)
}

fn validate_http_url(raw: &str) -> Result<Url, UpdateError> {
    let parsed = Url::parse(raw).map_err(|err| UpdateError::InvalidUrl {
        url: raw.to_string(),
        reason: err.to_string(),
    })?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(UpdateError::InvalidUrl {
            url: raw.to_string(),
            reason: format!("仅支持 http/https 协议，收到 {}", parsed.scheme()),
        });
    }
    Ok(parsed)
}

fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn parse_semver_u64(full: &str, seg: &str) -> Result<u64, UpdateError> {
    if seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_digit()) {
        return Err(UpdateError::InvalidSemVer {
            input: full.to_string(),
            reason: format!("数值段无效: {seg}"),
        });
    }
    if seg.len() > 1 && seg.starts_with('0') {
        return Err(UpdateError::InvalidSemVer {
            input: full.to_string(),
            reason: format!("数值段不能包含前导零: {seg}"),
        });
    }
    seg.parse::<u64>()
        .map_err(|err| UpdateError::InvalidSemVer {
            input: full.to_string(),
            reason: format!("数值段溢出（{seg}）: {err}"),
        })
}

fn parse_prerelease_identifiers(
    full: &str,
    pre_raw: &str,
) -> Result<Vec<PreReleaseId>, UpdateError> {
    if pre_raw.is_empty() {
        return Err(UpdateError::InvalidSemVer {
            input: full.to_string(),
            reason: "预发布标识不能为空".to_string(),
        });
    }
    let mut ids = Vec::new();
    for seg in pre_raw.split('.') {
        if seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            return Err(UpdateError::InvalidSemVer {
                input: full.to_string(),
                reason: format!("预发布标识符无效: {seg}"),
            });
        }
        if seg.bytes().all(|b| b.is_ascii_digit()) {
            if seg.len() > 1 && seg.starts_with('0') {
                return Err(UpdateError::InvalidSemVer {
                    input: full.to_string(),
                    reason: format!("纯数字预发布标识符不能含前导零: {seg}"),
                });
            }
            let num = seg
                .parse::<u128>()
                .map_err(|err| UpdateError::InvalidSemVer {
                    input: full.to_string(),
                    reason: format!("预发布数字标识符溢出（{seg}）: {err}"),
                })?;
            ids.push(PreReleaseId::Numeric(num));
        } else {
            ids.push(PreReleaseId::Alpha(seg.to_string()));
        }
    }
    Ok(ids)
}

fn validate_build_metadata(full: &str, build_raw: &str) -> Result<(), UpdateError> {
    if build_raw.is_empty() {
        return Err(UpdateError::InvalidSemVer {
            input: full.to_string(),
            reason: "构建元数据不能为空".to_string(),
        });
    }
    for seg in build_raw.split('.') {
        if seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            return Err(UpdateError::InvalidSemVer {
                input: full.to_string(),
                reason: format!("构建元数据标识符无效: {seg}"),
            });
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::io::Cursor;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    use tokio::io::AsyncReadExt as _;
    use tokio::net::TcpListener;
    use zip::CompressionMethod;
    use zip::write::SimpleFileOptions;

    use super::*;

    fn must_ok<T, E: fmt::Display>(res: Result<T, E>, ctx: &str) -> T {
        match res {
            Ok(v) => v,
            Err(err) => panic!("{ctx}: {err}"),
        }
    }

    fn sha256_hex(data: &[u8]) -> String {
        hex::encode(Sha256::digest(data))
    }

    enum TestZipEntry<'a> {
        File(&'a str, &'a [u8]),
        Symlink(&'a str, &'a str),
    }

    fn build_test_zip(entries: &[TestZipEntry<'_>]) -> Vec<u8> {
        let mut buf = Cursor::new(Vec::new());
        {
            let mut writer = zip::ZipWriter::new(&mut buf);
            for entry in entries {
                let opts =
                    SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
                match entry {
                    TestZipEntry::File(name, content) => {
                        must_ok(writer.start_file(*name, opts), "start zip entry");
                        must_ok(writer.write_all(content), "write zip entry");
                    }
                    TestZipEntry::Symlink(name, target) => {
                        must_ok(writer.add_symlink(*name, *target, opts), "add zip symlink");
                    }
                }
            }
            must_ok(writer.finish(), "finish zip");
        }
        buf.into_inner()
    }

    fn sample_manifest_with_tag(
        tag_name: &str,
        version: &str,
        zip_name: &str,
        zip_bytes: &[u8],
    ) -> UpdateManifest {
        UpdateManifest {
            schema_version: UPDATE_MANIFEST_SCHEMA_VERSION,
            product: UPDATE_PRODUCT_NAME.to_string(),
            version: version.to_string(),
            tag_name: tag_name.to_string(),
            prerelease: version.contains('-'),
            published_at: "2026-12-26T05:00:00Z".to_string(),
            minimum_source_version: String::new(),
            assets: vec![UpdateManifestAsset {
                kind: "portable_zip".to_string(),
                name: zip_name.to_string(),
                size: u64::try_from(zip_bytes.len()).unwrap_or(0),
                sha256: sha256_hex(zip_bytes),
            }],
        }
    }

    fn sample_manifest(version: &str, zip_name: &str, zip_bytes: &[u8]) -> UpdateManifest {
        sample_manifest_with_tag(
            &format!("{RELEASE_TAG_PREFIX}{version}"),
            version,
            zip_name,
            zip_bytes,
        )
    }

    async fn spawn_mock_http_server<F>(build_routes: F) -> (String, tokio::task::JoinHandle<()>)
    where
        F: FnOnce(&str) -> HashMap<String, (u16, String, Vec<u8>)>,
    {
        let listener = must_ok(
            TcpListener::bind("127.0.0.1:0").await,
            "bind mock http server",
        );
        let addr = must_ok(listener.local_addr(), "get mock server addr");
        let base_url = format!("http://{addr}");
        let shared = Arc::new(build_routes(&base_url));
        let handle = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let routes_clone = Arc::clone(&shared);
                tokio::spawn(async move {
                    let mut req_buf = [0u8; 4096];
                    let Ok(n) = stream.read(&mut req_buf).await else {
                        return;
                    };
                    if n == 0 {
                        return;
                    }
                    let req_text = String::from_utf8_lossy(&req_buf[..n]);
                    let path = req_text
                        .lines()
                        .next()
                        .and_then(|line| line.split_whitespace().nth(1))
                        .unwrap_or("/");
                    let (status, content_type, body) = routes_clone.get(path).map_or_else(
                        || (404u16, "text/plain".to_string(), b"not found".to_vec()),
                        Clone::clone,
                    );
                    let status_text = match status {
                        200 => "OK",
                        404 => "Not Found",
                        _ => "Error",
                    };
                    let header = format!(
                        "HTTP/1.1 {status} {status_text}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.write_all(&body).await;
                    let _ = stream.shutdown().await;
                });
            }
        });
        (base_url, handle)
    }

    #[test]
    fn semver_ordering_follows_spec_section_11() {
        let ordered = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0",
            "1.0.1",
            "1.1.0",
            "2.0.0",
        ];
        let parsed: Vec<SemVer> = ordered
            .iter()
            .map(|s| must_ok(SemVer::parse(s), s))
            .collect();
        for pair in parsed.windows(2) {
            assert!(pair[0] < pair[1], "expected {} < {}", pair[0], pair[1]);
        }

        // Numeric pre-release identifier has lower precedence than non-numeric.
        let num_pre = must_ok(SemVer::parse("1.0.0-1"), "1.0.0-1");
        let alpha_pre = must_ok(SemVer::parse("1.0.0-alpha"), "1.0.0-alpha");
        assert!(num_pre < alpha_pre);

        // Build metadata MUST be ignored in precedence and equality.
        let b1 = must_ok(SemVer::parse("1.0.0+build.1"), "b1");
        let b2 = must_ok(SemVer::parse("1.0.0+build.999"), "b2");
        let plain = must_ok(SemVer::parse("1.0.0"), "plain");
        assert_eq!(b1, b2);
        assert_eq!(b1.cmp(&plain), Ordering::Equal);
        assert_eq!(b1.build_metadata(), Some("build.1"));

        // Invalid SemVer cases.
        for invalid in [
            "",
            "v1.0.0",
            "1.0",
            "1.0.0.0",
            "01.0.0",
            "1.0.0-01",
            "1.0.0-",
            "1.0.0+",
            "1.0.0-alpha..1",
            "1.0.0+bad_char!",
        ] {
            assert!(
                SemVer::parse(invalid).is_err(),
                "expected invalid semver: {invalid}"
            );
        }
    }

    #[test]
    fn manifest_validation_rejects_invalid_fields_and_checks_min_source_version() {
        let current = must_ok(SemVer::parse("0.1.0"), "current");
        let zip_bytes = b"dummy-zip-content";
        let base = sample_manifest("0.2.0", "tsubasax-0.2.0-portable.zip", zip_bytes);

        let valid = must_ok(
            validate_manifest(&base, "windows-v0.2.0", &current),
            "valid",
        );
        assert!(valid.can_auto_apply);

        // Wrong schema_version
        let mut m = base.clone();
        m.schema_version = 2;
        assert!(matches!(
            validate_manifest(&m, "windows-v0.2.0", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));

        // Wrong product
        let mut m = base.clone();
        m.product = "other-product".to_string();
        assert!(matches!(
            validate_manifest(&m, "windows-v0.2.0", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));

        // Version disagrees with tag_name
        let mut m = base.clone();
        m.version = "0.2.1".to_string();
        assert!(matches!(
            validate_manifest(&m, "windows-v0.2.0", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));

        // Missing portable_zip
        let mut m = base.clone();
        m.assets[0].kind = "setup_exe".to_string();
        assert!(matches!(
            validate_manifest(&m, "windows-v0.2.0", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));

        // Invalid SHA-256 (uppercase or short)
        let mut m = base.clone();
        m.assets[0].sha256 = m.assets[0].sha256.to_ascii_uppercase();
        assert!(matches!(
            validate_manifest(&m, "windows-v0.2.0", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));
        m.assets[0].sha256 = "abcd".to_string();
        assert!(matches!(
            validate_manifest(&m, "windows-v0.2.0", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));

        // minimum_source_version higher than current -> can_auto_apply = false
        let mut m = base;
        m.minimum_source_version = "0.1.5".to_string();
        let gated = must_ok(
            validate_manifest(&m, "windows-v0.2.0", &current),
            "min source version gated",
        );
        assert!(!gated.can_auto_apply);

        let newer_current = must_ok(SemVer::parse("0.1.5"), "0.1.5");
        let allowed = must_ok(
            validate_manifest(&m, "windows-v0.2.0", &newer_current),
            "min source version met",
        );
        assert!(allowed.can_auto_apply);
    }

    fn build_mock_release_routes(
        base: &str,
        zip_name: &str,
        zip_bytes: &[u8],
        manifest_json: Vec<u8>,
    ) -> HashMap<String, (u16, String, Vec<u8>)> {
        let mut routes = HashMap::new();
        routes.insert(
            "/manifest.json".to_string(),
            (200, "application/json".to_string(), manifest_json),
        );
        routes.insert(
            format!("/{zip_name}"),
            (
                200,
                "application/octet-stream".to_string(),
                zip_bytes.to_vec(),
            ),
        );
        routes.insert(
            "/tampered.zip".to_string(),
            (
                200,
                "application/octet-stream".to_string(),
                vec![b'X'; zip_bytes.len()],
            ),
        );
        let releases = serde_json::json!([
            {
                "tag_name": "ios-v9.9.9",
                "draft": false,
                "prerelease": false,
                "body": "wrong platform",
                "html_url": format!("{base}/ios"),
                "assets": []
            },
            {
                "tag_name": "windows-v0.3.0-alpha.1",
                "draft": false,
                "prerelease": true,
                "body": "prerelease notes",
                "html_url": format!("{base}/pre"),
                "assets": []
            },
            {
                "tag_name": "windows-v0.4.0",
                "draft": true,
                "prerelease": false,
                "body": "draft release",
                "html_url": format!("{base}/draft"),
                "assets": []
            },
            {
                "tag_name": "windows-v0.2.0",
                "draft": false,
                "prerelease": false,
                "body": "Release 0.2.0 notes",
                "html_url": format!("{base}/releases/windows-v0.2.0"),
                "assets": [
                    {
                        "name": UPDATE_MANIFEST_ASSET_NAME,
                        "browser_download_url": format!("{base}/manifest.json"),
                        "size": 0
                    },
                    {
                        "name": zip_name,
                        "browser_download_url": format!("{base}/{zip_name}"),
                        "size": zip_bytes.len()
                    }
                ]
            }
        ]);
        routes.insert(
            "/releases".to_string(),
            (
                200,
                "application/json".to_string(),
                must_ok(serde_json::to_vec(&releases), "serialize releases"),
            ),
        );
        routes
    }

    #[tokio::test]
    async fn full_mock_http_check_download_verify_and_extract_flow() {
        let zip_bytes = build_test_zip(&[
            TestZipEntry::File(APP_UI_EXE, b"new-ui-binary"),
            TestZipEntry::File(APP_HELPER_EXE, b"new-helper-binary"),
            TestZipEntry::File(APP_CORE_EXE, b"new-core-binary"),
            TestZipEntry::File("NOTICE.txt", b"notice-v0.2.0"),
            TestZipEntry::File(".portable", b"should-not-extract"),
            TestZipEntry::File("extra-ignored.txt", b"ignore-me"),
        ]);
        let zip_name = "tsubasax-0.2.0-windows-amd64-portable.zip";
        let manifest = sample_manifest("0.2.0", zip_name, &zip_bytes);
        let manifest_json = must_ok(serde_json::to_vec(&manifest), "serialize manifest");

        let (base_url, server_handle) = spawn_mock_http_server(|base| {
            build_mock_release_routes(base, zip_name, &zip_bytes, manifest_json)
        })
        .await;

        let releases_url = format!("{base_url}/releases");

        // 1. Stable check finds 0.2.0 (skips draft 0.4.0, prerelease 0.3.0-alpha.1, ios-v9.9.9).
        let outcome = must_ok(
            check_for_updates_from_url(&releases_url, "0.1.0", false).await,
            "check stable updates",
        );
        let UpdateCheckOutcome::Available(info) = outcome else {
            panic!("expected Available update");
        };
        assert_eq!(info.version, "0.2.0");
        assert_eq!(info.release_notes, "Release 0.2.0 notes");
        assert!(info.can_auto_apply);

        // 2. Same or newer version returns UpToDate.
        let up_to_date = must_ok(
            check_for_updates_from_url(&releases_url, "0.2.0", false).await,
            "check up to date",
        );
        assert!(matches!(up_to_date, UpdateCheckOutcome::UpToDate { .. }));

        // 3. Prerelease channel selects 0.3.0-alpha.1 and errors on missing manifest without fallback.
        let pre_err = check_for_updates_from_url(&releases_url, "0.1.0", true).await;
        assert!(matches!(
            pre_err,
            Err(UpdateError::ManifestMissing { ref tag_name }) if tag_name == "windows-v0.3.0-alpha.1"
        ));

        // 4. Download + SHA-256 verification + whitelist extraction succeeds.
        let tmp_dir = must_ok(tempfile::tempdir(), "create work dir");
        let last_downloaded = Arc::new(AtomicU64::new(0));
        let progress_counter = Arc::clone(&last_downloaded);
        let payload_dir = must_ok(
            download_and_extract_update(&info, tmp_dir.path(), move |done, _total| {
                progress_counter.store(done, AtomicOrdering::SeqCst);
            })
            .await,
            "download and extract update",
        );
        assert_eq!(
            last_downloaded.load(AtomicOrdering::SeqCst),
            info.asset_size
        );
        assert_eq!(
            must_ok(fs::read(payload_dir.join(APP_UI_EXE)), "read extracted ui"),
            b"new-ui-binary"
        );
        assert!(payload_dir.join(APP_HELPER_EXE).is_file());
        assert!(payload_dir.join(APP_CORE_EXE).is_file());
        assert!(payload_dir.join("NOTICE.txt").is_file());
        assert!(!payload_dir.join(".portable").exists());
        assert!(!payload_dir.join("extra-ignored.txt").exists());
        let leftover_zips: Vec<_> = must_ok(fs::read_dir(tmp_dir.path()), "read work dir")
            .filter_map(Result::ok)
            .filter(|e| e.file_name().to_string_lossy().ends_with(".part"))
            .collect();
        assert!(leftover_zips.is_empty());

        // 5. Tampered payload fails SHA-256 and deletes temporary file immediately.
        let mut tampered_info = info;
        tampered_info.asset_url = format!("{base_url}/tampered.zip");
        let tampered_dir = must_ok(tempfile::tempdir(), "create tampered work dir");
        let tampered_res =
            download_and_extract_update(&tampered_info, tampered_dir.path(), |_, _| {}).await;
        assert!(matches!(
            tampered_res,
            Err(UpdateError::ChecksumMismatch { .. })
        ));
        let leftover_tampered: Vec<_> = must_ok(fs::read_dir(tampered_dir.path()), "read dir")
            .filter_map(Result::ok)
            .collect();
        assert!(leftover_tampered.is_empty());

        server_handle.abort();
    }

    #[test]
    fn zip_extraction_rejects_path_traversal_and_symlinks() {
        let tmp = must_ok(tempfile::tempdir(), "tempdir");

        // Path traversal entry
        let traversal_zip_bytes = build_test_zip(&[
            TestZipEntry::File("../evil.exe", b"evil"),
            TestZipEntry::File(APP_UI_EXE, b"ui"),
            TestZipEntry::File(APP_HELPER_EXE, b"helper"),
            TestZipEntry::File(APP_CORE_EXE, b"core"),
        ]);
        let traversal_zip = tmp.path().join("traversal.zip");
        must_ok(
            fs::write(&traversal_zip, traversal_zip_bytes),
            "write traversal zip",
        );
        let res = extract_whitelisted_payload(&traversal_zip, &tmp.path().join("out_traversal"));
        assert!(matches!(res, Err(UpdateError::UnsafeArchiveEntry { .. })));

        // Backslash traversal entry
        let win_traversal_bytes = build_test_zip(&[
            TestZipEntry::File(r"sub\..\..\evil.exe", b"evil"),
            TestZipEntry::File(APP_UI_EXE, b"ui"),
            TestZipEntry::File(APP_HELPER_EXE, b"helper"),
            TestZipEntry::File(APP_CORE_EXE, b"core"),
        ]);
        let win_traversal_zip = tmp.path().join("win_traversal.zip");
        must_ok(
            fs::write(&win_traversal_zip, win_traversal_bytes),
            "write win traversal zip",
        );
        let res =
            extract_whitelisted_payload(&win_traversal_zip, &tmp.path().join("out_win_traversal"));
        assert!(matches!(res, Err(UpdateError::UnsafeArchiveEntry { .. })));

        // Symlink entry
        let symlink_zip_bytes = build_test_zip(&[
            TestZipEntry::Symlink(APP_UI_EXE, "/etc/passwd"),
            TestZipEntry::File(APP_HELPER_EXE, b"helper"),
            TestZipEntry::File(APP_CORE_EXE, b"core"),
        ]);
        let symlink_zip = tmp.path().join("symlink.zip");
        must_ok(
            fs::write(&symlink_zip, symlink_zip_bytes),
            "write symlink zip",
        );
        let res = extract_whitelisted_payload(&symlink_zip, &tmp.path().join("out_symlink"));
        assert!(matches!(res, Err(UpdateError::UnsafeArchiveEntry { .. })));

        // Missing required binary
        let incomplete_zip_bytes = build_test_zip(&[
            TestZipEntry::File(APP_UI_EXE, b"ui"),
            TestZipEntry::File(APP_HELPER_EXE, b"helper"),
        ]);
        let incomplete_zip = tmp.path().join("incomplete.zip");
        must_ok(
            fs::write(&incomplete_zip, incomplete_zip_bytes),
            "write incomplete zip",
        );
        let res = extract_whitelisted_payload(&incomplete_zip, &tmp.path().join("out_incomplete"));
        assert!(matches!(
            res,
            Err(UpdateError::MissingPayloadFile { ref file_name }) if file_name == APP_CORE_EXE
        ));
    }

    #[test]
    fn manifest_validation_accepts_unified_v_tag_and_rejects_mismatched_tags() {
        let current = must_ok(SemVer::parse("1.0.1"), "current");
        let zip_bytes = b"unified-zip-content";
        let unified = sample_manifest_with_tag(
            "v1.0.2",
            "1.0.2",
            "tsubasax-tsubasa-noncommercial-1.0.2-windows-amd64-portable.zip",
            zip_bytes,
        );
        let validated = must_ok(
            validate_manifest(&unified, "v1.0.2", &current),
            "validate unified manifest",
        );
        assert_eq!(validated.version, must_ok(SemVer::parse("1.0.2"), "1.0.2"));
        assert!(validated.can_auto_apply);

        let unified_pre = sample_manifest_with_tag(
            "v1.1.0-rc.1",
            "1.1.0-rc.1",
            "tsubasax-tsubasa-noncommercial-1.1.0-rc.1-windows-amd64-portable.zip",
            zip_bytes,
        );
        let validated_pre = must_ok(
            validate_manifest(&unified_pre, "v1.1.0-rc.1", &current),
            "validate unified prerelease manifest",
        );
        assert!(validated_pre.version.is_prerelease());

        // Cross-tag mismatch (manifest says v1.0.2 while release tag is windows-v1.0.2) must fail.
        assert!(matches!(
            validate_manifest(&unified, "windows-v1.0.2", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));

        // Other platform tags must be rejected.
        let android_manifest =
            sample_manifest_with_tag("android-v1.0.2", "1.0.2", "dummy.zip", zip_bytes);
        assert!(matches!(
            validate_manifest(&android_manifest, "android-v1.0.2", &current),
            Err(UpdateError::InvalidManifest { .. })
        ));
    }

    #[test]
    fn select_latest_release_supports_unified_and_legacy_tags_with_semver_ordering() {
        let make_release = |tag: &str, draft: bool, prerelease: bool| GitHubRelease {
            tag_name: tag.to_string(),
            draft,
            prerelease,
            body: None,
            html_url: format!("https://github.com/shiyang1026/TsubasaX/releases/tag/{tag}"),
            assets: Vec::new(),
        };

        // Unified v1.0.2 beats legacy windows-v1.0.1 and ignores other platforms/drafts/prereleases.
        let selected = select_latest_release(
            vec![
                make_release("ios-v9.9.9", false, false),
                make_release("macos-v8.8.8", false, false),
                make_release("android-v7.7.7", false, false),
                make_release("vnot-semver", false, false),
                make_release("v2.0.0", true, false),
                make_release("v1.1.0-rc.1", false, true),
                make_release("windows-v1.0.1", false, false),
                make_release("v1.0.2", false, false),
            ],
            false,
        );
        let Some((ver, rel)) = selected else {
            panic!("should select unified v1.0.2");
        };
        assert_eq!(ver, must_ok(SemVer::parse("1.0.2"), "1.0.2"));
        assert_eq!(rel.tag_name, "v1.0.2");

        // Higher legacy windows-v1.0.3 beats lower unified v1.0.2.
        let selected_legacy = select_latest_release(
            vec![
                make_release("v1.0.2", false, false),
                make_release("windows-v1.0.3", false, false),
            ],
            false,
        );
        let Some((ver_legacy, rel_legacy)) = selected_legacy else {
            panic!("should select windows-v1.0.3");
        };
        assert_eq!(ver_legacy, must_ok(SemVer::parse("1.0.3"), "1.0.3"));
        assert_eq!(rel_legacy.tag_name, "windows-v1.0.3");

        // Identical SemVer prefers unified v* over legacy windows-v* regardless of input order.
        let legacy_first = select_latest_release(
            vec![
                make_release("windows-v1.0.2", false, false),
                make_release("v1.0.2", false, false),
            ],
            false,
        );
        let Some((_, legacy_first_winner)) = legacy_first else {
            panic!("legacy_first should select v1.0.2");
        };
        assert_eq!(legacy_first_winner.tag_name, "v1.0.2");

        let unified_first = select_latest_release(
            vec![
                make_release("v1.0.2", false, false),
                make_release("windows-v1.0.2", false, false),
            ],
            false,
        );
        let Some((_, unified_first_winner)) = unified_first else {
            panic!("unified_first should select v1.0.2");
        };
        assert_eq!(unified_first_winner.tag_name, "v1.0.2");
    }

    #[tokio::test]
    async fn unified_v_tag_release_checks_and_validates_end_to_end() {
        let zip_bytes = build_test_zip(&[
            TestZipEntry::File(APP_UI_EXE, b"ui-1.0.2"),
            TestZipEntry::File(APP_HELPER_EXE, b"helper-1.0.2"),
            TestZipEntry::File(APP_CORE_EXE, b"core-1.0.2"),
        ]);
        let zip_name = "tsubasax-tsubasa-noncommercial-1.0.2-windows-amd64-portable.zip";
        let manifest = sample_manifest_with_tag("v1.0.2", "1.0.2", zip_name, &zip_bytes);
        let manifest_json = must_ok(serde_json::to_vec(&manifest), "serialize unified manifest");

        let (base_url, server_handle) = spawn_mock_http_server(|base| {
            let mut routes = HashMap::new();
            routes.insert(
                "/manifest-v1.0.2.json".to_string(),
                (200, "application/json".to_string(), manifest_json),
            );
            routes.insert(
                format!("/{zip_name}"),
                (
                    200,
                    "application/octet-stream".to_string(),
                    zip_bytes.clone(),
                ),
            );
            let releases = serde_json::json!([
                {
                    "tag_name": "windows-v1.0.1",
                    "draft": false,
                    "prerelease": false,
                    "body": "legacy 1.0.1",
                    "html_url": format!("{base}/releases/windows-v1.0.1"),
                    "assets": []
                },
                {
                    "tag_name": "v1.0.2",
                    "draft": false,
                    "prerelease": false,
                    "body": "Unified 1.0.2 release",
                    "html_url": format!("{base}/releases/v1.0.2"),
                    "assets": [
                        {
                            "name": UPDATE_MANIFEST_ASSET_NAME,
                            "browser_download_url": format!("{base}/manifest-v1.0.2.json"),
                            "size": 0
                        },
                        {
                            "name": zip_name,
                            "browser_download_url": format!("{base}/{zip_name}"),
                            "size": zip_bytes.len()
                        }
                    ]
                }
            ]);
            routes.insert(
                "/releases".to_string(),
                (
                    200,
                    "application/json".to_string(),
                    must_ok(serde_json::to_vec(&releases), "serialize releases"),
                ),
            );
            routes
        })
        .await;

        let releases_url = format!("{base_url}/releases");
        let outcome = must_ok(
            check_for_updates_from_url(&releases_url, "1.0.1", false).await,
            "check unified release",
        );
        let UpdateCheckOutcome::Available(info) = outcome else {
            panic!("expected unified v1.0.2 update");
        };
        assert_eq!(info.tag_name, "v1.0.2");
        assert_eq!(info.version, "1.0.2");
        assert_eq!(info.asset_name, zip_name);
        assert!(info.can_auto_apply);

        let stage_dir = must_ok(tempfile::tempdir(), "create unified stage dir");
        let payload_dir = must_ok(
            download_and_extract_update(&info, stage_dir.path(), |_, _| {}).await,
            "download and extract unified update",
        );
        assert_eq!(
            must_ok(fs::read(payload_dir.join(APP_UI_EXE)), "read unified ui"),
            b"ui-1.0.2"
        );
        assert!(payload_dir.join(APP_HELPER_EXE).is_file());
        assert!(payload_dir.join(APP_CORE_EXE).is_file());

        let up_to_date = must_ok(
            check_for_updates_from_url(&releases_url, "1.0.2", false).await,
            "unified up to date",
        );
        assert!(matches!(up_to_date, UpdateCheckOutcome::UpToDate { .. }));

        server_handle.abort();
    }
}

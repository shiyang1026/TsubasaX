use std::fmt::Write as _;
use std::fs;
use std::path::{Component, Path, PathBuf};

use crate::error::HelperError;

pub const DEFAULT_MAX_CONFIG_BYTES: u64 = 16 * 1024 * 1024;
const BEARER_TOKEN_BYTES: usize = 32;

#[derive(Debug, Clone)]
pub struct PathPolicy {
    pub allowed_roots: Vec<PathBuf>,
    pub max_config_bytes: u64,
    pub require_non_empty_roots: bool,
    pub allow_macos_peer_app_dirs: bool,
}

impl Default for PathPolicy {
    fn default() -> Self {
        Self {
            allowed_roots: Vec::new(),
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            require_non_empty_roots: false,
            allow_macos_peer_app_dirs: false,
        }
    }
}

impl PathPolicy {
    #[must_use]
    pub fn with_allowed_roots(allowed_roots: Vec<PathBuf>) -> Self {
        Self {
            allowed_roots,
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            require_non_empty_roots: false,
            allow_macos_peer_app_dirs: false,
        }
    }

    #[must_use]
    pub fn strict_with_allowed_roots(allowed_roots: Vec<PathBuf>) -> Self {
        Self {
            allowed_roots,
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            require_non_empty_roots: true,
            allow_macos_peer_app_dirs: false,
        }
    }

    #[must_use]
    pub const fn with_macos_peer_app_dirs(mut self, enabled: bool) -> Self {
        self.allow_macos_peer_app_dirs = enabled;
        self
    }

    pub fn validate_config_path(&self, raw: &str) -> Result<PathBuf, HelperError> {
        self.validate_config_path_for_uid(raw, None)
    }

    pub fn validate_config_path_for_uid(
        &self,
        raw: &str,
        peer_uid: Option<u32>,
    ) -> Result<PathBuf, HelperError> {
        let candidate = parse_safe_path("config_path", raw)?;
        let meta = fs::metadata(&candidate).map_err(|err| {
            HelperError::NotFound(format!(
                "config file '{}' is not accessible: {err}",
                candidate.display()
            ))
        })?;
        if !meta.is_file() {
            return Err(HelperError::SecurityViolation(format!(
                "config_path '{}' must be a regular file",
                candidate.display()
            )));
        }
        if meta.len() > self.max_config_bytes {
            return Err(HelperError::InvalidInput(format!(
                "config file '{}' exceeds maximum allowed size of {} bytes",
                candidate.display(),
                self.max_config_bytes
            )));
        }
        let canonical = fs::canonicalize(&candidate).map_err(|err| {
            HelperError::SecurityViolation(format!(
                "failed to canonicalize config_path '{}': {err}",
                candidate.display()
            ))
        })?;
        self.ensure_within_allowed_roots("config_path", &canonical, peer_uid)?;
        Ok(canonical)
    }

    pub fn validate_directory_path(&self, field: &str, raw: &str) -> Result<PathBuf, HelperError> {
        self.validate_directory_path_for_uid(field, raw, None)
    }

    pub fn validate_directory_path_for_uid(
        &self,
        field: &str,
        raw: &str,
        peer_uid: Option<u32>,
    ) -> Result<PathBuf, HelperError> {
        let candidate = parse_safe_path(field, raw)?;
        let meta = fs::metadata(&candidate).map_err(|err| {
            HelperError::NotFound(format!(
                "{field} '{}' is not accessible: {err}",
                candidate.display()
            ))
        })?;
        if !meta.is_dir() {
            return Err(HelperError::SecurityViolation(format!(
                "{field} '{}' must be an existing directory",
                candidate.display()
            )));
        }
        let canonical = fs::canonicalize(&candidate).map_err(|err| {
            HelperError::SecurityViolation(format!(
                "failed to canonicalize {field} '{}': {err}",
                candidate.display()
            ))
        })?;
        self.ensure_within_allowed_roots(field, &canonical, peer_uid)?;
        Ok(canonical)
    }

    fn ensure_within_allowed_roots(
        &self,
        field: &str,
        canonical_target: &Path,
        peer_uid: Option<u32>,
    ) -> Result<(), HelperError> {
        if self.allowed_roots.is_empty() && !self.allow_macos_peer_app_dirs {
            if self.require_non_empty_roots {
                return Err(HelperError::SecurityViolation(format!(
                    "{field} rejected: strict path policy requires non-empty allowed_roots"
                )));
            }
            return Ok(());
        }
        for root in &self.allowed_roots {
            let Ok(canonical_root) = fs::canonicalize(root) else {
                continue;
            };
            if canonical_target.starts_with(&canonical_root) {
                return Ok(());
            }
        }
        #[cfg(target_os = "macos")]
        if self.allow_macos_peer_app_dirs
            && peer_uid.is_some_and(|uid| is_trusted_macos_peer_app_path(canonical_target, uid))
        {
            return Ok(());
        }
        #[cfg(not(target_os = "macos"))]
        let _ = peer_uid;

        Err(HelperError::SecurityViolation(format!(
            "{field} '{}' is outside allowed directory roots",
            canonical_target.display()
        )))
    }
}

#[cfg(target_os = "macos")]
fn is_trusted_macos_peer_app_path(canonical_target: &Path, peer_uid: u32) -> bool {
    use std::ffi::OsStr;
    use std::os::unix::fs::MetadataExt;

    let mut comps = canonical_target.components();
    let Some(Component::RootDir) = comps.next() else {
        return false;
    };
    let Some(Component::Normal(users_dir)) = comps.next() else {
        return false;
    };
    if users_dir != OsStr::new("Users") {
        return false;
    }
    let Some(Component::Normal(user_name)) = comps.next() else {
        return false;
    };
    let Some(Component::Normal(library_dir)) = comps.next() else {
        return false;
    };
    if library_dir != OsStr::new("Library") {
        return false;
    }
    let Some(Component::Normal(bucket_dir)) = comps.next() else {
        return false;
    };
    if bucket_dir != OsStr::new("Application Support") && bucket_dir != OsStr::new("Caches") {
        return false;
    }
    let Some(Component::Normal(app_dir)) = comps.next() else {
        return false;
    };
    if app_dir != OsStr::new("TsubasaX") {
        return false;
    }

    let app_root = PathBuf::from("/Users")
        .join(user_name)
        .join("Library")
        .join(bucket_dir)
        .join("TsubasaX");
    let Ok(meta) = fs::symlink_metadata(&app_root) else {
        return false;
    };
    if !meta.file_type().is_dir() {
        return false;
    }
    let owner = meta.uid();
    if owner != peer_uid && owner != 0 {
        return false;
    }
    (meta.mode() & 0o002) == 0
}

pub trait BinaryVerifier: Send + Sync {
    fn verify(&self, canonical_binary: &Path) -> Result<(), HelperError>;
}

#[derive(Debug, Default)]
pub struct DefaultBinaryVerifier;

impl BinaryVerifier for DefaultBinaryVerifier {
    fn verify(&self, canonical_binary: &Path) -> Result<(), HelperError> {
        validate_core_binary_permissions(canonical_binary)
    }
}

#[cfg(target_os = "macos")]
#[derive(Debug, Clone)]
pub struct MacosCodeSignBinaryVerifier {
    requirement: String,
}

#[cfg(target_os = "macos")]
impl MacosCodeSignBinaryVerifier {
    #[must_use]
    pub fn new(requirement: impl Into<String>) -> Self {
        Self {
            requirement: requirement.into(),
        }
    }
}

#[cfg(target_os = "macos")]
impl BinaryVerifier for MacosCodeSignBinaryVerifier {
    fn verify(&self, canonical_binary: &Path) -> Result<(), HelperError> {
        validate_core_binary_permissions(canonical_binary)?;
        macos_static_codesign::verify_path_requirement(canonical_binary, &self.requirement)
    }
}

pub fn validate_core_binary(
    binary_path: &Path,
    verifier: &dyn BinaryVerifier,
) -> Result<PathBuf, HelperError> {
    let meta = fs::metadata(binary_path).map_err(|err| {
        HelperError::NotFound(format!(
            "core binary '{}' is not accessible: {err}",
            binary_path.display()
        ))
    })?;
    if !meta.is_file() {
        return Err(HelperError::SecurityViolation(format!(
            "core binary '{}' must be a regular file",
            binary_path.display()
        )));
    }
    let canonical = fs::canonicalize(binary_path).map_err(|err| {
        HelperError::SecurityViolation(format!(
            "failed to canonicalize core binary '{}': {err}",
            binary_path.display()
        ))
    })?;
    verifier.verify(&canonical)?;
    Ok(canonical)
}

fn validate_core_binary_permissions(canonical_binary: &Path) -> Result<(), HelperError> {
    let meta = fs::symlink_metadata(canonical_binary).map_err(|err| {
        HelperError::SecurityViolation(format!(
            "failed to inspect core binary '{}': {err}",
            canonical_binary.display()
        ))
    })?;
    if !meta.is_file() {
        return Err(HelperError::SecurityViolation(format!(
            "core binary '{}' is not a regular file",
            canonical_binary.display()
        )));
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;

        let mode = meta.mode();
        if (mode & 0o002) != 0 {
            return Err(HelperError::SecurityViolation(format!(
                "core binary '{}' must not be world-writable (mode {:#o})",
                canonical_binary.display(),
                mode & 0o777
            )));
        }
        let owner_uid = meta.uid();
        let current_uid = rustix::process::geteuid().as_raw();
        let owner_allowed = owner_uid == 0
            || owner_uid == current_uid
            || is_same_bundle_sibling_owner(canonical_binary, owner_uid);
        if !owner_allowed {
            return Err(HelperError::SecurityViolation(format!(
                "core binary '{}' has untrusted owner uid {owner_uid}",
                canonical_binary.display()
            )));
        }
    }

    #[cfg(windows)]
    validate_windows_binary_dacl(canonical_binary)?;

    Ok(())
}

#[cfg(all(unix, not(target_os = "macos")))]
const fn is_same_bundle_sibling_owner(_canonical_binary: &Path, _binary_owner_uid: u32) -> bool {
    false
}

#[cfg(target_os = "macos")]
fn is_same_bundle_sibling_owner(canonical_binary: &Path, binary_owner_uid: u32) -> bool {
    use std::os::unix::fs::MetadataExt;

    let Ok(current_exe) = std::env::current_exe() else {
        return false;
    };
    let Ok(canonical_exe) = fs::canonicalize(&current_exe) else {
        return false;
    };
    let (Some(exe_dir), Some(bin_dir)) = (canonical_exe.parent(), canonical_binary.parent()) else {
        return false;
    };
    if exe_dir != bin_dir {
        return false;
    }
    let Ok(exe_meta) = fs::symlink_metadata(&canonical_exe) else {
        return false;
    };
    exe_meta.uid() == binary_owner_uid && (exe_meta.mode() & 0o002) == 0
}

#[cfg(target_os = "macos")]
mod macos_static_codesign {
    use std::ffi::c_void;
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr;

    use crate::error::HelperError;

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_SEC_CS_DEFAULT_FLAGS: u32 = 0;

    struct CfGuard(*const c_void);

    impl CfGuard {
        const fn as_ptr(&self) -> *const c_void {
            self.0
        }
    }

    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: `self.0` came from a CoreFoundation / Security Create API.
                #[allow(unsafe_code)]
                unsafe {
                    CFRelease(self.0);
                }
            }
        }
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn CFURLCreateFromFileSystemRepresentation(
            allocator: *const c_void,
            buffer: *const u8,
            buf_len: isize,
            is_directory: u8,
        ) -> *const c_void;
        fn CFStringCreateWithBytes(
            allocator: *const c_void,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external_representation: u8,
        ) -> *const c_void;
        fn CFRelease(cf: *const c_void);
    }

    #[link(name = "Security", kind = "framework")]
    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn SecStaticCodeCreateWithPath(
            path: *const c_void,
            flags: u32,
            static_code: *mut *const c_void,
        ) -> i32;
        fn SecRequirementCreateWithString(
            text: *const c_void,
            flags: u32,
            requirement: *mut *const c_void,
        ) -> i32;
        fn SecStaticCodeCheckValidity(
            static_code: *const c_void,
            flags: u32,
            requirement: *const c_void,
        ) -> i32;
    }

    pub fn verify_path_requirement(path: &Path, requirement: &str) -> Result<(), HelperError> {
        let raw_path = path.as_os_str().as_bytes();
        let path_len = isize::try_from(raw_path.len()).map_err(|_| {
            HelperError::SecurityViolation("core binary path exceeds CFIndex range".to_string())
        })?;
        // SAFETY: `raw_path` has valid length `path_len`.
        #[allow(unsafe_code)]
        let url_ref = unsafe {
            CFURLCreateFromFileSystemRepresentation(ptr::null(), raw_path.as_ptr(), path_len, 0)
        };
        if url_ref.is_null() {
            return Err(HelperError::SecurityViolation(
                "failed to create CFURL for core binary".to_string(),
            ));
        }
        let url_guard = CfGuard(url_ref);

        let mut code_ref: *const c_void = ptr::null();
        // SAFETY: `url_guard` holds a valid CFURLRef and `code_ref` receives a retained SecStaticCodeRef.
        #[allow(unsafe_code)]
        let create_status = unsafe {
            SecStaticCodeCreateWithPath(
                url_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                &raw mut code_ref,
            )
        };
        if create_status != 0 || code_ref.is_null() {
            return Err(HelperError::SecurityViolation(format!(
                "SecStaticCodeCreateWithPath failed for '{}' (OSStatus {create_status})",
                path.display()
            )));
        }
        let code_guard = CfGuard(code_ref);

        let req_len = isize::try_from(requirement.len()).map_err(|_| {
            HelperError::SecurityViolation("macOS core requirement exceeds CFIndex".to_string())
        })?;
        // SAFETY: `requirement` is valid UTF-8 for `req_len` bytes.
        #[allow(unsafe_code)]
        let req_str = unsafe {
            CFStringCreateWithBytes(
                ptr::null(),
                requirement.as_ptr(),
                req_len,
                K_CF_STRING_ENCODING_UTF8,
                0,
            )
        };
        if req_str.is_null() {
            return Err(HelperError::SecurityViolation(
                "failed to create CFString for macOS core requirement".to_string(),
            ));
        }
        let req_str_guard = CfGuard(req_str);

        let mut req_ref: *const c_void = ptr::null();
        // SAFETY: `req_str_guard` holds a valid CFStringRef and `req_ref` receives a retained SecRequirementRef.
        #[allow(unsafe_code)]
        let req_status = unsafe {
            SecRequirementCreateWithString(
                req_str_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                &raw mut req_ref,
            )
        };
        if req_status != 0 || req_ref.is_null() {
            return Err(HelperError::SecurityViolation(format!(
                "SecRequirementCreateWithString failed for core binary (OSStatus {req_status})"
            )));
        }
        let req_guard = CfGuard(req_ref);

        // SAFETY: Both `code_guard` and `req_guard` hold valid Security framework references.
        #[allow(unsafe_code)]
        let check_status = unsafe {
            SecStaticCodeCheckValidity(
                code_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                req_guard.as_ptr(),
            )
        };
        if check_status != 0 {
            return Err(HelperError::SecurityViolation(format!(
                "core binary '{}' failed macOS code-signing check (OSStatus {check_status})",
                path.display()
            )));
        }
        Ok(())
    }
}

#[cfg(windows)]
fn validate_windows_binary_dacl(canonical_binary: &Path) -> Result<(), HelperError> {
    let dacl_sddl = read_windows_file_dacl_sddl(canonical_binary)?;
    if has_unprivileged_write_ace(&dacl_sddl) {
        return Err(HelperError::SecurityViolation(format!(
            "core binary '{}' grants write permission to broad unprivileged Windows trustees",
            canonical_binary.display()
        )));
    }
    Ok(())
}

#[cfg(windows)]
pub(crate) fn read_windows_file_dacl_sddl(path: &Path) -> Result<String, HelperError> {
    use std::ffi::{OsString, c_void};
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use std::ptr;

    use windows_sys::Win32::Foundation::{ERROR_SUCCESS, FALSE, HLOCAL, LocalFree};
    use windows_sys::Win32::Security::Authorization::{
        ConvertSecurityDescriptorToStringSecurityDescriptorW, GetNamedSecurityInfoW,
        SDDL_REVISION_1, SE_FILE_OBJECT,
    };
    use windows_sys::Win32::Security::{DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR};
    use windows_sys::core::PWSTR;

    struct LocalMemGuard(HLOCAL);
    impl Drop for LocalMemGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: Allocated by Win32 GetNamedSecurityInfoW / ConvertSecurityDescriptorToStringSecurityDescriptorW.
                #[allow(unsafe_code)]
                unsafe {
                    let _ = LocalFree(self.0);
                }
            }
        }
    }

    let wide: Vec<u16> = path
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let mut sd_ptr: PSECURITY_DESCRIPTOR = ptr::null_mut();
    // SAFETY: `wide` is NUL-terminated UTF-16; Win32 allocates `sd_ptr` on ERROR_SUCCESS.
    #[allow(unsafe_code)]
    let status = unsafe {
        GetNamedSecurityInfoW(
            wide.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            &raw mut sd_ptr,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::SecurityViolation(format!(
            "GetNamedSecurityInfoW failed for '{}': Win32 error {status}",
            path.display()
        )));
    }
    let _sd_guard = LocalMemGuard(sd_ptr);

    let mut text_ptr: PWSTR = ptr::null_mut();
    // SAFETY: `sd_ptr` is valid for this scope; Win32 allocates `text_ptr`.
    #[allow(unsafe_code)]
    let ok = unsafe {
        ConvertSecurityDescriptorToStringSecurityDescriptorW(
            sd_ptr,
            SDDL_REVISION_1,
            DACL_SECURITY_INFORMATION,
            &raw mut text_ptr,
            ptr::null_mut(),
        )
    };
    if ok == FALSE || text_ptr.is_null() {
        return Err(HelperError::SecurityViolation(format!(
            "failed to format DACL SDDL for '{}'",
            path.display()
        )));
    }
    let _text_guard = LocalMemGuard(text_ptr.cast::<c_void>());

    // SAFETY: `text_ptr` is a NUL-terminated UTF-16 string valid until LocalFree.
    #[allow(unsafe_code)]
    let slice = unsafe {
        let mut len = 0usize;
        while *text_ptr.add(len) != 0 {
            len += 1;
        }
        std::slice::from_raw_parts(text_ptr, len)
    };
    Ok(OsString::from_wide(slice).to_string_lossy().into_owned())
}

#[cfg(any(windows, test))]
fn has_unprivileged_write_ace(dacl_sddl: &str) -> bool {
    const BROAD_TRUSTEES: &[&str] = &[
        "WD",
        "AU",
        "BU",
        "AN",
        "S-1-1-0",
        "S-1-5-7",
        "S-1-5-11",
        "S-1-5-32-545",
    ];
    let mut rest = dacl_sddl;
    while let Some(start) = rest.find('(') {
        let after = &rest[start + 1..];
        let Some(end) = after.find(')') else {
            break;
        };
        let ace = &after[..end];
        let parts: Vec<&str> = ace.split(';').collect();
        if parts.len() == 6 && parts[0] == "A" {
            let rights = parts[2];
            let trustee = parts[5];
            let is_broad = BROAD_TRUSTEES
                .iter()
                .any(|blocked| trustee.eq_ignore_ascii_case(blocked));
            let grants_write = rights.contains("FA")
                || rights.contains("GA")
                || rights.contains("GW")
                || rights.contains("FW")
                || rights.contains("WD")
                || rights.contains("WO")
                || rights.contains("0x1201bf")
                || rights.contains("0x1f01ff");
            if is_broad && grants_write {
                return true;
            }
        }
        rest = &after[end + 1..];
    }
    false
}

pub fn generate_bearer_token() -> Result<String, HelperError> {
    let mut raw = [0u8; BEARER_TOKEN_BYTES];
    getrandom::fill(&mut raw).map_err(|err| {
        HelperError::Core(format!(
            "failed to generate cryptographic bearer token: {err}"
        ))
    })?;
    let mut encoded = String::with_capacity(BEARER_TOKEN_BYTES * 2);
    for byte in raw {
        let _ = write!(encoded, "{byte:02x}");
    }
    Ok(encoded)
}

pub fn generate_snapshot_id() -> Result<String, HelperError> {
    let mut raw = [0u8; 8];
    getrandom::fill(&mut raw).map_err(|err| {
        HelperError::Snapshot(format!("failed to generate snapshot identifier: {err}"))
    })?;
    let mut encoded = String::from("snap-");
    for byte in raw {
        let _ = write!(encoded, "{byte:02x}");
    }
    Ok(encoded)
}

fn parse_safe_path(field: &str, raw: &str) -> Result<PathBuf, HelperError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(HelperError::InvalidInput(format!(
            "{field} must not be empty"
        )));
    }
    if trimmed.contains('\0') || trimmed.chars().any(char::is_control) {
        return Err(HelperError::SecurityViolation(format!(
            "{field} contains forbidden control characters"
        )));
    }
    if trimmed.split(['/', '\\']).any(|segment| segment == "..") {
        return Err(HelperError::SecurityViolation(format!(
            "{field} contains forbidden parent directory traversal"
        )));
    }
    let path = PathBuf::from(trimmed);
    if path
        .components()
        .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(HelperError::SecurityViolation(format!(
            "{field} contains forbidden parent directory traversal"
        )));
    }
    Ok(path)
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;

    #[test]
    fn path_policy_blocks_traversal_backslash_and_escape_outside_allowed_roots() {
        let Ok(allowed) = tempfile::tempdir() else {
            panic!("failed to create allowed temp dir");
        };
        let Ok(outside) = tempfile::tempdir() else {
            panic!("failed to create outside temp dir");
        };

        let inside_cfg = allowed.path().join("config.json");
        let outside_cfg = outside.path().join("config.json");
        assert!(fs::write(&inside_cfg, b"{}").is_ok());
        assert!(fs::write(&outside_cfg, b"{}").is_ok());

        let policy = PathPolicy::with_allowed_roots(vec![allowed.path().to_path_buf()]);
        assert!(
            policy
                .validate_config_path(&inside_cfg.to_string_lossy())
                .is_ok()
        );
        assert!(matches!(
            policy.validate_config_path(&outside_cfg.to_string_lossy()),
            Err(HelperError::SecurityViolation(_))
        ));
        assert!(matches!(
            policy.validate_config_path("../config.json"),
            Err(HelperError::SecurityViolation(_))
        ));
        assert!(matches!(
            policy.validate_config_path(r"C:\ProgramData\TsubasaX\..\Windows\win.ini"),
            Err(HelperError::SecurityViolation(_))
        ));

        let strict_empty = PathPolicy::strict_with_allowed_roots(Vec::new());
        assert!(matches!(
            strict_empty.validate_config_path(&inside_cfg.to_string_lossy()),
            Err(HelperError::SecurityViolation(_))
        ));
    }

    #[test]
    fn path_policy_rejects_oversized_config_file() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let cfg = dir.path().join("large.json");
        assert!(fs::write(&cfg, vec![b' '; 256]).is_ok());

        let policy = PathPolicy {
            allowed_roots: vec![dir.path().to_path_buf()],
            max_config_bytes: 128,
            require_non_empty_roots: true,
            ..PathPolicy::default()
        };
        assert!(matches!(
            policy.validate_config_path(&cfg.to_string_lossy()),
            Err(HelperError::InvalidInput(_))
        ));
    }

    #[test]
    fn windows_binary_dacl_inspector_detects_broad_write_aces() {
        assert!(has_unprivileged_write_ace(
            "D:(A;;FA;;;SY)(A;;0x1201bf;;;BU)"
        ));
        assert!(has_unprivileged_write_ace("D:(A;;GW;;;WD)"));
        assert!(!has_unprivileged_write_ace(
            "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;0x1200a9;;;BU)"
        ));
    }

    #[test]
    fn bearer_token_generation_produces_64_hex_chars_and_unique_values() {
        let Ok(first) = generate_bearer_token() else {
            panic!("failed to generate first token");
        };
        let Ok(second) = generate_bearer_token() else {
            panic!("failed to generate second token");
        };
        assert_eq!(first.len(), 64);
        assert!(first.chars().all(|ch| ch.is_ascii_hexdigit()));
        assert_ne!(first, second);
    }
}

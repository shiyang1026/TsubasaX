use std::fs::{self, DirBuilder, Permissions};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::UnixStream as StdUnixStream;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use tokio::net::{UnixListener, UnixStream};

use crate::error::IpcError;
use crate::transport::{ClientConfig, Endpoint, PeerAuthorizer, PeerIdentity, ServerConfig};

// macOS sockaddr_un.sun_path holds 104 bytes including the trailing NUL terminator.
const MAX_UNIX_SOCKET_PATH_BYTES: usize = 103;
const ROOT_UID: u32 = 0;

#[cfg(target_os = "macos")]
#[derive(Debug, Clone, PartialEq, Eq)]
struct PinnedMacosBundleDir {
    path: PathBuf,
    identity: Option<(u64, u64)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnixPeerPolicy {
    allowed_uids: Vec<u32>,
    allow_all_local_users_with_audit: bool,
    #[cfg(target_os = "macos")]
    macos_code_requirement: Option<String>,
    #[cfg(target_os = "macos")]
    macos_allowed_bundle_dir: Option<PinnedMacosBundleDir>,
}

impl UnixPeerPolicy {
    #[must_use]
    pub fn current_user_and_root() -> Self {
        let current = current_effective_uid();
        let mut allowed_uids = vec![current];
        if current != ROOT_UID {
            allowed_uids.push(ROOT_UID);
        }
        Self {
            allowed_uids,
            allow_all_local_users_with_audit: false,
            #[cfg(target_os = "macos")]
            macos_code_requirement: None,
            #[cfg(target_os = "macos")]
            macos_allowed_bundle_dir: None,
        }
    }

    #[must_use]
    pub const fn only_uids(allowed_uids: Vec<u32>) -> Self {
        Self {
            allowed_uids,
            allow_all_local_users_with_audit: false,
            #[cfg(target_os = "macos")]
            macos_code_requirement: None,
            #[cfg(target_os = "macos")]
            macos_allowed_bundle_dir: None,
        }
    }

    #[must_use]
    pub fn with_uid(mut self, uid: u32) -> Self {
        if !self.allowed_uids.contains(&uid) {
            self.allowed_uids.push(uid);
        }
        self
    }

    #[must_use]
    pub fn with_local_authenticated_users(mut self) -> Self {
        self.allow_all_local_users_with_audit = true;
        self
    }

    #[cfg(target_os = "macos")]
    #[must_use]
    pub fn with_macos_code_requirement(mut self, requirement: impl Into<String>) -> Self {
        let trimmed = requirement.into().trim().to_string();
        if !trimmed.is_empty() {
            self.macos_code_requirement = Some(trimmed);
        }
        self
    }

    #[cfg(target_os = "macos")]
    #[must_use]
    pub fn with_macos_allowed_bundle_dir(mut self, bundle_macos_dir: impl Into<PathBuf>) -> Self {
        let raw_dir = bundle_macos_dir.into();
        let canonical = fs::canonicalize(&raw_dir).unwrap_or(raw_dir);
        let identity = fs::symlink_metadata(&canonical)
            .ok()
            .filter(fs::Metadata::is_dir)
            .map(|meta| (meta.dev(), meta.ino()));
        self.macos_allowed_bundle_dir = Some(PinnedMacosBundleDir {
            path: canonical,
            identity,
        });
        self
    }

    #[must_use]
    pub fn allowed_uids(&self) -> &[u32] {
        &self.allowed_uids
    }
}

impl PeerAuthorizer for UnixPeerPolicy {
    fn authorize(&self, peer: &PeerIdentity) -> Result<(), String> {
        #[cfg(target_os = "macos")]
        if let Some(requirement) = &self.macos_code_requirement {
            if peer.uid == ROOT_UID && self.allowed_uids.contains(&ROOT_UID) {
                return Ok(());
            }
            let Some(token) = peer.audit_token else {
                return Err("missing macOS peer audit token for code-signing check".to_string());
            };
            macos_codesign::verify_audit_token_requirement(token, requirement)?;
            if self.allowed_uids.contains(&peer.uid)
                || (self.allow_all_local_users_with_audit && peer.pid.is_some())
            {
                return Ok(());
            }
            return Err(format!(
                "signed peer uid {} is not permitted by unix peer policy",
                peer.uid
            ));
        }

        #[cfg(target_os = "macos")]
        if let Some(bundle_dir) = &self.macos_allowed_bundle_dir {
            if peer.uid == ROOT_UID && self.allowed_uids.contains(&ROOT_UID) {
                return Ok(());
            }
            let Some(token) = peer.audit_token else {
                return Err("missing macOS peer audit token for bundle peer check".to_string());
            };
            let bundle_owner_uid = macos_codesign::verify_audit_token_in_bundle(
                token,
                &bundle_dir.path,
                bundle_dir.identity,
            )?;
            // For non-root-owned bundles (e.g. ad-hoc builds owned by an individual user),
            // only the bundle owner may control the privileged daemon to prevent cross-user
            // DYLD injection into an unhardened ad-hoc app bundle.
            if bundle_owner_uid != ROOT_UID && peer.uid != bundle_owner_uid {
                return Err(format!(
                    "peer uid {} does not match non-root bundle owner uid {}",
                    peer.uid, bundle_owner_uid
                ));
            }
            if self.allowed_uids.contains(&peer.uid)
                || (self.allow_all_local_users_with_audit && peer.pid.is_some())
            {
                return Ok(());
            }
            return Err(format!(
                "bundle peer uid {} is not permitted by unix peer policy",
                peer.uid
            ));
        }

        if self.allowed_uids.contains(&peer.uid) {
            return Ok(());
        }
        if self.allow_all_local_users_with_audit && peer.pid.is_some() {
            #[cfg(target_os = "macos")]
            {
                if peer.audit_token.is_some() {
                    return Ok(());
                }
            }
            #[cfg(not(target_os = "macos"))]
            {
                return Ok(());
            }
        }
        Err(format!(
            "peer uid {} is not in allowed uid set {:?}",
            peer.uid, self.allowed_uids
        ))
    }
}

#[must_use]
pub fn current_effective_uid() -> u32 {
    rustix::process::geteuid().as_raw()
}

pub fn validate_socket_path(path: &Path) -> Result<(), IpcError> {
    let raw = path.as_os_str().as_bytes();
    if raw.is_empty() {
        return Err(IpcError::InvalidEndpoint(
            "unix socket path must not be empty".to_string(),
        ));
    }
    if raw.contains(&0) {
        return Err(IpcError::InvalidEndpoint(
            "unix socket path must not contain NUL bytes".to_string(),
        ));
    }
    if raw.len() > MAX_UNIX_SOCKET_PATH_BYTES {
        return Err(IpcError::InvalidEndpoint(format!(
            "unix socket path exceeds {MAX_UNIX_SOCKET_PATH_BYTES} bytes"
        )));
    }
    if path
        .components()
        .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(IpcError::InvalidEndpoint(
            "unix socket path must not contain parent directory traversal segments".to_string(),
        ));
    }
    Ok(())
}

pub struct UnixIpcListener {
    listener: UnixListener,
    path: PathBuf,
    bound_identity: (u64, u64),
    authorizer: Arc<dyn PeerAuthorizer>,
}

impl UnixIpcListener {
    pub fn bind(config: &ServerConfig) -> Result<Self, IpcError> {
        let Endpoint::UnixSocket(path) = &config.endpoint;
        validate_socket_path(path)?;
        ensure_private_parent_dir(path, config.parent_dir_mode)?;
        ensure_safe_socket_slot(path)?;

        let listener = UnixListener::bind(path)?;
        if let Err(err) = fs::set_permissions(path, Permissions::from_mode(config.socket_mode)) {
            let _ = remove_if_socket(path);
            return Err(IpcError::Io(err));
        }
        let meta = match fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(err) => {
                let _ = remove_if_socket(path);
                return Err(IpcError::Io(err));
            }
        };

        tracing::info!(
            event = "unix_listener_bound",
            endpoint = %path.display(),
            socket_mode = format_args!("{:#o}", config.socket_mode),
            "bound unix domain socket listener"
        );

        Ok(Self {
            listener,
            path: path.clone(),
            bound_identity: (meta.dev(), meta.ino()),
            authorizer: Arc::clone(&config.authorizer),
        })
    }

    pub async fn accept(&mut self) -> Result<(UnixStream, PeerIdentity), IpcError> {
        let (stream, _) = self.listener.accept().await?;
        let cred = stream.peer_cred()?;
        let pid = cred.pid().and_then(|raw| u32::try_from(raw).ok());
        #[cfg(target_os = "macos")]
        let audit_token = read_macos_peer_audit_token(&stream);
        let peer = PeerIdentity {
            connection_id: 0,
            pid,
            uid: cred.uid(),
            gid: cred.gid(),
            #[cfg(target_os = "macos")]
            audit_token,
        };

        if let Err(reason) = self.authorizer.authorize(&peer) {
            tracing::warn!(
                event = "ipc_peer_rejected",
                peer_uid = peer.uid,
                peer_gid = peer.gid,
                peer_pid = ?peer.pid,
                err = %reason,
                "rejected unauthorized unix socket peer"
            );
            drop(stream);
            return Err(IpcError::Unauthorized { reason });
        }

        tracing::debug!(
            event = "ipc_peer_accepted",
            peer_uid = peer.uid,
            peer_gid = peer.gid,
            peer_pid = ?peer.pid,
            "accepted authorized unix socket peer"
        );
        Ok((stream, peer))
    }

    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for UnixIpcListener {
    fn drop(&mut self) {
        if let Err(err) = remove_if_same_socket(&self.path, self.bound_identity) {
            tracing::warn!(
                event = "unix_socket_cleanup_failed",
                endpoint = %self.path.display(),
                err = %err,
                "failed to remove unix socket during listener drop"
            );
        }
    }
}

#[cfg(target_os = "macos")]
fn read_macos_peer_audit_token(stream: &UnixStream) -> Option<[u32; 8]> {
    use std::ffi::c_void;
    use std::mem::size_of;
    use std::os::fd::AsRawFd;

    const SOL_LOCAL: i32 = 0;
    const LOCAL_PEERTOKEN: i32 = 0x0006;

    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn getsockopt(
            socket: i32,
            level: i32,
            option_name: i32,
            option_value: *mut c_void,
            option_len: *mut u32,
        ) -> i32;
    }

    let mut token = [0u32; 8];
    let mut len = u32::try_from(size_of::<[u32; 8]>()).ok()?;
    // SAFETY: `stream.as_raw_fd()` is an open Unix domain socket fd and `token` is a writable 32-byte buffer.
    #[allow(unsafe_code)]
    let rc = unsafe {
        getsockopt(
            stream.as_raw_fd(),
            SOL_LOCAL,
            LOCAL_PEERTOKEN,
            token.as_mut_ptr().cast::<c_void>(),
            &raw mut len,
        )
    };
    if rc == 0 && usize::try_from(len).ok() == Some(size_of::<[u32; 8]>()) {
        Some(token)
    } else {
        None
    }
}

#[cfg(target_os = "macos")]
mod macos_codesign {
    use std::ffi::c_void;
    use std::ptr;

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_SEC_CS_DEFAULT_FLAGS: u32 = 0;

    #[repr(C)]
    struct CfCallbacks {
        _opaque: usize,
    }

    struct CfGuard(*const c_void);

    impl CfGuard {
        const fn as_ptr(&self) -> *const c_void {
            self.0
        }
    }

    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: `self.0` was obtained from a CoreFoundation / Security Create/Copy API.
                #[allow(unsafe_code)]
                unsafe {
                    CFRelease(self.0);
                }
            }
        }
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    #[allow(unsafe_code, non_upper_case_globals)]
    unsafe extern "C" {
        static kCFTypeDictionaryKeyCallBacks: CfCallbacks;
        static kCFTypeDictionaryValueCallBacks: CfCallbacks;
        fn CFDataCreate(allocator: *const c_void, bytes: *const u8, length: isize)
        -> *const c_void;
        fn CFDictionaryCreate(
            allocator: *const c_void,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> *const c_void;
        fn CFStringCreateWithBytes(
            allocator: *const c_void,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external_representation: u8,
        ) -> *const c_void;
        fn CFURLGetFileSystemRepresentation(
            url: *const c_void,
            resolve_against_base: u8,
            buffer: *mut u8,
            max_buf_len: isize,
        ) -> u8;
        fn CFRelease(cf: *const c_void);
    }

    #[link(name = "Security", kind = "framework")]
    #[allow(unsafe_code, non_upper_case_globals)]
    unsafe extern "C" {
        static kSecGuestAttributeAudit: *const c_void;
        fn SecCodeCopyGuestWithAttributes(
            host: *const c_void,
            attributes: *const c_void,
            flags: u32,
            guest: *mut *const c_void,
        ) -> i32;
        fn SecCodeCopyStaticCode(
            code: *const c_void,
            flags: u32,
            static_code: *mut *const c_void,
        ) -> i32;
        fn SecCodeCopyPath(static_code: *const c_void, flags: u32, path: *mut *const c_void)
        -> i32;
        fn SecRequirementCreateWithString(
            text: *const c_void,
            flags: u32,
            requirement: *mut *const c_void,
        ) -> i32;
        fn SecCodeCheckValidity(code: *const c_void, flags: u32, requirement: *const c_void)
        -> i32;
    }

    fn copy_guest_code(audit_token: [u32; 8]) -> Result<CfGuard, String> {
        let mut token_bytes = [0u8; 32];
        for (idx, word) in audit_token.iter().enumerate() {
            let start = idx * 4;
            token_bytes[start..start + 4].copy_from_slice(&word.to_ne_bytes());
        }

        // SAFETY: `token_bytes` has length 32 and is copied by CFDataCreate.
        #[allow(unsafe_code)]
        let audit_data = unsafe { CFDataCreate(ptr::null(), token_bytes.as_ptr(), 32) };
        if audit_data.is_null() {
            return Err("failed to allocate CFData for macOS audit token".to_string());
        }
        let audit_guard = CfGuard(audit_data);

        // SAFETY: `kSecGuestAttributeAudit` is a static Security.framework CFStringRef constant.
        #[allow(unsafe_code)]
        let keys = [unsafe { kSecGuestAttributeAudit }];
        let values = [audit_guard.as_ptr()];
        // SAFETY: `keys` and `values` each contain 1 valid CFTypeRef pointer and standard CF callbacks are passed by address.
        #[allow(unsafe_code)]
        let attrs = unsafe {
            CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr(),
                values.as_ptr(),
                1,
                (&raw const kCFTypeDictionaryKeyCallBacks).cast::<c_void>(),
                (&raw const kCFTypeDictionaryValueCallBacks).cast::<c_void>(),
            )
        };
        if attrs.is_null() {
            return Err("failed to allocate CFDictionary for macOS peer attributes".to_string());
        }
        let attrs_guard = CfGuard(attrs);

        let mut code_ref: *const c_void = ptr::null();
        // SAFETY: `attrs_guard` holds a valid CFDictionaryRef and `code_ref` receives a retained SecCodeRef on status 0.
        #[allow(unsafe_code)]
        let status = unsafe {
            SecCodeCopyGuestWithAttributes(
                ptr::null(),
                attrs_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                &raw mut code_ref,
            )
        };
        if status != 0 || code_ref.is_null() {
            return Err(format!(
                "SecCodeCopyGuestWithAttributes failed with OSStatus {status}"
            ));
        }
        Ok(CfGuard(code_ref))
    }

    fn compile_requirement(requirement: &str) -> Result<CfGuard, String> {
        let req_len = isize::try_from(requirement.len())
            .map_err(|_| "macOS code requirement exceeds CFIndex range".to_string())?;
        // SAFETY: `requirement` is valid UTF-8 for `req_len` bytes.
        #[allow(unsafe_code)]
        let req_cf_str = unsafe {
            CFStringCreateWithBytes(
                ptr::null(),
                requirement.as_ptr(),
                req_len,
                K_CF_STRING_ENCODING_UTF8,
                0,
            )
        };
        if req_cf_str.is_null() {
            return Err("failed to allocate CFString for macOS code requirement".to_string());
        }
        let req_str_guard = CfGuard(req_cf_str);

        let mut req_ref: *const c_void = ptr::null();
        // SAFETY: `req_str_guard` holds a valid CFStringRef and `req_ref` receives a retained SecRequirementRef on status 0.
        #[allow(unsafe_code)]
        let status = unsafe {
            SecRequirementCreateWithString(
                req_str_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                &raw mut req_ref,
            )
        };
        if status != 0 || req_ref.is_null() {
            return Err(format!(
                "SecRequirementCreateWithString failed with OSStatus {status}"
            ));
        }
        Ok(CfGuard(req_ref))
    }

    pub fn verify_audit_token_requirement(
        audit_token: [u32; 8],
        requirement: &str,
    ) -> Result<(), String> {
        let code_guard = copy_guest_code(audit_token)?;
        let req_guard = compile_requirement(requirement)?;

        // SAFETY: Both `code_guard` and `req_guard` hold valid Security framework references.
        #[allow(unsafe_code)]
        let status = unsafe {
            SecCodeCheckValidity(
                code_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                req_guard.as_ptr(),
            )
        };
        if status != 0 {
            return Err(format!(
                "peer failed macOS code-signing requirement check (OSStatus {status})"
            ));
        }
        Ok(())
    }

    fn copy_static_code_path(audit_token: [u32; 8]) -> Result<std::path::PathBuf, String> {
        use std::ffi::OsStr;
        use std::os::unix::ffi::OsStrExt;
        use std::path::PathBuf;

        const MAX_PATH_BYTES: usize = 4096;

        let code_guard = copy_guest_code(audit_token)?;
        // Verify dynamic code integrity against its on-disk signature to reject modified binaries.
        // SAFETY: `code_guard` holds a valid SecCodeRef; NULL requirement checks signature validity only.
        #[allow(unsafe_code)]
        let validity = unsafe {
            SecCodeCheckValidity(code_guard.as_ptr(), K_SEC_CS_DEFAULT_FLAGS, ptr::null())
        };
        if validity != 0 {
            return Err(format!(
                "peer failed macOS code validity check (OSStatus {validity})"
            ));
        }

        let mut static_ref: *const c_void = ptr::null();
        // SAFETY: `code_guard` is a valid SecCodeRef and `static_ref` receives a retained SecStaticCodeRef on status 0.
        #[allow(unsafe_code)]
        let static_status = unsafe {
            SecCodeCopyStaticCode(
                code_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                &raw mut static_ref,
            )
        };
        if static_status != 0 || static_ref.is_null() {
            return Err(format!(
                "SecCodeCopyStaticCode failed with OSStatus {static_status}"
            ));
        }
        let static_guard = CfGuard(static_ref);

        let mut path_url: *const c_void = ptr::null();
        // SAFETY: `static_guard` is a valid SecStaticCodeRef and `path_url` receives a retained CFURLRef on status 0.
        #[allow(unsafe_code)]
        let path_status = unsafe {
            SecCodeCopyPath(
                static_guard.as_ptr(),
                K_SEC_CS_DEFAULT_FLAGS,
                &raw mut path_url,
            )
        };
        if path_status != 0 || path_url.is_null() {
            return Err(format!(
                "SecCodeCopyPath failed with OSStatus {path_status}"
            ));
        }
        let url_guard = CfGuard(path_url);

        let mut buf = vec![0u8; MAX_PATH_BYTES];
        let max_len = isize::try_from(buf.len()).map_err(|_| "buffer size overflow".to_string())?;
        // SAFETY: `url_guard` is a valid CFURLRef and `buf` is a writable buffer of `max_len` bytes.
        #[allow(unsafe_code)]
        let ok = unsafe {
            CFURLGetFileSystemRepresentation(url_guard.as_ptr(), 1, buf.as_mut_ptr(), max_len)
        };
        if ok == 0 {
            return Err("CFURLGetFileSystemRepresentation failed for peer code path".to_string());
        }
        let nul_pos = buf
            .iter()
            .position(|&byte| byte == 0)
            .ok_or_else(|| "peer code path missing NUL terminator".to_string())?;
        Ok(PathBuf::from(OsStr::from_bytes(&buf[..nul_pos])))
    }

    fn expected_app_bundle_root(
        canonical_bundle_macos_dir: &std::path::Path,
    ) -> Option<std::path::PathBuf> {
        use std::ffi::OsStr;

        if canonical_bundle_macos_dir.file_name() != Some(OsStr::new("MacOS")) {
            return None;
        }
        let contents_dir = canonical_bundle_macos_dir.parent()?;
        if contents_dir.file_name() != Some(OsStr::new("Contents")) {
            return None;
        }
        let app_dir = contents_dir.parent()?;
        if app_dir.extension() != Some(OsStr::new("app")) {
            return None;
        }
        Some(app_dir.to_path_buf())
    }

    fn check_non_broadly_writable(meta: &std::fs::Metadata, label: &str) -> Result<(), String> {
        use std::os::unix::fs::MetadataExt;

        // macOS `wheel` (gid 0) and `admin` (gid 80) are privileged administrative groups;
        // disallow group-write for shared unprivileged groups such as `staff` (gid 20).
        const MACOS_WHEEL_GID: u32 = 0;
        const MACOS_ADMIN_GID: u32 = 80;

        let mode = meta.mode();
        if (mode & 0o002) != 0 {
            return Err(format!("{label} must not be world-writable"));
        }
        if (mode & 0o020) != 0 && meta.gid() != MACOS_WHEEL_GID && meta.gid() != MACOS_ADMIN_GID {
            return Err(format!(
                "{label} must not be writable by unprivileged group gid {}",
                meta.gid()
            ));
        }
        Ok(())
    }

    pub fn verify_peer_code_path_in_bundle(
        peer_path: &std::path::Path,
        bundle_macos_dir: &std::path::Path,
        pinned_bundle_identity: Option<(u64, u64)>,
    ) -> Result<u32, String> {
        use std::os::unix::fs::MetadataExt;

        let canonical_peer = std::fs::canonicalize(peer_path)
            .map_err(|err| format!("failed to canonicalize peer code path: {err}"))?;
        let canonical_bundle = std::fs::canonicalize(bundle_macos_dir)
            .map_err(|err| format!("failed to canonicalize allowed bundle dir: {err}"))?;

        let bundle_meta = std::fs::symlink_metadata(&canonical_bundle)
            .map_err(|err| format!("failed to stat allowed bundle dir: {err}"))?;
        if !bundle_meta.is_dir() {
            return Err("allowed bundle path is not a directory".to_string());
        }
        check_non_broadly_writable(&bundle_meta, "allowed bundle directory")?;
        if let Some(expected_id) = pinned_bundle_identity {
            let actual_id = (bundle_meta.dev(), bundle_meta.ino());
            if actual_id != expected_id {
                return Err(
                    "allowed bundle directory identity changed since daemon startup".to_string(),
                );
            }
        }

        let peer_meta = std::fs::symlink_metadata(&canonical_peer)
            .map_err(|err| format!("failed to stat peer code path: {err}"))?;
        check_non_broadly_writable(&peer_meta, "peer code path")?;
        if peer_meta.uid() != super::ROOT_UID && peer_meta.uid() != bundle_meta.uid() {
            return Err(format!(
                "peer code path owner uid {} does not match root or bundle owner uid {}",
                peer_meta.uid(),
                bundle_meta.uid()
            ));
        }

        // SecCodeCopyPath returns the enclosing `.app` bundle directory for bundled macOS apps
        // and the executable file path for standalone binaries inside `Contents/MacOS`.
        let app_bundle_root = expected_app_bundle_root(&canonical_bundle);
        if let Some(app_root) = &app_bundle_root {
            if let Some(contents_dir) = canonical_bundle.parent() {
                let contents_meta = std::fs::symlink_metadata(contents_dir)
                    .map_err(|err| format!("failed to stat bundle Contents dir: {err}"))?;
                check_non_broadly_writable(&contents_meta, "bundle Contents directory")?;
                if contents_meta.uid() != super::ROOT_UID
                    && contents_meta.uid() != bundle_meta.uid()
                {
                    return Err("bundle Contents directory has untrusted owner".to_string());
                }
            }
            let app_meta = std::fs::symlink_metadata(app_root)
                .map_err(|err| format!("failed to stat app bundle root: {err}"))?;
            check_non_broadly_writable(&app_meta, "app bundle root")?;
            if app_meta.uid() != super::ROOT_UID && app_meta.uid() != bundle_meta.uid() {
                return Err("app bundle root has untrusted owner".to_string());
            }
        }

        let matches_app_bundle =
            app_bundle_root.as_deref() == Some(canonical_peer.as_path()) && peer_meta.is_dir();
        let matches_sibling_binary =
            canonical_peer.parent() == Some(canonical_bundle.as_path()) && peer_meta.is_file();
        if !matches_app_bundle && !matches_sibling_binary {
            return Err(format!(
                "peer code path '{}' is outside allowed bundle '{}'",
                canonical_peer.display(),
                canonical_bundle.display()
            ));
        }
        Ok(bundle_meta.uid())
    }

    pub fn verify_audit_token_in_bundle(
        audit_token: [u32; 8],
        bundle_macos_dir: &std::path::Path,
        pinned_bundle_identity: Option<(u64, u64)>,
    ) -> Result<u32, String> {
        let peer_path = copy_static_code_path(audit_token)?;
        verify_peer_code_path_in_bundle(&peer_path, bundle_macos_dir, pinned_bundle_identity)
    }
}

pub async fn connect_unix(config: &ClientConfig) -> Result<UnixStream, IpcError> {
    let Endpoint::UnixSocket(path) = &config.endpoint;
    validate_socket_path(path)?;
    tokio::time::timeout(config.io_timeout, UnixStream::connect(path))
        .await
        .map_err(|_| IpcError::Timeout)?
        .map_err(IpcError::Io)
}

fn ensure_private_parent_dir(path: &Path, create_mode: u32) -> Result<(), IpcError> {
    let Some(parent) = path.parent() else {
        return Ok(());
    };
    if parent.as_os_str().is_empty() {
        return Ok(());
    }
    match fs::symlink_metadata(parent) {
        Ok(meta) => {
            if !meta.file_type().is_dir() {
                return Err(IpcError::InvalidEndpoint(format!(
                    "unix socket parent is not a directory: {}",
                    parent.display()
                )));
            }
            let current_uid = current_effective_uid();
            if meta.uid() != current_uid && meta.uid() != ROOT_UID {
                return Err(IpcError::InvalidEndpoint(format!(
                    "unix socket parent directory has untrusted owner uid {}",
                    meta.uid()
                )));
            }
            let mode = meta.mode();
            if (mode & 0o022) != 0 && (mode & 0o1000) == 0 {
                return Err(IpcError::InvalidEndpoint(format!(
                    "unix socket parent directory {} is writable by group/other without sticky bit",
                    parent.display()
                )));
            }
            Ok(())
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => DirBuilder::new()
            .recursive(true)
            .mode(create_mode)
            .create(parent)
            .map_err(IpcError::Io),
        Err(err) => Err(IpcError::Io(err)),
    }
}

fn ensure_safe_socket_slot(path: &Path) -> Result<(), IpcError> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if !meta.file_type().is_socket() {
                return Err(IpcError::InvalidEndpoint(format!(
                    "refusing to overwrite non-socket path: {}",
                    path.display()
                )));
            }
            // Probe whether an active server is already bound before removing a stale socket file.
            match StdUnixStream::connect(path) {
                Ok(_) => Err(IpcError::InvalidEndpoint(format!(
                    "unix socket is already served by an active listener: {}",
                    path.display()
                ))),
                Err(err) if err.kind() == io::ErrorKind::ConnectionRefused => {
                    fs::remove_file(path)?;
                    Ok(())
                }
                Err(err) => Err(IpcError::Io(err)),
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(IpcError::Io(err)),
    }
}

fn remove_if_socket(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_socket() => fs::remove_file(path),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

fn remove_if_same_socket(path: &Path, expected_identity: (u64, u64)) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta)
            if meta.file_type().is_socket() && (meta.dev(), meta.ino()) == expected_identity =>
        {
            fs::remove_file(path)
        }
        Ok(_) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use std::path::Path;
    use std::sync::Arc;

    use tokio::net::UnixStream;

    use super::*;

    #[test]
    fn socket_path_validation_rejects_empty_and_oversized_paths() {
        assert!(matches!(
            validate_socket_path(Path::new("")),
            Err(IpcError::InvalidEndpoint(_))
        ));
        let too_long = format!("/tmp/{}.sock", "a".repeat(110));
        assert!(matches!(
            validate_socket_path(Path::new(&too_long)),
            Err(IpcError::InvalidEndpoint(_))
        ));
    }

    #[tokio::test]
    async fn unix_listener_enforces_0600_mode_cleanup_and_no_file_clobber() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let sock_path = tmp.path().join("tsubasax-test.sock");
        let cfg = ServerConfig::new(Endpoint::unix(&sock_path));

        let Ok(listener) = UnixIpcListener::bind(&cfg) else {
            panic!("failed to bind unix listener");
        };
        let Ok(meta) = fs::symlink_metadata(&sock_path) else {
            panic!("socket metadata missing");
        };
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        drop(listener);
        assert!(!sock_path.exists());

        let regular = tmp.path().join("regular-file");
        assert!(fs::write(&regular, b"keep").is_ok());
        let bad_cfg = ServerConfig::new(Endpoint::unix(&regular));
        assert!(matches!(
            UnixIpcListener::bind(&bad_cfg),
            Err(IpcError::InvalidEndpoint(_))
        ));
        assert_eq!(fs::read(&regular).ok().as_deref(), Some(b"keep".as_slice()));
    }

    #[tokio::test]
    async fn unix_listener_rejects_active_socket_conflict() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let sock_path = tmp.path().join("tsubasax-active.sock");
        let cfg = ServerConfig::new(Endpoint::unix(&sock_path));

        let Ok(active_listener) = UnixIpcListener::bind(&cfg) else {
            panic!("failed to bind primary unix listener");
        };
        assert!(matches!(
            UnixIpcListener::bind(&cfg),
            Err(IpcError::InvalidEndpoint(_))
        ));
        drop(active_listener);
    }

    #[test]
    fn unix_listener_rejects_world_writable_non_sticky_parent_dir() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let unsafe_dir = tmp.path().join("open");
        assert!(fs::create_dir(&unsafe_dir).is_ok());
        assert!(fs::set_permissions(&unsafe_dir, Permissions::from_mode(0o777)).is_ok());
        let sock_path = unsafe_dir.join("tsubasax.sock");
        let cfg = ServerConfig::new(Endpoint::unix(&sock_path));
        assert!(matches!(
            UnixIpcListener::bind(&cfg),
            Err(IpcError::InvalidEndpoint(_))
        ));
    }

    #[tokio::test]
    async fn unix_peer_cred_rejects_disallowed_uid() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let sock_path = tmp.path().join("tsubasax-auth.sock");
        let denied_uid = current_effective_uid().wrapping_add(1);
        let cfg = ServerConfig::new(Endpoint::unix(&sock_path))
            .with_authorizer(Arc::new(UnixPeerPolicy::only_uids(vec![denied_uid])));

        let Ok(mut listener) = UnixIpcListener::bind(&cfg) else {
            panic!("failed to bind unix listener");
        };

        let client_path = sock_path.clone();
        let client_task = tokio::spawn(async move { UnixStream::connect(&client_path).await });

        let accept_res = listener.accept().await;
        assert!(matches!(accept_res, Err(IpcError::Unauthorized { .. })));

        let _ = client_task.await;
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn macos_bundle_audit_token_accepts_same_dir_and_rejects_other_dir() {
        let Ok(exe) = std::env::current_exe() else {
            panic!("failed to resolve current exe");
        };
        let Some(exe_dir) = exe.parent() else {
            panic!("missing current exe parent");
        };

        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let allow_sock = tmp.path().join("tsubasax-bundle-allow.sock");
        let allow_policy = UnixPeerPolicy::only_uids(Vec::new())
            .with_local_authenticated_users()
            .with_macos_allowed_bundle_dir(exe_dir);
        let allow_cfg =
            ServerConfig::new(Endpoint::unix(&allow_sock)).with_authorizer(Arc::new(allow_policy));
        let Ok(mut allow_listener) = UnixIpcListener::bind(&allow_cfg) else {
            panic!("failed to bind allow listener");
        };
        let allow_client = {
            let p = allow_sock.clone();
            tokio::spawn(async move { UnixStream::connect(&p).await })
        };
        assert!(allow_listener.accept().await.is_ok());
        let _ = allow_client.await;

        // Disallowed UID policy must still be enforced even when bundle path matches.
        let uid_deny_sock = tmp.path().join("tsubasax-bundle-uid-deny.sock");
        let uid_deny_policy =
            UnixPeerPolicy::only_uids(vec![current_effective_uid().wrapping_add(1)])
                .with_macos_allowed_bundle_dir(exe_dir);
        let uid_deny_cfg = ServerConfig::new(Endpoint::unix(&uid_deny_sock))
            .with_authorizer(Arc::new(uid_deny_policy));
        let Ok(mut uid_deny_listener) = UnixIpcListener::bind(&uid_deny_cfg) else {
            panic!("failed to bind uid-deny listener");
        };
        let uid_deny_client = {
            let p = uid_deny_sock.clone();
            tokio::spawn(async move { UnixStream::connect(&p).await })
        };
        assert!(matches!(
            uid_deny_listener.accept().await,
            Err(IpcError::Unauthorized { .. })
        ));
        let _ = uid_deny_client.await;

        let Ok(other_dir) = tempfile::tempdir() else {
            panic!("failed to allocate other temp dir");
        };
        let deny_sock = tmp.path().join("tsubasax-bundle-deny.sock");
        let deny_policy = UnixPeerPolicy::only_uids(Vec::new())
            .with_local_authenticated_users()
            .with_macos_allowed_bundle_dir(other_dir.path());
        let deny_cfg =
            ServerConfig::new(Endpoint::unix(&deny_sock)).with_authorizer(Arc::new(deny_policy));
        let Ok(mut deny_listener) = UnixIpcListener::bind(&deny_cfg) else {
            panic!("failed to bind deny listener");
        };
        let deny_client = {
            let p = deny_sock.clone();
            tokio::spawn(async move { UnixStream::connect(&p).await })
        };
        assert!(matches!(
            deny_listener.accept().await,
            Err(IpcError::Unauthorized { .. })
        ));
        let _ = deny_client.await;
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_bundle_code_path_matches_app_root_and_rejects_external_or_world_writable() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let app_root = tmp.path().join("TsubasaX.app");
        let macos_dir = app_root.join("Contents").join("MacOS");
        assert!(fs::create_dir_all(&macos_dir).is_ok());
        let helper_bin = macos_dir.join("tsubasax-helper");
        assert!(fs::write(&helper_bin, b"stub").is_ok());

        // Bundled GUI app: SecCodeCopyPath resolves to `TsubasaX.app`.
        assert!(
            macos_codesign::verify_peer_code_path_in_bundle(&app_root, &macos_dir, None).is_ok()
        );
        // Sibling binary inside `Contents/MacOS`.
        assert!(
            macos_codesign::verify_peer_code_path_in_bundle(&helper_bin, &macos_dir, None).is_ok()
        );

        // Mismatched pinned (dev, ino) must be rejected.
        assert!(
            macos_codesign::verify_peer_code_path_in_bundle(&app_root, &macos_dir, Some((0, 0)))
                .is_err()
        );

        // Different app bundle must be rejected.
        let other_app = tmp.path().join("Other.app");
        assert!(fs::create_dir_all(&other_app).is_ok());
        assert!(
            macos_codesign::verify_peer_code_path_in_bundle(&other_app, &macos_dir, None).is_err()
        );

        // World-writable binary inside bundle must be rejected.
        let writable_bin = macos_dir.join("writable-peer");
        assert!(fs::write(&writable_bin, b"stub").is_ok());
        assert!(fs::set_permissions(&writable_bin, Permissions::from_mode(0o777)).is_ok());
        assert!(
            macos_codesign::verify_peer_code_path_in_bundle(&writable_bin, &macos_dir, None)
                .is_err()
        );
    }
}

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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnixPeerPolicy {
    allowed_uids: Vec<u32>,
    allow_all_local_users_with_audit: bool,
    #[cfg(target_os = "macos")]
    macos_code_requirement: Option<String>,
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
        }
    }

    #[must_use]
    pub const fn only_uids(allowed_uids: Vec<u32>) -> Self {
        Self {
            allowed_uids,
            allow_all_local_users_with_audit: false,
            #[cfg(target_os = "macos")]
            macos_code_requirement: None,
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
        let sock_path = tmp.path().join("oro-test.sock");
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
        let sock_path = tmp.path().join("oro-active.sock");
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
        let sock_path = unsafe_dir.join("oro.sock");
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
        let sock_path = tmp.path().join("oro-auth.sock");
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
}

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
        }
    }

    #[must_use]
    pub const fn only_uids(allowed_uids: Vec<u32>) -> Self {
        Self {
            allowed_uids,
            allow_all_local_users_with_audit: false,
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

    #[must_use]
    pub fn allowed_uids(&self) -> &[u32] {
        &self.allowed_uids
    }
}

impl PeerAuthorizer for UnixPeerPolicy {
    fn authorize(&self, peer: &PeerIdentity) -> Result<(), String> {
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

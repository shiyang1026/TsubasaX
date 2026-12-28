pub mod config_render;
pub mod core_supervisor;
pub mod error;
pub mod platform;
pub mod port_allocator;
pub mod security;
pub mod service_host;
pub mod snapshot;
pub mod state_machine;
pub mod ui_watchdog;

use std::sync::Arc;
use std::time::Duration;

use tokio::sync::{mpsc, oneshot, watch};
use tsubasax_ipc::transport::DEFAULT_IO_TIMEOUT;
#[cfg(unix)]
use tsubasax_ipc::transport::UnixPeerPolicy;
#[cfg(windows)]
use tsubasax_ipc::transport::WindowsAclPolicy;
use tsubasax_ipc::{Endpoint, FrameConfig, IpcError, IpcServer, ServerConfig};

pub use core_supervisor::{
    BackoffPolicy, CoreExitStatus, CoreLaunchSpec, CoreSupervisorBackend, ManagedCoreProcess,
    ProcessCoreBackend, SpawnedCore,
};
pub use error::HelperError;
pub use platform::{
    PlatformBackends, ProcessInspector, SystemProxyBackend, SystemProxySnapshot, TunNetworkBackend,
    TunNetworkSnapshot, TunPrepareSpec, TunRollbackReport, UserContext,
};
pub use port_allocator::{
    EmptyExclusionProvider, PortAllocation, PortAllocator, PortExclusionProvider, PortProbe,
    PortRange, SystemPortProbe, parse_netsh_excluded_port_ranges,
};
#[cfg(target_os = "macos")]
pub use security::MacosCodeSignBinaryVerifier;
pub use security::{BinaryVerifier, DefaultBinaryVerifier, PathPolicy};
pub use service_host::HostEvent;
pub use snapshot::{PersistedNetworkSnapshot, SNAPSHOT_SCHEMA_VERSION, SnapshotStore};
pub use state_machine::{
    HELPER_VERSION, HelperRuntime, RuntimeConfig, RuntimeIpcAdapter, default_core_binary_path,
    default_state_dir,
};
pub use ui_watchdog::{DEFAULT_UI_CRASH_GRACE, UiCrashPolicy, UiWatchdog};

#[derive(Debug, Clone)]
pub struct HelperConfig {
    pub endpoint: Endpoint,
    pub frame: FrameConfig,
    pub io_timeout: Duration,
    pub service_mode: bool,
    #[cfg(windows)]
    pub additional_user_sids: Vec<String>,
    #[cfg(unix)]
    pub additional_allowed_uids: Vec<u32>,
    #[cfg(unix)]
    pub socket_mode: u32,
    #[cfg(target_os = "macos")]
    pub macos_peer_requirement: Option<String>,
    #[cfg(target_os = "macos")]
    pub macos_allowed_bundle_dir: Option<std::path::PathBuf>,
}

impl Default for HelperConfig {
    fn default() -> Self {
        Self {
            endpoint: Endpoint::default_local(),
            frame: FrameConfig::default(),
            io_timeout: DEFAULT_IO_TIMEOUT,
            service_mode: false,
            #[cfg(windows)]
            additional_user_sids: Vec::new(),
            #[cfg(unix)]
            additional_allowed_uids: Vec::new(),
            #[cfg(unix)]
            socket_mode: 0o600,
            #[cfg(target_os = "macos")]
            macos_peer_requirement: None,
            #[cfg(target_os = "macos")]
            macos_allowed_bundle_dir: None,
        }
    }
}

pub fn bind_server(config: HelperConfig) -> Result<IpcServer, IpcError> {
    let mut server_config = ServerConfig::new(config.endpoint)
        .with_frame_config(config.frame)
        .with_io_timeout(config.io_timeout);

    #[cfg(windows)]
    {
        let mut acl = if config.service_mode {
            WindowsAclPolicy::service_with_active_console_user()
        } else {
            WindowsAclPolicy::current_user_and_system()
        };
        for sid in config.additional_user_sids {
            acl = acl.with_additional_user_sid(sid);
        }
        server_config = server_config.with_acl(acl);
    }

    #[cfg(unix)]
    {
        let mut policy = UnixPeerPolicy::current_user_and_root();
        #[cfg(target_os = "macos")]
        let macos_req = config.macos_peer_requirement.as_deref().map(str::trim);
        #[cfg(target_os = "macos")]
        let has_macos_requirement = macos_req.is_some_and(|s| !s.is_empty());
        #[cfg(target_os = "macos")]
        let macos_bundle_dir = resolve_macos_allowed_bundle_dir(
            config.macos_allowed_bundle_dir.as_deref(),
            config.service_mode,
            has_macos_requirement,
            !config.additional_allowed_uids.is_empty(),
        )?;
        #[cfg(target_os = "macos")]
        let has_macos_bundle_dir = macos_bundle_dir.is_some();
        #[cfg(target_os = "macos")]
        if config.service_mode
            && (has_macos_requirement || has_macos_bundle_dir)
            && config.additional_allowed_uids.is_empty()
        {
            policy = policy.with_local_authenticated_users();
        }
        #[cfg(not(target_os = "macos"))]
        if config.service_mode && config.additional_allowed_uids.is_empty() {
            policy = policy.with_local_authenticated_users();
        }
        for uid in config.additional_allowed_uids {
            policy = policy.with_uid(uid);
        }
        #[cfg(target_os = "macos")]
        if let Some(requirement) = config.macos_peer_requirement {
            policy = policy.with_macos_code_requirement(requirement);
        }
        #[cfg(target_os = "macos")]
        let allowed_bundle_dir_for_log = macos_bundle_dir
            .as_ref()
            .map_or_else(|| "<none>".to_string(), |p| p.display().to_string());
        #[cfg(target_os = "macos")]
        if let Some(bundle_dir) = macos_bundle_dir {
            policy = policy.with_macos_allowed_bundle_dir(bundle_dir);
        }
        let socket_mode = if config.service_mode && config.socket_mode == 0o600 {
            #[cfg(target_os = "macos")]
            {
                if has_macos_requirement || has_macos_bundle_dir {
                    0o666
                } else {
                    0o600
                }
            }
            #[cfg(not(target_os = "macos"))]
            {
                0o660
            }
        } else {
            config.socket_mode
        };
        #[cfg(target_os = "macos")]
        tracing::info!(
            event = "macos_ipc_peer_policy_configured",
            service_mode = config.service_mode,
            has_peer_requirement = has_macos_requirement,
            allowed_bundle_dir = %allowed_bundle_dir_for_log,
            socket_mode = format_args!("{:#o}", socket_mode),
            "configured macOS IPC peer authorization policy"
        );
        let parent_dir_mode = if config.service_mode { 0o755 } else { 0o700 };
        server_config = server_config
            .with_authorizer(Arc::new(policy))
            .with_socket_mode(socket_mode)
            .with_parent_dir_mode(parent_dir_mode);
    }

    IpcServer::bind(server_config)
}

#[cfg(target_os = "macos")]
fn resolve_macos_allowed_bundle_dir(
    explicit_raw: Option<&std::path::Path>,
    service_mode: bool,
    has_macos_requirement: bool,
    has_additional_uids: bool,
) -> Result<Option<std::path::PathBuf>, IpcError> {
    let explicit_bundle_dir = match explicit_raw {
        Some(dir) => Some(validate_macos_allowed_bundle_dir(dir)?),
        None => None,
    };
    if !service_mode || has_macos_requirement || has_additional_uids {
        return Ok(None);
    }
    if let Some(dir) = explicit_bundle_dir {
        return Ok(Some(dir));
    }
    Ok(std::env::current_exe()
        .ok()
        .and_then(|exe| std::fs::canonicalize(exe).ok())
        .and_then(|canonical| canonical.parent().map(std::path::Path::to_path_buf))
        .filter(|dir| is_macos_app_bundle_macos_dir(dir)))
}

#[cfg(target_os = "macos")]
#[must_use]
pub fn is_macos_app_bundle_macos_dir(dir: &std::path::Path) -> bool {
    use std::ffi::OsStr;

    if dir.file_name() != Some(OsStr::new("MacOS")) {
        return false;
    }
    let Some(contents_dir) = dir.parent() else {
        return false;
    };
    if contents_dir.file_name() != Some(OsStr::new("Contents")) {
        return false;
    }
    let Some(app_dir) = contents_dir.parent() else {
        return false;
    };
    app_dir.extension() == Some(OsStr::new("app"))
}

#[cfg(target_os = "macos")]
pub fn validate_macos_allowed_bundle_dir(
    raw: &std::path::Path,
) -> Result<std::path::PathBuf, IpcError> {
    if raw.as_os_str().is_empty() || !raw.is_absolute() {
        return Err(IpcError::InvalidAcl(format!(
            "macos allowed bundle dir '{}' must be an absolute *.app/Contents/MacOS path",
            raw.display()
        )));
    }
    let canonical = std::fs::canonicalize(raw).map_err(|err| {
        IpcError::InvalidAcl(format!(
            "failed to canonicalize macos allowed bundle dir '{}': {err}",
            raw.display()
        ))
    })?;
    let meta = std::fs::symlink_metadata(&canonical).map_err(|err| {
        IpcError::InvalidAcl(format!(
            "failed to inspect macos allowed bundle dir '{}': {err}",
            canonical.display()
        ))
    })?;
    if !meta.is_dir() {
        return Err(IpcError::InvalidAcl(format!(
            "macos allowed bundle dir '{}' must be a directory",
            canonical.display()
        )));
    }
    if !is_macos_app_bundle_macos_dir(&canonical) {
        return Err(IpcError::InvalidAcl(format!(
            "macos allowed bundle dir '{}' must resolve to a *.app/Contents/MacOS directory",
            canonical.display()
        )));
    }
    Ok(canonical)
}

pub async fn run_server(
    config: HelperConfig,
    runtime: Arc<HelperRuntime>,
    shutdown: watch::Receiver<bool>,
) -> Result<(), IpcError> {
    let server = bind_server(config)?;
    let result = server
        .serve(Arc::new(RuntimeIpcAdapter(Arc::clone(&runtime))), shutdown)
        .await;
    runtime.shutdown().await;
    result
}

pub async fn run_server_with_host_events(
    config: HelperConfig,
    runtime: Arc<HelperRuntime>,
    mut host_events: mpsc::UnboundedReceiver<HostEvent>,
    ready_signal: Option<oneshot::Sender<()>>,
) -> Result<(), IpcError> {
    if let Err(err) = runtime.initialize().await {
        tracing::error!(
            event = "helper_init_failed",
            err = %err,
            "failed to initialize tsubasax-helper state directory or startup recovery"
        );
    }

    let server = bind_server(config)?;
    if let Some(ready_tx) = ready_signal {
        let _ = ready_tx.send(());
    }

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let runtime_for_events = Arc::clone(&runtime);
    let event_task = tokio::spawn(async move {
        while let Some(event) = host_events.recv().await {
            let is_stop = matches!(event, HostEvent::Stop | HostEvent::Preshutdown);
            runtime_for_events.handle_host_event(event).await;
            if is_stop {
                let _ = shutdown_tx.send(true);
                break;
            }
        }
    });

    let serve_result = server
        .serve(
            Arc::new(RuntimeIpcAdapter(Arc::clone(&runtime))),
            shutdown_rx,
        )
        .await;
    runtime.shutdown().await;
    event_task.abort();
    serve_result
}

#[cfg(all(test, target_os = "macos"))]
mod macos_bind_tests {
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::path::PathBuf;

    use super::*;

    #[test]
    fn validate_macos_allowed_bundle_dir_accepts_bundle_and_rejects_invalid_paths() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to create tempdir");
        };
        let bundle_dir = tmp
            .path()
            .join("TsubasaX.app")
            .join("Contents")
            .join("MacOS");
        assert!(fs::create_dir_all(&bundle_dir).is_ok());

        let Ok(validated) = validate_macos_allowed_bundle_dir(&bundle_dir) else {
            panic!("expected valid *.app/Contents/MacOS directory to pass");
        };
        assert!(is_macos_app_bundle_macos_dir(&validated));

        // Relative path must be rejected fail-closed.
        assert!(matches!(
            validate_macos_allowed_bundle_dir(&PathBuf::from("TsubasaX.app/Contents/MacOS")),
            Err(IpcError::InvalidAcl(_))
        ));

        // Non-bundle directory must be rejected fail-closed.
        let plain_dir = tmp.path().join("PrivilegedHelperTools");
        assert!(fs::create_dir_all(&plain_dir).is_ok());
        assert!(matches!(
            validate_macos_allowed_bundle_dir(&plain_dir),
            Err(IpcError::InvalidAcl(_))
        ));

        // Symlink disguised as *.app/Contents/MacOS pointing outside a bundle must be rejected.
        let spoof_contents = tmp.path().join("Spoof.app").join("Contents");
        assert!(fs::create_dir_all(&spoof_contents).is_ok());
        let spoof_link = spoof_contents.join("MacOS");
        assert!(symlink(&plain_dir, &spoof_link).is_ok());
        assert!(matches!(
            validate_macos_allowed_bundle_dir(&spoof_link),
            Err(IpcError::InvalidAcl(_))
        ));

        // Regular file at *.app/Contents/MacOS must be rejected.
        let file_contents = tmp.path().join("File.app").join("Contents");
        assert!(fs::create_dir_all(&file_contents).is_ok());
        let file_path = file_contents.join("MacOS");
        assert!(fs::write(&file_path, b"not-a-dir").is_ok());
        assert!(matches!(
            validate_macos_allowed_bundle_dir(&file_path),
            Err(IpcError::InvalidAcl(_))
        ));
    }

    #[tokio::test]
    async fn bind_server_enforces_macos_socket_mode_and_fail_closed_bundle_dir() {
        let Ok(tmp) = tempfile::tempdir() else {
            panic!("failed to create tempdir");
        };
        let bundle_dir = tmp
            .path()
            .join("TsubasaX.app")
            .join("Contents")
            .join("MacOS");
        assert!(fs::create_dir_all(&bundle_dir).is_ok());

        // 1. Service mode with valid explicit bundle dir -> binds with 0o666.
        let sock_bundle = tmp.path().join("svc-bundle").join("helper.sock");
        let cfg_bundle = HelperConfig {
            endpoint: Endpoint::UnixSocket(sock_bundle.clone()),
            service_mode: true,
            macos_allowed_bundle_dir: Some(bundle_dir),
            ..HelperConfig::default()
        };
        let Ok(server_bundle) = bind_server(cfg_bundle) else {
            panic!("expected bind_server with valid macos_allowed_bundle_dir to succeed");
        };
        let Ok(meta_bundle) = fs::symlink_metadata(&sock_bundle) else {
            panic!("missing bound socket for bundle test");
        };
        assert_eq!(meta_bundle.permissions().mode() & 0o777, 0o666);
        drop(server_bundle);

        // 2. Service mode with invalid bundle dir -> fails closed without creating socket.
        let sock_invalid = tmp.path().join("svc-invalid").join("helper.sock");
        let bad_dir = tmp.path().join("not-a-bundle");
        assert!(fs::create_dir_all(&bad_dir).is_ok());
        let cfg_invalid = HelperConfig {
            endpoint: Endpoint::UnixSocket(sock_invalid.clone()),
            service_mode: true,
            macos_allowed_bundle_dir: Some(bad_dir),
            ..HelperConfig::default()
        };
        assert!(matches!(
            bind_server(cfg_invalid),
            Err(IpcError::InvalidAcl(_))
        ));
        assert!(!sock_invalid.exists());

        // 3. Service mode without peer requirement and without bundle dir (exe not in .app) -> 0o600.
        let sock_locked = tmp.path().join("svc-locked").join("helper.sock");
        let cfg_locked = HelperConfig {
            endpoint: Endpoint::UnixSocket(sock_locked.clone()),
            service_mode: true,
            ..HelperConfig::default()
        };
        let Ok(server_locked) = bind_server(cfg_locked) else {
            panic!("expected fail-closed service bind_server to succeed");
        };
        let Ok(meta_locked) = fs::symlink_metadata(&sock_locked) else {
            panic!("missing bound socket for locked test");
        };
        assert_eq!(meta_locked.permissions().mode() & 0o777, 0o600);
        drop(server_locked);

        // 4. Non-service foreground mode -> 0o600.
        let sock_user = tmp.path().join("user").join("helper.sock");
        let cfg_user = HelperConfig {
            endpoint: Endpoint::UnixSocket(sock_user.clone()),
            service_mode: false,
            ..HelperConfig::default()
        };
        let Ok(server_user) = bind_server(cfg_user) else {
            panic!("expected user-mode bind_server to succeed");
        };
        let Ok(meta_user) = fs::symlink_metadata(&sock_user) else {
            panic!("missing bound socket for user test");
        };
        assert_eq!(meta_user.permissions().mode() & 0o777, 0o600);
        drop(server_user);
    }
}

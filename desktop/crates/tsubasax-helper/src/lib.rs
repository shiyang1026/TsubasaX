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
        let macos_bundle_dir = if config.service_mode
            && !has_macos_requirement
            && config.additional_allowed_uids.is_empty()
        {
            std::env::current_exe()
                .ok()
                .and_then(|exe| std::fs::canonicalize(exe).ok())
                .and_then(|canonical| canonical.parent().map(std::path::Path::to_path_buf))
                .filter(|dir| is_macos_app_bundle_macos_dir(dir))
        } else {
            None
        };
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
        let parent_dir_mode = if config.service_mode { 0o755 } else { 0o700 };
        server_config = server_config
            .with_authorizer(Arc::new(policy))
            .with_socket_mode(socket_mode)
            .with_parent_dir_mode(parent_dir_mode);
    }

    IpcServer::bind(server_config)
}

#[cfg(target_os = "macos")]
fn is_macos_app_bundle_macos_dir(dir: &std::path::Path) -> bool {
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

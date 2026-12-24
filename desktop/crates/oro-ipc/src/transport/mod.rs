use std::fmt;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use crate::codec::FrameConfig;
use crate::error::IpcError;

#[cfg(unix)]
pub mod unix;
#[cfg(windows)]
pub mod windows;
#[cfg(windows)]
pub mod windows_acl;

#[cfg(unix)]
pub use self::unix::{UnixIpcListener, UnixPeerPolicy};
#[cfg(windows)]
pub use self::windows::WindowsIpcListener;
#[cfg(windows)]
pub use self::windows_acl::{
    SYSTEM_SID, WindowsAclPolicy, active_console_user_sid, current_process_user_sid,
};

pub const DEFAULT_IO_TIMEOUT: Duration = Duration::from_secs(30);
pub const DEFAULT_MAX_CONNECTIONS: usize = 64;

#[cfg(unix)]
pub type ServerStream = tokio::net::UnixStream;
#[cfg(unix)]
pub type ClientStream = tokio::net::UnixStream;
#[cfg(unix)]
pub type IpcListener = UnixIpcListener;

#[cfg(windows)]
pub type ServerStream = tokio::net::windows::named_pipe::NamedPipeServer;
#[cfg(windows)]
pub type ClientStream = tokio::net::windows::named_pipe::NamedPipeClient;
#[cfg(windows)]
pub type IpcListener = WindowsIpcListener;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Endpoint {
    #[cfg(unix)]
    UnixSocket(PathBuf),
    #[cfg(windows)]
    WindowsNamedPipe(String),
}

impl Endpoint {
    #[cfg(unix)]
    #[must_use]
    pub fn unix(path: impl Into<PathBuf>) -> Self {
        Self::UnixSocket(path.into())
    }

    #[cfg(windows)]
    #[must_use]
    pub fn named_pipe(name: impl Into<String>) -> Self {
        Self::WindowsNamedPipe(name.into())
    }

    #[cfg(target_os = "macos")]
    #[must_use]
    pub fn default_macos_daemon() -> Self {
        Self::UnixSocket(PathBuf::from("/var/run/oro-proxy/oro-helper.sock"))
    }

    #[must_use]
    pub fn default_local() -> Self {
        #[cfg(unix)]
        {
            let base_dir = std::env::var_os("XDG_RUNTIME_DIR").map_or_else(
                || {
                    std::env::temp_dir()
                        .join(format!("oro-proxy-{}", unix::current_effective_uid()))
                },
                |runtime| PathBuf::from(runtime).join("oro-proxy"),
            );
            Self::UnixSocket(base_dir.join("oro-helper.sock"))
        }
        #[cfg(windows)]
        {
            Self::WindowsNamedPipe(r"\\.\pipe\oro-helper".to_string())
        }
    }

    pub fn from_raw(raw: &str) -> Result<Self, IpcError> {
        let trimmed = raw.trim();
        #[cfg(unix)]
        let endpoint = Self::UnixSocket(PathBuf::from(trimmed));
        #[cfg(windows)]
        let endpoint = Self::WindowsNamedPipe(trimmed.to_string());
        endpoint.validate()?;
        Ok(endpoint)
    }

    pub fn validate(&self) -> Result<(), IpcError> {
        match self {
            #[cfg(unix)]
            Self::UnixSocket(path) => unix::validate_socket_path(path),
            #[cfg(windows)]
            Self::WindowsNamedPipe(name) => windows::validate_pipe_name(name),
        }
    }
}

impl fmt::Display for Endpoint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            #[cfg(unix)]
            Self::UnixSocket(path) => write!(f, "{}", path.display()),
            #[cfg(windows)]
            Self::WindowsNamedPipe(name) => f.write_str(name),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerIdentity {
    pub connection_id: u64,
    pub pid: Option<u32>,
    #[cfg(unix)]
    pub uid: u32,
    #[cfg(unix)]
    pub gid: u32,
    #[cfg(target_os = "macos")]
    pub audit_token: Option<[u32; 8]>,
    #[cfg(windows)]
    pub verified_by_dacl: bool,
    #[cfg(windows)]
    pub user_sid: Option<String>,
}

pub trait PeerAuthorizer: Send + Sync {
    fn authorize(&self, peer: &PeerIdentity) -> Result<(), String>;
}

#[derive(Debug, Default)]
pub struct DefaultPeerAuthorizer;

impl PeerAuthorizer for DefaultPeerAuthorizer {
    fn authorize(&self, peer: &PeerIdentity) -> Result<(), String> {
        #[cfg(unix)]
        {
            UnixPeerPolicy::current_user_and_root().authorize(peer)
        }
        #[cfg(windows)]
        {
            if !peer.verified_by_dacl {
                return Err("peer was not admitted by a protected named pipe DACL".to_string());
            }
            if peer.pid.is_none() {
                return Err("peer process id could not be determined".to_string());
            }
            if peer.user_sid.is_none() {
                return Err("peer user SID could not be determined".to_string());
            }
            Ok(())
        }
    }
}

pub struct FnAuthorizer<F>(pub F);

impl<F> PeerAuthorizer for FnAuthorizer<F>
where
    F: Fn(&PeerIdentity) -> Result<(), String> + Send + Sync,
{
    fn authorize(&self, peer: &PeerIdentity) -> Result<(), String> {
        (self.0)(peer)
    }
}

#[derive(Clone)]
pub struct ServerConfig {
    pub endpoint: Endpoint,
    pub frame: FrameConfig,
    pub io_timeout: Duration,
    pub max_connections: usize,
    pub authorizer: Arc<dyn PeerAuthorizer>,
    #[cfg(unix)]
    pub socket_mode: u32,
    #[cfg(unix)]
    pub parent_dir_mode: u32,
    #[cfg(windows)]
    pub acl: WindowsAclPolicy,
}

impl ServerConfig {
    #[must_use]
    pub fn new(endpoint: Endpoint) -> Self {
        Self {
            endpoint,
            frame: FrameConfig::default(),
            io_timeout: DEFAULT_IO_TIMEOUT,
            max_connections: DEFAULT_MAX_CONNECTIONS,
            authorizer: Arc::new(DefaultPeerAuthorizer),
            #[cfg(unix)]
            socket_mode: 0o600,
            #[cfg(unix)]
            parent_dir_mode: 0o700,
            #[cfg(windows)]
            acl: WindowsAclPolicy::current_user_and_system(),
        }
    }

    #[must_use]
    pub fn with_authorizer(mut self, authorizer: Arc<dyn PeerAuthorizer>) -> Self {
        self.authorizer = authorizer;
        self
    }

    #[must_use]
    pub const fn with_frame_config(mut self, frame: FrameConfig) -> Self {
        self.frame = frame;
        self
    }

    #[must_use]
    pub const fn with_io_timeout(mut self, io_timeout: Duration) -> Self {
        self.io_timeout = io_timeout;
        self
    }

    #[must_use]
    pub const fn with_max_connections(mut self, max_connections: usize) -> Self {
        self.max_connections = max_connections;
        self
    }

    #[cfg(unix)]
    #[must_use]
    pub const fn with_socket_mode(mut self, socket_mode: u32) -> Self {
        self.socket_mode = socket_mode;
        self
    }

    #[cfg(unix)]
    #[must_use]
    pub const fn with_parent_dir_mode(mut self, parent_dir_mode: u32) -> Self {
        self.parent_dir_mode = parent_dir_mode;
        self
    }

    #[cfg(windows)]
    #[must_use]
    pub fn with_acl(mut self, acl: WindowsAclPolicy) -> Self {
        self.acl = acl;
        self
    }
}

#[derive(Debug, Clone)]
pub struct ClientConfig {
    pub endpoint: Endpoint,
    pub frame: FrameConfig,
    pub io_timeout: Duration,
}

impl ClientConfig {
    #[must_use]
    pub fn new(endpoint: Endpoint) -> Self {
        Self {
            endpoint,
            frame: FrameConfig::default(),
            io_timeout: DEFAULT_IO_TIMEOUT,
        }
    }

    #[must_use]
    pub const fn with_frame_config(mut self, frame: FrameConfig) -> Self {
        self.frame = frame;
        self
    }

    #[must_use]
    pub const fn with_io_timeout(mut self, io_timeout: Duration) -> Self {
        self.io_timeout = io_timeout;
        self
    }
}

pub fn bind_listener(config: &ServerConfig) -> Result<IpcListener, IpcError> {
    config.endpoint.validate()?;
    config.frame.validate()?;
    if config.max_connections == 0 {
        return Err(IpcError::InvalidPayload(
            "max_connections must be greater than zero".to_string(),
        ));
    }
    #[cfg(unix)]
    {
        UnixIpcListener::bind(config)
    }
    #[cfg(windows)]
    {
        WindowsIpcListener::bind(config)
    }
}

pub async fn connect_client(config: &ClientConfig) -> Result<ClientStream, IpcError> {
    config.endpoint.validate()?;
    config.frame.validate()?;
    #[cfg(unix)]
    {
        unix::connect_unix(config).await
    }
    #[cfg(windows)]
    {
        windows::connect_windows(config).await
    }
}

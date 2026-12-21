use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient, NamedPipeServer};
use windows_sys::Win32::Foundation::ERROR_PIPE_BUSY;
use windows_sys::Win32::Storage::FileSystem::{SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT};

use crate::error::IpcError;
use crate::transport::windows_acl::{
    active_console_user_sid, build_sddl_and_allowed_sids, client_process_id,
    create_secure_pipe_server, process_user_sid,
};
use crate::transport::{ClientConfig, Endpoint, PeerAuthorizer, PeerIdentity, ServerConfig};

const PIPE_PREFIX: &str = r"\\.\pipe\";
const MAX_PIPE_NAME_UTF16_UNITS: usize = 256;
const PIPE_BUSY_RETRY_DELAY: Duration = Duration::from_millis(15);

pub fn validate_pipe_name(name: &str) -> Result<(), IpcError> {
    if !name.starts_with(PIPE_PREFIX) {
        return Err(IpcError::InvalidEndpoint(format!(
            "windows named pipe must start with {PIPE_PREFIX}"
        )));
    }
    let suffix = &name[PIPE_PREFIX.len()..];
    if suffix.is_empty() {
        return Err(IpcError::InvalidEndpoint(
            "windows named pipe name suffix must not be empty".to_string(),
        ));
    }
    if name.encode_utf16().count() > MAX_PIPE_NAME_UTF16_UNITS {
        return Err(IpcError::InvalidEndpoint(format!(
            "windows named pipe exceeds {MAX_PIPE_NAME_UTF16_UNITS} UTF-16 units"
        )));
    }
    if suffix
        .chars()
        .any(|ch| ch == '\\' || ch == '\0' || ch.is_control())
    {
        return Err(IpcError::InvalidEndpoint(
            "windows named pipe suffix contains invalid characters".to_string(),
        ));
    }
    Ok(())
}

pub struct WindowsIpcListener {
    pipe_name: String,
    sddl: String,
    allowed_sids: Vec<String>,
    allow_dynamic_console_user: bool,
    pending_server: Option<NamedPipeServer>,
    authorizer: Arc<dyn PeerAuthorizer>,
}

impl WindowsIpcListener {
    pub fn bind(config: &ServerConfig) -> Result<Self, IpcError> {
        let Endpoint::WindowsNamedPipe(pipe_name) = &config.endpoint;
        validate_pipe_name(pipe_name)?;
        let (sddl, allowed_sids) = build_sddl_and_allowed_sids(&config.acl)?;
        let pending_server = create_secure_pipe_server(pipe_name, &sddl, true)?;

        tracing::info!(
            event = "windows_pipe_bound",
            endpoint = %pipe_name,
            allowed_sid_count = allowed_sids.len(),
            dynamic_console_user = config.acl.allow_interactive_console,
            "bound windows named pipe listener with protected DACL"
        );

        Ok(Self {
            pipe_name: pipe_name.clone(),
            sddl,
            allowed_sids,
            allow_dynamic_console_user: config.acl.allow_interactive_console,
            pending_server: Some(pending_server),
            authorizer: Arc::clone(&config.authorizer),
        })
    }

    pub async fn accept(&mut self) -> Result<(NamedPipeServer, PeerIdentity), IpcError> {
        let server = if let Some(server) = self.pending_server.as_mut() {
            server
        } else {
            let fresh = create_secure_pipe_server(&self.pipe_name, &self.sddl, false)?;
            self.pending_server.insert(fresh)
        };
        let connect_result = server.connect().await;

        // Take ownership immediately so error paths never leave a connected or broken handle behind.
        let Some(connected) = self.pending_server.take() else {
            return Err(IpcError::ConnectionClosed);
        };

        if let Err(err) = connect_result {
            drop(connected);
            return Err(IpcError::Io(err));
        }

        match create_secure_pipe_server(&self.pipe_name, &self.sddl, false) {
            Ok(next_server) => self.pending_server = Some(next_server),
            Err(err) => {
                tracing::warn!(
                    event = "windows_pipe_precreate_failed",
                    endpoint = %self.pipe_name,
                    err = %err,
                    "failed to pre-create next named pipe instance; will retry on next accept"
                );
            }
        }

        let pid = client_process_id(&connected)?;
        // Query peer user SID via process token at accept() time (ImpersonateNamedPipeClient
        // fails with ERROR_CANNOT_IMPERSONATE before the first ReadFile on Windows), then re-check
        // GetNamedPipeClientProcessId to mitigate PID-reuse TOCTOU.
        let user_sid = process_user_sid(pid)?;
        if client_process_id(&connected)? != pid {
            drop(connected);
            return Err(IpcError::Unauthorized {
                reason: "named pipe client pid changed during token verification".to_string(),
            });
        }
        let allowed_static = self
            .allowed_sids
            .iter()
            .any(|allowed| allowed.eq_ignore_ascii_case(&user_sid));
        let allowed_dynamic = self.allow_dynamic_console_user
            && active_console_user_sid()
                .is_ok_and(|console_sid| console_sid.eq_ignore_ascii_case(&user_sid));
        if !allowed_static && !allowed_dynamic {
            tracing::warn!(
                event = "ipc_peer_sid_rejected",
                peer_pid = pid,
                peer_sid = %user_sid,
                "rejected windows named pipe peer whose SID is outside ACL policy"
            );
            drop(connected);
            return Err(IpcError::Unauthorized {
                reason: format!("peer SID {user_sid} is not in allowed ACL set"),
            });
        }

        let peer = PeerIdentity {
            connection_id: 0,
            pid: Some(pid),
            verified_by_dacl: true,
            user_sid: Some(user_sid),
        };

        if let Err(reason) = self.authorizer.authorize(&peer) {
            tracing::warn!(
                event = "ipc_peer_rejected",
                peer_pid = pid,
                err = %reason,
                "rejected unauthorized windows named pipe peer"
            );
            drop(connected);
            return Err(IpcError::Unauthorized { reason });
        }

        tracing::debug!(
            event = "ipc_peer_accepted",
            peer_pid = pid,
            "accepted authorized windows named pipe peer"
        );
        Ok((connected, peer))
    }

    #[must_use]
    pub fn pipe_name(&self) -> &str {
        &self.pipe_name
    }

    #[must_use]
    pub fn sddl(&self) -> &str {
        &self.sddl
    }
}

pub async fn connect_windows(config: &ClientConfig) -> Result<NamedPipeClient, IpcError> {
    let Endpoint::WindowsNamedPipe(pipe_name) = &config.endpoint;
    validate_pipe_name(pipe_name)?;

    let deadline = Instant::now().checked_add(config.io_timeout);
    let busy_code = i32::try_from(ERROR_PIPE_BUSY).unwrap_or(231);

    loop {
        let mut options = ClientOptions::new();
        options.security_qos_flags(SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION);

        match options.open(pipe_name) {
            Ok(client) => return Ok(client),
            Err(err) if err.raw_os_error() == Some(busy_code) => {
                let delay = match deadline {
                    Some(limit) => {
                        let now = Instant::now();
                        if now >= limit {
                            return Err(IpcError::Timeout);
                        }
                        limit
                            .saturating_duration_since(now)
                            .min(PIPE_BUSY_RETRY_DELAY)
                    }
                    None => PIPE_BUSY_RETRY_DELAY,
                };
                tokio::time::sleep(delay).await;
            }
            Err(err) => return Err(IpcError::Io(err)),
        }
    }
}

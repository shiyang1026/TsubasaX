use std::time::Duration;

use crate::codec::FramedTransport;
use crate::error::IpcError;
use crate::protocol::{
    ControlApiCredentials, CoreLifecycleAck, HandshakeAck, HelperStatus, InboundMode, ModeState,
    NetworkSnapshotInfo, OutboundMode, RecoveryReport, Request, RequestEnvelope, Response,
    ResponseEnvelope, ResponseResult,
};
use crate::transport::{ClientConfig, ClientStream, connect_client};

pub struct IpcClient {
    transport: FramedTransport<ClientStream>,
    io_timeout: Duration,
    next_id: u64,
    poisoned: bool,
}

impl IpcClient {
    pub async fn connect(config: &ClientConfig) -> Result<Self, IpcError> {
        let stream = connect_client(config).await?;
        let transport = FramedTransport::new(stream, config.frame)?;
        Ok(Self {
            transport,
            io_timeout: config.io_timeout,
            next_id: 1,
            poisoned: false,
        })
    }

    pub async fn send_envelope(
        &mut self,
        envelope: &RequestEnvelope,
    ) -> Result<ResponseEnvelope, IpcError> {
        if self.poisoned {
            return Err(IpcError::ConnectionClosed);
        }

        let Ok(send_res) =
            tokio::time::timeout(self.io_timeout, self.transport.send_message(envelope)).await
        else {
            self.poisoned = true;
            return Err(IpcError::Timeout);
        };
        if let Err(err) = send_res {
            self.poisoned = true;
            return Err(err);
        }

        let Ok(recv_res) = tokio::time::timeout(
            self.io_timeout,
            self.transport.recv_message::<ResponseEnvelope>(),
        )
        .await
        else {
            self.poisoned = true;
            return Err(IpcError::Timeout);
        };
        let reply = match recv_res {
            Ok(reply) => reply,
            Err(err) => {
                self.poisoned = true;
                return Err(err);
            }
        };

        reply.validate()?;
        if reply.id != envelope.id {
            self.poisoned = true;
            return Err(IpcError::RequestIdMismatch {
                expected: envelope.id,
                actual: reply.id,
            });
        }
        Ok(reply)
    }

    pub async fn request(&mut self, payload: Request) -> Result<Response, IpcError> {
        let id = self.allocate_id();
        let envelope = RequestEnvelope::new(id, payload);
        envelope.validate()?;
        let reply = self.send_envelope(&envelope).await?;
        match reply.result {
            ResponseResult::Ok(response) => Ok(response),
            ResponseResult::Err(err) => Err(IpcError::Protocol(err)),
        }
    }

    pub async fn handshake(
        &mut self,
        client_name: impl Into<String>,
        client_version: impl Into<String>,
    ) -> Result<HandshakeAck, IpcError> {
        match self
            .request(Request::Handshake {
                client_name: client_name.into(),
                client_version: client_version.into(),
            })
            .await?
        {
            Response::HandshakeAck(ack) => Ok(ack),
            other => Err(unexpected_response("handshake_ack", &other)),
        }
    }

    pub async fn ping(&mut self) -> Result<u64, IpcError> {
        match self.request(Request::Ping).await? {
            Response::Pong { server_time_ms } => Ok(server_time_ms),
            other => Err(unexpected_response("pong", &other)),
        }
    }

    pub async fn get_status(&mut self) -> Result<HelperStatus, IpcError> {
        match self.request(Request::GetStatus).await? {
            Response::Status(status) => Ok(status),
            other => Err(unexpected_response("status", &other)),
        }
    }

    pub async fn start_core(
        &mut self,
        config_path: impl Into<String>,
        working_dir: Option<String>,
        temp_dir: Option<String>,
        inbound_mode: InboundMode,
        outbound_mode: OutboundMode,
    ) -> Result<CoreLifecycleAck, IpcError> {
        match self
            .request(Request::StartCore {
                config_path: config_path.into(),
                working_dir,
                temp_dir,
                inbound_mode,
                outbound_mode,
            })
            .await?
        {
            Response::CoreLifecycle(ack) => Ok(ack),
            other => Err(unexpected_response("core_lifecycle", &other)),
        }
    }

    pub async fn stop_core(
        &mut self,
        graceful_timeout_ms: u64,
    ) -> Result<CoreLifecycleAck, IpcError> {
        match self
            .request(Request::StopCore {
                graceful_timeout_ms,
            })
            .await?
        {
            Response::CoreLifecycle(ack) => Ok(ack),
            other => Err(unexpected_response("core_lifecycle", &other)),
        }
    }

    pub async fn restart_core(
        &mut self,
        config_path: impl Into<String>,
        working_dir: Option<String>,
        temp_dir: Option<String>,
        graceful_timeout_ms: u64,
    ) -> Result<CoreLifecycleAck, IpcError> {
        match self
            .request(Request::RestartCore {
                config_path: config_path.into(),
                working_dir,
                temp_dir,
                graceful_timeout_ms,
            })
            .await?
        {
            Response::CoreLifecycle(ack) => Ok(ack),
            other => Err(unexpected_response("core_lifecycle", &other)),
        }
    }

    pub async fn reload_config(
        &mut self,
        config_path: impl Into<String>,
    ) -> Result<CoreLifecycleAck, IpcError> {
        match self
            .request(Request::ReloadConfig {
                config_path: config_path.into(),
            })
            .await?
        {
            Response::CoreLifecycle(ack) => Ok(ack),
            other => Err(unexpected_response("core_lifecycle", &other)),
        }
    }

    pub async fn set_inbound_mode(&mut self, mode: InboundMode) -> Result<ModeState, IpcError> {
        match self.request(Request::SetInboundMode { mode }).await? {
            Response::ModeState(state) => Ok(state),
            other => Err(unexpected_response("mode_state", &other)),
        }
    }

    pub async fn set_outbound_mode(&mut self, mode: OutboundMode) -> Result<ModeState, IpcError> {
        match self.request(Request::SetOutboundMode { mode }).await? {
            Response::ModeState(state) => Ok(state),
            other => Err(unexpected_response("mode_state", &other)),
        }
    }

    pub async fn capture_network_snapshot(&mut self) -> Result<NetworkSnapshotInfo, IpcError> {
        match self.request(Request::CaptureNetworkSnapshot).await? {
            Response::NetworkSnapshot(info) => Ok(info),
            other => Err(unexpected_response("network_snapshot", &other)),
        }
    }

    pub async fn recover_network(&mut self, force: bool) -> Result<RecoveryReport, IpcError> {
        match self.request(Request::RecoverNetwork { force }).await? {
            Response::Recovery(report) => Ok(report),
            other => Err(unexpected_response("recovery", &other)),
        }
    }

    pub async fn get_control_api_credentials(&mut self) -> Result<ControlApiCredentials, IpcError> {
        match self.request(Request::GetControlApiCredentials).await? {
            Response::ControlApiCredentials(creds) => Ok(creds),
            other => Err(unexpected_response("control_api_credentials", &other)),
        }
    }

    fn allocate_id(&mut self) -> u64 {
        let id = self.next_id;
        self.next_id = id.checked_add(1).unwrap_or(1);
        id
    }
}

fn unexpected_response(expected: &str, actual: &Response) -> IpcError {
    IpcError::InvalidPayload(format!(
        "unexpected response variant: expected {expected}, got {actual:?}"
    ))
}

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use tokio::sync::{OwnedSemaphorePermit, Semaphore, watch};
use tokio::task::JoinSet;

use crate::codec::{FrameConfig, FramedTransport};
use crate::error::IpcError;
use crate::protocol::{
    ErrorCode, ProtocolError, Request, RequestEnvelope, Response, ResponseEnvelope,
};
use crate::transport::{IpcListener, PeerIdentity, ServerConfig, ServerStream, bind_listener};

const ACCEPT_ERROR_BACKOFF: Duration = Duration::from_millis(25);
const UNAUTHORIZED_BACKOFF: Duration = Duration::from_millis(10);

pub type HandlerFuture<'a> =
    Pin<Box<dyn Future<Output = Result<Response, ProtocolError>> + Send + 'a>>;

pub trait RequestHandler: Send + Sync {
    fn handle<'a>(&'a self, peer: &'a PeerIdentity, request: Request) -> HandlerFuture<'a>;

    fn on_peer_disconnected(&self, _peer: &PeerIdentity) {}
}

pub struct IpcServer {
    listener: IpcListener,
    config: ServerConfig,
}

impl IpcServer {
    pub fn bind(config: ServerConfig) -> Result<Self, IpcError> {
        let listener = bind_listener(&config)?;
        Ok(Self { listener, config })
    }

    #[must_use]
    pub const fn listener(&self) -> &IpcListener {
        &self.listener
    }

    pub async fn serve<H>(
        mut self,
        handler: Arc<H>,
        mut shutdown: watch::Receiver<bool>,
    ) -> Result<(), IpcError>
    where
        H: RequestHandler + 'static,
    {
        let permits = Arc::new(Semaphore::new(self.config.max_connections));
        let next_conn_id = AtomicU64::new(1);
        let mut tasks = JoinSet::new();

        tracing::info!(
            event = "ipc_server_started",
            endpoint = %self.config.endpoint,
            max_connections = self.config.max_connections,
            "ipc server accepting connections"
        );

        loop {
            while tasks.try_join_next().is_some() {}
            if *shutdown.borrow() {
                break;
            }
            tokio::select! {
                () = wait_for_shutdown(&mut shutdown) => {
                    break;
                }
                accepted = self.listener.accept() => {
                    match accepted {
                        Ok((stream, mut peer)) => {
                            peer.connection_id = next_conn_id.fetch_add(1, Ordering::Relaxed);
                            let Ok(permit) = Arc::clone(&permits).try_acquire_owned() else {
                                tracing::warn!(
                                    event = "ipc_max_connections_reached",
                                    peer_pid = ?peer.pid,
                                    max_connections = self.config.max_connections,
                                    "dropping ipc connection because concurrency limit was reached"
                                );
                                drop(stream);
                                continue;
                            };
                            let handler = Arc::clone(&handler);
                            let frame = self.config.frame;
                            let io_timeout = self.config.io_timeout;
                            let conn_shutdown = shutdown.clone();
                            tasks.spawn(async move {
                                serve_connection(
                                    stream,
                                    peer,
                                    handler,
                                    frame,
                                    io_timeout,
                                    conn_shutdown,
                                    permit,
                                )
                                .await;
                            });
                        }
                        Err(IpcError::Unauthorized { .. }) => {
                            tokio::time::sleep(UNAUTHORIZED_BACKOFF).await;
                        }
                        Err(err) => {
                            tracing::error!(
                                event = "ipc_accept_failed",
                                endpoint = %self.config.endpoint,
                                err = %err,
                                "failed to accept ipc connection"
                            );
                            tokio::time::sleep(ACCEPT_ERROR_BACKOFF).await;
                        }
                    }
                }
            }
        }

        let drain_result = tokio::time::timeout(self.config.io_timeout, async {
            while tasks.join_next().await.is_some() {}
        })
        .await;
        if drain_result.is_err() {
            tracing::warn!(
                event = "ipc_server_drain_timeout",
                remaining = tasks.len(),
                "aborting remaining ipc connection tasks after drain timeout"
            );
            tasks.abort_all();
        }

        tracing::info!(
            event = "ipc_server_stopped",
            endpoint = %self.config.endpoint,
            "ipc server shut down cleanly"
        );
        Ok(())
    }
}

async fn serve_connection<H>(
    stream: ServerStream,
    peer: PeerIdentity,
    handler: Arc<H>,
    frame_config: FrameConfig,
    io_timeout: Duration,
    mut shutdown: watch::Receiver<bool>,
    _permit: OwnedSemaphorePermit,
) where
    H: RequestHandler + 'static,
{
    let mut transport = match FramedTransport::new(stream, frame_config) {
        Ok(transport) => transport,
        Err(err) => {
            tracing::error!(
                event = "ipc_transport_init_failed",
                peer_pid = ?peer.pid,
                err = %err,
                "failed to initialize framed ipc transport"
            );
            return;
        }
    };

    loop {
        if *shutdown.borrow() {
            break;
        }

        let recv_fut =
            tokio::time::timeout(io_timeout, transport.recv_message::<RequestEnvelope>());
        let incoming = tokio::select! {
            () = wait_for_shutdown(&mut shutdown) => break,
            result = recv_fut => result,
        };

        let envelope = match incoming {
            Ok(Ok(envelope)) => envelope,
            Ok(Err(IpcError::ConnectionClosed)) => {
                tracing::debug!(
                    event = "ipc_connection_closed",
                    peer_pid = ?peer.pid,
                    "ipc peer closed connection"
                );
                break;
            }
            Ok(Err(err)) => {
                tracing::warn!(
                    event = "ipc_frame_rejected",
                    peer_pid = ?peer.pid,
                    err = %err,
                    "closing ipc connection after invalid frame"
                );
                break;
            }
            Err(_) => {
                tracing::warn!(
                    event = "ipc_connection_timeout",
                    peer_pid = ?peer.pid,
                    "closing idle ipc connection after io timeout"
                );
                break;
            }
        };

        let method = envelope.payload.method_name();
        let reply = dispatch_envelope(handler.as_ref(), &peer, envelope, io_timeout).await;

        let write_result = tokio::time::timeout(io_timeout, transport.send_message(&reply)).await;
        match write_result {
            Ok(Ok(())) => {}
            Ok(Err(err)) => {
                tracing::warn!(
                    event = "ipc_response_write_failed",
                    peer_pid = ?peer.pid,
                    method = method,
                    err = %err,
                    "failed to write ipc response"
                );
                break;
            }
            Err(_) => {
                tracing::warn!(
                    event = "ipc_response_write_timeout",
                    peer_pid = ?peer.pid,
                    method = method,
                    "timed out writing ipc response"
                );
                break;
            }
        }
    }

    handler.on_peer_disconnected(&peer);
}

async fn dispatch_envelope<H: RequestHandler>(
    handler: &H,
    peer: &PeerIdentity,
    envelope: RequestEnvelope,
    handler_timeout: Duration,
) -> ResponseEnvelope {
    let request_id = envelope.id;
    let method = envelope.payload.method_name();

    if let Err(err) = envelope.validate() {
        let proto_err = match err {
            IpcError::UnsupportedProtocolVersion { expected, actual } => ProtocolError::new(
                ErrorCode::UnsupportedVersion,
                format!("unsupported protocol version {actual}; expected {expected}"),
                false,
            ),
            other => ProtocolError::new(ErrorCode::InvalidRequest, other.to_string(), false),
        };
        tracing::warn!(
            event = "ipc_request_validation_failed",
            request_id = request_id,
            method = method,
            peer_pid = ?peer.pid,
            err = %proto_err,
            "rejected invalid ipc request"
        );
        return ResponseEnvelope::err(request_id, proto_err);
    }

    match tokio::time::timeout(handler_timeout, handler.handle(peer, envelope.payload)).await {
        Ok(Ok(response)) => ResponseEnvelope::ok(request_id, response),
        Ok(Err(proto_err)) => {
            tracing::warn!(
                event = "ipc_request_failed",
                request_id = request_id,
                method = method,
                peer_pid = ?peer.pid,
                err = %proto_err,
                "ipc request handler returned protocol error"
            );
            ResponseEnvelope::err(request_id, proto_err)
        }
        Err(_) => {
            let timeout_err = ProtocolError::new(
                ErrorCode::Timeout,
                format!("handler timed out for {method}"),
                true,
            );
            tracing::warn!(
                event = "ipc_handler_timeout",
                request_id = request_id,
                method = method,
                peer_pid = ?peer.pid,
                "ipc request handler timed out"
            );
            ResponseEnvelope::err(request_id, timeout_err)
        }
    }
}

async fn wait_for_shutdown(shutdown: &mut watch::Receiver<bool>) {
    while !*shutdown.borrow() {
        if shutdown.changed().await.is_err() {
            break;
        }
    }
}

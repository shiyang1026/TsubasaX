use crate::protocol::ProtocolError;

#[derive(Debug, thiserror::Error)]
pub enum IpcError {
    #[error("ipc io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid ipc endpoint: {0}")]
    InvalidEndpoint(String),
    #[error("invalid acl configuration: {0}")]
    InvalidAcl(String),
    #[error("ipc peer unauthorized: {reason}")]
    Unauthorized { reason: String },
    #[error("received empty ipc frame")]
    EmptyFrame,
    #[error("ipc frame exceeds limit of {limit} bytes")]
    FrameTooLarge { size: Option<usize>, limit: usize },
    #[error("truncated ipc frame before stream end")]
    TruncatedFrame,
    #[error("ipc frame payload is not valid utf-8: {0}")]
    InvalidUtf8(#[from] std::str::Utf8Error),
    #[error("ipc json codec error: {0}")]
    Serialization(#[from] serde_json::Error),
    #[error("invalid ipc payload: {0}")]
    InvalidPayload(String),
    #[error("unsupported protocol version: expected {expected}, got {actual}")]
    UnsupportedProtocolVersion { expected: u16, actual: u16 },
    #[error("response id mismatch: expected {expected}, got {actual}")]
    RequestIdMismatch { expected: u64, actual: u64 },
    #[error("ipc remote protocol error: {0}")]
    Protocol(#[from] ProtocolError),
    #[error("ipc operation timed out")]
    Timeout,
    #[error("ipc connection closed")]
    ConnectionClosed,
}

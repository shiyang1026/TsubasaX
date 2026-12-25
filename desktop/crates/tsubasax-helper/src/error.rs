use tsubasax_ipc::{ErrorCode, ProtocolError};

#[derive(Debug, thiserror::Error)]
pub enum HelperError {
    #[error("invalid state: {0}")]
    InvalidState(String),
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("security policy rejected request: {0}")]
    SecurityViolation(String),
    #[error("administrator privilege or authorization required: {0}")]
    Unauthorized(String),
    #[error("not found: {0}")]
    NotFound(String),
    #[error("port allocation failed: {0}")]
    PortUnavailable(String),
    #[error("config error: {0}")]
    Config(String),
    #[error("core supervisor error: {0}")]
    Core(String),
    #[error("network takeover error: {0}")]
    Network(String),
    #[error("snapshot persistence error: {0}")]
    Snapshot(String),
    #[error("service host error: {0}")]
    ServiceHost(String),
    #[error("operation timed out: {0}")]
    Timeout(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

impl HelperError {
    #[must_use]
    pub fn to_protocol_error(&self) -> ProtocolError {
        match self {
            Self::InvalidState(msg) => ProtocolError::new(ErrorCode::InvalidState, msg, false),
            Self::InvalidInput(msg) | Self::Config(msg) => {
                ProtocolError::new(ErrorCode::InvalidRequest, msg, false)
            }
            Self::SecurityViolation(msg) | Self::Unauthorized(msg) => {
                ProtocolError::new(ErrorCode::Unauthorized, msg, false)
            }
            Self::NotFound(msg) => ProtocolError::new(ErrorCode::NotFound, msg, false),
            Self::Timeout(msg) => ProtocolError::new(ErrorCode::Timeout, msg, true),
            Self::PortUnavailable(msg)
            | Self::Core(msg)
            | Self::Network(msg)
            | Self::Snapshot(msg)
            | Self::ServiceHost(msg) => ProtocolError::new(ErrorCode::Internal, msg, true),
            Self::Io(err) => ProtocolError::new(ErrorCode::Internal, err.to_string(), true),
        }
    }
}

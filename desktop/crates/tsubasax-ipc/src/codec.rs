use bytes::{Buf, BufMut, Bytes, BytesMut};
use futures_util::{SinkExt, StreamExt};
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_util::codec::{Decoder, Encoder, Framed};

use crate::error::IpcError;

pub const FRAME_HEADER_LEN: usize = 4;
pub const DEFAULT_MAX_FRAME_LEN: usize = 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameConfig {
    pub max_frame_len: usize,
}

impl Default for FrameConfig {
    fn default() -> Self {
        Self {
            max_frame_len: DEFAULT_MAX_FRAME_LEN,
        }
    }
}

impl FrameConfig {
    pub fn validate(self) -> Result<(), IpcError> {
        if self.max_frame_len == 0 {
            return Err(IpcError::InvalidPayload(
                "max_frame_len must be greater than zero".to_string(),
            ));
        }
        if u32::try_from(self.max_frame_len).is_err() {
            return Err(IpcError::InvalidPayload(
                "max_frame_len must fit in u32".to_string(),
            ));
        }
        Ok(())
    }
}

pub fn encode_payload<T: Serialize>(value: &T, max_frame_len: usize) -> Result<Bytes, IpcError> {
    FrameConfig { max_frame_len }.validate()?;
    let payload = serde_json::to_vec(value)?;
    if payload.is_empty() {
        return Err(IpcError::EmptyFrame);
    }
    if payload.len() > max_frame_len {
        return Err(IpcError::FrameTooLarge {
            size: Some(payload.len()),
            limit: max_frame_len,
        });
    }
    Ok(Bytes::from(payload))
}

pub fn encode_frame<T: Serialize>(value: &T, max_frame_len: usize) -> Result<Bytes, IpcError> {
    let payload = encode_payload(value, max_frame_len)?;
    let payload_len = u32::try_from(payload.len()).map_err(|_| IpcError::FrameTooLarge {
        size: Some(payload.len()),
        limit: max_frame_len,
    })?;
    let mut framed = BytesMut::with_capacity(FRAME_HEADER_LEN + payload.len());
    framed.put_u32(payload_len);
    framed.extend_from_slice(&payload);
    Ok(framed.freeze())
}

pub fn decode_payload<T: DeserializeOwned>(
    payload: &[u8],
    max_frame_len: usize,
) -> Result<T, IpcError> {
    FrameConfig { max_frame_len }.validate()?;
    if payload.is_empty() {
        return Err(IpcError::EmptyFrame);
    }
    if payload.len() > max_frame_len {
        return Err(IpcError::FrameTooLarge {
            size: Some(payload.len()),
            limit: max_frame_len,
        });
    }
    let text = std::str::from_utf8(payload)?;
    Ok(serde_json::from_str(text)?)
}

struct TsubasaXFrameCodec {
    max_frame_len: usize,
}

impl Decoder for TsubasaXFrameCodec {
    type Item = Bytes;
    type Error = IpcError;

    fn decode(&mut self, src: &mut BytesMut) -> Result<Option<Self::Item>, Self::Error> {
        if src.len() < FRAME_HEADER_LEN {
            return Ok(None);
        }

        // Keep header bytes buffered until the full payload arrives so decode_eof detects header-only truncation.
        let header = [src[0], src[1], src[2], src[3]];
        let frame_len = u32::from_be_bytes(header) as usize;
        if frame_len == 0 {
            src.advance(FRAME_HEADER_LEN);
            return Err(IpcError::EmptyFrame);
        }
        if frame_len > self.max_frame_len {
            return Err(IpcError::FrameTooLarge {
                size: Some(frame_len),
                limit: self.max_frame_len,
            });
        }

        let total_len = FRAME_HEADER_LEN
            .checked_add(frame_len)
            .ok_or(IpcError::FrameTooLarge {
                size: Some(frame_len),
                limit: self.max_frame_len,
            })?;
        if src.len() < total_len {
            src.reserve(total_len - src.len());
            return Ok(None);
        }

        src.advance(FRAME_HEADER_LEN);
        Ok(Some(src.split_to(frame_len).freeze()))
    }

    fn decode_eof(&mut self, src: &mut BytesMut) -> Result<Option<Self::Item>, Self::Error> {
        match self.decode(src)? {
            Some(frame) => Ok(Some(frame)),
            None if src.is_empty() => Ok(None),
            None => Err(IpcError::TruncatedFrame),
        }
    }
}

impl Encoder<Bytes> for TsubasaXFrameCodec {
    type Error = IpcError;

    fn encode(&mut self, item: Bytes, dst: &mut BytesMut) -> Result<(), Self::Error> {
        if item.is_empty() {
            return Err(IpcError::EmptyFrame);
        }
        if item.len() > self.max_frame_len {
            return Err(IpcError::FrameTooLarge {
                size: Some(item.len()),
                limit: self.max_frame_len,
            });
        }
        let payload_len = u32::try_from(item.len()).map_err(|_| IpcError::FrameTooLarge {
            size: Some(item.len()),
            limit: self.max_frame_len,
        })?;
        dst.reserve(FRAME_HEADER_LEN + item.len());
        dst.put_u32(payload_len);
        dst.extend_from_slice(&item);
        Ok(())
    }
}

pub struct FramedTransport<S> {
    framed: Framed<S, TsubasaXFrameCodec>,
    max_frame_len: usize,
}

impl<S> FramedTransport<S>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    pub fn new(stream: S, config: FrameConfig) -> Result<Self, IpcError> {
        config.validate()?;
        let codec = TsubasaXFrameCodec {
            max_frame_len: config.max_frame_len,
        };
        Ok(Self {
            framed: Framed::new(stream, codec),
            max_frame_len: config.max_frame_len,
        })
    }

    pub async fn send_message<T: Serialize>(&mut self, message: &T) -> Result<(), IpcError> {
        let payload = encode_payload(message, self.max_frame_len)?;
        self.framed.send(payload).await
    }

    pub async fn recv_message<T: DeserializeOwned>(&mut self) -> Result<T, IpcError> {
        match self.framed.next().await {
            Some(Ok(frame)) => decode_payload(&frame, self.max_frame_len),
            Some(Err(err)) => Err(err),
            None => Err(IpcError::ConnectionClosed),
        }
    }
}

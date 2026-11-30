//! Reading and writing length-prefixed frames on async streams.

use localdrop_core::{Error, Result};
use localdrop_protocol::{MAX_FRAME_LEN, decode_frame, encode_frame};
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub(crate) fn io_err(e: std::io::Error) -> Error {
    match e.kind() {
        std::io::ErrorKind::UnexpectedEof => Error::Protocol("unit stream ended early".into()),
        _ => Error::Transport(e.to_string()),
    }
}

/// Reads one frame; `Ok(None)` if the stream ended cleanly before it.
pub(crate) async fn read_frame<T, R>(r: &mut R) -> Result<Option<T>>
where
    T: DeserializeOwned,
    R: AsyncRead + Unpin,
{
    let mut len = [0u8; 4];
    let mut got = 0;
    while got < 4 {
        let n = r.read(&mut len[got..]).await.map_err(io_err)?;
        if n == 0 {
            return if got == 0 {
                Ok(None)
            } else {
                Err(Error::Protocol("unit stream ended inside a frame".into()))
            };
        }
        got += n;
    }
    let n = u32::from_be_bytes(len) as usize;
    if n > MAX_FRAME_LEN {
        return Err(Error::Protocol("frame too large".into()));
    }
    let mut buf = vec![0u8; 4 + n];
    buf[..4].copy_from_slice(&len);
    r.read_exact(&mut buf[4..]).await.map_err(io_err)?;
    decode_frame(&buf)?
        .map(|(m, _)| m)
        .ok_or_else(|| Error::Protocol("short frame".into()))
        .map(Some)
}

/// Reads one frame that must be there.
pub(crate) async fn expect_frame<T, R>(r: &mut R) -> Result<T>
where
    T: DeserializeOwned,
    R: AsyncRead + Unpin,
{
    read_frame(r)
        .await?
        .ok_or_else(|| Error::Protocol("unit stream ended early".into()))
}

#[allow(dead_code)]
pub(crate) async fn write_frame<T, W>(w: &mut W, msg: &T) -> Result<()>
where
    T: Serialize,
    W: AsyncWrite + Unpin,
{
    w.write_all(&encode_frame(msg)?).await.map_err(io_err)
}

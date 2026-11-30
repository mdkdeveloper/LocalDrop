//! Sending one unit (`docs/transfers.md#pipeline-sender`).
//!
//! A blocking task reads the unit's files in chunks, hashes them in the same pass and
//! produces the encoded stream piece by piece; the async side only writes those pieces to
//! the network. A bounded channel between them gives end-to-end backpressure.

use std::fs::{File, Metadata};
use std::io::{ErrorKind, Read, Seek, SeekFrom};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

use localdrop_core::{Error, Result};
use localdrop_protocol::{
    EntryHeader, EntryTrailer, SegmentTrailer, SkipReason, UnitHeader, content_hash, encode_frame,
};
use tokio::io::{AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;

use crate::Limits;
use crate::frame::io_err;

/// One file of a unit, as the sender knows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceFile {
    /// Manifest index.
    pub index: u32,
    /// Where to read it.
    pub path: PathBuf,
    /// Size from the manifest.
    pub size: u64,
    /// Modification time from the manifest (Unix ms); a different value means the
    /// file changed after the job was created.
    pub mtime_unix_ms: i64,
}

enum Piece {
    /// Encoded frames or raw data; `payload` bytes of it are file content.
    Bytes { buf: Vec<u8>, payload: u64 },
    /// The file was not sent (or abandoned mid-way).
    Skipped(u32, SkipReason),
    /// Reading failed in a way that ends the unit.
    Failed(Error),
}

/// Streams one unit into `w`: [`UnitHeader`], then every file as an entry with its
/// segments and trailers (`docs/protocol.md#unit-data-streams`).
///
/// `sent` grows by the file bytes written. Returns the files that were not delivered
/// and why: they are absent from the stream (missing, locked or changed before they
/// started) or were abandoned with a [`SegmentTrailer::skip`] (changed or unreadable
/// while being sent). The caller finishes the stream.
pub async fn send_unit<W>(
    w: &mut W,
    header: UnitHeader,
    files: Vec<SourceFile>,
    limits: Limits,
    sent: &AtomicU64,
) -> Result<Vec<(u32, SkipReason)>>
where
    W: AsyncWrite + Unpin,
{
    let (tx, mut rx) = mpsc::channel(limits.chunks_in_flight.max(1));
    let reader = tokio::task::spawn_blocking(move || produce(header, files, limits, &tx));
    let mut skipped = Vec::new();
    while let Some(piece) = rx.recv().await {
        match piece {
            Piece::Bytes { buf, payload } => {
                w.write_all(&buf).await.map_err(io_err)?;
                sent.fetch_add(payload, Ordering::Relaxed);
            }
            Piece::Skipped(i, why) => skipped.push((i, why)),
            Piece::Failed(e) => return Err(e),
        }
    }
    reader
        .await
        .map_err(|e| Error::Io(std::io::Error::other(e)))?;
    w.flush().await.map_err(io_err)?;
    Ok(skipped)
}

/// Runs on the blocking pool. Returns early when the receiving side is gone.
fn produce(header: UnitHeader, files: Vec<SourceFile>, limits: Limits, tx: &mpsc::Sender<Piece>) {
    let send = |p: Piece| tx.blocking_send(p).is_ok();
    match encode_frame(&header) {
        Ok(buf) => {
            if !send(Piece::Bytes { buf, payload: 0 }) {
                return;
            }
        }
        Err(e) => {
            send(Piece::Failed(e));
            return;
        }
    }
    let seg_len = limits.segment_len.max(1);
    let first_segment = header.first_segment;
    for f in files {
        let offset = first_segment.saturating_mul(seg_len).min(f.size);
        let mut file = match open_checked(&f) {
            Ok(file) => file,
            Err(why) => {
                if !send(Piece::Skipped(f.index, why)) {
                    return;
                }
                continue;
            }
        };
        if offset > 0 && file.seek(SeekFrom::Start(offset)).is_err() {
            if !send(Piece::Skipped(f.index, SkipReason::ReadError)) {
                return;
            }
            continue;
        }
        let entry = EntryHeader {
            index: f.index,
            offset,
            len: f.size - offset,
        };
        if !send(frame(&entry)) {
            return;
        }
        match send_entry(&mut file, &f, entry, seg_len, limits.chunk_len, &send) {
            Some(Ok(())) => {}
            Some(Err(why)) => {
                if !send(Piece::Skipped(f.index, why)) {
                    return;
                }
            }
            None => return,
        }
    }
}

fn frame<T: serde::Serialize>(msg: &T) -> Piece {
    match encode_frame(msg) {
        Ok(buf) => Piece::Bytes { buf, payload: 0 },
        Err(e) => Piece::Failed(e),
    }
}

/// Sends the segments and trailers of one entry. `None` = the channel closed;
/// `Some(Err)` = the file was abandoned with a skip trailer.
fn send_entry(
    file: &mut File,
    f: &SourceFile,
    entry: EntryHeader,
    seg_len: u64,
    chunk_len: usize,
    send: &impl Fn(Piece) -> bool,
) -> Option<std::result::Result<(), SkipReason>> {
    let mut remaining = entry.len;
    let mut segment = entry.offset / seg_len;
    let mut hashes = Vec::new();
    let mut failed: Option<SkipReason> = None;
    loop {
        let seg_bytes = remaining.min(seg_len);
        let mut hasher = blake3::Hasher::new();
        let mut left = seg_bytes;
        while left > 0 {
            let n = left.min(chunk_len as u64) as usize;
            let mut buf = vec![0u8; n];
            if failed.is_none() {
                match read_full(file, &mut buf) {
                    Ok(got) if got == n => {}
                    // Shorter than the manifest says: it changed. Pad the segment.
                    Ok(_) => failed = Some(SkipReason::SourceChanged),
                    Err(_) => failed = Some(SkipReason::ReadError),
                }
                if failed.is_some() {
                    buf.fill(0);
                }
            }
            hasher.update(&buf);
            left -= n as u64;
            if !send(Piece::Bytes {
                buf,
                payload: n as u64,
            }) {
                return None;
            }
        }
        remaining -= seg_bytes;
        let hash = *hasher.finalize().as_bytes();
        // Checked at every segment boundary and at the end
        // (docs/transfers.md#source-file-changes-during-sending).
        if failed.is_none() && file.metadata().map_or(true, |m| changed(&m, f)) {
            failed = Some(SkipReason::SourceChanged);
        }
        if !send(frame(&SegmentTrailer {
            segment,
            blake3: hash,
            skip: failed,
        })) {
            return None;
        }
        if let Some(why) = failed {
            return Some(Err(why));
        }
        hashes.push(hash);
        if remaining == 0 {
            break;
        }
        segment += 1;
    }
    // A resumed file (`offset > 0`) only carries the hashes of what was sent now; the
    // receiver combines them with the ones it kept (resume lands in M3b).
    if !send(frame(&EntryTrailer {
        index: f.index,
        content_hash: content_hash(&hashes),
    })) {
        return None;
    }
    Some(Ok(()))
}

fn read_full(file: &mut File, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut got = 0;
    while got < buf.len() {
        match file.read(&mut buf[got..]) {
            Ok(0) => break,
            Ok(n) => got += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(got)
}

/// Opens a source and checks it still matches the manifest.
fn open_checked(f: &SourceFile) -> std::result::Result<File, SkipReason> {
    let file = File::open(&f.path).map_err(|e| skip_reason(&e))?;
    let meta = file.metadata().map_err(|_| SkipReason::ReadError)?;
    if changed(&meta, f) {
        return Err(SkipReason::SourceChanged);
    }
    Ok(file)
}

fn changed(meta: &Metadata, f: &SourceFile) -> bool {
    meta.len() != f.size || mtime_ms(meta) != f.mtime_unix_ms
}

fn mtime_ms(meta: &Metadata) -> i64 {
    match meta.modified().map(|t| t.duration_since(UNIX_EPOCH)) {
        Ok(Ok(d)) => d.as_millis() as i64,
        Ok(Err(before)) => -(before.duration().as_millis() as i64),
        Err(_) => 0,
    }
}

fn skip_reason(e: &std::io::Error) -> SkipReason {
    // Windows: ERROR_SHARING_VIOLATION (32), ERROR_LOCK_VIOLATION (33).
    let locked = cfg!(windows) && matches!(e.raw_os_error(), Some(32 | 33));
    match e.kind() {
        ErrorKind::NotFound => SkipReason::SourceMissing,
        ErrorKind::PermissionDenied => SkipReason::SourceLocked,
        _ if locked => SkipReason::SourceLocked,
        _ => SkipReason::ReadError,
    }
}

/// The manifest's mtime for a file on disk (Unix ms), as [`SourceFile`] expects it.
pub fn file_mtime_ms(meta: &Metadata) -> i64 {
    mtime_ms(meta)
}

//! Receiving one unit (`docs/receiving.md`).
//!
//! The async side parses the stream and hands chunks to a writer on the blocking pool
//! through a bounded channel (backpressure). The writer creates `.<name>.ldpart` next to
//! each target, hashes while writing, checks every segment and the content hash, and at
//! the end of the unit flushes all verified files and renames them into place. A file
//! appears under its real name only when it is complete, verified and on disk.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Seek, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, UNIX_EPOCH};

use localdrop_core::{Error, JobId, Result};
use localdrop_protocol::{
    EntryHeader, EntryTrailer, FailedFile, FileFailReason, SegmentTrailer, SkipReason, UnitHeader,
    content_hash,
};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::mpsc;

use crate::Limits;
use crate::frame::{expect_frame, io_err, read_frame};

/// Where one incoming file goes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetFile {
    /// Final path (sanitized, inside the destination). If something exists there when
    /// the unit finishes, the file is kept as `name (n).ext` instead.
    pub path: PathBuf,
    /// Size from the manifest.
    pub size: u64,
    /// Modification time to set (Unix ms).
    pub mtime_unix_ms: i64,
    /// Set the executable bit (Unix).
    pub executable: bool,
    /// What to do if something is at `path` when the file is placed.
    pub existing: Existing,
}

/// How an incoming file treats a file already at its target (`docs/receiving.md`,
/// "Interaction with conflict modes").
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Existing {
    /// Never replace: the incoming file becomes `name (n).ext` (inbox, new files).
    #[default]
    KeepBoth,
    /// Replace it atomically. With `keep_old_at`, the old version is first given a
    /// second name there (a hard link, or a copy where links don't work), so there is
    /// no moment without either version; `trash_old` then hands that second name to
    /// the caller to move to the trash ([`UnitOutcome::to_trash`]).
    Replace {
        /// Where the old version is kept (backup set, or a holding place for the trash).
        keep_old_at: Option<PathBuf>,
        /// The kept old version goes to the trash afterwards.
        trash_old: bool,
    },
}

/// A partly written file the receiver can continue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Resumable {
    /// The `.ldpart` file, at least `segments.len()` segments long.
    pub temp: PathBuf,
    /// Hashes of the verified segments at its start.
    pub segments: Vec<[u8; 32]>,
}

/// Called on the writer thread each time a file's verified prefix grows: manifest
/// index, temp file, hashes of all verified segments. The data is flushed to disk
/// before the call, so the caller can persist "verified up to segment n".
pub type Checkpoint = Box<dyn Fn(u32, &Path, &[[u8; 32]]) + Send + Sync>;

/// What the receiver accepted for a job.
pub struct ReceivePlan {
    /// The job.
    pub job_id: JobId,
    /// Files that may arrive, by manifest index.
    pub files: HashMap<u32, TargetFile>,
    /// File bytes received so far (progress); grows while units arrive.
    pub written: AtomicU64,
    /// Partly written files a unit may continue (`UnitHeader::first_segment > 0`).
    pub resume: HashMap<u32, Resumable>,
    /// Durable checkpoints of files with more than one segment.
    pub checkpoint: Option<Checkpoint>,
}

impl std::fmt::Debug for ReceivePlan {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ReceivePlan")
            .field("job_id", &self.job_id)
            .field("files", &self.files.len())
            .field("resume", &self.resume)
            .finish_non_exhaustive()
    }
}

/// The result of one unit, reported in `UnitDone`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct UnitOutcome {
    /// Unit number.
    pub unit: u32,
    /// Files finalized, with the path they got.
    pub ok: Vec<(u32, PathBuf)>,
    /// Files that failed on this side.
    pub failed: Vec<FailedFile>,
    /// Files the sender abandoned mid-way (`SegmentTrailer::skip`).
    pub skipped: Vec<(u32, SkipReason)>,
    /// Failed files (hash mismatch) whose verified start is kept: send them again from
    /// this segment (`SegmentFailed`).
    pub kept: Vec<(u32, u64)>,
    /// Replaced old versions to move to the trash (`Existing::Replace{trash_old}`).
    pub to_trash: Vec<PathBuf>,
}

/// Reads the first frame of a unit data stream.
pub async fn read_unit_header<R: AsyncRead + Unpin>(r: &mut R) -> Result<UnitHeader> {
    expect_frame(r).await
}

enum Cmd {
    Begin(EntryHeader),
    Data(Vec<u8>),
    SegEnd(SegmentTrailer),
    EntryEnd(EntryTrailer),
    Finish,
}

/// Receives the rest of a unit stream whose `header` was read already.
///
/// On an error (stream broken, protocol violation) the temporary files of the unit are
/// deleted, except those with a checkpoint (they continue later); files finalized by
/// earlier units are not touched.
pub async fn receive_unit<R>(
    r: &mut R,
    header: UnitHeader,
    plan: Arc<ReceivePlan>,
    limits: Limits,
) -> Result<UnitOutcome>
where
    R: AsyncRead + Unpin,
{
    if header.job_id != plan.job_id {
        return Err(Error::Protocol("unit of another job".into()));
    }
    let (tx, rx) = mpsc::channel(limits.chunks_in_flight.max(1));
    let writer_plan = Arc::clone(&plan);
    let seg_len = limits.segment_len.max(1);
    let writer =
        tokio::task::spawn_blocking(move || Writer::new(writer_plan, header.unit, seg_len).run(rx));
    let parsed = parse(r, &header, &plan, &limits, &tx).await;
    if parsed.is_ok() {
        let _ = tx.send(Cmd::Finish).await;
    }
    drop(tx);
    let outcome = writer
        .await
        .map_err(|e| Error::Io(std::io::Error::other(e)))?;
    parsed?;
    outcome.ok_or_else(|| Error::Io(std::io::Error::other("writer stopped")))
}

async fn parse<R: AsyncRead + Unpin>(
    r: &mut R,
    header: &UnitHeader,
    plan: &ReceivePlan,
    limits: &Limits,
    tx: &mpsc::Sender<Cmd>,
) -> Result<()> {
    let send = |c| async { tx.send(c).await.map_err(|_| Error::InvalidState) };
    let seg_len = limits.segment_len.max(1);
    let mut last_index: Option<u32> = None;
    while let Some(entry) = read_frame::<EntryHeader, _>(r).await? {
        let Some(target) = plan.files.get(&entry.index) else {
            return Err(Error::Protocol(format!(
                "file {} not expected",
                entry.index
            )));
        };
        if last_index.is_some_and(|l| entry.index <= l) {
            return Err(Error::Protocol("entries out of order".into()));
        }
        let first = last_index.is_none();
        last_index = Some(entry.index);
        let expected_offset = if first {
            header.first_segment.saturating_mul(seg_len)
        } else {
            0
        };
        if entry.offset != expected_offset
            || entry.offset.checked_add(entry.len) != Some(target.size)
            || (entry.offset > 0 && entry.len == 0)
        {
            return Err(Error::Protocol(
                "entry length does not match the manifest".into(),
            ));
        }
        if entry.offset > 0
            && plan
                .resume
                .get(&entry.index)
                .map(|p| p.segments.len() as u64)
                != Some(entry.offset / seg_len)
        {
            return Err(Error::Protocol("resumed at a segment we don't have".into()));
        }
        send(Cmd::Begin(entry)).await?;
        let mut remaining = entry.len;
        let mut segment = entry.offset / seg_len;
        loop {
            let seg_bytes = remaining.min(seg_len);
            let mut left = seg_bytes;
            while left > 0 {
                let n = left.min(limits.chunk_len as u64) as usize;
                let mut buf = vec![0u8; n];
                r.read_exact(&mut buf).await.map_err(io_err)?;
                plan.written.fetch_add(n as u64, Ordering::Relaxed);
                left -= n as u64;
                send(Cmd::Data(buf)).await?;
            }
            remaining -= seg_bytes;
            let trailer: SegmentTrailer = expect_frame(r).await?;
            if trailer.segment != segment {
                return Err(Error::Protocol("segment out of order".into()));
            }
            let abandoned = trailer.skip.is_some();
            send(Cmd::SegEnd(trailer)).await?;
            if abandoned {
                break;
            }
            if remaining == 0 {
                let t: EntryTrailer = expect_frame(r).await?;
                if t.index != entry.index {
                    return Err(Error::Protocol("trailer of another file".into()));
                }
                send(Cmd::EntryEnd(t)).await?;
                break;
            }
            segment += 1;
        }
    }
    Ok(())
}

/// The file being written now.
struct Current {
    index: u32,
    temp: Option<PathBuf>,
    file: Option<File>,
    hasher: blake3::Hasher,
    /// All verified segment hashes, including the resumed start.
    seg_hashes: Vec<[u8; 32]>,
    /// Segments that were there before this unit (resume).
    resumed: usize,
    /// Segments covered by the last checkpoint that is on disk.
    checkpointed: usize,
    /// Checkpoints were handed to the [`Checkpointer`] (`checkpointed` is known only
    /// after [`Writer::settle`]).
    checkpoint_pending: bool,
    /// Segments the file has in total.
    total_segments: usize,
    fail: Option<FileFailReason>,
}

struct Writer {
    plan: Arc<ReceivePlan>,
    outcome: UnitOutcome,
    current: Option<Current>,
    /// Flushes and closes verified files while the unit goes on.
    syncer: Syncer,
    /// Flushes segment checkpoints while the unit goes on.
    checkpointer: Option<Checkpointer>,
    /// Folders known to exist.
    dirs_made: HashSet<PathBuf>,
    seg_len: u64,
    /// Files with a checkpoint in this unit: their temp files survive an abort.
    checkpointed: HashSet<u32>,
}

impl Writer {
    fn new(plan: Arc<ReceivePlan>, unit: u32, seg_len: u64) -> Self {
        let checkpointer = plan
            .checkpoint
            .is_some()
            .then(|| Checkpointer::new(Arc::clone(&plan)));
        Self {
            plan,
            outcome: UnitOutcome {
                unit,
                ..UnitOutcome::default()
            },
            current: None,
            syncer: Syncer::new(),
            checkpointer,
            dirs_made: HashSet::new(),
            seg_len,
            checkpointed: HashSet::new(),
        }
    }

    /// Returns the outcome after `Finish`, or `None` (temps deleted) if the stream
    /// side went away first.
    fn run(mut self, mut rx: mpsc::Receiver<Cmd>) -> Option<UnitOutcome> {
        while let Some(cmd) = rx.blocking_recv() {
            match cmd {
                Cmd::Begin(e) => self.begin(e),
                Cmd::Data(buf) => self.data(&buf),
                Cmd::SegEnd(t) => self.seg_end(t),
                Cmd::EntryEnd(t) => self.entry_end(t),
                Cmd::Finish => {
                    self.finish();
                    return Some(self.outcome);
                }
            }
        }
        self.abort();
        None
    }

    fn begin(&mut self, e: EntryHeader) {
        let target = &self.plan.files[&e.index];
        let mut cur = Current {
            index: e.index,
            temp: None,
            file: None,
            hasher: blake3::Hasher::new(),
            seg_hashes: Vec::new(),
            resumed: 0,
            checkpointed: 0,
            checkpoint_pending: false,
            total_segments: target.size.div_ceil(self.seg_len).max(1) as usize,
            fail: None,
        };
        if e.offset > 0 {
            let r = &self.plan.resume[&e.index];
            cur.seg_hashes = r.segments.clone();
            cur.resumed = r.segments.len();
            cur.checkpointed = r.segments.len();
            cur.temp = Some(r.temp.clone());
            match open_for_resume(&r.temp, e.offset) {
                Ok(f) => cur.file = Some(f),
                Err(err) => {
                    tracing::warn!(path = %r.temp.display(), "can't continue the file: {err}");
                    cur.fail = Some(FileFailReason::WriteError);
                }
            }
            self.checkpointed.insert(e.index);
            self.current = Some(cur);
            return;
        }
        match create_temp(
            &target.path,
            self.plan.job_id,
            e.index,
            target.size,
            &mut self.dirs_made,
        ) {
            Ok((temp, file)) => {
                cur.temp = Some(temp);
                cur.file = Some(file);
            }
            Err(err) => {
                tracing::warn!(path = %target.path.display(), "can't create the file: {err}");
                cur.fail = Some(FileFailReason::WriteError);
            }
        }
        self.current = Some(cur);
    }

    fn data(&mut self, buf: &[u8]) {
        let Some(cur) = self.current.as_mut() else {
            return;
        };
        cur.hasher.update(buf);
        if let Some(f) = cur.file.as_mut() {
            if let Err(err) = f.write_all(buf) {
                tracing::warn!("write failed: {err}");
                cur.fail.get_or_insert(FileFailReason::WriteError);
                cur.file = None;
            }
        }
    }

    fn seg_end(&mut self, t: SegmentTrailer) {
        let Some(cur) = self.current.as_mut() else {
            return;
        };
        let hash = *std::mem::take(&mut cur.hasher).finalize().as_bytes();
        if let Some(why) = t.skip {
            let cur = self.current.take().expect("checked");
            drop_temp(cur.file, cur.temp.as_deref());
            self.outcome.skipped.push((cur.index, why));
            return;
        }
        if hash != t.blake3 {
            cur.fail.get_or_insert(FileFailReason::HashMismatch);
        }
        cur.seg_hashes.push(hash);
        // Durable checkpoint after every verified segment of a multi-segment file,
        // except the last one (the end of the unit covers it).
        let more = cur.seg_hashes.len() < cur.total_segments;
        if cur.fail.is_none() && more {
            if let (Some(f), Some(temp), Some(cb)) = (&cur.file, &cur.temp, &self.plan.checkpoint) {
                // On its own thread, so receiving goes on while the disk flushes.
                if let (Some(cp), Ok(handle)) = (&self.checkpointer, f.try_clone()) {
                    cp.push(cur.index, temp.clone(), cur.seg_hashes.clone(), handle);
                    cur.checkpoint_pending = true;
                    return;
                }
                match f.sync_data() {
                    Ok(()) => {
                        cb(cur.index, temp, &cur.seg_hashes);
                        cur.checkpointed = cur.seg_hashes.len();
                        self.checkpointed.insert(cur.index);
                    }
                    Err(err) => {
                        tracing::warn!("flush failed: {err}");
                        cur.fail = Some(FileFailReason::WriteError);
                    }
                }
            }
        }
    }

    /// Waits for the file's checkpoints handed to the [`Checkpointer`]; a failed flush
    /// fails the file.
    fn settle(&mut self, cur: &mut Current) {
        if !std::mem::take(&mut cur.checkpoint_pending) {
            return;
        }
        let Some(cp) = &self.checkpointer else { return };
        let (done, failed) = cp.wait(cur.index);
        cur.checkpointed = cur.checkpointed.max(done);
        if cur.checkpointed > 0 {
            self.checkpointed.insert(cur.index);
        }
        if failed {
            cur.fail.get_or_insert(FileFailReason::WriteError);
        }
    }

    fn entry_end(&mut self, t: EntryTrailer) {
        let Some(mut cur) = self.current.take() else {
            return;
        };
        self.settle(&mut cur);
        // A resumed file's trailer covers the segments sent in this unit.
        if cur.fail.is_none() && content_hash(&cur.seg_hashes[cur.resumed..]) != t.content_hash {
            cur.fail = Some(FileFailReason::HashMismatch);
        }
        let target = &self.plan.files[&cur.index];
        if cur.fail.is_none() {
            if let Some(f) = &cur.file {
                set_times(f, target);
            }
        }
        match (cur.fail, cur.temp, cur.file) {
            (None, Some(temp), Some(file)) => self.syncer.push(cur.index, temp, file),
            (Some(FileFailReason::HashMismatch), Some(_), file) if cur.checkpointed > 0 => {
                // Keep the verified start; the sender continues from there.
                drop(file);
                self.outcome.kept.push((cur.index, cur.checkpointed as u64));
                self.outcome.failed.push(FailedFile {
                    index: cur.index,
                    reason: FileFailReason::HashMismatch,
                });
            }
            (fail, temp, file) => {
                drop_temp(file, temp.as_deref());
                self.outcome.failed.push(FailedFile {
                    index: cur.index,
                    reason: fail.unwrap_or(FileFailReason::WriteError),
                });
            }
        }
    }

    /// Flush all verified files, then rename them into place, then flush the folders
    /// (`docs/receiving.md#finalizing-a-unit-batched`).
    fn finish(&mut self) {
        if let Some(mut cur) = self.current.take() {
            self.settle(&mut cur);
            drop_temp(cur.file, cur.temp.as_deref());
        }
        // No checkpoint may land after the unit is reported (it would bring a finished
        // file back as partial).
        if let Some(cp) = self.checkpointer.take() {
            cp.finish();
        }
        let t0 = std::time::Instant::now();
        let synced = self.syncer.finish();
        let t_sync = t0.elapsed();
        let mut dirs = Vec::new();
        // One after another: NTFS serializes changes to a folder anyway.
        for (index, temp, sync) in synced {
            let target = &self.plan.files[&index];
            let placed = sync.and_then(|()| match &target.existing {
                Existing::KeepBoth => place(&temp, &target.path).map(|p| (p, None)),
                Existing::Replace {
                    keep_old_at,
                    trash_old,
                } => replace(&temp, &target.path, keep_old_at.as_deref())
                    .map(|kept| (target.path.clone(), kept.filter(|_| *trash_old))),
            });
            match placed {
                Ok((path, trash)) => {
                    self.outcome.to_trash.extend(trash);
                    if let Some(parent) = path.parent() {
                        if !dirs.iter().any(|d: &PathBuf| d == parent) {
                            dirs.push(parent.to_owned());
                        }
                    }
                    self.outcome.ok.push((index, path));
                }
                Err(err) => {
                    tracing::warn!(path = %target.path.display(), "can't finish the file: {err}");
                    let _ = fs::remove_file(&temp);
                    let reason = if err.kind() == ErrorKind::PermissionDenied {
                        FileFailReason::TargetLocked
                    } else {
                        FileFailReason::WriteError
                    };
                    self.outcome.failed.push(FailedFile { index, reason });
                }
            }
        }
        for d in dirs {
            sync_dir(&d);
        }
        tracing::debug!(
            unit = self.outcome.unit,
            files = self.outcome.ok.len(),
            sync_ms = t_sync.as_millis() as u64,
            place_ms = (t0.elapsed() - t_sync).as_millis() as u64,
            "unit finalized"
        );
    }

    /// The stream broke: files with a checkpoint keep their temp file (resume); the
    /// others are deleted.
    fn abort(&mut self) {
        if let Some(mut cur) = self.current.take() {
            self.settle(&mut cur);
            if cur.checkpointed > 0 {
                drop(cur.file);
            } else {
                drop_temp(cur.file, cur.temp.as_deref());
            }
        }
        if let Some(cp) = self.checkpointer.take() {
            cp.finish();
        }
        for (index, temp, _) in self.syncer.finish() {
            if !self.checkpointed.contains(&index) {
                let _ = fs::remove_file(temp);
            }
        }
    }
}

/// Opens a partly written temp file to continue at `offset`.
fn open_for_resume(temp: &Path, offset: u64) -> std::io::Result<File> {
    let mut f = OpenOptions::new().write(true).open(temp)?;
    if f.metadata()?.len() < offset {
        return Err(std::io::Error::other("shorter than its verified part"));
    }
    f.seek(std::io::SeekFrom::Start(offset))?;
    Ok(f)
}

fn drop_temp(file: Option<File>, temp: Option<&Path>) {
    drop(file);
    if let Some(t) = temp {
        let _ = fs::remove_file(t);
    }
}

/// `.<name>.ldpart` next to the target (`docs/receiving.md#naming-and-hiding`), created
/// exclusively and pre-allocated.
fn create_temp(
    target: &Path,
    job: JobId,
    index: u32,
    size: u64,
    made: &mut HashSet<PathBuf>,
) -> std::io::Result<(PathBuf, File)> {
    let dir = target.parent().ok_or(ErrorKind::InvalidInput)?;
    if !made.contains(dir) {
        fs::create_dir_all(dir)?;
        made.insert(dir.to_owned());
    }
    let name = target
        .file_name()
        .ok_or(ErrorKind::InvalidInput)?
        .to_string_lossy();
    let fallback = dir.join(format!(".ld-{job}-{index}.ldpart"));
    let preferred = format!(".{name}.ldpart");
    let mut candidates = Vec::new();
    if preferred.len() <= 255 {
        candidates.push(dir.join(preferred));
    }
    candidates.push(fallback.clone());
    for (i, path) in candidates.iter().enumerate() {
        let last = i + 1 == candidates.len();
        match OpenOptions::new().write(true).create_new(true).open(path) {
            Ok(f) => {
                preallocate(&f, size)?;
                return Ok((path.clone(), f));
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists && !last => {}
            // Ours (job id and index in the name) left from an earlier attempt.
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                fs::remove_file(&fallback)?;
                let f = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&fallback)?;
                preallocate(&f, size)?;
                return Ok((fallback, f));
            }
            Err(e) => return Err(e),
        }
    }
    unreachable!("the fallback is always tried")
}

/// Reserves the file's size up front, so a full disk shows at the start and big files
/// aren't fragmented. Small files skip it: one write is all they need.
fn preallocate(f: &File, size: u64) -> std::io::Result<()> {
    const MIN: u64 = 1024 * 1024;
    if size >= MIN { f.set_len(size) } else { Ok(()) }
}

/// The modification time a peer sent, if this system can represent it (Windows can't
/// go before 1601, and nobody can go 290 million years ahead: `+`/`-` would panic).
pub(crate) fn mtime_of(unix_ms: i64) -> Option<std::time::SystemTime> {
    let d = Duration::from_millis(unix_ms.unsigned_abs());
    if unix_ms >= 0 {
        UNIX_EPOCH.checked_add(d)
    } else {
        UNIX_EPOCH.checked_sub(d)
    }
}

fn set_times(f: &File, target: &TargetFile) {
    match mtime_of(target.mtime_unix_ms) {
        Some(t) => {
            if let Err(e) = f.set_modified(t) {
                tracing::debug!("can't set the modification time: {e}");
            }
        }
        None => tracing::debug!(
            ms = target.mtime_unix_ms,
            "modification time out of range; left as is"
        ),
    }
    #[cfg(unix)]
    if target.executable {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(m) = f.metadata() {
            let mut p = m.permissions();
            p.set_mode(p.mode() | (p.mode() & 0o444) >> 2);
            let _ = f.set_permissions(p);
        }
    }
}

enum CheckpointMsg {
    /// Flush the file, then record its verified segments.
    Sync {
        index: u32,
        temp: PathBuf,
        segments: Vec<[u8; 32]>,
        file: File,
    },
    /// Answer once everything sent before is done.
    Wait(std::sync::mpsc::Sender<()>),
}

/// Per file: segments checkpointed, and whether a flush failed.
type CheckpointState = Arc<std::sync::Mutex<HashMap<u32, (usize, bool)>>>;

/// A thread that flushes partly written files and records their checkpoints
/// ([`Checkpoint`]), so that `fsync` every segment doesn't stop the stream. Of several
/// waiting checkpoints of a file only the newest is written: it covers the others.
struct Checkpointer {
    tx: std::sync::mpsc::Sender<CheckpointMsg>,
    worker: std::thread::JoinHandle<()>,
    state: CheckpointState,
}

impl Checkpointer {
    fn new(plan: Arc<ReceivePlan>) -> Self {
        let (tx, rx) = std::sync::mpsc::channel::<CheckpointMsg>();
        let state = CheckpointState::default();
        let shared = Arc::clone(&state);
        let worker = std::thread::spawn(move || {
            while let Ok(first) = rx.recv() {
                let mut syncs: Vec<(u32, PathBuf, Vec<[u8; 32]>, File)> = Vec::new();
                let mut waiting = Vec::new();
                for msg in std::iter::once(first).chain(rx.try_iter()) {
                    match msg {
                        CheckpointMsg::Sync {
                            index,
                            temp,
                            segments,
                            file,
                        } => match syncs.iter_mut().find(|s| s.0 == index) {
                            Some(s) => *s = (index, temp, segments, file),
                            None => syncs.push((index, temp, segments, file)),
                        },
                        CheckpointMsg::Wait(reply) => waiting.push(reply),
                    }
                }
                for (index, temp, segments, file) in syncs {
                    let failed = shared
                        .lock()
                        .map_or(true, |s| s.get(&index).is_some_and(|e| e.1));
                    if failed {
                        continue;
                    }
                    let result = file.sync_data();
                    drop(file);
                    let ok = match result {
                        Ok(()) => {
                            if let Some(cb) = &plan.checkpoint {
                                cb(index, &temp, &segments);
                            }
                            true
                        }
                        Err(err) => {
                            tracing::warn!("flush failed: {err}");
                            false
                        }
                    };
                    if let Ok(mut s) = shared.lock() {
                        let e = s.entry(index).or_insert((0, false));
                        if ok {
                            e.0 = e.0.max(segments.len());
                        } else {
                            e.1 = true;
                        }
                    }
                }
                for reply in waiting {
                    let _ = reply.send(());
                }
            }
        });
        Self { tx, worker, state }
    }

    fn push(&self, index: u32, temp: PathBuf, segments: Vec<[u8; 32]>, file: File) {
        let _ = self.tx.send(CheckpointMsg::Sync {
            index,
            temp,
            segments,
            file,
        });
    }

    /// Waits for everything handed over so far; returns the file's checkpointed
    /// segments and whether a flush failed.
    fn wait(&self, index: u32) -> (usize, bool) {
        let (reply, done) = std::sync::mpsc::channel();
        if self.tx.send(CheckpointMsg::Wait(reply)).is_ok() {
            let _ = done.recv();
        }
        self.state
            .lock()
            .map_or((0, true), |s| s.get(&index).copied().unwrap_or((0, false)))
    }

    /// Finishes the checkpoints handed over and stops the thread.
    fn finish(self) {
        drop(self.tx);
        let _ = self.worker.join();
    }
}

type Synced = (u32, PathBuf, std::io::Result<()>);

/// A few threads that flush (`fsync` / `FlushFileBuffers`) and close verified files as
/// they come, so that per-file flushing and closing (slow on Windows, where the
/// virus scanner runs on close) overlap with receiving instead of running one by one
/// at the end of the unit. Files are handed over open, so nothing is opened twice.
struct Syncer {
    tx: Option<std::sync::mpsc::Sender<(u32, PathBuf, File)>>,
    workers: Vec<std::thread::JoinHandle<Vec<Synced>>>,
}

impl Syncer {
    const THREADS: usize = 8;

    fn new() -> Self {
        let (tx, rx) = std::sync::mpsc::channel::<(u32, PathBuf, File)>();
        let rx = Arc::new(std::sync::Mutex::new(rx));
        let workers = (0..Self::THREADS)
            .map(|_| {
                let rx = Arc::clone(&rx);
                std::thread::spawn(move || {
                    let mut done = Vec::new();
                    loop {
                        let next = rx.lock().map_or(None, |r| r.recv().ok());
                        let Some((index, temp, file)) = next else {
                            break;
                        };
                        let r = file.sync_all();
                        drop(file);
                        done.push((index, temp, r));
                    }
                    done
                })
            })
            .collect();
        Self {
            tx: Some(tx),
            workers,
        }
    }

    fn push(&self, index: u32, temp: PathBuf, file: File) {
        if let Some(tx) = &self.tx {
            // The workers only stop after `finish`, so this can't fail.
            let _ = tx.send((index, temp, file));
        }
    }

    /// Waits for all files; returns them in manifest order.
    fn finish(&mut self) -> Vec<Synced> {
        self.tx = None;
        let mut all: Vec<Synced> = self
            .workers
            .drain(..)
            .flat_map(|w| w.join().unwrap_or_default())
            .collect();
        all.sort_by_key(|(i, _, _)| *i);
        all
    }
}

/// Moves `temp` to `target`, or to `name (n).ext` if `target` exists; an existing file
/// is never replaced. A hard link is the atomic "rename unless it exists" every desktop
/// file system offers (and much cheaper on Windows than reserving the name first);
/// file systems without hard links (FAT, exFAT, some network drives) use [`place_reserved`].
fn place(temp: &Path, target: &Path) -> std::io::Result<PathBuf> {
    for n in 0..10_000u32 {
        let candidate = if n == 0 {
            target.to_owned()
        } else {
            numbered(target, n)
        };
        match fs::hard_link(temp, &candidate) {
            Ok(()) => {
                let _ = fs::remove_file(temp);
                return Ok(candidate);
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            // A folder of that name, on some systems.
            Err(_) if candidate.exists() => {}
            Err(_) => return place_reserved(temp, target),
        }
    }
    Err(ErrorKind::AlreadyExists.into())
}

/// Puts `temp` at `target`, replacing what is there. If `keep_old_at` is given and a
/// file is at `target`, it gets that second name first (hard link, or a copy on file
/// systems without links), so a crash at any point leaves the old version, the new one
/// or both, never neither. Returns where the old version was kept, if anything was
/// there. A target held open by another program (Windows) is retried for ~5 s.
fn replace(
    temp: &Path,
    target: &Path,
    keep_old_at: Option<&Path>,
) -> std::io::Result<Option<PathBuf>> {
    let mut kept = None;
    if let (Some(keep), Ok(meta)) = (keep_old_at, fs::symlink_metadata(target)) {
        if meta.is_file() {
            if let Some(dir) = keep.parent() {
                fs::create_dir_all(dir)?;
            }
            match fs::hard_link(target, keep) {
                Ok(()) => {}
                // Kept already by an earlier attempt of the same job.
                Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                Err(_) => {
                    fs::copy(target, keep)?;
                }
            }
            kept = Some(keep.to_owned());
        }
    }
    let mut tries = 0;
    loop {
        match fs::rename(temp, target) {
            Ok(()) => return Ok(kept),
            Err(e) if e.kind() == ErrorKind::PermissionDenied && tries < 25 => {
                tries += 1;
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            Err(e) => return Err(e),
        }
    }
}

/// Like [`place`], reserving the name with an exclusive create, then renaming over it.
fn place_reserved(temp: &Path, target: &Path) -> std::io::Result<PathBuf> {
    for n in 0..10_000u32 {
        let candidate = if n == 0 {
            target.to_owned()
        } else {
            numbered(target, n)
        };
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
        {
            Ok(placeholder) => {
                drop(placeholder);
                if let Err(e) = fs::rename(temp, &candidate) {
                    let _ = fs::remove_file(&candidate);
                    return Err(e);
                }
                return Ok(candidate);
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            // A folder of that name, on Windows.
            Err(e) if e.kind() == ErrorKind::PermissionDenied && candidate.is_dir() => {}
            Err(e) => return Err(e),
        }
    }
    Err(ErrorKind::AlreadyExists.into())
}

/// `photo.jpg` → `photo (2).jpg`; `.bashrc` → `.bashrc (2)`; `archive` → `archive (2)`.
pub(crate) fn numbered(path: &Path, n: u32) -> PathBuf {
    let name = path
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_default();
    let new = match name.rfind('.') {
        Some(dot) if dot > 0 => format!("{} ({n}){}", &name[..dot], &name[dot..]),
        _ => format!("{name} ({n})"),
    };
    path.with_file_name(new)
}

#[cfg(unix)]
fn sync_dir(dir: &Path) {
    if let Ok(d) = File::open(dir) {
        let _ = d.sync_all();
    }
}

#[cfg(not(unix))]
fn sync_dir(_dir: &Path) {
    // NTFS journals the rename; there is no directory handle to flush.
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn any_modification_time_is_safe() {
        // Peers choose the time; extremes must not panic (Windows starts at 1601).
        for ms in [
            i64::MIN,
            i64::MIN + 1,
            -11_644_473_600_001,
            -1,
            0,
            1,
            i64::MAX,
        ] {
            let _ = mtime_of(ms);
        }
        assert_eq!(mtime_of(0), Some(UNIX_EPOCH));
        assert_eq!(
            mtime_of(1_700_000_000_000),
            Some(UNIX_EPOCH + Duration::from_secs(1_700_000_000))
        );
        let dir = std::env::temp_dir().join(format!("ld-mtime-{}", JobId::random()));
        fs::create_dir_all(&dir).unwrap();
        let f = File::create(dir.join("f")).unwrap();
        for ms in [i64::MIN, i64::MAX] {
            set_times(
                &f,
                &TargetFile {
                    path: dir.join("f"),
                    size: 0,
                    mtime_unix_ms: ms,
                    executable: false,
                    existing: Existing::KeepBoth,
                },
            );
        }
        drop(f);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn numbered_names() {
        let p = Path::new("dir");
        assert_eq!(numbered(&p.join("a.jpg"), 1), p.join("a (1).jpg"));
        assert_eq!(numbered(&p.join("a.tar.gz"), 2), p.join("a.tar (2).gz"));
        assert_eq!(numbered(&p.join(".bashrc"), 1), p.join(".bashrc (1)"));
        assert_eq!(numbered(&p.join("README"), 3), p.join("README (3)"));
    }
}

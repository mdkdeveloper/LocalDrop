//! Jobs over a session (M3a): one task per connected device runs both pair queues
//! (`docs/transfers.md#pair-queues`).
//!
//! **Outgoing**: jobs are offered in queue order, one offer at a time; accepted jobs are
//! split into units. One unit is sent at a time, but the next one starts as soon as the
//! previous one is written out, while the receiver still finalizes it, so the link
//! doesn't go quiet between units ([`UNITS_IN_FLIGHT`]). A job the receiver holds
//! (`JobPending`) is skipped until it answers. Files whose segment hash failed are sent
//! again as a new unit at the end of the job, up to [`MAX_ATTEMPTS`] times.
//!
//! **Incoming**: an offer is checked, the accept policy applied, the destination chosen
//! and `JobAccept` sent with the files already received (so a job offered again after a
//! disconnect continues where it stopped). Every unit stream is written by the engine
//! and answered with `UnitDone`; once every file has an outcome the receiver sends
//! `JobDone`.
//!
//! The receiver's per-file state ([`ReceiverState`]) is kept in the store, so a job
//! continues after a disconnect or a restart of either side: finished files are skipped
//! and a partly written file continues at its first unverified segment
//! (`JobAccept::resume`). A segment whose hash fails is sent again on its own
//! (`SegmentFailed`). Before data moves, and after every unit, the receiver checks the
//! free space and pauses the job (`JobPending{LowSpace}`) before the disk is full.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use localdrop_core::{AcceptPolicy, AcceptSettings, DeviceId, Error, JobId, Result};
use localdrop_engine::{
    Checkpoint, Existing, Limits, MAX_ATTEMPTS, ReceivePlan, Resumable, SourceFile, TargetFile,
    Unit, UnitOutcome, plan_units, read_unit_header, receive_unit, resume_unit, send_unit,
};
use localdrop_protocol::{
    ConflictMode, ControlMessage, Destination, EntryKind, FailedFile, FileFailReason,
    MAX_MANIFEST_ENTRIES, ManifestEntry, PendingReason, RejectReason, ResumePoint, SkipReason,
    UnitHeader, check_path_len, manifest_chunks, sanitize_file_name,
};
use localdrop_store::{
    Direction, Job, JobEntry, JobState, PartialFile, ReceiverState, SourceStorage,
};
use localdrop_transport::{RecvStream, Session, code};
use tokio::sync::{mpsc, oneshot};
use tokio::task::AbortHandle;

use crate::api::JobAction;
use crate::network::Shared;
use crate::{NodeEvent, drop_cache, now_unix};

/// How often receivers report progress (`Progress`, ~4 per second).
const PROGRESS_EVERY: Duration = Duration::from_millis(250);
/// Units sent but not yet acknowledged with `UnitDone`, at most: one being sent and one
/// the receiver is flushing and renaming into place.
const UNITS_IN_FLIGHT: usize = 2;
/// The receiver keeps at least max(1 GiB, 2 % of the volume) free
/// (`docs/transfers.md#disk-and-file-system-checks-before-any-data-is-sent`).
const SPACE_MARGIN_MIN: u64 = 1024 * 1024 * 1024;
/// How often a job paused for low space checks again.
pub(crate) const LOW_SPACE_RECHECK: Duration = Duration::from_secs(30);
/// Conflicts per `ConflictReport` (each is ~20 bytes; well inside a frame).
const CONFLICTS_PER_REPORT: usize = 10_000;
/// How long an incoming request waits for the user (`ACCEPT_TIMEOUT`).
pub(crate) const ACCEPT_TIMEOUT: Duration = Duration::from_secs(10 * 60);

/// A request to the task serving one device.
#[derive(Debug)]
pub(crate) enum LinkCmd {
    /// The outgoing queue changed: look for work.
    Kick,
    /// The user acted on a job of this device.
    Action(JobId, JobAction),
    /// The user answered an incoming request.
    Answer(JobId, bool),
    /// The user answered a conflict dialog; `None` cancels the job.
    Conflict(JobId, Option<ConflictMode>),
}

/// Where incoming files go and whether to ask first.
#[derive(Debug, Clone)]
pub(crate) struct ReceiveConfig {
    pub inbox_dir: PathBuf,
    pub deferred_inbox_dir: Option<PathBuf>,
    pub job_subfolder: bool,
    pub accept: AcceptSettings,
    /// Per-device folders (`Settings::device_folders`).
    pub per_device: HashMap<DeviceId, crate::settings::DeviceFolders>,
}

impl ReceiveConfig {
    /// The folder a job from `peer` lands in: the device's own folder for its offline
    /// queue, else the app's, else the inbox; the device's own inbox, else the app's.
    pub fn base_dir(&self, peer: &DeviceId, deferred: bool) -> PathBuf {
        let dev = self.per_device.get(peer);
        let inbox = dev
            .and_then(|d| d.inbox_dir.clone())
            .unwrap_or_else(|| self.inbox_dir.clone());
        if !deferred {
            return inbox;
        }
        dev.and_then(|d| d.deferred_inbox_dir.clone())
            .or_else(|| self.deferred_inbox_dir.clone())
            .unwrap_or(inbox)
    }
}

fn file_entries(job: &Job) -> impl Iterator<Item = &ManifestEntry> {
    job.entries
        .iter()
        .map(|e| &e.manifest)
        .filter(|m| m.kind == EntryKind::File)
}

/// Files that need no more data: received, failed for good, or given up by the sender.
fn settled(st: &ReceiverState) -> HashSet<u32> {
    st.done
        .keys()
        .chain(st.failed.keys())
        .chain(st.skipped.keys())
        .chain(st.kept.iter())
        .copied()
        .collect()
}

fn all_settled(st: &ReceiverState, job: &Job) -> bool {
    let settled = settled(st);
    file_entries(job).all(|e| settled.contains(&e.index))
}

fn partial_bytes(st: &ReceiverState, seg_len: u64) -> u64 {
    st.partial
        .values()
        .map(|p| p.segments.len() as u64 * seg_len)
        .sum()
}

/// Bytes on disk for the job: finished files plus verified parts.
fn received_bytes(st: &ReceiverState, job: &Job, seg_len: u64) -> u64 {
    let done: u64 = file_entries(job)
        .filter(|e| st.done.contains_key(&e.index) || st.kept.contains(&e.index))
        .map(|e| e.size)
        .sum();
    done + partial_bytes(st, seg_len)
}

/// Bytes still to be written.
fn remaining_bytes(st: &ReceiverState, job: &Job, seg_len: u64) -> u64 {
    let settled = settled(st);
    let open: u64 = file_entries(job)
        .filter(|e| !settled.contains(&e.index))
        .map(|e| e.size)
        .sum();
    open.saturating_sub(partial_bytes(st, seg_len))
}

fn with_errors(st: &ReceiverState) -> bool {
    !st.failed.is_empty() || !st.skipped.is_empty()
}

/// Deletes temp files, retrying for a while: a receive task that was just stopped may
/// still hold one open (Windows can't delete open files).
fn delete_later(temps: Vec<PathBuf>) {
    if temps.is_empty() {
        return;
    }
    tokio::task::spawn_blocking(move || {
        for t in temps {
            for _ in 0..20 {
                match std::fs::remove_file(&t) {
                    Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                        std::thread::sleep(Duration::from_millis(250));
                    }
                    _ => break,
                }
            }
        }
    });
}

impl Shared {
    /// Starts the task that serves `s` (replacing the one of an older session).
    pub(crate) fn start_link(self: &Arc<Self>, s: Arc<Session>) {
        let Some(control) = s.take_incoming() else {
            return;
        };
        let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();
        let peer = s.peer().device_id;
        self.links
            .lock()
            .expect("poisoned")
            .insert(peer, (s.stable_id(), cmd_tx));
        let link = Link::new(Arc::clone(self), s);
        tokio::spawn(link.run(control, cmd_rx));
    }

    /// Passes a command to the task serving `peer`, if it is connected.
    pub(crate) fn link_cmd(&self, peer: &DeviceId, cmd: LinkCmd) {
        if let Some((_, tx)) = self.links.lock().expect("poisoned").get(peer) {
            let _ = tx.send(cmd);
        }
    }

    /// Reads, changes and saves an incoming job's receiver state.
    pub(crate) fn update_recv<R>(
        &self,
        id: &JobId,
        f: impl FnOnce(&mut ReceiverState) -> R,
    ) -> Option<R> {
        let _guard = self.recv_lock.lock().expect("poisoned");
        let mut st = self.store.receiver_state(id).ok().flatten()?;
        let r = f(&mut st);
        if let Err(e) = self.store.put_receiver_state(id, &st) {
            tracing::warn!(%id, "can't save the receiver state: {e}");
        }
        Some(r)
    }

    /// Once per node, at start: jobs that were running wait for their device again, and
    /// temp files of jobs that ended or no longer exist are deleted
    /// (`docs/receiving.md#resume-cancel-crash-recovery`).
    pub(crate) fn recover(&self) {
        if self.recovered.swap(true, Ordering::SeqCst) {
            return;
        }
        for j in self.store.jobs().unwrap_or_default() {
            let reset = match j.state {
                JobState::InProgress | JobState::LowSpace => true,
                JobState::AwaitingAccept => j.direction == Direction::Outgoing,
                _ => false,
            };
            if reset {
                let _ = self.store.set_state(&j.id, JobState::Waiting);
            }
        }
        // Old versions a crash left on their way to the trash, and retention.
        let shares = self.settings.lock().expect("poisoned").shares.clone();
        for s in &shares.shares {
            let pending = s
                .root
                .join(localdrop_fs::INTERNAL_DIR)
                .join("trash-pending");
            if let Ok(jobs) = std::fs::read_dir(&pending) {
                for j in jobs.flatten() {
                    let _ = localdrop_fs::delete_in_share(
                        &s.root,
                        &j.path(),
                        localdrop_protocol::DeleteMode::Trash,
                    );
                }
            }
            localdrop_fs::backups::apply_retention(&s.root, shares.retention_of(s));
        }
        for (id, mut st) in self.store.receiver_states().unwrap_or_default() {
            let job = self.store.job(&id).ok().flatten();
            if job.as_ref().is_some_and(|j| j.state.is_active()) {
                continue;
            }
            for p in std::mem::take(&mut st.partial).into_values() {
                tracing::info!(temp = %p.temp.display(), "deleting the part of a job that ended");
                let _ = std::fs::remove_file(&p.temp);
            }
            let completed = job.is_some_and(|j| {
                matches!(j.state, JobState::Completed | JobState::CompletedWithErrors)
            });
            let _ = if completed {
                self.store.put_receiver_state(&id, &st)
            } else {
                self.store.remove_receiver_state(&id)
            };
        }
    }

    /// *Retry failed*: forgets the failures, reads the current size and time of those
    /// files (a changed file is sent as it is now) and puts the job back in the queue.
    /// Offered again, the receiver gives the failed files another chance and skips the
    /// ones it has.
    pub(crate) fn prepare_retry(&self, job: &Job) -> localdrop_core::Result<()> {
        let st = self.store.receiver_state(&job.id)?.unwrap_or_default();
        let retry: HashSet<u32> = st.failed.keys().chain(st.skipped.keys()).copied().collect();
        self.update_recv(&job.id, |st| {
            st.failed.clear();
            st.skipped.clear();
            st.attempts.clear();
        });
        self.store.update_job(&job.id, &mut |j| {
            for e in &mut j.entries {
                if !retry.contains(&e.manifest.index) {
                    continue;
                }
                if let Some(meta) = e
                    .local_path
                    .as_ref()
                    .and_then(|p| std::fs::metadata(p).ok())
                {
                    e.manifest.size = meta.len();
                    e.manifest.mtime_unix_ms = localdrop_engine::send::file_mtime_ms(&meta);
                }
            }
            j.total_bytes = j.entries.iter().map(|e| e.manifest.size).sum();
        })
    }

    /// Puts a new outgoing job at the end of its pair queue, reports it and wakes the
    /// task serving the device.
    pub(crate) fn insert_outgoing(
        &self,
        id: JobId,
        target: DeviceId,
        scanned: crate::manifest::Scanned,
        destination: Destination,
        deferred: bool,
        storage: SourceStorage,
    ) -> Result<JobId> {
        self.store.insert_job(Job {
            id,
            peer: target,
            direction: Direction::Outgoing,
            name: scanned.name,
            destination,
            deferred,
            entries: scanned.entries,
            storage,
            total_bytes: scanned.total_bytes,
            bytes_done: 0,
            position: 0,
            created_unix: now_unix(),
            expires_unix: None,
            state: JobState::Waiting,
        })?;
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        tracing::info!(%id, %target, files = job.entries.len(), "job queued");
        self.emit(NodeEvent::JobAdded {
            job: self.job_view(&job),
        });
        self.link_cmd(&target, LinkCmd::Kick);
        Ok(id)
    }

    fn set_job_state(&self, id: &JobId, state: JobState) {
        let changed = self
            .store
            .job(id)
            .ok()
            .flatten()
            .is_some_and(|j| j.state != state);
        if changed && self.store.set_state(id, state).is_ok() {
            self.emit(NodeEvent::JobStateChanged { id: *id, state });
        }
    }
}

enum Internal {
    Sent {
        job: JobId,
        unit: u32,
        result: Result<Vec<(u32, SkipReason)>>,
    },
    Received {
        job: Option<JobId>,
        result: Result<UnitOutcome>,
    },
}

struct OutJob {
    manifest: Vec<ManifestEntry>,
    units: VecDeque<Unit>,
    next_unit: u32,
    attempts: HashMap<u32, u8>,
    skipped: HashMap<u32, SkipReason>,
    failed: HashMap<u32, FileFailReason>,
    /// `SegmentFailed`: where a file is sent again from.
    resume_at: HashMap<u32, u64>,
    sent: Arc<AtomicU64>,
}

struct InFlight {
    job: JobId,
    unit: u32,
    cancel: Option<oneshot::Sender<()>>,
    acked: bool,
    finished: bool,
}

struct Offer {
    name: String,
    destination: Destination,
    total_files: u32,
    total_bytes: u64,
    deferred: bool,
    entries: Vec<ManifestEntry>,
}

/// A receive task: which job it turned out to be, and how to stop it.
struct Receiving {
    job: Arc<OnceLock<JobId>>,
    abort: AbortHandle,
}

struct Speed {
    bytes: u64,
    at: Instant,
    bps: u64,
}

struct Link {
    shared: Arc<Shared>,
    s: Arc<Session>,
    peer: DeviceId,
    limits: Limits,
    internal_tx: mpsc::UnboundedSender<Internal>,
    internal_rx: Option<mpsc::UnboundedReceiver<Internal>>,
    // Outgoing.
    offered: Option<JobId>,
    held: HashSet<JobId>,
    out: HashMap<JobId, OutJob>,
    /// Oldest first; an entry leaves once it is both sent and acknowledged.
    in_flight: Vec<InFlight>,
    // Incoming.
    offers: HashMap<JobId, Offer>,
    plans: Arc<Mutex<HashMap<JobId, Arc<ReceivePlan>>>>,
    receiving: Vec<Receiving>,
    reported: HashMap<JobId, u64>,
    speeds: HashMap<JobId, Speed>,
    /// Incoming jobs paused for low space, and when they were last checked.
    low_space: HashMap<JobId, Instant>,
    /// Incoming jobs waiting for the user, since when (`ACCEPT_TIMEOUT`).
    asked: HashMap<JobId, Instant>,
    /// Owner: uploads waiting for a conflict decision, with the allowed modes.
    conflict_asks: HashMap<JobId, Vec<ConflictMode>>,
    /// Sender: conflict reports being received (count, allowed, removals).
    conflict_reports: HashMap<JobId, (u32, Vec<ConflictMode>, u32, Vec<String>)>,
}

impl Link {
    fn new(shared: Arc<Shared>, s: Arc<Session>) -> Self {
        let (internal_tx, internal_rx) = mpsc::unbounded_channel();
        Self {
            peer: s.peer().device_id,
            limits: shared.limits,
            shared,
            s,
            internal_tx,
            internal_rx: Some(internal_rx),
            offered: None,
            held: HashSet::new(),
            out: HashMap::new(),
            in_flight: Vec::new(),
            offers: HashMap::new(),
            plans: Arc::default(),
            receiving: Vec::new(),
            reported: HashMap::new(),
            speeds: HashMap::new(),
            low_space: HashMap::new(),
            asked: HashMap::new(),
            conflict_asks: HashMap::new(),
            conflict_reports: HashMap::new(),
        }
    }

    async fn run(
        mut self,
        mut control: mpsc::UnboundedReceiver<ControlMessage>,
        mut cmds: mpsc::UnboundedReceiver<LinkCmd>,
    ) {
        let mut internal = self.internal_rx.take().expect("set in new");
        let mut tick = tokio::time::interval(PROGRESS_EVERY);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        self.pump().await;
        loop {
            let s = Arc::clone(&self.s);
            tokio::select! {
                m = control.recv() => match m {
                    Some(m) => {
                        if let Err(e) = self.on_control(m).await {
                            tracing::warn!(peer = %self.peer, "protocol error: {e}");
                            self.s.close(code::PROTOCOL, "protocol violation");
                            break;
                        }
                    }
                    None => break,
                },
                c = cmds.recv() => match c {
                    Some(c) => self.on_cmd(c).await,
                    None => break,
                },
                Some(i) = internal.recv() => self.on_internal(i).await,
                st = s.accept_uni() => match st {
                    Ok(st) => self.on_stream(st),
                    Err(_) => break,
                },
                rq = s.accept_bi() => match rq {
                    Ok((send, recv)) => {
                        tokio::spawn(Arc::clone(&self.shared).serve_request(self.peer, send, recv));
                    }
                    Err(_) => break,
                },
                _ = tick.tick() => self.report_progress().await,
            }
        }
        self.on_exit();
    }

    async fn send(&self, m: ControlMessage) {
        if let Err(e) = self.s.send(&m).await {
            tracing::debug!(peer = %self.peer, "control send failed: {e}");
        }
    }

    fn job(&self, id: &JobId) -> Option<Job> {
        self.shared
            .store
            .job(id)
            .ok()
            .flatten()
            .filter(|j| j.peer == self.peer)
    }

    // -- Outgoing ------------------------------------------------------------------------

    /// Offers the next job or starts the next unit, in queue order.
    async fn pump(&mut self) {
        // Headers only: the manifest is loaded for the job that needs it.
        let Ok(queue) = self
            .shared
            .store
            .queue_headers(&self.peer, Direction::Outgoing)
        else {
            return;
        };
        for head in queue {
            if matches!(head.state, JobState::Paused | JobState::SourceChanged)
                || self.held.contains(&head.id)
            {
                continue;
            }
            if let Some(o) = self.out.get(&head.id) {
                if self.can_start_unit() && !o.units.is_empty() {
                    if let Some(job) = self.job(&head.id) {
                        self.start_unit(&job);
                    }
                }
                continue;
            }
            if self.offered.is_some() {
                continue;
            }
            if let Some(job) = self.job(&head.id) {
                // Send ahead: expired, or its files changed since it was queued.
                if self.shared.ready_to_offer(&job) {
                    self.offer(&job).await;
                }
            }
        }
    }

    async fn offer(&mut self, job: &Job) {
        self.offered = Some(job.id);
        let manifest: Vec<_> = job.entries.iter().map(|e| e.manifest.clone()).collect();
        tracing::info!(id = %job.id, peer = %self.peer, files = manifest.len(), "offering job");
        self.send(ControlMessage::JobOffer {
            job_id: job.id,
            name: job.name.clone(),
            destination: job.destination.clone(),
            total_files: manifest.len() as u32,
            total_bytes: job.total_bytes,
            deferred: job.deferred,
        })
        .await;
        for chunk in manifest_chunks(job.id, manifest) {
            self.send(chunk).await;
        }
    }

    /// Nothing is being sent now and there is room for another unacknowledged unit.
    fn can_start_unit(&self) -> bool {
        self.in_flight.len() < UNITS_IN_FLIGHT && self.in_flight.iter().all(|f| f.finished)
    }

    /// Cancels the units in flight that `which` picks.
    fn cancel_units(&mut self, which: impl Fn(&InFlight) -> bool) {
        self.in_flight.retain_mut(|f| {
            if !which(f) {
                return true;
            }
            if let Some(c) = f.cancel.take() {
                let _ = c.send(());
            }
            false
        });
    }

    fn start_unit(&mut self, job: &Job) {
        let Some(o) = self.out.get_mut(&job.id) else {
            return;
        };
        let Some(unit) = o.units.pop_front() else {
            return;
        };
        let files: Vec<SourceFile> = unit
            .files
            .iter()
            .filter_map(|i| {
                let e = job.entries.get(*i as usize)?;
                Some(SourceFile {
                    index: *i,
                    path: e.local_path.clone()?,
                    size: e.manifest.size,
                    mtime_unix_ms: e.manifest.mtime_unix_ms,
                })
            })
            .collect();
        let header = UnitHeader {
            job_id: job.id,
            unit: unit.number,
            kind: unit.kind,
            first_segment: unit.first_segment,
        };
        let (cancel_tx, cancel_rx) = oneshot::channel::<()>();
        self.in_flight.push(InFlight {
            job: job.id,
            unit: unit.number,
            cancel: Some(cancel_tx),
            acked: false,
            finished: false,
        });
        if job.state != JobState::InProgress {
            self.shared.set_job_state(&job.id, JobState::InProgress);
        }
        tracing::debug!(id = %job.id, unit = unit.number, files = files.len(), "sending unit");
        let (s, limits, sent, tx) = (
            Arc::clone(&self.s),
            self.limits,
            Arc::clone(&o.sent),
            self.internal_tx.clone(),
        );
        let (job_id, number) = (job.id, unit.number);
        tokio::spawn(async move {
            let result = async {
                let mut stream = s.open_uni().await?;
                tokio::select! {
                    r = send_unit(&mut stream, header, files, limits, &sent) => {
                        let skipped = r?;
                        stream
                            .finish()
                            .map_err(|e| Error::Transport(e.to_string()))?;
                        Ok(skipped)
                    }
                    _ = cancel_rx => {
                        let _ = stream.reset(code::BYE);
                        Err(Error::InvalidState)
                    }
                }
            }
            .await;
            let _ = tx.send(Internal::Sent {
                job: job_id,
                unit: number,
                result,
            });
        });
    }

    /// Plans the job's units from what the receiver still needs. A job accepted again
    /// (after low space, or offered again) keeps its attempts and failures.
    fn accepted(&mut self, id: JobId, skip: &[u32], resume: Option<ResumePoint>) {
        let Some(job) = self.job(&id) else { return };
        let manifest: Vec<_> = job.entries.iter().map(|e| e.manifest.clone()).collect();
        let mut skip: HashSet<u32> = skip.iter().copied().collect();
        let mut units = Vec::new();
        if let Some(r) = resume.filter(|r| (r.file_index as usize) < manifest.len()) {
            skip.insert(r.file_index);
            units.push(resume_unit(r.file_index, r.segment, 0));
        }
        let first = units.len() as u32;
        units.extend(plan_units(&manifest, &skip, &self.limits, first));
        tracing::info!(%id, units = units.len(), skipped = skip.len(), ?resume, "job accepted");
        if matches!(self.shared.store.receiver_state(&id), Ok(None)) {
            let _ = self
                .shared
                .store
                .put_receiver_state(&id, &ReceiverState::default());
        }
        // Files the receiver doesn't need (identical, kept) are settled here too.
        let resumed = resume.map(|r| r.file_index);
        let not_sent: Vec<u32> = skip
            .iter()
            .copied()
            .filter(|i| Some(*i) != resumed)
            .collect();
        self.shared.update_recv(&id, |st| {
            // The job has started: its destination and expiry are fixed now.
            st.accepted = true;
            for i in not_sent {
                if !st.done.contains_key(&i)
                    && !st.failed.contains_key(&i)
                    && !st.skipped.contains_key(&i)
                {
                    st.kept.insert(i);
                }
            }
        });
        let o = self.out.entry(id).or_insert_with(|| OutJob {
            manifest,
            units: VecDeque::new(),
            next_unit: 0,
            attempts: HashMap::new(),
            skipped: HashMap::new(),
            failed: HashMap::new(),
            resume_at: HashMap::new(),
            sent: Arc::new(AtomicU64::new(0)),
        });
        o.next_unit = units.len() as u32;
        o.units = units.into();
        if job.state != JobState::Paused {
            self.shared.set_job_state(&id, JobState::InProgress);
        }
    }

    fn unit_done(&mut self, id: JobId, unit: u32, ok: &[u32], failed: &[FailedFile]) {
        if let Some(f) = self
            .in_flight
            .iter_mut()
            .find(|f| f.job == id && f.unit == unit)
        {
            f.acked = true;
        }
        self.in_flight.retain(|f| !(f.acked && f.finished));
        let limits = self.limits;
        let Some(o) = self.out.get_mut(&id) else {
            return;
        };
        let ok_paths: Vec<(u32, PathBuf)> = ok
            .iter()
            .filter_map(|i| Some((*i, PathBuf::from(&o.manifest.get(*i as usize)?.path))))
            .collect();
        let mut again = HashSet::new();
        for f in failed {
            let n = o.attempts.entry(f.index).or_insert(1);
            if f.reason == FileFailReason::HashMismatch && *n < MAX_ATTEMPTS {
                *n += 1;
                again.insert(f.index);
            } else {
                o.failed.insert(f.index, f.reason);
            }
        }
        // Files with a kept verified start continue there; the rest start over.
        let mut whole = HashSet::new();
        for i in again {
            match o.resume_at.remove(&i) {
                Some(segment) => {
                    o.units.push_back(resume_unit(i, segment, o.next_unit));
                    o.next_unit += 1;
                }
                None => {
                    whole.insert(i);
                }
            }
        }
        let again = whole;
        if !again.is_empty() {
            let skip: HashSet<u32> = o
                .manifest
                .iter()
                .map(|e| e.index)
                .filter(|i| !again.contains(i))
                .collect();
            let units = plan_units(&o.manifest, &skip, &limits, o.next_unit);
            o.next_unit += units.len() as u32;
            o.units.extend(units);
        }
        // The sender's own record of each file, for the details screen and history.
        let failed_for_good: Vec<(u32, FileFailReason)> =
            o.failed.iter().map(|(i, r)| (*i, *r)).collect();
        self.shared.update_recv(&id, |st| {
            st.done.extend(ok_paths);
            st.failed.extend(failed_for_good);
        });
    }

    fn sent(
        &mut self,
        id: JobId,
        unit: u32,
        result: Result<Vec<(u32, SkipReason)>>,
    ) -> Vec<(u32, SkipReason)> {
        let Some(pos) = self
            .in_flight
            .iter()
            .position(|f| f.job == id && f.unit == unit)
        else {
            return Vec::new(); // cancelled meanwhile
        };
        match result {
            Ok(skipped) => {
                let f = &mut self.in_flight[pos];
                f.finished = true;
                f.cancel = None;
                if f.acked {
                    self.in_flight.remove(pos);
                }
                if let Some(o) = self.out.get_mut(&id) {
                    o.skipped.extend(skipped.iter().copied());
                }
                self.shared
                    .update_recv(&id, |st| st.skipped.extend(skipped.iter().copied()));
                skipped
            }
            Err(e) => {
                tracing::warn!(%id, unit, "sending failed: {e}");
                self.in_flight.remove(pos);
                Vec::new()
            }
        }
    }

    // -- Incoming ------------------------------------------------------------------------

    async fn offer_complete(&mut self, id: JobId) {
        let Some(offer) = self.offers.remove(&id) else {
            return;
        };
        if let Err(why) = validate(&offer) {
            tracing::warn!(%id, peer = %self.peer, "rejecting a malformed offer: {why}");
            self.send(ControlMessage::JobReject {
                job_id: id,
                reason: RejectReason::Other,
            })
            .await;
            return;
        }
        if let Destination::Share { .. } = &offer.destination {
            // Checked before anything is stored: may this device upload there at all?
            let shares = self
                .shared
                .settings
                .lock()
                .expect("poisoned")
                .shares
                .clone();
            if let Err(e) = crate::uploads::upload_target(&shares, &self.peer, &offer.destination) {
                tracing::info!(%id, peer = %self.peer, "upload refused: {e}");
                self.send(ControlMessage::JobReject {
                    job_id: id,
                    reason: RejectReason::Denied,
                })
                .await;
                return;
            }
        }
        let existing = self.shared.store.job(&id).ok().flatten();
        match existing {
            Some(j) if j.peer != self.peer || j.direction != Direction::Incoming => {
                self.send(ControlMessage::JobReject {
                    job_id: id,
                    reason: RejectReason::Other,
                })
                .await;
            }
            Some(j) => match j.state {
                JobState::Cancelled | JobState::Failed | JobState::Expired => {
                    self.send(ControlMessage::JobCancel { job_id: id }).await;
                }
                JobState::Rejected => {
                    self.send(ControlMessage::JobReject {
                        job_id: id,
                        reason: RejectReason::Declined,
                    })
                    .await;
                }
                JobState::AwaitingAccept => {
                    self.asked.entry(id).or_insert_with(Instant::now);
                    self.send(ControlMessage::JobPending {
                        job_id: id,
                        reason: PendingReason::AwaitingAccept,
                    })
                    .await;
                }
                _ => {
                    self.refresh_manifest(&j, &offer);
                    // A finished job with errors offered again is *Retry failed* on
                    // the sender: the failed and skipped files get another chance.
                    if j.state == JobState::CompletedWithErrors {
                        self.shared.update_recv(&id, |st| {
                            st.failed.clear();
                            st.skipped.clear();
                            st.attempts.clear();
                        });
                        self.shared.set_job_state(&id, JobState::Waiting);
                    }
                    let st = self.shared.store.receiver_state(&id).ok().flatten();
                    if st.is_none() {
                        let _ = self
                            .shared
                            .store
                            .put_receiver_state(&id, &ReceiverState::default());
                    }
                    let accepted = st.is_some_and(|s| s.accepted);
                    // Send ahead: the sender may change the destination until the job
                    // is accepted (checked against our shares above).
                    if !accepted && j.destination != offer.destination {
                        let _ = self.shared.store.update_job(&id, &mut |x| {
                            x.destination = offer.destination.clone();
                        });
                    }
                    if accepted {
                        self.accept(id).await;
                    } else {
                        self.apply_policy(&j, &offer).await;
                    }
                }
            },
            None => {
                let job = Job {
                    id,
                    peer: self.peer,
                    direction: Direction::Incoming,
                    name: offer.name.clone(),
                    destination: offer.destination.clone(),
                    deferred: offer.deferred,
                    entries: offer
                        .entries
                        .iter()
                        .map(|m| JobEntry {
                            manifest: m.clone(),
                            local_path: None,
                        })
                        .collect(),
                    storage: SourceStorage::Reference,
                    total_bytes: offer.total_bytes,
                    bytes_done: 0,
                    position: 0,
                    created_unix: now_unix(),
                    expires_unix: None,
                    state: JobState::Waiting,
                };
                if let Err(e) = self.shared.store.insert_job(job) {
                    tracing::warn!(%id, "can't store the incoming job: {e}");
                    return;
                }
                // A download this device asked for has its state (folder, accepted)
                // already; anything else starts fresh.
                let requested = self
                    .shared
                    .store
                    .receiver_state(&id)
                    .ok()
                    .flatten()
                    .is_some_and(|st| st.accepted);
                if !requested {
                    let _ = self
                        .shared
                        .store
                        .put_receiver_state(&id, &ReceiverState::default());
                }
                let Some(job) = self.job(&id) else { return };
                self.shared.emit(NodeEvent::JobAdded {
                    job: self.shared.job_view(&job),
                });
                if requested {
                    self.accept(id).await;
                } else {
                    self.apply_policy(&job, &offer).await;
                }
            }
        }
    }

    /// A job offered again may carry new sizes and times for files not received yet
    /// (the sender re-reads them for *Retry failed*). Paths and kinds must not change.
    fn refresh_manifest(&self, job: &Job, offer: &Offer) {
        let same_shape = offer.entries.len() == job.entries.len()
            && offer
                .entries
                .iter()
                .zip(&job.entries)
                .all(|(o, e)| o.path == e.manifest.path && o.kind == e.manifest.kind);
        if !same_shape {
            tracing::warn!(id = %job.id, "offered again with another manifest; keeping ours");
            return;
        }
        let changed =
            offer.entries.iter().zip(&job.entries).any(|(o, e)| {
                o.size != e.manifest.size || o.mtime_unix_ms != e.manifest.mtime_unix_ms
            });
        if !changed {
            return;
        }
        let done = self
            .shared
            .store
            .receiver_state(&job.id)
            .ok()
            .flatten()
            .map(|st| st.done.into_keys().collect::<HashSet<_>>())
            .unwrap_or_default();
        let _ = self.shared.store.update_job(&job.id, &mut |j| {
            for (e, o) in j.entries.iter_mut().zip(&offer.entries) {
                if !done.contains(&o.index) {
                    e.manifest.size = o.size;
                    e.manifest.mtime_unix_ms = o.mtime_unix_ms;
                }
            }
            j.total_bytes = j.entries.iter().map(|e| e.manifest.size).sum();
        });
    }

    async fn apply_policy(&mut self, job: &Job, offer: &Offer) {
        let policy = self
            .shared
            .store
            .device(&self.peer)
            .ok()
            .flatten()
            .and_then(|d| d.accept_override)
            .unwrap_or_else(|| {
                self.shared
                    .recv_cfg
                    .lock()
                    .expect("poisoned")
                    .accept
                    .policy_for(&self.peer)
            });
        match policy {
            AcceptPolicy::AutoAccept => self.accept(job.id).await,
            AcceptPolicy::Ask => {
                self.asked.insert(job.id, Instant::now());
                self.shared.set_job_state(&job.id, JobState::AwaitingAccept);
                self.send(ControlMessage::JobPending {
                    job_id: job.id,
                    reason: PendingReason::AwaitingAccept,
                })
                .await;
                self.shared.emit(NodeEvent::IncomingRequest {
                    id: job.id,
                    from: self.peer,
                    name: offer.name.clone(),
                    files: offer
                        .entries
                        .iter()
                        .filter(|e| e.kind == EntryKind::File)
                        .count() as u32,
                    bytes: offer.total_bytes,
                    destination: offer.destination.clone(),
                });
            }
        }
    }

    /// Chooses the folder, creates the job's folders, looks for conflicts (uploads into
    /// shares), checks the free space and sends `JobAccept` with what is there already:
    /// finished and kept files to skip and the partly written file to continue. With
    /// conflicts and no decided mode, both sides are asked first.
    async fn accept(&mut self, id: JobId) {
        let Some(job) = self.job(&id) else { return };
        let cfg = self.shared.recv_cfg.lock().expect("poisoned").clone();
        let shares = self
            .shared
            .settings
            .lock()
            .expect("poisoned")
            .shares
            .clone();
        let seg_len = self.limits.segment_len.max(1);
        let upload = match crate::uploads::upload_target(&shares, &self.peer, &job.destination) {
            Ok(u) => u,
            Err(e) => {
                tracing::info!(%id, "upload refused: {e}");
                self.refuse(&job, RejectReason::Denied).await;
                return;
            }
        };
        let prepared = self
            .shared
            .update_recv(&id, |st| prepare(st, &job, &cfg, seg_len, upload.as_ref()))
            .transpose();
        let p = match prepared {
            Ok(Some(p)) => p,
            Ok(None) => return,
            Err(Error::PermissionDenied) => {
                tracing::info!(%id, "upload refused: a target isn't allowed");
                self.refuse(&job, RejectReason::Denied).await;
                return;
            }
            Err(e) => {
                tracing::warn!(%id, "can't prepare the destination: {e}");
                self.shared.emit(NodeEvent::Error {
                    message: format!("Can't receive “{}”: {e}", job.name),
                });
                self.refuse(&job, RejectReason::Other).await;
                return;
            }
        };
        if let Some(ask) = p.ask {
            self.ask_conflicts(id, ask).await;
            return;
        }
        if let Some((free, needed)) = self.short_of_space(&p.root, p.needed) {
            if p.started {
                self.pause_low_space(id, free, needed).await;
            } else {
                tracing::info!(%id, free, needed, "not enough space; rejecting");
                self.shared.emit(NodeEvent::Error {
                    message: format!(
                        "Not enough space for “{}”: {} MB free, {} MB needed",
                        job.name,
                        free / 1_000_000,
                        needed / 1_000_000
                    ),
                });
                self.refuse(&job, RejectReason::NoSpace).await;
                if p.root != cfg.inbox_dir && upload.is_none() {
                    let _ = std::fs::remove_dir(&p.root); // only if still empty
                }
            }
            return;
        }
        let files: HashMap<u32, TargetFile> = file_entries(&job)
            .filter_map(|m| {
                let (path, existing) = p.targets.get(&m.index)?.clone();
                Some((
                    m.index,
                    TargetFile {
                        path,
                        size: m.size,
                        mtime_unix_ms: m.mtime_unix_ms,
                        executable: m.executable,
                        existing,
                    },
                ))
            })
            .collect();
        let targets = p.targets.clone();
        let _ = self.shared.store.update_job(&id, &mut |j| {
            for e in &mut j.entries {
                if let Some((path, _)) = targets.get(&e.manifest.index) {
                    e.local_path = Some(path.clone());
                }
            }
        });
        let shared = Arc::clone(&self.shared);
        let checkpoint: Checkpoint = Box::new(move |index, temp, segments| {
            shared.update_recv(&id, |st| {
                st.partial.insert(
                    index,
                    PartialFile {
                        temp: temp.to_owned(),
                        segments: segments.to_vec(),
                    },
                );
            });
        });
        self.plans.lock().expect("poisoned").insert(
            id,
            Arc::new(ReceivePlan {
                job_id: id,
                files,
                written: AtomicU64::new(p.received),
                resume: p.resume,
                checkpoint: Some(checkpoint),
            }),
        );
        self.low_space.remove(&id);
        self.send(ControlMessage::JobAccept {
            job_id: id,
            skip: p.skip,
            resume: p.resume_point,
        })
        .await;
        if job.state != JobState::Paused {
            self.shared.set_job_state(&id, JobState::InProgress);
        }
        self.check_done(id).await;
    }

    /// Rejects an incoming job for good.
    async fn refuse(&mut self, job: &Job, reason: RejectReason) {
        self.send(ControlMessage::JobReject {
            job_id: job.id,
            reason,
        })
        .await;
        self.shared.set_job_state(&job.id, JobState::Failed);
        let _ = self.shared.store.remove_receiver_state(&job.id);
    }

    /// Holds the job and asks both sides how to handle existing files
    /// (`docs/shares.md#policy`): `ConflictReport`s and `JobPending` to the sender, a
    /// `ConflictAsked` event here. The first answer wins ([`Link::decide`]).
    async fn ask_conflicts(&mut self, id: JobId, ask: Ask) {
        let first = !self.conflict_asks.contains_key(&id);
        self.conflict_asks.insert(id, ask.allowed.clone());
        if !first {
            // Asked in this session already: remind the sender only.
            self.send(ControlMessage::JobPending {
                job_id: id,
                reason: PendingReason::AwaitingConflictDecision,
            })
            .await;
            return;
        }
        tracing::info!(%id, conflicts = ask.conflicts.len(), "asking how to handle existing files");
        let count = ask.conflicts.len() as u32;
        let chunks: Vec<Vec<localdrop_protocol::Conflict>> = if ask.conflicts.is_empty() {
            vec![Vec::new()]
        } else {
            ask.conflicts
                .chunks(CONFLICTS_PER_REPORT)
                .map(<[_]>::to_vec)
                .collect()
        };
        let n = chunks.len();
        for (i, conflicts) in chunks.into_iter().enumerate() {
            self.send(ControlMessage::ConflictReport {
                job_id: id,
                conflicts,
                allowed_modes: ask.allowed.clone(),
                removes_total: ask.removes_total,
                removes: ask.removes.clone(),
                last: i + 1 == n,
            })
            .await;
        }
        self.send(ControlMessage::JobPending {
            job_id: id,
            reason: PendingReason::AwaitingConflictDecision,
        })
        .await;
        self.shared
            .set_job_state(&id, JobState::AwaitingConflictDecision);
        self.shared.emit(NodeEvent::ConflictAsked {
            id,
            conflicts: count,
            allowed_modes: ask.allowed,
            removes_total: ask.removes_total,
            removes: ask.removes,
        });
    }

    /// Owner: a conflict decision from either side. The first valid one wins; later
    /// ones are ignored. `None` cancels the job.
    async fn decide(&mut self, id: JobId, mode: Option<ConflictMode>, from_peer: bool) {
        let waiting = self
            .job(&id)
            .is_some_and(|j| j.state == JobState::AwaitingConflictDecision);
        if !waiting {
            return;
        }
        let Some(mode) = mode else {
            self.cancel_local(id);
            if !from_peer {
                self.send(ControlMessage::JobCancel { job_id: id }).await;
            }
            self.shared.set_job_state(&id, JobState::Cancelled);
            self.shared.emit(NodeEvent::DecisionMade { id });
            return;
        };
        let allowed = self
            .conflict_asks
            .get(&id)
            .is_some_and(|a| a.contains(&mode));
        if !allowed {
            tracing::info!(%id, ?mode, "conflict mode not allowed; still waiting");
            return;
        }
        tracing::info!(%id, ?mode, from_peer, "conflict decided");
        self.conflict_asks.remove(&id);
        self.shared
            .update_recv(&id, |st| st.conflict_mode = Some(mode));
        self.shared.emit(NodeEvent::DecisionMade { id });
        self.accept(id).await;
    }

    /// `Some((free, needed))` if the destination can't take `needed` more bytes and
    /// still keep the safety margin.
    fn short_of_space(&self, dir: &Path, needed: u64) -> Option<(u64, u64)> {
        let (free, total) = match (self.shared.free_space.lock().expect("poisoned"))(dir) {
            Ok(x) => x,
            Err(e) => {
                tracing::debug!(dir = %dir.display(), "free space unknown: {e}");
                return None;
            }
        };
        let margin = (total / 50).max(SPACE_MARGIN_MIN);
        (free < needed.saturating_add(margin)).then_some((free, needed))
    }

    /// Holds a running incoming job until there is space again
    /// (`docs/transfers.md#running-out-of-space`).
    async fn pause_low_space(&mut self, id: JobId, free: u64, needed: u64) {
        if self.low_space.insert(id, Instant::now()).is_some() {
            return; // already paused and told to this session
        }
        tracing::info!(%id, free, needed, "low on space; pausing");
        self.send(ControlMessage::JobPending {
            job_id: id,
            reason: PendingReason::LowSpace { free, needed },
        })
        .await;
        self.shared.set_job_state(&id, JobState::LowSpace);
        self.shared.emit(NodeEvent::LowSpace { id, free, needed });
    }

    fn on_stream(&mut self, mut stream: RecvStream) {
        self.receiving.retain(|r| !r.abort.is_finished());
        let job = Arc::new(OnceLock::new());
        let (plans, limits, tx, seen) = (
            Arc::clone(&self.plans),
            self.limits,
            self.internal_tx.clone(),
            Arc::clone(&job),
        );
        let handle = tokio::spawn(async move {
            let result = async {
                let header = read_unit_header(&mut stream).await?;
                let _ = seen.set(header.job_id);
                let plan = plans
                    .lock()
                    .expect("poisoned")
                    .get(&header.job_id)
                    .cloned()
                    .ok_or(Error::NotFound)?;
                receive_unit(&mut stream, header, plan, limits).await
            }
            .await;
            let _ = tx.send(Internal::Received {
                job: seen.get().copied(),
                result,
            });
        });
        self.receiving.push(Receiving {
            job,
            abort: handle.abort_handle(),
        });
    }

    async fn received(&mut self, job: Option<JobId>, result: Result<UnitOutcome>) {
        let Some(id) = job else {
            if let Err(e) = result {
                tracing::debug!(peer = %self.peer, "unit stream failed before its header: {e}");
            }
            return;
        };
        let out = match result {
            Ok(out) => out,
            Err(Error::NotFound) => {
                // Not accepted, or cancelled meanwhile.
                tracing::debug!(%id, "unit for a job that isn't receiving");
                return;
            }
            Err(e @ Error::Protocol(_)) => {
                tracing::warn!(%id, peer = %self.peer, "bad unit stream: {e}");
                self.s.close(code::PROTOCOL, "bad unit stream");
                return;
            }
            Err(e) => {
                tracing::debug!(%id, "unit stream ended: {e}");
                return;
            }
        };
        let kept: HashMap<u32, u64> = out.kept.iter().copied().collect();
        let failed = out.failed.clone();
        let mut gone = Vec::new();
        let resend = self
            .shared
            .update_recv(&id, |st| {
                for (index, path) in &out.ok {
                    st.done.insert(*index, path.clone());
                    st.partial.remove(index);
                }
                for (index, why) in &out.skipped {
                    st.skipped.insert(*index, *why);
                    st.partial.remove(index);
                }
                let mut resend = Vec::new();
                for f in &failed {
                    let n = st.attempts.entry(f.index).or_insert(0);
                    *n += 1;
                    if f.reason != FileFailReason::HashMismatch || *n >= MAX_ATTEMPTS {
                        st.failed.insert(f.index, f.reason);
                        if let Some(p) = st.partial.remove(&f.index) {
                            gone.push(p.temp);
                        }
                    } else if let Some(segment) = kept.get(&f.index) {
                        resend.push((f.index, *segment));
                    } else {
                        st.partial.remove(&f.index);
                    }
                }
                resend
            })
            .unwrap_or_default();
        delete_later(gone);
        // Replaced old versions that go to the trash (the share deletes to the trash).
        if !out.to_trash.is_empty() {
            let to_trash = out.to_trash.clone();
            let roots: Vec<PathBuf> = self
                .shared
                .settings
                .lock()
                .expect("poisoned")
                .shares
                .shares
                .iter()
                .map(|s| s.root.clone())
                .collect();
            tokio::task::spawn_blocking(move || {
                for p in to_trash {
                    let Some(root) = roots.iter().find(|r| p.starts_with(r)) else {
                        continue;
                    };
                    if let Err(e) = localdrop_fs::delete_in_share(
                        root,
                        &p,
                        localdrop_protocol::DeleteMode::Trash,
                    ) {
                        tracing::warn!(path = %p.display(), "can't move to the trash: {e}");
                    }
                }
            });
        }
        tracing::debug!(%id, unit = out.unit, ok = out.ok.len(), failed = failed.len(), "unit received");
        // Before `UnitDone`, so the sender knows where to continue those files.
        for (file_index, segment) in resend {
            self.send(ControlMessage::SegmentFailed {
                job_id: id,
                file_index,
                segment,
            })
            .await;
        }
        self.send(ControlMessage::UnitDone {
            job_id: id,
            unit: out.unit,
            files_ok: out.ok.iter().map(|(i, _)| *i).collect(),
            files_failed: failed,
        })
        .await;
        if self.check_done(id).await {
            return;
        }
        // The space is checked again after every unit.
        let Some(job) = self.job(&id) else { return };
        let seg_len = self.limits.segment_len.max(1);
        let state = self.shared.store.receiver_state(&id).ok().flatten();
        let Some((root, needed)) =
            state.and_then(|st| Some((st.root.clone()?, remaining_bytes(&st, &job, seg_len))))
        else {
            return;
        };
        if let Some((free, needed)) = self.short_of_space(&root, needed) {
            self.pause_low_space(id, free, needed).await;
        }
    }

    /// `Mirror`: removes what is in the job's folder but not in the upload, the way the
    /// share deletes (trash or for good), before `JobDone`.
    async fn mirror(&self, job: &Job, root: PathBuf) {
        let shares = self
            .shared
            .settings
            .lock()
            .expect("poisoned")
            .shares
            .clone();
        let Ok(Some(target)) = crate::uploads::upload_target(&shares, &self.peer, &job.destination)
        else {
            return;
        };
        let keep: HashSet<String> = job
            .entries
            .iter()
            .filter_map(|e| crate::uploads::rel_of(&e.manifest.path))
            .collect();
        let id = job.id;
        let _ = tokio::task::spawn_blocking(move || {
            for rel in crate::uploads::mirror_extras(&root, &keep) {
                let Ok(abs) = localdrop_fs::resolve(&root, &rel) else {
                    continue;
                };
                let mode = target.delete_mode(&abs);
                match localdrop_fs::delete_in_share(&target.share.root, &abs, mode) {
                    Ok(()) => tracing::info!(%id, path = %rel, ?mode, "removed (mirror)"),
                    Err(e) => tracing::warn!(%id, path = %rel, "can't remove (mirror): {e}"),
                }
            }
        })
        .await;
    }

    /// After an upload that replaced files with backups: records the set (when, from
    /// which device) and applies the share's retention.
    fn record_backup_set(&self, job: &Job) {
        let shares = self
            .shared
            .settings
            .lock()
            .expect("poisoned")
            .shares
            .clone();
        let Ok(Some(target)) = crate::uploads::upload_target(&shares, &self.peer, &job.destination)
        else {
            return;
        };
        let set = target
            .share
            .root
            .join(localdrop_fs::INTERNAL_DIR)
            .join("backups")
            .join(format!(
                "{}_{}",
                crate::uploads::backup_stamp(job.created_unix),
                job.id
            ));
        if !set.is_dir() {
            return;
        }
        let from = self
            .shared
            .store
            .device(&self.peer)
            .ok()
            .flatten()
            .map(|d| d.name);
        let _ = localdrop_fs::backups::write_meta(
            &set,
            &localdrop_fs::SetMeta {
                created_unix: job.created_unix,
                job_id: Some(job.id.to_string()),
                from,
            },
        );
        let retention = shares.retention_of(&target.share);
        let root = target.share.root.clone();
        tokio::task::spawn_blocking(move || {
            let n = localdrop_fs::backups::apply_retention(&root, retention);
            if n > 0 {
                tracing::info!(sets = n, "old backup sets removed");
            }
        });
    }

    /// Sends `JobDone` once every file has an outcome. Returns whether it did.
    async fn check_done(&mut self, id: JobId) -> bool {
        let Some(job) = self.job(&id) else {
            return false;
        };
        let seg_len = self.limits.segment_len.max(1);
        let state = self.shared.store.receiver_state(&id).ok().flatten();
        let Some((errors, bytes, mirror_root)) = state
            .filter(|st| st.accepted && all_settled(st, &job))
            .map(|st| {
                let mirror = (st.conflict_mode == Some(ConflictMode::Mirror))
                    .then(|| st.root.clone())
                    .flatten();
                (with_errors(&st), received_bytes(&st, &job, seg_len), mirror)
            })
        else {
            return false;
        };
        if let Some(root) = mirror_root {
            self.mirror(&job, root).await;
        }
        self.record_backup_set(&job);
        self.plans.lock().expect("poisoned").remove(&id);
        self.reported.remove(&id);
        self.speeds.remove(&id);
        self.low_space.remove(&id);
        let _ = self.shared.store.set_progress(&id, bytes);
        self.send(ControlMessage::JobDone { job_id: id }).await;
        let state = if errors {
            JobState::CompletedWithErrors
        } else {
            JobState::Completed
        };
        tracing::info!(%id, ?state, "job received");
        self.shared.set_job_state(&id, state);
        true
    }

    // -- Both ----------------------------------------------------------------------------

    async fn on_control(&mut self, m: ControlMessage) -> Result<()> {
        match m {
            // Receiver side.
            ControlMessage::JobOffer {
                job_id,
                name,
                destination,
                total_files,
                total_bytes,
                deferred,
            } => {
                if total_files > MAX_MANIFEST_ENTRIES {
                    return Err(Error::Protocol("manifest too long".into()));
                }
                self.offers.insert(
                    job_id,
                    Offer {
                        name,
                        destination,
                        total_files,
                        total_bytes,
                        deferred,
                        entries: Vec::new(),
                    },
                );
            }
            ControlMessage::ManifestChunk {
                job_id,
                entries,
                last,
            } => {
                let Some(o) = self.offers.get_mut(&job_id) else {
                    return Err(Error::Protocol("manifest without an offer".into()));
                };
                if o.entries.len() + entries.len() > o.total_files as usize {
                    return Err(Error::Protocol("manifest longer than announced".into()));
                }
                o.entries.extend(entries);
                if last {
                    self.offer_complete(job_id).await;
                }
            }
            ControlMessage::FileSkipped {
                job_id,
                file_index,
                reason,
            } => {
                if self
                    .shared
                    .update_recv(&job_id, |st| {
                        st.skipped.entry(file_index).or_insert(reason);
                    })
                    .is_some()
                {
                    self.check_done(job_id).await;
                }
            }

            // Sender side.
            ControlMessage::JobAccept {
                job_id,
                skip,
                resume,
            } => {
                if self.offered == Some(job_id) {
                    self.offered = None;
                }
                self.held.remove(&job_id);
                if self
                    .job(&job_id)
                    .is_some_and(|j| j.state == JobState::AwaitingConflictDecision)
                {
                    // Decided (by either side): close the dialog here.
                    self.shared.emit(NodeEvent::DecisionMade { id: job_id });
                }
                // With a unit of this job in flight its plan is still right (an accept
                // that crossed it); otherwise plan from what the receiver says.
                let busy = self.in_flight.iter().any(|f| f.job == job_id);
                let ours = self
                    .job(&job_id)
                    .is_some_and(|j| j.direction == Direction::Outgoing && j.state.is_active());
                if ours && !busy {
                    self.accepted(job_id, &skip, resume);
                }
                self.pump().await;
            }
            ControlMessage::SegmentFailed {
                job_id,
                file_index,
                segment,
            } => {
                if let Some(o) = self.out.get_mut(&job_id) {
                    o.resume_at.insert(file_index, segment);
                }
            }
            ControlMessage::JobPending { job_id, reason } => {
                if self.offered == Some(job_id) {
                    self.offered = None;
                }
                if self.job(&job_id).is_some() {
                    self.held.insert(job_id);
                    let state = match reason {
                        PendingReason::AwaitingAccept => JobState::AwaitingAccept,
                        PendingReason::AwaitingConflictDecision => {
                            JobState::AwaitingConflictDecision
                        }
                        PendingReason::LowSpace { free, needed } => {
                            self.shared.emit(NodeEvent::LowSpace {
                                id: job_id,
                                free,
                                needed,
                            });
                            JobState::LowSpace
                        }
                    };
                    self.shared.set_job_state(&job_id, state);
                }
                self.pump().await;
            }
            ControlMessage::JobReject { job_id, reason } => {
                if self.offered == Some(job_id) {
                    self.offered = None;
                }
                self.held.remove(&job_id);
                self.out.remove(&job_id);
                if let Some(job) = self.job(&job_id) {
                    if job.direction == Direction::Outgoing {
                        tracing::info!(id = %job_id, ?reason, "job rejected");
                        let state = match reason {
                            // A deferred job waits for the next connection; it isn't
                            // offered again in this one (docs/security.md#accept-policy).
                            RejectReason::NoAnswer if job.deferred => {
                                self.held.insert(job_id);
                                JobState::Waiting
                            }
                            RejectReason::NoAnswer => JobState::NoAnswer,
                            _ => JobState::Rejected,
                        };
                        self.shared.set_job_state(&job_id, state);
                    }
                }
                self.pump().await;
            }
            ControlMessage::UnitDone {
                job_id,
                unit,
                files_ok,
                files_failed,
            } => {
                self.unit_done(job_id, unit, &files_ok, &files_failed);
                self.pump().await;
            }
            ControlMessage::JobDone { job_id } => {
                if let Some(o) = self.out.remove(&job_id) {
                    let errors = !o.failed.is_empty() || !o.skipped.is_empty();
                    if let Some(job) = self.job(&job_id) {
                        let _ = self.shared.store.set_progress(&job_id, job.total_bytes);
                        self.shared.emit(NodeEvent::JobProgress {
                            id: job_id,
                            bytes_done: job.total_bytes,
                            bytes_total: job.total_bytes,
                            speed_bps: 0,
                        });
                        drop_cache(&job);
                    }
                    let state = if errors {
                        JobState::CompletedWithErrors
                    } else {
                        JobState::Completed
                    };
                    tracing::info!(id = %job_id, ?state, "job delivered");
                    self.shared.set_job_state(&job_id, state);
                    self.speeds.remove(&job_id);
                }
                self.pump().await;
            }
            ControlMessage::Progress {
                job_id,
                bytes_written,
            } => {
                if let Some(job) = self.job(&job_id) {
                    if job.direction == Direction::Outgoing {
                        let bytes = bytes_written.min(job.total_bytes);
                        let _ = self.shared.store.set_progress(&job_id, bytes);
                        let speed_bps = self.speed(job_id, bytes);
                        self.shared.emit(NodeEvent::JobProgress {
                            id: job_id,
                            bytes_done: bytes,
                            bytes_total: job.total_bytes,
                            speed_bps,
                        });
                    }
                }
            }

            // Either side.
            ControlMessage::JobPause { job_id } => {
                if self.job(&job_id).is_some_and(|j| j.state.is_active()) {
                    self.shared.set_job_state(&job_id, JobState::Paused);
                }
            }
            ControlMessage::JobResume { job_id } => {
                if let Some(j) = self.job(&job_id).filter(|j| j.state == JobState::Paused) {
                    let running = self.out.contains_key(&j.id)
                        || self.plans.lock().expect("poisoned").contains_key(&j.id);
                    let state = if running {
                        JobState::InProgress
                    } else {
                        JobState::Waiting
                    };
                    self.shared.set_job_state(&job_id, state);
                    self.pump().await;
                }
            }
            ControlMessage::JobCancel { job_id } => {
                if self.job(&job_id).is_some_and(|j| j.state.is_active()) {
                    self.cancel_local(job_id);
                    self.shared.set_job_state(&job_id, JobState::Cancelled);
                    if let Some(job) = self.job(&job_id) {
                        drop_cache(&job);
                    }
                }
                self.pump().await;
            }

            // Conflicts (M4b). Owner: a decision from the sender.
            ControlMessage::ConflictDecision { job_id, mode } => {
                if self
                    .job(&job_id)
                    .is_some_and(|j| j.direction == Direction::Incoming)
                {
                    self.decide(job_id, Some(mode), true).await;
                }
            }
            // Sender: the owner asks; the dialog opens here too.
            ControlMessage::ConflictReport {
                job_id,
                conflicts,
                allowed_modes,
                removes_total,
                removes,
                last,
            } => {
                let is_ours = self
                    .job(&job_id)
                    .is_some_and(|j| j.direction == Direction::Outgoing);
                if is_ours {
                    let r = self.conflict_reports.entry(job_id).or_default();
                    r.0 += conflicts.len() as u32;
                    r.1 = allowed_modes;
                    r.2 = removes_total;
                    r.3 = removes;
                    if last {
                        let (count, allowed, total, removes) =
                            self.conflict_reports.remove(&job_id).unwrap_or_default();
                        if self.offered == Some(job_id) {
                            self.offered = None;
                        }
                        self.held.insert(job_id);
                        self.shared
                            .set_job_state(&job_id, JobState::AwaitingConflictDecision);
                        self.shared.emit(NodeEvent::ConflictAsked {
                            id: job_id,
                            conflicts: count,
                            allowed_modes: allowed,
                            removes_total: total,
                            removes,
                        });
                    }
                }
            }

            // Not handled: retrying files with `FileRetry` (a retry offers the job again).
            other => {
                tracing::debug!(peer = %self.peer, "control message not handled yet: {other:?}");
            }
        }
        Ok(())
    }

    /// Stops whatever runs for the job on this side.
    fn cancel_local(&mut self, id: JobId) {
        if self.offered == Some(id) {
            self.offered = None;
        }
        self.held.remove(&id);
        self.out.remove(&id);
        self.cancel_units(|f| f.job == id);
        self.plans.lock().expect("poisoned").remove(&id);
        for r in &self.receiving {
            if r.job.get() == Some(&id) {
                r.abort.abort();
            }
        }
        // Partial files of a cancelled job go; finished ones stay.
        if let Ok(Some(st)) = self.shared.store.receiver_state(&id) {
            delete_later(st.partial.into_values().map(|p| p.temp).collect());
        }
        let _ = self.shared.store.remove_receiver_state(&id);
        self.low_space.remove(&id);
        self.reported.remove(&id);
        self.speeds.remove(&id);
    }

    async fn on_cmd(&mut self, c: LinkCmd) {
        match c {
            LinkCmd::Kick => self.pump().await,
            LinkCmd::Action(id, action) => match action {
                JobAction::Pause => self.send(ControlMessage::JobPause { job_id: id }).await,
                JobAction::Resume => {
                    self.send(ControlMessage::JobResume { job_id: id }).await;
                    let running = self.out.contains_key(&id)
                        || self.plans.lock().expect("poisoned").contains_key(&id);
                    if running {
                        self.shared.set_job_state(&id, JobState::InProgress);
                    }
                    self.pump().await;
                }
                JobAction::Cancel => {
                    self.cancel_local(id);
                    self.send(ControlMessage::JobCancel { job_id: id }).await;
                    self.pump().await;
                }
                JobAction::OfferAgain | JobAction::RetryFailed => {
                    self.held.remove(&id);
                    self.out.remove(&id);
                    self.pump().await;
                }
                _ => self.pump().await,
            },
            LinkCmd::Conflict(id, mode) => {
                let outgoing = self
                    .job(&id)
                    .is_some_and(|j| j.direction == Direction::Outgoing);
                if !outgoing {
                    self.decide(id, mode, false).await;
                    return;
                }
                // Sender: pass the answer on; the owner confirms with `JobAccept`.
                match mode {
                    Some(mode) => {
                        self.send(ControlMessage::ConflictDecision { job_id: id, mode })
                            .await
                    }
                    None => {
                        self.cancel_local(id);
                        self.send(ControlMessage::JobCancel { job_id: id }).await;
                        self.shared.set_job_state(&id, JobState::Cancelled);
                        self.shared.emit(NodeEvent::DecisionMade { id });
                    }
                }
            }
            LinkCmd::Answer(id, accept) => {
                self.asked.remove(&id);
                let waiting = self
                    .job(&id)
                    .is_some_and(|j| j.state == JobState::AwaitingAccept);
                if !waiting {
                    return;
                }
                self.shared.emit(NodeEvent::DecisionMade { id });
                if accept {
                    self.accept(id).await;
                } else {
                    self.send(ControlMessage::JobReject {
                        job_id: id,
                        reason: RejectReason::Declined,
                    })
                    .await;
                    let _ = self.shared.store.remove_receiver_state(&id);
                    self.shared.set_job_state(&id, JobState::Rejected);
                }
            }
        }
    }

    async fn on_internal(&mut self, i: Internal) {
        match i {
            Internal::Sent { job, unit, result } => {
                for (index, reason) in self.sent(job, unit, result) {
                    self.send(ControlMessage::FileSkipped {
                        job_id: job,
                        file_index: index,
                        reason,
                    })
                    .await;
                }
                self.pump().await;
            }
            Internal::Received { job, result } => self.received(job, result).await,
        }
    }

    /// Receiver: `Progress` to the sender and `JobProgress` to the UI for every job
    /// whose byte count moved.
    async fn report_progress(&mut self) {
        // Requests nobody answered in time are declined (`docs/security.md#accept-policy`).
        let timeout = self.shared.accept_timeout;
        let expired: Vec<JobId> = self
            .asked
            .iter()
            .filter(|(_, t)| t.elapsed() >= timeout)
            .map(|(id, _)| *id)
            .collect();
        for id in expired {
            self.asked.remove(&id);
            if self
                .job(&id)
                .is_some_and(|j| j.state == JobState::AwaitingAccept)
            {
                tracing::info!(%id, "no answer in time; declining");
                self.send(ControlMessage::JobReject {
                    job_id: id,
                    reason: RejectReason::NoAnswer,
                })
                .await;
                self.shared.emit(NodeEvent::DecisionMade { id });
                self.shared.set_job_state(&id, JobState::NoAnswer);
            }
        }

        // Jobs paused for low space look again now and then.
        let recheck = self.shared.low_space_recheck;
        let due: Vec<JobId> = self
            .low_space
            .iter()
            .filter(|(_, t)| t.elapsed() >= recheck)
            .map(|(id, _)| *id)
            .collect();
        for id in due {
            self.low_space.insert(id, Instant::now());
            self.accept(id).await;
        }

        let plans: Vec<_> = self
            .plans
            .lock()
            .expect("poisoned")
            .iter()
            .map(|(id, p)| (*id, p.written.load(Ordering::Relaxed)))
            .collect();
        for (id, written) in plans {
            if self.reported.get(&id) == Some(&written) {
                continue;
            }
            self.reported.insert(id, written);
            let Some(job) = self.job(&id) else { continue };
            let bytes = written.min(job.total_bytes);
            let _ = self.shared.store.set_progress(&id, bytes);
            let speed_bps = self.speed(id, bytes);
            self.shared.emit(NodeEvent::JobProgress {
                id,
                bytes_done: bytes,
                bytes_total: job.total_bytes,
                speed_bps,
            });
            self.send(ControlMessage::Progress {
                job_id: id,
                bytes_written: bytes,
            })
            .await;
        }
    }

    /// Bytes per second, smoothed over the last updates.
    fn speed(&mut self, id: JobId, bytes: u64) -> u64 {
        let now = Instant::now();
        let s = self.speeds.entry(id).or_insert(Speed {
            bytes,
            at: now,
            bps: 0,
        });
        let dt = now.duration_since(s.at).as_secs_f64();
        if dt >= 0.2 {
            let current = bytes.saturating_sub(s.bytes) as f64 / dt;
            s.bps = if s.bps == 0 {
                current as u64
            } else {
                (0.7 * s.bps as f64 + 0.3 * current) as u64
            };
            s.bytes = bytes;
            s.at = now;
        }
        s.bps
    }

    /// The session ended: running jobs wait for the device to come back.
    fn on_exit(&mut self) {
        self.cancel_units(|_| true);
        for r in &self.receiving {
            r.abort.abort();
        }
        let ours = {
            let mut links = self.shared.links.lock().expect("poisoned");
            let ours = links
                .get(&self.peer)
                .is_some_and(|(sid, _)| *sid == self.s.stable_id());
            if ours {
                links.remove(&self.peer);
            }
            ours
        };
        if !ours {
            return; // a newer session took over these jobs
        }
        let jobs = self.shared.store.jobs().unwrap_or_default();
        for j in jobs.iter().filter(|j| j.peer == self.peer) {
            if matches!(j.state, JobState::InProgress | JobState::AwaitingAccept) {
                self.shared.set_job_state(&j.id, JobState::Waiting);
            }
        }
    }
}

/// Checks an offer before anything is created for it.
fn validate(o: &Offer) -> std::result::Result<(), &'static str> {
    if o.entries.len() != o.total_files as usize {
        return Err("manifest length differs from the offer");
    }
    let mut total = 0u64;
    for (i, e) in o.entries.iter().enumerate() {
        if e.index as usize != i {
            return Err("manifest indices are not dense");
        }
        let Some(parts) = sanitize_file_name(&e.path).filter(|_| check_path_len(&e.path).is_ok())
        else {
            return Err("bad path");
        };
        // Our senders never offer these; a file placed under `.localdrop` would land
        // among a share's backups and trash.
        if parts.iter().any(|p| localdrop_fs::path::is_hidden_name(p)) {
            return Err("internal file name");
        }
        if e.kind == EntryKind::Symlink {
            return Err("symlinks are never sent");
        }
        total = total.saturating_add(e.size);
    }
    if total != o.total_bytes {
        return Err("sizes don't add up");
    }
    Ok(())
}

/// The safe target of a manifest path under `root`.
fn target_path(root: &Path, rel: &str) -> Option<PathBuf> {
    sanitize_file_name(rel).map(|parts| parts.iter().fold(root.to_owned(), |p, c| p.join(c)))
}

/// Existing files to ask about (`ConflictReport`).
struct Ask {
    conflicts: Vec<localdrop_protocol::Conflict>,
    allowed: Vec<ConflictMode>,
    removes_total: u32,
    removes: Vec<String>,
}

/// What [`prepare`] found out.
struct Prepared {
    root: PathBuf,
    skip: Vec<u32>,
    resume_point: Option<ResumePoint>,
    resume: HashMap<u32, Resumable>,
    /// Where each file still to come goes, and what it does to a file already there.
    targets: HashMap<u32, (PathBuf, Existing)>,
    /// Bytes on disk already (finished, kept and verified parts).
    received: u64,
    /// Bytes still to write.
    needed: u64,
    /// Something was received already (low space pauses instead of rejecting).
    started: bool,
    /// Conflicts with no decided mode: ask before accepting.
    ask: Option<Ask>,
}

/// Chooses (once) the job's root folder, creates its folders and works out what is
/// there already. Of the partly written files, one (the protocol has one resume point)
/// continues if its temp file is still there and long enough; the others are deleted
/// and start over.
///
/// For an upload into a share every target is resolved safely inside the share with
/// upload permission (any refusal fails the job with `PermissionDenied`); identical
/// files are kept, other existing files are conflicts. The share's policy may decide
/// the mode (`Auto`); otherwise `ask` is set until a decision is made.
fn prepare(
    st: &mut ReceiverState,
    job: &Job,
    cfg: &ReceiveConfig,
    seg_len: u64,
    upload: Option<&crate::uploads::UploadTarget>,
) -> Result<Prepared> {
    use crate::uploads::{Found, allowed_modes, compare, mirror_extras, rel_of};
    let manifest: Vec<&ManifestEntry> = job.entries.iter().map(|e| &e.manifest).collect();
    let denied = |_: localdrop_fs::FsError| Error::PermissionDenied;
    let root = match (&st.root, upload) {
        (Some(r), _) => r.clone(),
        (None, Some(u)) => u.root.clone(),
        (None, None) => {
            let base = cfg.base_dir(&job.peer, job.deferred);
            std::fs::create_dir_all(&base)?;
            let tops: HashSet<String> = manifest
                .iter()
                .filter_map(|e| sanitize_file_name(&e.path).and_then(|p| p.into_iter().next()))
                .collect();
            if cfg.job_subfolder && tops.len() > 1 {
                let name = sanitize_file_name(&job.name)
                    .map_or_else(|| "LocalDrop".to_owned(), |p| p.join(" "));
                new_folder(&base.join(name))?
            } else {
                base
            }
        }
    };
    st.root = Some(root.clone());
    std::fs::create_dir_all(&root)?;
    let target_of = |path: &str| -> Result<PathBuf> {
        match upload {
            Some(u) => u.target(path).map_err(denied),
            None => target_path(&root, path).ok_or(Error::PermissionDenied),
        }
    };
    for e in manifest.iter().filter(|e| e.kind == EntryKind::Dir) {
        let dir = target_of(&e.path)?;
        if let Err(err) = std::fs::create_dir_all(&dir) {
            tracing::debug!(dir = %dir.display(), "can't create the folder: {err}");
        }
    }
    st.accepted = true;

    // Uploads: what is there already.
    let mut conflicts = Vec::new();
    let mut targets = HashMap::new();
    let open = |st: &ReceiverState| {
        let s = settled(st);
        manifest
            .iter()
            .filter(|e| e.kind == EntryKind::File && !s.contains(&e.index))
            .map(|e| (e.index, e.path.clone(), e.size, e.mtime_unix_ms))
            .collect::<Vec<_>>()
    };
    for (index, path, size, mtime) in open(st) {
        let abs = target_of(&path)?;
        if upload.is_some() {
            match compare(index, &abs, size, mtime) {
                Found::New => {}
                Found::Identical => {
                    st.kept.insert(index);
                    continue;
                }
                Found::Conflict(c) => conflicts.push(c),
            }
        }
        targets.insert(index, (abs, Existing::KeepBoth));
    }
    let mut ask = None;
    if let Some(u) = upload {
        let allowed = allowed_modes(&u.perms);
        if st.conflict_mode.is_none() {
            if let localdrop_fs::ConflictPolicy::Auto(m) = u.policy {
                if allowed.contains(&m) {
                    st.conflict_mode = Some(m);
                }
            }
        }
        let keep: HashSet<String> = manifest.iter().filter_map(|e| rel_of(&e.path)).collect();
        match st.conflict_mode {
            None if !conflicts.is_empty() => {
                let extras = if allowed.contains(&ConflictMode::Mirror) {
                    mirror_extras(&root, &keep)
                } else {
                    Vec::new()
                };
                ask = Some(Ask {
                    conflicts: conflicts.clone(),
                    allowed,
                    removes_total: extras.len() as u32,
                    removes: extras
                        .into_iter()
                        .take(crate::uploads::REMOVES_SHOWN)
                        .collect(),
                });
            }
            Some(ConflictMode::KeepExisting) => {
                for c in &conflicts {
                    st.kept.insert(c.index);
                    targets.remove(&c.index);
                }
            }
            Some(mode) => {
                for c in &conflicts {
                    if let Some((abs, existing)) = targets.get_mut(&c.index) {
                        *existing = u.existing(mode, abs, job.id, job.created_unix);
                    }
                }
            }
            None => {}
        }
    }

    let settled_now = settled(st);
    let mut keep: Option<(u32, PartialFile)> = None;
    for (index, p) in std::mem::take(&mut st.partial) {
        let size = manifest.get(index as usize).map_or(0, |e| e.size);
        let have = p.segments.len() as u64;
        let usable = keep.is_none()
            && !settled_now.contains(&index)
            && have > 0
            && have < size.div_ceil(seg_len)
            && std::fs::metadata(&p.temp).is_ok_and(|m| m.len() >= have * seg_len);
        if usable {
            keep = Some((index, p));
        } else {
            let _ = std::fs::remove_file(&p.temp);
        }
    }
    let mut resume = HashMap::new();
    let mut resume_point = None;
    if let Some((index, p)) = keep {
        if let Some(e) = manifest.get(index as usize) {
            targets
                .entry(index)
                .or_insert((target_of(&e.path)?, Existing::KeepBoth));
        }
        resume_point = Some(ResumePoint {
            unit: 0,
            file_index: index,
            segment: p.segments.len() as u64,
        });
        resume.insert(
            index,
            Resumable {
                temp: p.temp.clone(),
                segments: p.segments.clone(),
            },
        );
        st.partial.insert(index, p);
    }
    let mut skip: Vec<u32> = settled(st).into_iter().collect();
    skip.sort_unstable();
    Ok(Prepared {
        root,
        skip,
        resume_point,
        resume,
        targets,
        received: received_bytes(st, job, seg_len),
        needed: remaining_bytes(st, job, seg_len),
        started: !st.done.is_empty() || !st.partial.is_empty(),
        ask,
    })
}

/// Creates `path`, or `path (n)` if it exists.
fn new_folder(path: &Path) -> Result<PathBuf> {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    for n in 0..10_000u32 {
        let p = if n == 0 {
            path.to_owned()
        } else {
            path.with_file_name(format!("{name} ({n})"))
        };
        match std::fs::create_dir(&p) {
            Ok(()) => return Ok(p),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e.into()),
        }
    }
    Err(Error::InvalidState)
}

#[cfg(test)]
pub(crate) mod tests {
    use std::fs;

    use super::*;
    use crate::connections::tests::{next, node, port};
    use crate::manifest;

    #[test]
    fn offers_with_internal_names_are_refused() {
        let offer = |path: &str| Offer {
            name: "x".into(),
            destination: Destination::Inbox,
            total_files: 1,
            total_bytes: 1,
            deferred: false,
            entries: vec![ManifestEntry {
                index: 0,
                path: path.into(),
                kind: EntryKind::File,
                size: 1,
                mtime_unix_ms: 0,
                executable: false,
            }],
        };
        assert_eq!(validate(&offer("a/b.jpg")), Ok(()));
        for bad in [
            ".localdrop/backups/x",
            "a/.LocalDrop/x",
            "a/.b.jpg.ldpart",
            "../..",
        ] {
            assert!(validate(&offer(bad)).is_err(), "{bad}");
        }
    }

    /// Two connected nodes; B receives into a temporary inbox.
    pub(crate) async fn pair() -> (
        Arc<Shared>,
        mpsc::UnboundedReceiver<NodeEvent>,
        Arc<Shared>,
        mpsc::UnboundedReceiver<NodeEvent>,
        PathBuf,
    ) {
        let (a, mut ea) = node("pw", "Laptop");
        let (b, eb) = node("pw", "Desk PC");
        let root = manifest::tests::tempdir();
        b.recv_cfg.lock().unwrap().inbox_dir = root.join("inbox");
        a.start().await;
        b.start().await;
        a.connect_address(&format!("127.0.0.1:{}", port(&b)))
            .await
            .unwrap();
        next(&mut ea, |e| matches!(e, NodeEvent::PeerOnline { .. })).await;
        (a, ea, b, eb, root)
    }

    /// Queues `sources` from `from` to `to`, like `Node::send`.
    fn send(from: &Arc<Shared>, to: DeviceId, sources: &[PathBuf]) -> JobId {
        enqueue(from, to, manifest::scan(sources).unwrap())
    }

    fn enqueue(from: &Arc<Shared>, to: DeviceId, scanned: manifest::Scanned) -> JobId {
        let id = JobId::random();
        from.store
            .insert_job(Job {
                id,
                peer: to,
                direction: Direction::Outgoing,
                name: scanned.name,
                destination: Destination::Inbox,
                deferred: false,
                entries: scanned.entries,
                storage: SourceStorage::Reference,
                total_bytes: scanned.total_bytes,
                bytes_done: 0,
                position: 0,
                created_unix: 0,
                expires_unix: None,
                state: JobState::Waiting,
            })
            .unwrap();
        from.link_cmd(&to, LinkCmd::Kick);
        id
    }

    pub(crate) async fn finished(
        rx: &mut mpsc::UnboundedReceiver<NodeEvent>,
        job: JobId,
    ) -> JobState {
        let e = next(rx, |e| {
            matches!(e, NodeEvent::JobStateChanged { id, state } if *id == job && state.is_finished())
        })
        .await;
        let NodeEvent::JobStateChanged { state, .. } = e else {
            unreachable!()
        };
        state
    }

    fn tree(dir: &Path) -> Vec<(String, Vec<u8>)> {
        let mut out = Vec::new();
        fn walk(base: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
            for e in fs::read_dir(dir).unwrap() {
                let p = e.unwrap().path();
                let rel = p
                    .strip_prefix(base)
                    .unwrap()
                    .to_string_lossy()
                    .replace('\\', "/");
                if p.is_dir() {
                    out.push((format!("{rel}/"), vec![]));
                    walk(base, &p, out);
                } else {
                    out.push((rel, fs::read(&p).unwrap()));
                }
            }
        }
        walk(dir, dir, &mut out);
        out.sort();
        out
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_folder_arrives_intact_in_the_inbox() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        let src = root.join("src");
        fs::create_dir_all(src.join("Photos/day 1")).unwrap();
        fs::create_dir_all(src.join("Photos/empty")).unwrap();
        fs::write(src.join("Photos/day 1/a.jpg"), b"aaaa").unwrap();
        fs::write(src.join("Photos/zero"), b"").unwrap();
        let big: Vec<u8> = (0..150_000u32).map(|i| (i % 251) as u8).collect();
        fs::write(src.join("Photos/big.bin"), &big).unwrap();
        for i in 0..120 {
            fs::write(src.join(format!("Photos/day 1/s{i:03}.txt")), i.to_string()).unwrap();
        }
        fs::write(src.join("notes.txt"), b"two items: own subfolder").unwrap();

        let id = send(
            &a,
            b.device_id,
            &[src.join("Photos"), src.join("notes.txt")],
        );
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        assert_eq!(finished(&mut eb, id).await, JobState::Completed);

        let landed = root.join("inbox").join("Photos and 1 more");
        assert_eq!(tree(&landed), tree(&src));
        let incoming = b.store.job(&id).unwrap().unwrap();
        assert_eq!(incoming.direction, Direction::Incoming);
        assert_eq!(incoming.bytes_done, incoming.total_bytes);
        let outgoing = a.store.job(&id).unwrap().unwrap();
        assert_eq!(outgoing.bytes_done, outgoing.total_bytes);
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn ask_policy_waits_for_the_user() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        b.recv_cfg.lock().unwrap().accept.default = AcceptPolicy::Ask;
        fs::write(root.join("one.txt"), b"1").unwrap();
        fs::write(root.join("two.txt"), b"2").unwrap();

        let first = send(&a, b.device_id, &[root.join("one.txt")]);
        next(
            &mut eb,
            |e| matches!(e, NodeEvent::IncomingRequest { id, files: 1, .. } if *id == first),
        )
        .await;
        next(&mut ea, |e| {
            matches!(e, NodeEvent::JobStateChanged { id, state: JobState::AwaitingAccept } if *id == first)
        })
        .await;
        // The held job doesn't block the queue.
        let second = send(&a, b.device_id, &[root.join("two.txt")]);
        next(
            &mut eb,
            |e| matches!(e, NodeEvent::IncomingRequest { id, .. } if *id == second),
        )
        .await;

        b.link_cmd(&a.device_id, LinkCmd::Answer(second, false));
        assert_eq!(finished(&mut ea, second).await, JobState::Rejected);
        b.link_cmd(&a.device_id, LinkCmd::Answer(first, true));
        assert_eq!(finished(&mut ea, first).await, JobState::Completed);
        assert_eq!(fs::read(root.join("inbox/one.txt")).unwrap(), b"1");
        assert!(!root.join("inbox/two.txt").exists());
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn cancel_from_the_receiver_stops_the_sender() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        b.recv_cfg.lock().unwrap().accept.default = AcceptPolicy::Ask;
        fs::write(root.join("f.txt"), b"x").unwrap();
        let id = send(&a, b.device_id, &[root.join("f.txt")]);
        next(&mut eb, |e| matches!(e, NodeEvent::IncomingRequest { .. })).await;
        b.store.set_state(&id, JobState::Cancelled).unwrap();
        b.link_cmd(&a.device_id, LinkCmd::Action(id, JobAction::Cancel));
        assert_eq!(finished(&mut ea, id).await, JobState::Cancelled);
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_large_file_continues_after_the_connection_drops() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        let content: Vec<u8> = (0..3_000_000u32)
            .map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8)
            .collect();
        fs::write(root.join("big.bin"), &content).unwrap();
        let id = send(&a, b.device_id, &[root.join("big.bin")]);

        // Wait until a part is verified on B, then cut the connection.
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let partial = b
                .store
                .receiver_state(&id)
                .unwrap()
                .is_some_and(|st| st.partial.values().any(|p| p.segments.len() >= 20));
            if partial {
                break;
            }
            assert!(Instant::now() < deadline, "no checkpoint in time");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        a.close_sessions();
        next(&mut ea, |e| {
            matches!(e, NodeEvent::JobStateChanged { id: j, state: JobState::Waiting } if *j == id)
        })
        .await;
        let kept = b.store.receiver_state(&id).unwrap().unwrap().partial[&0]
            .segments
            .len();
        assert!(kept >= 20);

        a.connect_address(&format!("127.0.0.1:{}", port(&b)))
            .await
            .unwrap();
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        assert_eq!(finished(&mut eb, id).await, JobState::Completed);
        assert_eq!(fs::read(root.join("inbox/big.bin")).unwrap(), content);
        let st = b.store.receiver_state(&id).unwrap().unwrap();
        assert!(st.partial.is_empty());
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn no_space_rejects_and_low_space_pauses_until_there_is_room() {
        use std::sync::atomic::AtomicU32;
        let (a, mut ea, b, _eb, root) = pair().await;
        const GIB: u64 = 1 << 30;
        // Not even the margin is free: rejected before anything moves.
        *b.free_space.lock().unwrap() = Box::new(|_| Ok((GIB / 2, 100 * GIB)));
        fs::write(root.join("x.bin"), b"x").unwrap();
        let rejected = send(&a, b.device_id, &[root.join("x.bin")]);
        assert_eq!(finished(&mut ea, rejected).await, JobState::Rejected);

        // Enough at first; after the first unit the disk "fills up" until `room` is set.
        let calls = Arc::new(AtomicU32::new(0));
        let room = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (c, r) = (Arc::clone(&calls), Arc::clone(&room));
        *b.free_space.lock().unwrap() = Box::new(move |_| {
            let first = c.fetch_add(1, Ordering::SeqCst) == 0;
            let ok = first || r.load(Ordering::SeqCst);
            Ok((if ok { 50 * GIB } else { GIB }, 100 * GIB))
        });
        let src = root.join("three");
        fs::create_dir_all(&src).unwrap();
        for i in 0..3 {
            fs::write(src.join(format!("{i}.bin")), vec![i as u8; 50_000]).unwrap();
        }
        let id = send(&a, b.device_id, &[src]);
        next(&mut ea, |e| {
            matches!(e, NodeEvent::JobStateChanged { id: j, state: JobState::LowSpace } if *j == id)
        })
        .await;
        room.store(true, Ordering::SeqCst);
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        for i in 0..3 {
            assert_eq!(
                fs::read(root.join(format!("inbox/three/{i}.bin"))).unwrap(),
                vec![i as u8; 50_000]
            );
        }
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn recovery_resets_running_jobs_and_drops_parts_of_ended_ones() {
        let (b, _eb) = node("pw", "Desk PC");
        let root = manifest::tests::tempdir();
        let mk = |state, direction| {
            let id = JobId::random();
            b.store
                .insert_job(Job {
                    id,
                    peer: DeviceId([9; 16]),
                    direction,
                    name: "j".into(),
                    destination: Destination::Inbox,
                    deferred: false,
                    entries: vec![],
                    storage: SourceStorage::Reference,
                    total_bytes: 0,
                    bytes_done: 0,
                    position: 0,
                    created_unix: 0,
                    expires_unix: None,
                    state,
                })
                .unwrap();
            id
        };
        let running = mk(JobState::InProgress, Direction::Incoming);
        let asking = mk(JobState::AwaitingAccept, Direction::Incoming);
        let cancelled = mk(JobState::Cancelled, Direction::Incoming);
        let temp = root.join(".a.ldpart");
        fs::write(&temp, b"part").unwrap();
        let mut st = ReceiverState::default();
        st.partial.insert(
            0,
            PartialFile {
                temp: temp.clone(),
                segments: vec![[0; 32]],
            },
        );
        b.store.put_receiver_state(&running, &st).unwrap();
        b.store.put_receiver_state(&cancelled, &st).unwrap();

        b.recover();
        let state = |id| b.store.job(&id).unwrap().unwrap().state;
        assert_eq!(state(running), JobState::Waiting);
        assert_eq!(state(asking), JobState::AwaitingAccept);
        assert!(b.store.receiver_state(&cancelled).unwrap().is_none());
        assert!(!temp.exists(), "the part of the cancelled job is deleted");
        // The running job keeps its state (and would keep its own part).
        assert!(b.store.receiver_state(&running).unwrap().is_some());
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn an_unanswered_request_times_out_and_can_be_offered_again() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        b.recv_cfg.lock().unwrap().accept.default = AcceptPolicy::Ask;
        fs::write(root.join("f.txt"), b"x").unwrap();
        let id = send(&a, b.device_id, &[root.join("f.txt")]);
        next(&mut eb, |e| matches!(e, NodeEvent::IncomingRequest { .. })).await;
        // Nobody answers (the timeout is 2 s in tests).
        next(
            &mut eb,
            |e| matches!(e, NodeEvent::DecisionMade { id: j } if *j == id),
        )
        .await;
        assert_eq!(finished_or_no_answer(&mut ea, id).await, JobState::NoAnswer);

        // *Offer again now* asks again.
        a.store.set_state(&id, JobState::Waiting).unwrap();
        a.link_cmd(&b.device_id, LinkCmd::Action(id, JobAction::OfferAgain));
        next(
            &mut eb,
            |e| matches!(e, NodeEvent::IncomingRequest { id: j, .. } if *j == id),
        )
        .await;
        b.link_cmd(&a.device_id, LinkCmd::Answer(id, true));
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn retry_failed_sends_the_missing_file_once_it_is_back() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        let src = root.join("pics");
        fs::create_dir_all(&src).unwrap();
        fs::write(src.join("a.jpg"), b"aaa").unwrap();
        fs::write(src.join("b.jpg"), b"bbb").unwrap();
        // b.jpg disappears after the job was created.
        let scanned = manifest::scan(std::slice::from_ref(&src)).unwrap();
        fs::remove_file(src.join("b.jpg")).unwrap();
        let id = enqueue(&a, b.device_id, scanned);
        assert_eq!(finished(&mut ea, id).await, JobState::CompletedWithErrors);
        assert_eq!(finished(&mut eb, id).await, JobState::CompletedWithErrors);
        let st = a.store.receiver_state(&id).unwrap().unwrap();
        assert_eq!(st.skipped.get(&2), Some(&SkipReason::SourceMissing));

        fs::write(src.join("b.jpg"), b"bbb, again and longer").unwrap();
        let job = a.store.job(&id).unwrap().unwrap();
        a.prepare_retry(&job).unwrap();
        a.store.set_state(&id, JobState::Waiting).unwrap();
        a.link_cmd(&b.device_id, LinkCmd::Action(id, JobAction::RetryFailed));
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        assert_eq!(finished(&mut eb, id).await, JobState::Completed);
        assert_eq!(
            fs::read(root.join("inbox/pics/b.jpg")).unwrap(),
            b"bbb, again and longer"
        );
        assert!(
            !root.join("inbox/pics/a (1).jpg").exists(),
            "a.jpg isn't sent twice"
        );
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    async fn finished_or_no_answer(
        rx: &mut mpsc::UnboundedReceiver<NodeEvent>,
        job: JobId,
    ) -> JobState {
        let e = next(rx, |e| {
            matches!(e, NodeEvent::JobStateChanged { id, state } if *id == job && (state.is_finished() || *state == JobState::NoAnswer))
        })
        .await;
        let NodeEvent::JobStateChanged { state, .. } = e else {
            unreachable!()
        };
        state
    }
}

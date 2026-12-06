//! Send ahead (`docs/deferred-send.md`): what is special about jobs queued for a device
//! that is offline.
//!
//! - Before a deferred job is offered for the first time, its files are compared with
//!   the manifest (size and modification time). Changes put it in `SourceChanged` until
//!   the sender answers ([`Shared::answer_source_changed`]).
//! - An optional expiry drops a job that hasn't started by then.
//! - The destination can be changed until the receiver accepts the job.
//! - Each peer's share list is cached at every connection, so an upload into one of its
//!   shares can be queued while it is away. The owner checks the permission again on
//!   delivery.

use std::time::Duration;

use localdrop_core::{DeviceId, Error, JobId, Result};
use localdrop_protocol::{Destination, EntryKind, Request, Response, ShareInfo};
use localdrop_store::{Direction, Job, JobState, ReceiverState, SourceStorage};

use crate::api::{ChangedFile, JobAction, JobView, SourceChangedChoice, SourceChanges};
use crate::network::Shared;
use crate::settings::PeerShares;
use crate::transfers::LinkCmd;
use crate::{NodeEvent, drop_cache, now_unix};

/// How often the node looks for queued jobs whose expiry passed.
pub(crate) const EXPIRY_SWEEP: Duration = Duration::from_secs(30);

impl Shared {
    /// Whether the receiver has accepted the job (the sender keeps its own record of
    /// each file from then on). Until then the job hasn't started: its destination and
    /// expiry may change, and the expiry applies.
    pub(crate) fn started(&self, id: &JobId) -> bool {
        self.store
            .receiver_state(id)
            .ok()
            .flatten()
            .is_some_and(|st| st.accepted)
    }

    /// Compares the files of an outgoing job with the disk.
    pub(crate) fn source_changes(&self, job: &Job) -> SourceChanges {
        let mut out = SourceChanges::default();
        for e in &job.entries {
            let m = &e.manifest;
            if m.kind != EntryKind::File {
                continue;
            }
            let meta = e
                .local_path
                .as_ref()
                .and_then(|p| std::fs::metadata(p).ok())
                .filter(|meta| meta.is_file());
            match meta {
                None => out.missing.push(m.path.clone()),
                Some(meta) => {
                    let mtime = localdrop_engine::send::file_mtime_ms(&meta);
                    if meta.len() != m.size || mtime != m.mtime_unix_ms {
                        out.changed.push(ChangedFile {
                            path: m.path.clone(),
                            size_before: m.size,
                            size_now: meta.len(),
                        });
                    } else {
                        out.unchanged += 1;
                    }
                }
            }
        }
        out
    }

    /// Called before a job is offered. Drops it if its expiry passed; for a deferred job
    /// that reads the original files and was never checked, compares them with the
    /// manifest and asks the sender if anything changed. Returns whether the job may be
    /// offered now.
    pub(crate) fn ready_to_offer(&self, job: &Job) -> bool {
        if self.expire_if_due(job) {
            return false;
        }
        let unchecked = job.direction == Direction::Outgoing
            && job.deferred
            && job.storage == SourceStorage::Reference
            && job.state == JobState::Waiting
            && matches!(self.store.receiver_state(&job.id), Ok(None));
        if !unchecked {
            return true;
        }
        let changes = self.source_changes(job);
        if changes.is_empty() {
            return true;
        }
        tracing::info!(
            id = %job.id,
            changed = changes.changed.len(),
            missing = changes.missing.len(),
            "queued files changed"
        );
        if self
            .store
            .set_state(&job.id, JobState::SourceChanged)
            .is_ok()
        {
            self.emit(NodeEvent::JobStateChanged {
                id: job.id,
                state: JobState::SourceChanged,
            });
            self.emit(NodeEvent::SourceChanged {
                id: job.id,
                changed: changes.changed,
                missing: changes.missing,
                unchanged: changes.unchanged,
            });
        }
        false
    }

    /// The sender's answer to "files changed". *Send the current versions* takes the
    /// files as they are now (missing ones are skipped when sending); *Skip changed
    /// files* keeps the manifest, so the changed and missing files are skipped when
    /// sending; *Later* leaves the job waiting for an answer.
    pub(crate) fn answer_source_changed(
        &self,
        id: JobId,
        choice: SourceChangedChoice,
    ) -> Result<Option<JobState>> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        if job.direction != Direction::Outgoing || job.state != JobState::SourceChanged {
            return Err(Error::InvalidState);
        }
        match choice {
            SourceChangedChoice::Later => return Ok(None),
            SourceChangedChoice::Cancel => return Ok(Some(JobState::Cancelled)),
            SourceChangedChoice::SendCurrent => {
                self.store.update_job(&id, &mut |j| {
                    for e in &mut j.entries {
                        if e.manifest.kind != EntryKind::File {
                            continue;
                        }
                        if let Some(meta) = e
                            .local_path
                            .as_ref()
                            .and_then(|p| std::fs::metadata(p).ok())
                            .filter(|m| m.is_file())
                        {
                            e.manifest.size = meta.len();
                            e.manifest.mtime_unix_ms = localdrop_engine::send::file_mtime_ms(&meta);
                        }
                    }
                    j.total_bytes = j.entries.iter().map(|e| e.manifest.size).sum();
                })?;
            }
            SourceChangedChoice::SkipChanged => {}
        }
        // The sender's record of the job marks it as checked.
        self.store
            .put_receiver_state(&id, &ReceiverState::default())?;
        self.store.set_state(&id, JobState::Waiting)?;
        self.emit(NodeEvent::JobStateChanged {
            id,
            state: JobState::Waiting,
        });
        if let Some(job) = self.store.job(&id)? {
            self.emit(NodeEvent::JobUpdated {
                job: self.job_view(&job),
            });
        }
        self.link_cmd(&job.peer, LinkCmd::Kick);
        Ok(None)
    }

    /// Drops a job that hasn't started and whose expiry passed. Returns whether it did.
    pub(crate) fn expire_if_due(&self, job: &Job) -> bool {
        let due = job.direction == Direction::Outgoing
            && job.state.is_active()
            && job.expires_unix.is_some_and(|t| t <= now_unix())
            && !self.started(&job.id);
        if !due {
            return false;
        }
        tracing::info!(id = %job.id, "queued job expired");
        if self.store.set_state(&job.id, JobState::Expired).is_err() {
            return false;
        }
        let _ = self.store.remove_receiver_state(&job.id);
        drop_cache(job);
        self.emit(NodeEvent::JobStateChanged {
            id: job.id,
            state: JobState::Expired,
        });
        // Withdraws an offer the receiver may be asking about.
        self.link_cmd(&job.peer, LinkCmd::Action(job.id, JobAction::Cancel));
        true
    }

    /// Expires every queued job whose time passed (at start and every
    /// [`EXPIRY_SWEEP`]).
    pub(crate) fn expire_due(&self) {
        let now = now_unix();
        for j in self.store.jobs().unwrap_or_default() {
            if j.expires_unix.is_some_and(|t| t <= now) {
                self.expire_if_due(&j);
            }
        }
    }

    /// Sets or clears the expiry of an outgoing job that hasn't started. A time in the
    /// past expires it right away.
    pub(crate) fn set_job_expiry(&self, id: JobId, expires_unix: Option<u64>) -> Result<()> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        if job.direction != Direction::Outgoing || !job.state.is_active() || self.started(&id) {
            return Err(Error::InvalidState);
        }
        self.store
            .update_job(&id, &mut |j| j.expires_unix = expires_unix)?;
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        self.emit(NodeEvent::JobUpdated {
            job: self.job_view(&job),
        });
        self.expire_if_due(&job);
        Ok(())
    }

    /// *Change destination* of an outgoing job that is waiting and hasn't been accepted:
    /// the receiver's inbox, or one of its shares where this device may upload.
    pub(crate) fn change_destination(&self, id: JobId, destination: Destination) -> Result<()> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        let waiting = matches!(
            job.state,
            JobState::Waiting | JobState::Paused | JobState::SourceChanged
        );
        if job.direction != Direction::Outgoing || !waiting || self.started(&id) {
            return Err(Error::InvalidState);
        }
        self.check_upload_target(&job.peer, &destination)?;
        self.store
            .update_job(&id, &mut |j| j.destination = destination.clone())?;
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        tracing::info!(%id, destination = ?job.destination, "destination changed");
        self.emit(NodeEvent::JobUpdated {
            job: self.job_view(&job),
        });
        Ok(())
    }

    /// For a device that is offline, an upload must go into a share it listed with
    /// `upload` for this device at the last connection. Online devices check it
    /// themselves when the job is offered.
    pub(crate) fn check_upload_target(
        &self,
        peer: &DeviceId,
        destination: &Destination,
    ) -> Result<()> {
        let Destination::Share { share_id, .. } = destination else {
            return Ok(());
        };
        if self.is_connected(peer) {
            return Ok(());
        }
        let allowed = self
            .cached_shares(peer)
            .iter()
            .any(|s| &s.share_id == share_id && s.permissions.upload);
        if allowed {
            Ok(())
        } else {
            Err(Error::PermissionDenied)
        }
    }

    /// A peer's shares from the last connection (empty if never fetched).
    /// A job as front-ends see it, with the destination share's name filled in.
    pub(crate) fn job_view(&self, job: &Job) -> JobView {
        let mut view = JobView::from(job);
        if let Destination::Share { share_id, .. } = &job.destination {
            view.share_name = match job.direction {
                Direction::Outgoing => self
                    .cached_shares(&job.peer)
                    .into_iter()
                    .find(|s| &s.share_id == share_id)
                    .map(|s| s.name),
                Direction::Incoming => {
                    let settings = self.settings.lock().expect("poisoned");
                    settings
                        .shares
                        .shares
                        .iter()
                        .find(|s| &s.id == share_id)
                        .map(|s| s.name.clone())
                }
            }
            .unwrap_or_default();
        }
        view
    }

    pub(crate) fn cached_shares(&self, peer: &DeviceId) -> Vec<ShareInfo> {
        self.settings
            .lock()
            .expect("poisoned")
            .peer_shares
            .iter()
            .find(|p| &p.device == peer)
            .map(|p| p.shares.clone())
            .unwrap_or_default()
    }

    /// Remembers a peer's share list (saved with the settings when it changed).
    pub(crate) fn cache_shares(&self, peer: DeviceId, shares: Vec<ShareInfo>) {
        let changed = {
            let mut s = self.settings.lock().expect("poisoned");
            let entry = PeerShares {
                device: peer,
                shares,
                fetched_unix: now_unix(),
            };
            match s.peer_shares.iter_mut().find(|p| p.device == peer) {
                Some(p) if p.shares == entry.shares => {
                    p.fetched_unix = entry.fetched_unix;
                    false
                }
                Some(p) => {
                    *p = entry;
                    true
                }
                None => {
                    s.peer_shares.push(entry);
                    true
                }
            }
        };
        if changed {
            if let Err(e) = self.save() {
                tracing::warn!("can't save the share list of {peer}: {e}");
            }
        }
    }

    /// Forgets a peer's cached share list.
    pub(crate) fn forget_shares(&self, peer: &DeviceId) {
        self.settings
            .lock()
            .expect("poisoned")
            .peer_shares
            .retain(|p| &p.device != peer);
        let _ = self.save();
    }

    /// Asks a peer that just connected for its shares and caches them.
    pub(crate) async fn refresh_shares(&self, peer: DeviceId) {
        match self.request(&peer, Request::ListShares).await {
            Ok(Response::Shares(v)) => self.cache_shares(peer, v),
            Ok(other) => tracing::debug!(%peer, "unexpected answer to ListShares: {other:?}"),
            Err(e) => tracing::debug!(%peer, "can't fetch the share list: {e}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::sync::Arc;

    use localdrop_core::{DeviceIdentity, ShareId};
    use localdrop_fs::{Audience, PermissionOverrides, Share};
    use localdrop_protocol::DeleteMode;
    use localdrop_store::{KnownDevice, MemoryStore, Store};
    use tokio::sync::mpsc;

    use super::*;
    use crate::connections::tests::{next, node, node_with, port};
    use crate::manifest;
    use crate::transfers::tests::finished;

    type Events = mpsc::UnboundedReceiver<NodeEvent>;

    /// A device that can be stopped and started again with the same key and store.
    struct Device {
        secret: [u8; 32],
        store: Arc<dyn Store>,
        name: &'static str,
    }

    impl Device {
        fn new(name: &'static str) -> Self {
            Self {
                secret: DeviceIdentity::generate().secret_bytes(),
                store: Arc::new(MemoryStore::new()),
                name,
            }
        }

        fn id(&self) -> DeviceId {
            DeviceIdentity::from_secret_bytes(&self.secret).device_id()
        }

        /// A fresh process: recovery runs, then the endpoint starts.
        async fn boot(&self, inbox: &Path) -> (Arc<Shared>, Events) {
            let (s, e) = node_with(
                "pw",
                self.name,
                DeviceIdentity::from_secret_bytes(&self.secret),
                Arc::clone(&self.store),
            );
            s.recv_cfg.lock().unwrap().inbox_dir = inbox.to_path_buf();
            s.recover();
            s.expire_due();
            s.start().await;
            (s, e)
        }

        /// Pins `other` as a known device, as after an earlier connection.
        fn knows(&self, other: &Device) {
            let pk = DeviceIdentity::from_secret_bytes(&other.secret).public_key();
            self.store
                .upsert_device(KnownDevice {
                    id: pk.device_id(),
                    public_key: pk,
                    name: other.name.into(),
                    last_seen_unix: 1,
                    accept_override: None,
                    platform: String::new(),
                    form_factor: String::new(),
                })
                .unwrap();
        }
    }

    async fn connect(a: &Arc<Shared>, ea: &mut Events, b: &Arc<Shared>) {
        a.connect_address(&format!("127.0.0.1:{}", port(b)))
            .await
            .unwrap();
        next(ea, |e| matches!(e, NodeEvent::PeerOnline { .. })).await;
    }

    /// Queues `sources` for `to` while it is offline, like `Node::queue_send`.
    fn queue(from: &Arc<Shared>, to: DeviceId, sources: &[PathBuf], dest: Destination) -> JobId {
        from.check_upload_target(&to, &dest).unwrap();
        from.insert_outgoing(
            JobId::random(),
            to,
            manifest::scan(sources).unwrap(),
            dest,
            true,
            SourceStorage::Reference,
        )
        .unwrap()
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_queued_job_is_delivered_after_both_sides_restart() {
        let root = manifest::tests::tempdir();
        fs::create_dir_all(root.join("src/Photos")).unwrap();
        fs::write(root.join("src/Photos/a.jpg"), vec![7u8; 50_000]).unwrap();
        fs::write(root.join("src/Photos/b.jpg"), b"b").unwrap();
        let (laptop, desk) = (Device::new("Laptop"), Device::new("Desk PC"));
        laptop.knows(&desk);
        let inbox = root.join("inbox");

        // Queued while the desk PC is off; then the laptop restarts.
        let (a, _ea) = laptop.boot(&root.join("a-inbox")).await;
        let id = queue(
            &a,
            desk.id(),
            &[root.join("src/Photos")],
            Destination::Inbox,
        );
        a.stop().await;
        drop(a);
        let (a, mut ea) = laptop.boot(&root.join("a-inbox")).await;
        assert_eq!(a.store.job(&id).unwrap().unwrap().state, JobState::Waiting);

        // The desk PC starts, goes away and starts again before they meet.
        let (b, _eb) = desk.boot(&inbox).await;
        b.stop().await;
        drop(b);
        let (b, _eb) = desk.boot(&inbox).await;

        connect(&a, &mut ea, &b).await;
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        assert_eq!(
            fs::read(inbox.join("Photos/a.jpg")).unwrap(),
            vec![7u8; 50_000]
        );
        assert_eq!(fs::read(inbox.join("Photos/b.jpg")).unwrap(), b"b");
        let theirs = b.store.job(&id).unwrap().unwrap();
        assert!(theirs.deferred);
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    fn touch(path: &Path, content: &[u8]) {
        fs::write(path, content).unwrap();
        // Another modification time even on coarse clocks.
        let t = std::time::SystemTime::now() + Duration::from_secs(5);
        fs::File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(t)
            .unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn changed_files_wait_for_the_senders_answer() {
        let root = manifest::tests::tempdir();
        for job in ["one", "two"] {
            let dir = root.join("src").join(job);
            fs::create_dir_all(&dir).unwrap();
            for f in ["a.txt", "b.txt", "c.txt"] {
                fs::write(dir.join(f), format!("{job} {f}")).unwrap();
            }
        }
        let (laptop, desk) = (Device::new("Laptop"), Device::new("Desk PC"));
        laptop.knows(&desk);
        let inbox = root.join("inbox");
        let (a, mut ea) = laptop.boot(&root.join("a-inbox")).await;
        let one = queue(&a, desk.id(), &[root.join("src/one")], Destination::Inbox);
        let two = queue(&a, desk.id(), &[root.join("src/two")], Destination::Inbox);
        for job in ["one", "two"] {
            touch(&root.join("src").join(job).join("a.txt"), b"edited, longer");
            fs::remove_file(root.join("src").join(job).join("c.txt")).unwrap();
        }

        let (b, _eb) = desk.boot(&inbox).await;
        connect(&a, &mut ea, &b).await;
        for id in [one, two] {
            let e = next(
                &mut ea,
                |e| matches!(e, NodeEvent::SourceChanged { id: j, .. } if *j == id),
            )
            .await;
            let NodeEvent::SourceChanged {
                changed,
                missing,
                unchanged,
                ..
            } = e
            else {
                unreachable!()
            };
            assert_eq!(changed.len(), 1);
            assert!(changed[0].path.ends_with("a.txt"));
            assert_eq!(changed[0].size_now, 14);
            assert_eq!(missing.len(), 1);
            assert!(missing[0].ends_with("c.txt"));
            assert_eq!(unchanged, 1);
        }
        assert_eq!(
            a.store.job(&one).unwrap().unwrap().state,
            JobState::SourceChanged
        );
        assert!(b.store.job(&one).unwrap().is_none(), "not offered");
        a.answer_source_changed(one, SourceChangedChoice::Later)
            .unwrap();
        assert_eq!(
            a.store.job(&one).unwrap().unwrap().state,
            JobState::SourceChanged
        );

        a.answer_source_changed(one, SourceChangedChoice::SendCurrent)
            .unwrap();
        assert_eq!(
            finished(&mut ea, one).await,
            JobState::CompletedWithErrors,
            "the missing file is skipped"
        );
        assert_eq!(
            fs::read(inbox.join("one/a.txt")).unwrap(),
            b"edited, longer"
        );
        assert!(inbox.join("one/b.txt").exists());

        a.answer_source_changed(two, SourceChangedChoice::SkipChanged)
            .unwrap();
        assert_eq!(finished(&mut ea, two).await, JobState::CompletedWithErrors);
        assert!(!inbox.join("two/a.txt").exists(), "changed: skipped");
        assert!(inbox.join("two/b.txt").exists());
        assert!(matches!(
            a.answer_source_changed(two, SourceChangedChoice::SendCurrent),
            Err(Error::InvalidState)
        ));
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn expiry_drops_jobs_that_have_not_started() {
        let root = manifest::tests::tempdir();
        fs::write(root.join("f.txt"), b"f").unwrap();
        let (a, mut ea) = node("pw", "Laptop");
        let peer = Device::new("Desk PC");
        a.store
            .upsert_device(KnownDevice {
                id: peer.id(),
                public_key: DeviceIdentity::from_secret_bytes(&peer.secret).public_key(),
                name: "Desk PC".into(),
                last_seen_unix: 1,
                accept_override: None,
                platform: String::new(),
                form_factor: String::new(),
            })
            .unwrap();
        let soon = queue(&a, peer.id(), &[root.join("f.txt")], Destination::Inbox);
        let later = queue(&a, peer.id(), &[root.join("f.txt")], Destination::Inbox);
        a.set_job_expiry(later, Some(now_unix() + 3600)).unwrap();
        a.expire_due();
        assert_eq!(
            a.store.job(&later).unwrap().unwrap().state,
            JobState::Waiting
        );
        next(&mut ea, |e| {
            matches!(e, NodeEvent::JobUpdated { job } if job.id == later && job.expires_unix.is_some())
        })
        .await;

        a.set_job_expiry(soon, Some(now_unix() - 1)).unwrap();
        assert_eq!(
            a.store.job(&soon).unwrap().unwrap().state,
            JobState::Expired
        );
        assert!(matches!(
            a.set_job_expiry(soon, None),
            Err(Error::InvalidState)
        ));
        // A job the receiver accepted is delivered whatever its expiry says.
        a.store
            .put_receiver_state(
                &later,
                &ReceiverState {
                    accepted: true,
                    ..Default::default()
                },
            )
            .unwrap();
        a.store
            .update_job(&later, &mut |j| j.expires_unix = Some(1))
            .unwrap();
        a.expire_due();
        assert_eq!(
            a.store.job(&later).unwrap().unwrap().state,
            JobState::Waiting
        );
        fs::remove_dir_all(root).unwrap();
    }

    /// Shares `root` on `b` (test nodes keep their settings in memory only, so a booted
    /// device shares its folders again with the same ids).
    fn share(b: &Shared, id: ShareId, root: &Path, upload: bool) {
        fs::create_dir_all(root).unwrap();
        b.settings.lock().unwrap().shares.shares.push(Share {
            id,
            name: root.file_name().unwrap().to_string_lossy().into_owned(),
            root: fs::canonicalize(root).unwrap(),
            audience: Audience::AllMembers,
            permissions: PermissionOverrides {
                browse: Some(true),
                download: None,
                upload: Some(upload),
                delete: Some(DeleteMode::Trash),
            },
            conflicts: None,
            backups: None,
        });
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn uploads_into_cached_shares_are_checked_again_on_delivery() {
        let root = manifest::tests::tempdir();
        fs::create_dir_all(root.join("src")).unwrap();
        fs::write(root.join("src/report.pdf"), b"pdf").unwrap();
        fs::write(root.join("src/notes.txt"), b"notes").unwrap();
        let (laptop, desk) = (Device::new("Laptop"), Device::new("Desk PC"));
        let inbox = root.join("inbox");
        let (a, mut ea) = laptop.boot(&root.join("a-inbox")).await;
        let (b, _eb) = desk.boot(&inbox).await;
        let (projects, music, photos) = (ShareId::random(), ShareId::random(), ShareId::random());
        share(&b, projects, &root.join("Projects"), true);
        share(&b, music, &root.join("Music"), true);
        share(&b, photos, &root.join("Photos"), false);

        // The share list is cached when they connect.
        connect(&a, &mut ea, &b).await;
        for _ in 0..100 {
            if a.cached_shares(&desk.id()).len() == 3 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert_eq!(a.cached_shares(&desk.id()).len(), 3);
        b.stop().await;
        drop(b);
        next(&mut ea, |e| matches!(e, NodeEvent::PeerOffline { .. })).await;

        let to = |share_id| Destination::Share {
            share_id,
            path: String::new(),
        };
        assert!(matches!(
            a.check_upload_target(&desk.id(), &to(photos)),
            Err(Error::PermissionDenied)
        ));
        assert!(matches!(
            a.check_upload_target(&desk.id(), &to(ShareId::random())),
            Err(Error::PermissionDenied)
        ));
        let report = queue(
            &a,
            desk.id(),
            &[root.join("src/report.pdf")],
            Destination::Inbox,
        );
        assert!(matches!(
            a.change_destination(report, to(photos)),
            Err(Error::PermissionDenied)
        ));
        a.change_destination(report, to(projects)).unwrap();
        // The view names the share from the cached list.
        let job = a.store.job(&report).unwrap().unwrap();
        assert_eq!(a.job_view(&job).share_name, "Projects");
        let notes = queue(&a, desk.id(), &[root.join("src/notes.txt")], to(music));

        // Meanwhile the owner takes back `upload` on Music.
        let (b, _eb) = desk.boot(&inbox).await;
        share(&b, projects, &root.join("Projects"), true);
        share(&b, music, &root.join("Music"), false);
        connect(&a, &mut ea, &b).await;
        assert_eq!(finished(&mut ea, report).await, JobState::Completed);
        assert_eq!(fs::read(root.join("Projects/report.pdf")).unwrap(), b"pdf");
        // Refused while the first job ran (its event may have gone by already).
        for _ in 0..100 {
            if a.store.job(&notes).unwrap().unwrap().state.is_finished() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert_eq!(
            a.store.job(&notes).unwrap().unwrap().state,
            JobState::Rejected
        );
        assert!(!root.join("Music/notes.txt").exists());
        assert!(matches!(
            a.change_destination(report, Destination::Inbox),
            Err(Error::InvalidState)
        ));
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }
}

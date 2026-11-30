//! Persistent state (see `docs/transfers.md` and `docs/deferred-send.md`).
//!
//! - [`KnownDevices`]: group members we have authenticated at least once, with their
//!   pinned public keys. Deferred jobs can only target these.
//! - [`Jobs`]: the pair queues in both directions, including deferred jobs waiting for
//!   an offline device, and finished jobs for history.
//!
//! - [`ReceiverStates`]: per incoming job, which files arrived, failed or are partly
//!   written, so a job continues where it stopped after a disconnect or a crash.
//!
//! [`RedbStore`] keeps everything in one `redb` file; [`MemoryStore`] is the in-memory
//! implementation for tests.

mod memory;
mod redb_store;
pub mod types;

use localdrop_core::{DeviceId, JobId, Result};
pub use memory::MemoryStore;
pub use redb_store::RedbStore;
pub use types::{
    Direction, Job, JobEntry, JobState, KnownDevice, PartialFile, ReceiverState, SourceStorage,
};

/// Registry of known group members.
pub trait KnownDevices: Send + Sync {
    /// Inserts or updates a device.
    ///
    /// Returns [`Error::KeyMismatch`](localdrop_core::Error::KeyMismatch) if a device with
    /// the same id is already stored with a different public key.
    fn upsert_device(&self, device: KnownDevice) -> Result<()>;
    /// Looks up a device.
    fn device(&self, id: &DeviceId) -> Result<Option<KnownDevice>>;
    /// All known devices.
    fn devices(&self) -> Result<Vec<KnownDevice>>;
    /// Forgets a device (and its pinned key).
    fn remove_device(&self, id: &DeviceId) -> Result<()>;
}

/// Jobs in all pair queues.
pub trait Jobs: Send + Sync {
    /// Adds a job at the end of its pair queue (its `position` is assigned here).
    fn insert_job(&self, job: Job) -> Result<()>;
    /// Looks up a job.
    fn job(&self, id: &JobId) -> Result<Option<Job>>;
    /// All jobs, active and finished.
    fn jobs(&self) -> Result<Vec<Job>>;
    /// Active jobs of one pair queue, in queue order.
    fn queue(&self, peer: &DeviceId, direction: Direction) -> Result<Vec<Job>>;
    /// Like [`Jobs::queue`], without the manifests (`entries` is empty): cheap enough to
    /// call whenever the queue may have moved.
    fn queue_headers(&self, peer: &DeviceId, direction: Direction) -> Result<Vec<Job>> {
        let mut q = self.queue(peer, direction)?;
        for j in &mut q {
            j.entries = Vec::new();
        }
        Ok(q)
    }
    /// Updates a job's state.
    fn set_state(&self, id: &JobId, state: JobState) -> Result<()>;
    /// Updates a job's progress.
    fn set_progress(&self, id: &JobId, bytes_done: u64) -> Result<()>;
    /// Changes a job in place (e.g. the receiver records where its files go).
    fn update_job(&self, id: &JobId, f: &mut dyn FnMut(&mut Job)) -> Result<()>;
    /// Moves a job to the front of its pair queue.
    fn move_to_top(&self, id: &JobId) -> Result<()>;
    /// Removes a job.
    fn remove_job(&self, id: &JobId) -> Result<()>;
}

/// Receiver state of incoming jobs.
pub trait ReceiverStates: Send + Sync {
    /// The state of one job.
    fn receiver_state(&self, id: &JobId) -> Result<Option<ReceiverState>>;
    /// Replaces the state of one job.
    fn put_receiver_state(&self, id: &JobId, state: &ReceiverState) -> Result<()>;
    /// Forgets the state of one job.
    fn remove_receiver_state(&self, id: &JobId) -> Result<()>;
    /// All stored states (for clean-up at start).
    fn receiver_states(&self) -> Result<Vec<(JobId, ReceiverState)>>;
}

/// Combined store used by the node.
pub trait Store: KnownDevices + Jobs + ReceiverStates {}
impl<T: KnownDevices + Jobs + ReceiverStates> Store for T {}

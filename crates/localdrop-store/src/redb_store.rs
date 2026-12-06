//! Persistent store in one `redb` file.
//!
//! Values are `postcard`-encoded. A job's manifest is kept apart from the rest of the
//! job, so state and progress updates (several per second) don't rewrite a manifest
//! that can hold a million entries. Progress is committed with eventual durability;
//! everything else is on disk when the call returns.

use std::path::Path;

use localdrop_core::{DeviceId, Error, JobId, Result};
use redb::{Database, Durability, ReadableTable, TableDefinition};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::{
    Direction, Job, JobEntry, Jobs, KnownDevice, KnownDevices, ReceiverState, ReceiverStates,
};

const DEVICES: TableDefinition<&[u8], &[u8]> = TableDefinition::new("devices");
/// Jobs without their entries.
const JOBS: TableDefinition<&[u8], &[u8]> = TableDefinition::new("jobs");
/// `Vec<JobEntry>` per job.
const ENTRIES: TableDefinition<&[u8], &[u8]> = TableDefinition::new("job_entries");
const RECEIVING: TableDefinition<&[u8], &[u8]> = TableDefinition::new("receiving");
const META: TableDefinition<&str, u64> = TableDefinition::new("meta");

const NEXT_POSITION: &str = "next_position";

fn db_err(e: impl std::fmt::Display) -> Error {
    Error::Io(std::io::Error::other(format!("database: {e}")))
}

fn encode<T: Serialize>(v: &T) -> Result<Vec<u8>> {
    postcard::to_stdvec(v).map_err(db_err)
}

fn decode<T: DeserializeOwned>(b: &[u8]) -> Result<T> {
    postcard::from_bytes(b).map_err(db_err)
}

/// A [`KnownDevice`] as written before `platform` and `form_factor` were added.
#[derive(serde::Deserialize)]
struct KnownDeviceV1 {
    id: DeviceId,
    public_key: localdrop_core::PublicKey,
    name: String,
    last_seen_unix: u64,
    accept_override: Option<localdrop_core::AcceptPolicy>,
}

/// Reads a device record of any version.
fn decode_device(b: &[u8]) -> Result<KnownDevice> {
    decode(b).or_else(|e| {
        let Ok(d) = decode::<KnownDeviceV1>(b) else {
            return Err(e);
        };
        Ok(KnownDevice {
            id: d.id,
            public_key: d.public_key,
            name: d.name,
            last_seen_unix: d.last_seen_unix,
            accept_override: d.accept_override,
            platform: String::new(),
            form_factor: String::new(),
        })
    })
}

/// [`KnownDevices`] + [`Jobs`] + [`ReceiverStates`] in a `redb` database file.
pub struct RedbStore {
    db: Database,
}

impl std::fmt::Debug for RedbStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RedbStore").finish_non_exhaustive()
    }
}

impl RedbStore {
    /// Opens (or creates) the database at `path`.
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let db = Database::create(path).map_err(db_err)?;
        let tx = db.begin_write().map_err(db_err)?;
        {
            tx.open_table(DEVICES).map_err(db_err)?;
            tx.open_table(JOBS).map_err(db_err)?;
            tx.open_table(ENTRIES).map_err(db_err)?;
            tx.open_table(RECEIVING).map_err(db_err)?;
            tx.open_table(META).map_err(db_err)?;
        }
        tx.commit().map_err(db_err)?;
        Ok(Self { db })
    }

    fn get<T: DeserializeOwned>(
        &self,
        table: TableDefinition<&[u8], &[u8]>,
        key: &[u8],
    ) -> Result<Option<T>> {
        self.get_with(table, key, decode)
    }

    fn get_with<T>(
        &self,
        table: TableDefinition<&[u8], &[u8]>,
        key: &[u8],
        decode: fn(&[u8]) -> Result<T>,
    ) -> Result<Option<T>> {
        let tx = self.db.begin_read().map_err(db_err)?;
        let t = tx.open_table(table).map_err(db_err)?;
        t.get(key)
            .map_err(db_err)?
            .map(|v| decode(v.value()))
            .transpose()
    }

    fn all<T: DeserializeOwned>(&self, table: TableDefinition<&[u8], &[u8]>) -> Result<Vec<T>> {
        self.all_with(table, decode)
    }

    fn all_with<T>(
        &self,
        table: TableDefinition<&[u8], &[u8]>,
        decode: fn(&[u8]) -> Result<T>,
    ) -> Result<Vec<T>> {
        let tx = self.db.begin_read().map_err(db_err)?;
        let t = tx.open_table(table).map_err(db_err)?;
        let mut out = Vec::new();
        for row in t.iter().map_err(db_err)? {
            let (_, v) = row.map_err(db_err)?;
            out.push(decode(v.value())?);
        }
        Ok(out)
    }

    fn put<T: Serialize>(
        &self,
        table: TableDefinition<&[u8], &[u8]>,
        key: &[u8],
        value: &T,
    ) -> Result<()> {
        let bytes = encode(value)?;
        let tx = self.db.begin_write().map_err(db_err)?;
        tx.open_table(table)
            .map_err(db_err)?
            .insert(key, bytes.as_slice())
            .map_err(db_err)?;
        tx.commit().map_err(db_err)
    }

    fn remove(&self, tables: &[TableDefinition<&[u8], &[u8]>], key: &[u8]) -> Result<()> {
        let tx = self.db.begin_write().map_err(db_err)?;
        for t in tables {
            tx.open_table(*t)
                .map_err(db_err)?
                .remove(key)
                .map_err(db_err)?;
        }
        tx.commit().map_err(db_err)
    }

    /// Reads, changes and writes back a job header in one transaction.
    fn change_job(
        &self,
        id: &JobId,
        durability: Durability,
        f: impl FnOnce(&mut Job),
    ) -> Result<()> {
        let mut tx = self.db.begin_write().map_err(db_err)?;
        tx.set_durability(durability);
        {
            let mut t = tx.open_table(JOBS).map_err(db_err)?;
            let mut job: Job = match t.get(id.0.as_slice()).map_err(db_err)? {
                Some(v) => decode(v.value())?,
                None => return Err(Error::NotFound),
            };
            f(&mut job);
            let bytes = encode(&job)?;
            t.insert(id.0.as_slice(), bytes.as_slice())
                .map_err(db_err)?;
        }
        tx.commit().map_err(db_err)
    }

    fn headers(&self) -> Result<Vec<Job>> {
        self.all(JOBS)
    }

    fn with_entries(&self, mut job: Job) -> Result<Job> {
        job.entries = self
            .get::<Vec<JobEntry>>(ENTRIES, &job.id.0)?
            .unwrap_or_default();
        Ok(job)
    }
}

impl KnownDevices for RedbStore {
    fn upsert_device(&self, device: KnownDevice) -> Result<()> {
        if let Some(existing) = self.device(&device.id)? {
            if existing.public_key != device.public_key {
                return Err(Error::KeyMismatch(device.id));
            }
        }
        self.put(DEVICES, &device.id.0, &device)
    }

    fn device(&self, id: &DeviceId) -> Result<Option<KnownDevice>> {
        self.get_with(DEVICES, &id.0, decode_device)
    }

    fn devices(&self) -> Result<Vec<KnownDevice>> {
        self.all_with(DEVICES, decode_device)
    }

    fn remove_device(&self, id: &DeviceId) -> Result<()> {
        self.remove(&[DEVICES], &id.0)
    }
}

impl Jobs for RedbStore {
    fn insert_job(&self, mut job: Job) -> Result<()> {
        let entries = std::mem::take(&mut job.entries);
        let entries = encode(&entries)?;
        let tx = self.db.begin_write().map_err(db_err)?;
        {
            let mut jobs = tx.open_table(JOBS).map_err(db_err)?;
            if jobs.get(job.id.0.as_slice()).map_err(db_err)?.is_some() {
                return Err(Error::Protocol(format!("duplicate job id {}", job.id)));
            }
            let mut meta = tx.open_table(META).map_err(db_err)?;
            let next = meta
                .get(NEXT_POSITION)
                .map_err(db_err)?
                .map_or(0, |v| v.value())
                + 1;
            meta.insert(NEXT_POSITION, next).map_err(db_err)?;
            // Positions start high so that `move_to_top` can always go below them.
            job.position = u64::MAX / 2 + next;
            let header = encode(&job)?;
            jobs.insert(job.id.0.as_slice(), header.as_slice())
                .map_err(db_err)?;
            tx.open_table(ENTRIES)
                .map_err(db_err)?
                .insert(job.id.0.as_slice(), entries.as_slice())
                .map_err(db_err)?;
        }
        tx.commit().map_err(db_err)
    }

    fn job(&self, id: &JobId) -> Result<Option<Job>> {
        self.get::<Job>(JOBS, &id.0)?
            .map(|j| self.with_entries(j))
            .transpose()
    }

    fn jobs(&self) -> Result<Vec<Job>> {
        self.headers()?
            .into_iter()
            .map(|j| self.with_entries(j))
            .collect()
    }

    fn queue(&self, peer: &DeviceId, direction: Direction) -> Result<Vec<Job>> {
        self.queue_headers(peer, direction)?
            .into_iter()
            .map(|j| self.with_entries(j))
            .collect()
    }

    fn queue_headers(&self, peer: &DeviceId, direction: Direction) -> Result<Vec<Job>> {
        let mut v: Vec<_> = self
            .headers()?
            .into_iter()
            .filter(|j| &j.peer == peer && j.direction == direction && j.state.is_active())
            .collect();
        v.sort_by_key(|j| (j.position, j.created_unix));
        Ok(v)
    }

    fn set_state(&self, id: &JobId, state: crate::JobState) -> Result<()> {
        self.change_job(id, Durability::Immediate, |j| j.state = state)
    }

    fn set_progress(&self, id: &JobId, bytes_done: u64) -> Result<()> {
        self.change_job(id, Durability::Eventual, |j| j.bytes_done = bytes_done)
    }

    fn update_job(&self, id: &JobId, f: &mut dyn FnMut(&mut Job)) -> Result<()> {
        let mut job = self.job(id)?.ok_or(Error::NotFound)?;
        let (position, created) = (job.position, job.created_unix);
        f(&mut job);
        (job.position, job.created_unix) = (position, created);
        let entries = encode(&std::mem::take(&mut job.entries))?;
        let header = encode(&job)?;
        let tx = self.db.begin_write().map_err(db_err)?;
        tx.open_table(JOBS)
            .map_err(db_err)?
            .insert(id.0.as_slice(), header.as_slice())
            .map_err(db_err)?;
        tx.open_table(ENTRIES)
            .map_err(db_err)?
            .insert(id.0.as_slice(), entries.as_slice())
            .map_err(db_err)?;
        tx.commit().map_err(db_err)
    }

    fn move_to_top(&self, id: &JobId) -> Result<()> {
        let job = self.get::<Job>(JOBS, &id.0)?.ok_or(Error::NotFound)?;
        let min = self
            .headers()?
            .iter()
            .filter(|j| j.peer == job.peer && j.direction == job.direction)
            .map(|j| j.position)
            .min()
            .unwrap_or(u64::MAX / 2);
        self.change_job(id, Durability::Immediate, |j| {
            j.position = min.saturating_sub(1);
        })
    }

    fn remove_job(&self, id: &JobId) -> Result<()> {
        self.remove(&[JOBS, ENTRIES, RECEIVING], &id.0)
    }
}

impl ReceiverStates for RedbStore {
    fn receiver_state(&self, id: &JobId) -> Result<Option<ReceiverState>> {
        self.get(RECEIVING, &id.0)
    }

    fn put_receiver_state(&self, id: &JobId, state: &ReceiverState) -> Result<()> {
        self.put(RECEIVING, &id.0, state)
    }

    fn remove_receiver_state(&self, id: &JobId) -> Result<()> {
        self.remove(&[RECEIVING], &id.0)
    }

    fn receiver_states(&self) -> Result<Vec<(JobId, ReceiverState)>> {
        let tx = self.db.begin_read().map_err(db_err)?;
        let t = tx.open_table(RECEIVING).map_err(db_err)?;
        let mut out = Vec::new();
        for row in t.iter().map_err(db_err)? {
            let (k, v) = row.map_err(db_err)?;
            let id: [u8; 16] = k.value().try_into().map_err(db_err)?;
            out.push((JobId(id), decode(v.value())?));
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use localdrop_core::{DeviceIdentity, PublicKey};
    use localdrop_protocol::{Destination, EntryKind, ManifestEntry};

    use super::*;
    use crate::{JobState, PartialFile, SourceStorage};

    fn path() -> std::path::PathBuf {
        std::env::temp_dir().join(format!("ld-redb-{}.redb", JobId::random()))
    }

    fn device(pk: PublicKey) -> KnownDevice {
        KnownDevice {
            id: pk.device_id(),
            public_key: pk,
            name: "dev".into(),
            last_seen_unix: 1,
            accept_override: None,
            platform: "windows".into(),
            form_factor: "laptop".into(),
        }
    }

    #[test]
    fn reads_devices_written_before_platform() {
        #[derive(serde::Serialize)]
        struct Old {
            id: DeviceId,
            public_key: PublicKey,
            name: String,
            last_seen_unix: u64,
            accept_override: Option<localdrop_core::AcceptPolicy>,
        }
        let d = device(DeviceIdentity::generate().public_key());
        let old = encode(&Old {
            id: d.id,
            public_key: d.public_key,
            name: d.name.clone(),
            last_seen_unix: d.last_seen_unix,
            accept_override: None,
        })
        .unwrap();
        let read = decode_device(&old).unwrap();
        assert_eq!(read.name, d.name);
        assert_eq!(
            (read.platform.as_str(), read.form_factor.as_str()),
            ("", "")
        );
        assert_eq!(decode_device(&encode(&d).unwrap()).unwrap(), d);
    }

    fn job(peer: DeviceId, direction: Direction, files: u32) -> Job {
        Job {
            id: JobId::random(),
            peer,
            direction,
            name: "job".into(),
            destination: Destination::Inbox,
            deferred: false,
            entries: (0..files)
                .map(|i| JobEntry {
                    manifest: ManifestEntry {
                        index: i,
                        path: format!("f{i}"),
                        kind: EntryKind::File,
                        size: 1,
                        mtime_unix_ms: 0,
                        executable: false,
                    },
                    local_path: None,
                })
                .collect(),
            storage: SourceStorage::Reference,
            total_bytes: u64::from(files),
            bytes_done: 0,
            position: 0,
            created_unix: 0,
            expires_unix: None,
            state: JobState::Waiting,
        }
    }

    #[test]
    fn everything_survives_reopening() {
        let p = path();
        let peer = DeviceId([1; 16]);
        let (a, b) = (
            job(peer, Direction::Outgoing, 3),
            job(peer, Direction::Outgoing, 0),
        );
        let pk = DeviceIdentity::generate().public_key();
        {
            let s = RedbStore::open(&p).unwrap();
            s.upsert_device(device(pk)).unwrap();
            let mut forged = device(DeviceIdentity::generate().public_key());
            forged.id = pk.device_id();
            assert!(matches!(
                s.upsert_device(forged),
                Err(Error::KeyMismatch(_))
            ));
            s.insert_job(a.clone()).unwrap();
            s.insert_job(b.clone()).unwrap();
            assert!(s.insert_job(a.clone()).is_err());
            s.set_progress(&a.id, 2).unwrap();
            s.set_state(&a.id, JobState::InProgress).unwrap();
            s.move_to_top(&b.id).unwrap();
            let mut st = ReceiverState::default();
            st.partial.insert(
                1,
                PartialFile {
                    temp: "x.ldpart".into(),
                    segments: vec![[7; 32]],
                },
            );
            s.put_receiver_state(&a.id, &st).unwrap();
        }
        let s = RedbStore::open(&p).unwrap();
        assert_eq!(s.devices().unwrap().len(), 1);
        let q = s.queue(&peer, Direction::Outgoing).unwrap();
        assert_eq!(q.iter().map(|j| j.id).collect::<Vec<_>>(), [b.id, a.id]);
        assert_eq!(q[1].entries, a.entries);
        assert_eq!((q[1].bytes_done, q[1].state), (2, JobState::InProgress));
        assert!(
            s.queue_headers(&peer, Direction::Outgoing).unwrap()[1]
                .entries
                .is_empty()
        );
        let states = s.receiver_states().unwrap();
        assert_eq!(states.len(), 1);
        assert_eq!(states[0].1.partial[&1].segments, vec![[7; 32]]);

        s.update_job(&a.id, &mut |j| j.entries.truncate(1)).unwrap();
        assert_eq!(s.job(&a.id).unwrap().unwrap().entries.len(), 1);
        s.remove_job(&a.id).unwrap();
        assert!(s.job(&a.id).unwrap().is_none());
        assert!(s.receiver_state(&a.id).unwrap().is_none());
        assert!(matches!(
            s.set_state(&a.id, JobState::Waiting),
            Err(Error::NotFound)
        ));
        drop(s);
        let _ = std::fs::remove_file(p);
    }
}

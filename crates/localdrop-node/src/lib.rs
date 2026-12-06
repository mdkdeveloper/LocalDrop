//! The LocalDrop node: ties discovery, transport, protocol and storage together.
//!
//! This is the single entry point for front-ends. The Flutter app calls it through
//! `flutter_rust_bridge`, so the public API sticks to owned, FFI-friendly types
//! ([`api`]) and one event channel ([`NodeEvent`]) instead of callbacks. The full
//! surface, including what later milestones fill in, is described in `docs/node-api.md`.
//!
//! With the `fake` feature, [`fake`] provides scripted events for UI work without a
//! network.

pub mod api;
mod config;
mod connections;
mod events;
#[cfg(feature = "fake")]
pub mod fake;
#[cfg(all(feature = "system-keys", not(target_os = "android")))]
mod keys;
mod manifest;
mod network;
mod outbox;
mod requests;
mod sealed;
pub mod settings;
mod transfers;
mod uploads;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{SystemTime, UNIX_EPOCH};

pub use api::{
    AcceptAnswer, BackupSetView, ChangedFile, ConflictMode, Destination, DeviceView, FileState,
    FileView, GroupInfo, JobAction, JobView, NetworkTrust, NetworkView, Presence, SendRequest,
    SourceChangedChoice, SourceChanges,
};
pub use config::{NodeConfig, OutboxStorage};
pub use events::NodeEvent;
use localdrop_core::{
    AcceptPolicy, DeviceId, DeviceIdentity, Error, GroupConfig, GroupKey, JobId, Result, ShareId,
};
pub use localdrop_discovery::NetworkKey;
pub use localdrop_discovery::net::set_wifi_name;
pub use localdrop_fs::{
    Audience, ConflictPolicy, PermissionOverrides, Permissions, Restored, Retention, SetKind, Share,
};
use localdrop_protocol::{Cursor, DirEntry, Request, Response, SearchHit};
pub use localdrop_protocol::{DeleteMode, EntryKind, FileFailReason, ShareInfo, SkipReason};
pub use localdrop_protocol::{local_form_factor, local_platform, set_form_factor};
pub use localdrop_store::{Direction, JobState};
use localdrop_store::{Job, SourceStorage, Store};
pub use settings::{
    AppPrefs, CloseAction, DeviceFolders, NetworkSelection, NotifyPrefs, OnNewNetwork, PeerShares,
    SecretStore, Settings, StateDir, ThemeMode,
};
use tokio::sync::mpsc;

use crate::network::{Shared, key_matches};
use crate::transfers::{LinkCmd, ReceiveConfig};

/// Joins (or re-joins) a group in `dir` (the join form, `join` / `d-join`): checks the
/// password rule, derives the key (slow: Argon2id, run it off the UI thread), keeps or
/// creates the device identity and saves everything. With `trust_this_network`, the
/// Wi-Fi/Ethernet networks connected now (those with a default gateway) are trusted.
/// Returns the group and the labels of the networks it trusted.
pub fn join_group(
    dir: &StateDir,
    group_name: &str,
    password: &str,
    device_name: &str,
    trust_this_network: bool,
    kdf: localdrop_core::KdfParams,
) -> Result<(GroupInfo, Vec<String>)> {
    if password.chars().count() < localdrop_core::MIN_PASSWORD_LEN {
        return Err(Error::InvalidPassword("use at least 10 characters"));
    }
    let device_name = device_name.trim();
    if device_name.is_empty() {
        return Err(Error::InvalidState);
    }
    let joined = dir.init(
        group_name,
        password,
        |g| Settings::new(device_name, g.name()),
        kdf,
    )?;
    let mut settings = joined.settings;
    let mut trusted = Vec::new();
    if trust_this_network {
        for i in localdrop_discovery::net::list_interfaces() {
            if i.class.usable_by_default() && i.gateway_ip.is_some() {
                let id = localdrop_discovery::net::network_id(&i);
                settings.set_trust(
                    id.key,
                    &id.default_label,
                    id.kind,
                    id.weak,
                    NetworkTrust::Trusted,
                );
                trusted.push(id.default_label);
            }
        }
        dir.save_settings(&settings)?;
    }
    Ok((
        GroupInfo {
            name: joined.group.name().to_owned(),
            fingerprint: joined.key.fingerprint(),
        },
        trusted,
    ))
}

/// A running (or not yet started) LocalDrop node.
pub struct Node {
    config: NodeConfig,
    identity: DeviceIdentity,
    group: GroupConfig,
    store: Arc<dyn Store>,
    events_tx: mpsc::UnboundedSender<NodeEvent>,
    shared: Arc<Shared>,
}

impl Node {
    /// Creates a node for a joined group with settings kept in memory only. Returns the
    /// node and the receiver for its events.
    pub fn new(
        config: NodeConfig,
        identity: DeviceIdentity,
        group: GroupConfig,
        group_key: GroupKey,
        store: Arc<dyn Store>,
    ) -> (Self, mpsc::UnboundedReceiver<NodeEvent>) {
        let settings = Settings::new(config.device_name.clone(), group.name());
        Self::build(config, identity, group, group_key, store, settings, None)
    }

    /// Opens the node of a joined [`StateDir`] with its persistent store
    /// (`state.redb` in the same folder): known devices, queues, history and the state
    /// of incoming jobs survive restarts. Only one process can have it open.
    pub fn open_persistent(dir: StateDir) -> Result<(Self, mpsc::UnboundedReceiver<NodeEvent>)> {
        let store = localdrop_store::RedbStore::open(dir.path().join("state.redb"))?;
        Self::open(dir, Arc::new(store))
    }

    /// Opens the node of a joined [`StateDir`]; settings changes are saved there.
    pub fn open(
        dir: StateDir,
        store: Arc<dyn Store>,
    ) -> Result<(Self, mpsc::UnboundedReceiver<NodeEvent>)> {
        let joined = dir.load()?;
        let mut config = NodeConfig::new(joined.settings.device_name.clone());
        config.listen_port = joined.settings.listen_port;
        config.inbox_dir = joined
            .settings
            .inbox_dir
            .clone()
            .unwrap_or_else(|| dir.default_inbox());
        config
            .deferred_inbox_dir
            .clone_from(&joined.settings.deferred_inbox_dir);
        config.accept.default = joined.settings.accept_default;
        Ok(Self::build(
            config,
            joined.identity,
            joined.group,
            joined.key,
            store,
            joined.settings,
            Some(dir),
        ))
    }

    fn build(
        config: NodeConfig,
        identity: DeviceIdentity,
        group: GroupConfig,
        group_key: GroupKey,
        store: Arc<dyn Store>,
        settings: Settings,
        dir: Option<StateDir>,
    ) -> (Self, mpsc::UnboundedReceiver<NodeEvent>) {
        let (events_tx, events_rx) = mpsc::unbounded_channel();
        let shared = Self::shared(
            Shared::new(
                settings,
                dir,
                events_tx.clone(),
                DeviceIdentity::from_secret_bytes(&identity.secret_bytes()),
                group_key.clone(),
                Arc::clone(&store),
            ),
            &config,
        );
        (
            Self {
                config,
                identity,
                group,
                store,
                events_tx,
                shared,
            },
            events_rx,
        )
    }

    fn shared(shared: Shared, config: &NodeConfig) -> Arc<Shared> {
        let per_device = shared
            .settings
            .lock()
            .expect("poisoned")
            .device_folders
            .iter()
            .map(|f| (f.device, f.clone()))
            .collect();
        *shared.recv_cfg.lock().expect("poisoned") = ReceiveConfig {
            inbox_dir: config.inbox_dir.clone(),
            deferred_inbox_dir: config.deferred_inbox_dir.clone(),
            job_subfolder: config.job_subfolder,
            accept: config.accept.clone(),
            per_device,
        };
        Arc::new(shared)
    }

    // -- Lifecycle ----------------------------------------------------------------------

    /// This device's id.
    pub fn device_id(&self) -> DeviceId {
        self.identity.device_id()
    }

    /// Node configuration.
    pub fn config(&self) -> &NodeConfig {
        &self.config
    }

    /// A copy of the current settings.
    pub fn settings(&self) -> Settings {
        self.shared.settings.lock().expect("poisoned").clone()
    }

    /// Starts the QUIC endpoint and discovery on the trusted networks, connects to the
    /// group members it finds and watches for network changes. Must be called inside a
    /// tokio runtime. Queue delivery follows in M3.
    pub async fn start(&self) -> Result<()> {
        if self.shared.left.load(Ordering::SeqCst) {
            return Err(Error::InvalidState);
        }
        self.shared.recover();
        self.shared.expire_due();
        self.shared.start().await;
        Ok(())
    }

    /// Stops all network activity. Queues are kept.
    pub async fn stop(&self) -> Result<()> {
        self.shared.stop().await;
        Ok(())
    }

    /// The discovery switch on the main screen. Lasts until the next network change or
    /// restart; then *Discovery at launch* applies again.
    pub async fn set_discovery(&self, on: bool) -> Result<()> {
        self.shared.discovery_on.store(on, Ordering::SeqCst);
        self.shared.reconcile().await;
        Ok(())
    }

    /// Whether the discovery switch is on.
    pub fn discovery_on(&self) -> bool {
        self.shared.discovery_on.load(Ordering::SeqCst)
    }

    /// *Visible to your group*: announce, or only browse.
    pub async fn set_visible(&self, visible: bool) -> Result<()> {
        self.update_settings(|s| s.visible = visible)?;
        self.shared.reconcile().await;
        Ok(())
    }

    /// Renames this device. Devices that are connected now see the new name after the
    /// next reconnect; new connections send it in `Hello` right away.
    pub fn set_device_name(&self, name: String) -> Result<()> {
        let name = name.trim().to_owned();
        if name.is_empty() || name.len() > 64 {
            return Err(Error::InvalidState);
        }
        self.update_settings(|s| s.device_name = name.clone())?;
        if let Some(ep) = self.shared.endpoint.lock().expect("poisoned").as_ref() {
            ep.set_device_name(name);
        }
        Ok(())
    }

    /// The fixed listening port, or 0 for a random port at every start (the default;
    /// avoids linking announcements over time).
    pub fn fixed_port(&self) -> u16 {
        self.settings().listen_port
    }

    /// Sets a fixed listening port (0 = random). A running node restarts its endpoint
    /// and discovery so the new port is used and announced; connections reconnect.
    /// A fixed port makes *Connect by address* work without typing the port when it is
    /// 47474.
    pub async fn set_fixed_port(&self, port: u16) -> Result<()> {
        if port != 0 && port < 1024 {
            return Err(Error::InvalidState);
        }
        if self.fixed_port() == port {
            return Ok(());
        }
        self.update_settings(|s| s.listen_port = port)?;
        if self.shared.is_started().await {
            self.shared.stop().await;
            self.shared.start().await;
        }
        Ok(())
    }

    /// Where pushed files land now.
    pub fn inbox_dir(&self) -> PathBuf {
        self.shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .inbox_dir
            .clone()
    }

    /// Changes where pushed files land (saved in the settings). Jobs that are already
    /// being received keep their folder.
    pub fn set_inbox_dir(&self, dir: PathBuf) -> Result<()> {
        self.update_settings(|s| s.inbox_dir = Some(dir.clone()))?;
        self.shared.recv_cfg.lock().expect("poisoned").inbox_dir = dir;
        Ok(())
    }

    /// Where files from senders' offline queues land; `None` = like the inbox.
    pub fn deferred_inbox_dir(&self) -> Option<PathBuf> {
        self.shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .deferred_inbox_dir
            .clone()
    }

    /// Sets where files from offline queues land (`None` = like the inbox); saved.
    pub fn set_deferred_inbox_dir(&self, dir: Option<PathBuf>) -> Result<()> {
        self.update_settings(|s| s.deferred_inbox_dir.clone_from(&dir))?;
        self.shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .deferred_inbox_dir = dir;
        Ok(())
    }

    /// The incoming accept policy for devices without an override.
    pub fn default_accept(&self) -> AcceptPolicy {
        self.shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .accept
            .default
    }

    /// Sets the incoming accept policy for devices without an override; saved.
    pub fn set_default_accept(&self, policy: AcceptPolicy) -> Result<()> {
        self.update_settings(|s| s.accept_default = policy)?;
        self.shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .accept
            .default = policy;
        Ok(())
    }

    /// A device's own receive folders (both `None` = like the app settings).
    pub fn device_folders(&self, device: DeviceId) -> settings::DeviceFolders {
        self.shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .per_device
            .get(&device)
            .cloned()
            .unwrap_or(settings::DeviceFolders {
                device,
                inbox_dir: None,
                deferred_inbox_dir: None,
            })
    }

    /// Sets a known device's own receive folders; saved. Jobs already being received
    /// keep their folder.
    pub fn set_device_folders(&self, folders: settings::DeviceFolders) -> Result<()> {
        if self.store.device(&folders.device)?.is_none() {
            return Err(Error::UnknownDevice(folders.device));
        }
        let clear = folders.inbox_dir.is_none() && folders.deferred_inbox_dir.is_none();
        self.update_settings(|s| {
            s.device_folders.retain(|f| f.device != folders.device);
            if !clear {
                s.device_folders.push(folders.clone());
            }
        })?;
        let mut cfg = self.shared.recv_cfg.lock().expect("poisoned");
        if clear {
            cfg.per_device.remove(&folders.device);
        } else {
            cfg.per_device.insert(folders.device, folders);
        }
        Ok(())
    }

    /// Settings of the app around the node (theme, startup, notifications).
    pub fn app_prefs(&self) -> settings::AppPrefs {
        self.shared.settings.lock().expect("poisoned").app
    }

    /// Saves the app's settings.
    pub fn set_app_prefs(&self, prefs: settings::AppPrefs) -> Result<()> {
        self.update_settings(|s| s.app = prefs)
    }

    /// How the app's views were left, as the app saved it (empty: never saved).
    pub fn ui_layout(&self) -> String {
        self.shared
            .settings
            .lock()
            .expect("poisoned")
            .ui_layout
            .clone()
    }

    /// Keeps the app's view layout (opaque to the node).
    pub fn set_ui_layout(&self, layout: String) -> Result<()> {
        self.update_settings(|s| s.ui_layout = layout)
    }

    // -- Group --------------------------------------------------------------------------

    /// Group name and fingerprint.
    pub fn group_info(&self) -> GroupInfo {
        GroupInfo {
            name: self.group.name().to_owned(),
            fingerprint: self.shared.group_key().fingerprint(),
        }
    }

    /// Changes the group password (docs/security.md#changing-the-password).
    ///
    /// `current` is checked by deriving the key again and comparing it with the stored
    /// one (`Error::InvalidPassword` if wrong); `new` needs at least
    /// [`MIN_PASSWORD_LEN`](localdrop_core::MIN_PASSWORD_LEN) characters. Devices that
    /// don't get the new password drop out; known devices and queues are kept. Returns
    /// the new fingerprint.
    pub async fn change_password(&self, current: String, new: String) -> Result<GroupInfo> {
        if new.chars().count() < localdrop_core::MIN_PASSWORD_LEN {
            return Err(Error::InvalidPassword("use at least 10 characters"));
        }
        if new == current {
            return Err(Error::InvalidPassword("the new password is the same"));
        }
        let kdf = self.settings().kdf;
        let group = self.group.clone();
        let (old, fresh) = tokio::task::spawn_blocking(move || {
            Ok::<_, Error>((
                GroupKey::derive(&group, &current, kdf)?,
                GroupKey::derive(&group, &new, kdf)?,
            ))
        })
        .await
        .map_err(|e| Error::Kdf(e.to_string()))??;
        if !old.same_as(&self.shared.group_key()) {
            return Err(Error::InvalidPassword("the current password is wrong"));
        }
        if let Some(dir) = &self.shared.state_dir {
            dir.save_key(&fresh)?;
        }
        tracing::info!(fingerprint = %fresh.fingerprint(), "group password changed");
        self.shared.change_key(fresh).await;
        Ok(self.group_info())
    }

    /// Leaves the group (docs/security.md#leaving-the-group): stops discovery and all
    /// connections and deletes the group key. With `keep_queue` false, queued outgoing
    /// jobs are cancelled; with `forget_devices`, known devices and their pinned keys are
    /// removed. Files, shares, backups and trusted networks are not touched. The node
    /// can't be started again; the front-end goes back to joining.
    pub async fn leave_group(&self, keep_queue: bool, forget_devices: bool) -> Result<()> {
        self.shared.left.store(true, Ordering::SeqCst);
        self.shared.stop().await;
        if !keep_queue {
            for job in self.store.jobs()? {
                if job.direction == Direction::Outgoing && job.state.is_active() {
                    self.job_action(job.id, JobAction::Cancel)?;
                }
            }
        }
        if forget_devices {
            for d in self.store.devices()? {
                self.store.remove_device(&d.id)?;
            }
        }
        if let Some(dir) = &self.shared.state_dir {
            dir.forget_group()?;
        }
        tracing::info!(keep_queue, forget_devices, "left the group");
        Ok(())
    }

    // -- Devices ------------------------------------------------------------------------

    /// Known devices, plus group members discovered but not yet authenticated (named by
    /// their short id until the handshake tells their name, M2).
    pub fn devices(&self) -> Result<Vec<DeviceView>> {
        let found = self.shared.peers.lock().expect("poisoned").clone();
        let online: std::collections::HashMap<DeviceId, String> = self
            .shared
            .sessions
            .lock()
            .expect("poisoned")
            .iter()
            .filter(|(_, s)| !s.is_closed())
            .map(|(id, s)| (*id, s.peer().name.clone()))
            .collect();
        let mut out: Vec<DeviceView> = self
            .store
            .devices()?
            .into_iter()
            .map(|d| {
                Ok(DeviceView {
                    queued_jobs: self.store.queue(&d.id, Direction::Outgoing)?.len() as u32,
                    presence: if online.contains_key(&d.id) {
                        Presence::Online
                    } else if found.contains_key(&d.id) {
                        Presence::Found
                    } else {
                        Presence::Offline
                    },
                    id: d.id,
                    name: d.name,
                    last_seen_unix: d.last_seen_unix,
                    accept_override: d.accept_override,
                    platform: d.platform,
                    form_factor: d.form_factor,
                })
            })
            .collect::<Result<_>>()?;
        for id in found.keys() {
            if !out.iter().any(|d| &d.id == id) {
                out.push(DeviceView {
                    id: *id,
                    name: format!("Device {}", &id.to_string()[..8]),
                    presence: Presence::Found,
                    last_seen_unix: 0,
                    accept_override: None,
                    queued_jobs: 0,
                    platform: String::new(),
                    form_factor: String::new(),
                });
            }
        }
        Ok(out)
    }

    /// Addresses a discovered peer announced (empty if not on the network).
    pub fn peer_addrs(&self, device: DeviceId) -> Vec<std::net::SocketAddr> {
        self.shared
            .peers
            .lock()
            .expect("poisoned")
            .get(&device)
            .cloned()
            .unwrap_or_default()
    }

    /// Sets or clears a device's accept override (`None` = like the app default).
    pub fn set_device_accept(&self, device: DeviceId, policy: Option<AcceptPolicy>) -> Result<()> {
        let mut d = self
            .store
            .device(&device)?
            .ok_or(Error::UnknownDevice(device))?;
        d.accept_override = policy;
        self.store.upsert_device(d)
    }

    /// Forgets a device and its pinned key. Its queued jobs are cancelled.
    pub fn forget_device(&self, device: DeviceId) -> Result<()> {
        for job in self.store.queue(&device, Direction::Outgoing)? {
            self.job_action(job.id, JobAction::Cancel)?;
        }
        self.shared.forget_shares(&device);
        if self
            .shared
            .recv_cfg
            .lock()
            .expect("poisoned")
            .per_device
            .remove(&device)
            .is_some()
        {
            self.update_settings(|s| s.device_folders.retain(|f| f.device != device))?;
        }
        self.store.remove_device(&device)
    }

    /// *Connect by address*: `ip[:port]` or a host name; without a port the device must
    /// listen on the fixed port 47474. The address must be on a trusted network (the
    /// other side only accepts connections from its active subnets). With `remember`, the
    /// address is tried again at every start. Returns the device that answered.
    pub async fn connect_address(&self, address: String, remember: bool) -> Result<DeviceId> {
        let id = self.shared.connect_address(&address).await?;
        if remember {
            let a = address.trim().to_owned();
            self.update_settings(|s| {
                if !s.remembered_addresses.contains(&a) {
                    s.remembered_addresses.push(a);
                }
            })?;
        }
        Ok(id)
    }

    /// Sends `Ping` over the device's connection and returns the round-trip time.
    pub async fn ping(&self, device: DeviceId) -> Result<std::time::Duration> {
        let s = self
            .shared
            .session(&device)
            .ok_or(Error::Transport("not connected".into()))?;
        s.ping().await
    }

    /// The UDP port the QUIC endpoint listens on (announced to the group), once started.
    pub fn listen_port(&self) -> Option<u16> {
        self.shared
            .endpoint
            .lock()
            .expect("poisoned")
            .as_ref()
            .and_then(|e| e.local_addr().ok())
            .map(|a| a.port())
    }

    // -- Networks -----------------------------------------------------------------------

    /// Connected networks (trusted or not) and remembered ones.
    pub fn networks(&self) -> Result<Vec<NetworkView>> {
        Ok(self.shared.current_plan().0.views)
    }

    /// Trusts or distrusts a network, by its key (full hex, or the first 8 characters).
    /// The network must be connected or remembered.
    pub async fn set_network_trust(&self, key: String, trust: NetworkTrust) -> Result<()> {
        let (_, conns) = self.shared.current_plan();
        let connected = conns.into_iter().find(|c| key_matches(&c.id.key, &key));
        self.update_settings(|s| {
            if let Some(c) = &connected {
                let label = s
                    .network(&c.id.key)
                    .map_or_else(|| c.id.default_label.clone(), |n| n.label.clone());
                s.set_trust(c.id.key, &label, c.id.kind, c.id.weak, trust);
                Ok(())
            } else if let Some(n) = s
                .known_networks
                .iter_mut()
                .find(|n| key_matches(&n.key, &key))
            {
                n.trust = trust;
                Ok(())
            } else {
                Err(Error::NotFound)
            }
        })??;
        self.shared.reconcile().await;
        Ok(())
    }

    /// Renames a remembered network.
    pub fn rename_network(&self, key: String, label: String) -> Result<()> {
        self.update_settings(|s| {
            s.known_networks
                .iter_mut()
                .find(|n| key_matches(&n.key, &key))
                .map(|n| n.label = label)
                .ok_or(Error::NotFound)
        })?
    }

    /// Forgets a remembered network (it is asked about again next time).
    pub fn forget_network(&self, key: String) -> Result<()> {
        self.update_settings(|s| s.known_networks.retain(|n| !key_matches(&n.key, &key)))
    }

    /// *Settings › Networks*: trust every network, network menu selection, discovery at
    /// launch, what to do on a new network.
    pub fn network_settings(&self) -> settings::NetworkSettings {
        self.shared
            .settings
            .lock()
            .expect("poisoned")
            .networks
            .clone()
    }

    /// Changes the network settings (trust every network, selection, …).
    pub async fn set_network_settings(
        &self,
        f: impl FnOnce(&mut settings::NetworkSettings),
    ) -> Result<()> {
        self.update_settings(|s| f(&mut s.networks))?;
        self.shared.reconcile().await;
        Ok(())
    }

    fn update_settings<R>(&self, f: impl FnOnce(&mut Settings) -> R) -> Result<R> {
        let r = f(&mut self.shared.settings.lock().expect("poisoned"));
        self.shared.save()?;
        Ok(r)
    }

    // -- Jobs ---------------------------------------------------------------------------

    /// Sends files and folders: live if the target is online, otherwise queued until it
    /// shows up ("send ahead").
    pub fn send(&self, req: SendRequest) -> Result<JobId> {
        let live = self.shared.is_connected(&req.target);
        self.enqueue(req, !live)
    }

    /// Queues a job for a known device. It is offered automatically the next time the
    /// device authenticates while this node runs (`docs/deferred-send.md`).
    ///
    /// Only metadata is collected here; files are not read or hashed until they are sent.
    pub fn queue_send(&self, req: SendRequest) -> Result<JobId> {
        self.enqueue(req, true)
    }

    fn enqueue(&self, req: SendRequest, deferred: bool) -> Result<JobId> {
        if self.store.device(&req.target)?.is_none() {
            return Err(Error::UnknownDevice(req.target));
        }
        self.shared
            .check_upload_target(&req.target, &req.destination)?;
        let mut scanned = manifest::scan(&req.sources)?;
        let id = JobId::random();
        let storage = match &self.config.outbox_storage {
            OutboxStorage::Reference => SourceStorage::Reference,
            OutboxStorage::CopyToCache(base) => {
                let dir = base.join(id.to_string());
                manifest::copy_to_cache(&mut scanned.entries, &dir, base)?;
                SourceStorage::Cached { dir }
            }
        };
        self.shared
            .insert_outgoing(id, req.target, scanned, req.destination, deferred, storage)
    }

    /// Number of files and total size of files and folders, from metadata only: what
    /// the app shows before copying them into the outbox cache
    /// (`OutboxStorage::CopyToCache`), or before sending.
    pub fn measure_sources(&self, sources: Vec<PathBuf>) -> Result<(u32, u64)> {
        let scanned = manifest::scan(&sources)?;
        let files = scanned
            .entries
            .iter()
            .filter(|e| e.manifest.kind == EntryKind::File)
            .count() as u32;
        Ok((files, scanned.total_bytes))
    }

    /// Whether files are copied when queued (`OutboxStorage::CopyToCache`, mobile):
    /// then the app shows the size and asks before queuing large folders.
    pub fn copies_to_outbox(&self) -> bool {
        matches!(self.config.outbox_storage, OutboxStorage::CopyToCache(_))
    }

    /// All jobs in both directions, active ones in queue order first, then history.
    pub fn jobs(&self) -> Result<Vec<JobView>> {
        let mut jobs = self.store.jobs()?;
        jobs.sort_by_key(|j| (!j.state.is_active(), j.position, j.created_unix));
        Ok(jobs.iter().map(|j| self.shared.job_view(j)).collect())
    }

    /// Applies an action from a job's ⋮ menu.
    pub fn job_action(&self, id: JobId, action: JobAction) -> Result<()> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        let new_state = match (action, job.state) {
            (JobAction::Pause, s) if s.is_active() && s != JobState::Paused => {
                Some(JobState::Paused)
            }
            (JobAction::Resume, JobState::Paused) => Some(JobState::Waiting),
            (JobAction::MoveToTop, s) if s.is_active() => {
                self.store.move_to_top(&id)?;
                self.shared.link_cmd(&job.peer, LinkCmd::Kick);
                None
            }
            (JobAction::Cancel, s) if s.is_active() || s == JobState::NoAnswer => {
                Some(JobState::Cancelled)
            }
            (JobAction::Clear, s) if !s.is_active() => {
                self.store.remove_job(&id)?;
                self.emit(NodeEvent::JobRemoved { id });
                return Ok(());
            }
            (JobAction::OfferAgain, JobState::NoAnswer) => Some(JobState::Waiting),
            (JobAction::RetryFailed, JobState::CompletedWithErrors)
                if job.direction == Direction::Outgoing =>
            {
                self.shared.prepare_retry(&job)?;
                Some(JobState::Waiting)
            }
            _ => return Err(Error::InvalidState),
        };
        if let Some(state) = new_state {
            self.store.set_state(&id, state)?;
            if state == JobState::Cancelled {
                drop_cache(&job);
            }
            self.emit(NodeEvent::JobStateChanged { id, state });
            self.shared.link_cmd(&job.peer, LinkCmd::Action(id, action));
        }
        Ok(())
    }

    /// The files of a job with their state, in manifest order (folders left out).
    pub fn job_files(&self, id: JobId) -> Result<Vec<FileView>> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        let st = self.store.receiver_state(&id)?.unwrap_or_default();
        Ok(job
            .entries
            .iter()
            .map(|e| &e.manifest)
            .filter(|m| m.kind == localdrop_protocol::EntryKind::File)
            .map(|m| FileView {
                index: m.index,
                path: m.path.clone(),
                size: m.size,
                state: if st.done.contains_key(&m.index) {
                    FileState::Done
                } else if st.kept.contains(&m.index) {
                    FileState::Kept
                } else if let Some(r) = st.failed.get(&m.index) {
                    FileState::Failed(*r)
                } else if let Some(r) = st.skipped.get(&m.index) {
                    FileState::Skipped(*r)
                } else {
                    FileState::Waiting
                },
            })
            .collect())
    }

    /// Where the finished files of an incoming job landed (Android indexes them in
    /// MediaStore, so gallery and file apps see them).
    pub fn received_paths(&self, id: JobId) -> Result<Vec<PathBuf>> {
        let st = self.store.receiver_state(&id)?.ok_or(Error::NotFound)?;
        Ok(st.done.into_values().collect())
    }

    /// Answers an incoming request (accept policy `Ask`). With `always`, later jobs from
    /// the same device are accepted without asking.
    pub fn answer_request(&self, id: JobId, answer: AcceptAnswer) -> Result<()> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        if job.direction != Direction::Incoming || job.state != JobState::AwaitingAccept {
            return Err(Error::InvalidState);
        }
        if !self.shared.is_connected(&job.peer) {
            return Err(Error::Transport("the device is not connected".into()));
        }
        if answer.accept && answer.always {
            self.set_device_accept(job.peer, Some(AcceptPolicy::AutoAccept))?;
        }
        self.shared
            .link_cmd(&job.peer, LinkCmd::Answer(id, answer.accept));
        Ok(())
    }

    /// Answers a conflict dialog (sender or owner; the first answer wins). `None`
    /// cancels the job.
    pub fn answer_conflict(&self, id: JobId, mode: Option<ConflictMode>) -> Result<()> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        if job.state != JobState::AwaitingConflictDecision {
            return Err(Error::InvalidState);
        }
        if !self.shared.is_connected(&job.peer) {
            return Err(Error::Transport("the device is not connected".into()));
        }
        self.shared.link_cmd(&job.peer, LinkCmd::Conflict(id, mode));
        Ok(())
    }

    /// Answers "files changed since you queued them" for a job in `SourceChanged`:
    /// send the current versions (missing files are skipped), skip the changed files,
    /// cancel the job, or ask again later (the job stays in `SourceChanged`).
    pub fn answer_source_changed(&self, id: JobId, choice: SourceChangedChoice) -> Result<()> {
        if let Some(JobState::Cancelled) = self.shared.answer_source_changed(id, choice)? {
            self.job_action(id, JobAction::Cancel)?;
        }
        Ok(())
    }

    /// What changed in the files of an outgoing job since it was queued, checked now
    /// (to show the question again from Transfers).
    pub fn source_changes(&self, id: JobId) -> Result<SourceChanges> {
        let job = self.store.job(&id)?.ok_or(Error::NotFound)?;
        if job.direction != Direction::Outgoing {
            return Err(Error::InvalidState);
        }
        Ok(self.shared.source_changes(&job))
    }

    /// *Change destination* of an outgoing job that hasn't been accepted yet: the
    /// receiver's inbox, or one of its shares where this device may upload (for an
    /// offline device: as listed at the last connection).
    pub fn change_destination(&self, id: JobId, destination: Destination) -> Result<()> {
        self.shared.change_destination(id, destination)
    }

    /// Sets or clears when an outgoing job that hasn't started is dropped (Unix
    /// seconds; it ends as `Expired`). A job the receiver has accepted is delivered.
    pub fn set_job_expiry(&self, id: JobId, expires_unix: Option<u64>) -> Result<()> {
        self.shared.set_job_expiry(id, expires_unix)
    }

    // -- Backups and app trash (M4c) ----------------------------------------------------

    fn share_root(&self, id: &ShareId) -> Result<(PathBuf, String)> {
        self.settings()
            .shares
            .shares
            .iter()
            .find(|s| &s.id == id)
            .map(|s| (s.root.clone(), s.name.clone()))
            .ok_or(Error::NotFound)
    }

    /// Backup sets and app-trash entries of one share, or of all; newest first. Local
    /// only: peers can't see them.
    pub fn backups(&self, share: Option<ShareId>) -> Vec<BackupSetView> {
        let cfg = self.settings().shares;
        let mut out: Vec<BackupSetView> = cfg
            .shares
            .iter()
            .filter(|s| share.is_none_or(|id| id == s.id))
            .flat_map(|s| {
                [SetKind::Backup, SetKind::Trash]
                    .into_iter()
                    .flat_map(|k| localdrop_fs::backups::list_sets(&s.root, k))
                    .map(|b| BackupSetView {
                        share_id: s.id,
                        share_name: s.name.clone(),
                        name: b.name,
                        kind: b.kind,
                        created_unix: b.meta.created_unix,
                        from: b.meta.from,
                        files: b.files,
                        bytes: b.bytes,
                    })
                    .collect::<Vec<_>>()
            })
            .collect();
        out.sort_by_key(|b| std::cmp::Reverse(b.created_unix));
        out
    }

    /// The files of a set (paths in the share) with their sizes.
    pub fn backup_files(
        &self,
        share: ShareId,
        kind: SetKind,
        set: String,
    ) -> Result<Vec<(String, u64)>> {
        let (root, _) = self.share_root(&share)?;
        localdrop_fs::backups::set_files(&root, kind, &set).map_err(fs_error)
    }

    /// Puts files of a set back (all, or `only` these): the current versions go to the
    /// trash, deleted files come back. With `keep_set` the set stays.
    pub fn restore_backup(
        &self,
        share: ShareId,
        kind: SetKind,
        set: String,
        only: Option<Vec<String>>,
        keep_set: bool,
    ) -> Result<Restored> {
        let (root, name) = self.share_root(&share)?;
        let r = localdrop_fs::backups::restore(&root, kind, &set, only.as_deref(), keep_set)
            .map_err(fs_error)?;
        tracing::info!(share = %name, %set, files = r.files, errors = r.errors.len(), "restored");
        Ok(r)
    }

    /// Deletes one set for good.
    pub fn delete_backup(&self, share: ShareId, kind: SetKind, set: String) -> Result<()> {
        let (root, _) = self.share_root(&share)?;
        localdrop_fs::backups::delete_set(&root, kind, &set).map_err(fs_error)
    }

    /// *Clear all backups* (or empty the app trash) of one share or of all, for good.
    /// Returns how many sets went. Current files are not touched.
    pub fn clear_backups(&self, share: Option<ShareId>, kind: SetKind) -> Result<u32> {
        let mut n = 0;
        for b in self.backups(share).into_iter().filter(|b| b.kind == kind) {
            self.delete_backup(b.share_id, kind, b.name)?;
            n += 1;
        }
        Ok(n)
    }

    /// Backup retention: the app default (`share = None`), or one share's override
    /// (`retention = None` = like the default). Applied right away.
    pub fn set_backup_retention(
        &self,
        share: Option<ShareId>,
        retention: Option<Retention>,
    ) -> Result<()> {
        self.update_settings(|s| match share {
            None => {
                s.shares.backups = retention.unwrap_or_default();
                Ok(())
            }
            Some(id) => s
                .shares
                .shares
                .iter_mut()
                .find(|x| x.id == id)
                .map(|x| x.backups = retention)
                .ok_or(Error::NotFound),
        })??;
        let cfg = self.settings().shares;
        for s in &cfg.shares {
            localdrop_fs::backups::apply_retention(&s.root, cfg.retention_of(s));
        }
        Ok(())
    }

    // -- Remote shares (M4) -------------------------------------------------------------

    // -- Own shares (M4) ----------------------------------------------------------------

    /// This device's shared folders, with their permissions (defaults filled in).
    pub fn shares(&self) -> Vec<(Share, Permissions)> {
        let cfg = self.settings().shares;
        cfg.shares
            .iter()
            .map(|s| (s.clone(), cfg.permissions_of(s)))
            .collect()
    }

    /// Adds a folder to the whitelist (*Add folder*, `add-share` / `d-add-share`). Every
    /// permission not overridden comes from the app defaults (read-only out of the box).
    pub fn add_share(
        &self,
        name: String,
        root: PathBuf,
        audience: Audience,
        permissions: PermissionOverrides,
    ) -> Result<ShareId> {
        let name = name.trim().to_owned();
        if name.is_empty() {
            return Err(Error::InvalidState);
        }
        let root = std::fs::canonicalize(&root)?;
        if !root.is_dir()
            || root
                .components()
                .any(|c| c.as_os_str() == localdrop_fs::INTERNAL_DIR)
        {
            return Err(Error::InvalidState);
        }
        let id = ShareId::random();
        self.update_settings(|s| {
            s.shares.shares.push(Share {
                id,
                name,
                root,
                audience,
                permissions,
                conflicts: None,
                backups: None,
            });
        })?;
        Ok(id)
    }

    /// Changes a share (name, audience, permissions, conflict policy; not its folder).
    pub fn update_share(&self, share: Share) -> Result<()> {
        self.update_settings(|s| {
            let slot = s
                .shares
                .shares
                .iter_mut()
                .find(|x| x.id == share.id)
                .ok_or(Error::NotFound)?;
            let root = slot.root.clone();
            *slot = Share { root, ..share };
            Ok(())
        })?
    }

    /// Removes a folder from the whitelist; nothing on disk is touched.
    pub fn remove_share(&self, id: ShareId) -> Result<()> {
        self.update_settings(|s| s.shares.shares.retain(|x| x.id != id))
    }

    /// App-wide defaults the shares inherit from.
    pub fn share_defaults(&self) -> (Permissions, ConflictPolicy) {
        let c = self.settings().shares;
        (c.defaults, c.conflicts)
    }

    /// Changes the app-wide defaults; shares that don't override a field follow.
    pub fn set_share_defaults(
        &self,
        permissions: Permissions,
        conflicts: ConflictPolicy,
    ) -> Result<()> {
        self.update_settings(|s| {
            s.shares.defaults = permissions;
            s.shares.conflicts = conflicts;
        })
    }

    // -- Remote shares (M4) -------------------------------------------------------------

    /// Shares of an online peer that this device may see, with its permissions there.
    pub async fn remote_shares(&self, peer: DeviceId) -> Result<Vec<ShareInfo>> {
        match self.shared.request(&peer, Request::ListShares).await? {
            Response::Shares(v) => {
                self.shared.cache_shares(peer, v.clone());
                Ok(v)
            }
            other => Err(requests::unexpected(other)),
        }
    }

    /// A peer's shares as they were at the last connection (empty if never seen): the
    /// destinations an upload queued for it while it is offline may use (those with
    /// `upload`). Refreshed every time it connects.
    pub fn cached_shares(&self, peer: DeviceId) -> Vec<ShareInfo> {
        self.shared.cached_shares(&peer)
    }

    /// One page of a folder in a peer's share (folders first).
    pub async fn list_dir(
        &self,
        peer: DeviceId,
        share: ShareId,
        path: String,
        cursor: Option<Cursor>,
    ) -> Result<(Vec<DirEntry>, Option<Cursor>)> {
        let req = Request::ListDir {
            share_id: share,
            path,
            cursor,
        };
        match self.shared.request(&peer, req).await? {
            Response::DirPage {
                entries,
                next_cursor,
            } => Ok((entries, next_cursor)),
            other => Err(requests::unexpected(other)),
        }
    }

    /// Name search in a peer's shares (empty `shares` = all it may browse).
    pub async fn search(
        &self,
        peer: DeviceId,
        shares: Vec<ShareId>,
        query: String,
        cursor: Option<Cursor>,
    ) -> Result<(Vec<SearchHit>, Option<Cursor>)> {
        let req = Request::Search {
            share_ids: shares,
            query,
            cursor,
        };
        match self.shared.request(&peer, req).await? {
            Response::SearchPage { hits, next_cursor } => Ok((hits, next_cursor)),
            other => Err(requests::unexpected(other)),
        }
    }

    /// Downloads files or folders from a peer's share into `to`: the peer queues a job
    /// to this device, which lands in `to` without asking. Returns the job id.
    pub async fn download(
        &self,
        peer: DeviceId,
        share: ShareId,
        paths: Vec<String>,
        to: PathBuf,
    ) -> Result<JobId> {
        self.shared.download(peer, share, paths, to).await
    }

    /// Deletes in a peer's share; returns per-path errors (`None` = deleted). Where the
    /// files go (trash or gone) is the owner's setting.
    pub async fn delete_remote(
        &self,
        peer: DeviceId,
        share: ShareId,
        paths: Vec<String>,
    ) -> Result<Vec<(String, Option<String>)>> {
        let req = Request::Delete {
            share_id: share,
            paths,
        };
        match self.shared.request(&peer, req).await? {
            Response::DeleteResult(v) => Ok(v.into_iter().map(|r| (r.path, r.error)).collect()),
            other => Err(requests::unexpected(other)),
        }
    }

    /// Creates a folder in a peer's share (needs `upload`).
    pub async fn make_dir(&self, peer: DeviceId, share: ShareId, path: String) -> Result<()> {
        let req = Request::MakeDir {
            share_id: share,
            path,
        };
        match self.shared.request(&peer, req).await? {
            Response::Ok => Ok(()),
            other => Err(requests::unexpected(other)),
        }
    }

    /// Renames a file or folder in a peer's share, in the folder it is in (needs
    /// `upload` and `delete ≠ Deny` there). Never replaces another file.
    pub async fn rename_remote(
        &self,
        peer: DeviceId,
        share: ShareId,
        path: String,
        new_name: String,
    ) -> Result<()> {
        let req = Request::Rename {
            share_id: share,
            path,
            new_name,
        };
        match self.shared.request(&peer, req).await? {
            Response::Ok => Ok(()),
            other => Err(requests::unexpected(other)),
        }
    }

    /// Metadata of some paths in a peer's share (`None` where a path doesn't exist or
    /// may not be browsed).
    pub async fn stat_remote(
        &self,
        peer: DeviceId,
        share: ShareId,
        paths: Vec<String>,
    ) -> Result<Vec<(String, Option<DirEntry>)>> {
        let req = Request::Stat {
            share_id: share,
            paths,
        };
        match self.shared.request(&peer, req).await? {
            Response::Stats(v) => Ok(v.into_iter().map(|s| (s.path, s.entry)).collect()),
            other => Err(requests::unexpected(other)),
        }
    }

    fn emit(&self, event: NodeEvent) {
        // A closed channel only means nobody listens (e.g. the CLI); not an error.
        let _ = self.events_tx.send(event);
    }
}

fn fs_error(e: localdrop_fs::FsError) -> Error {
    match e {
        localdrop_fs::FsError::NotFound => Error::NotFound,
        localdrop_fs::FsError::Denied(_) => Error::InvalidState,
        localdrop_fs::FsError::Io(e) => Error::Io(e),
    }
}

fn drop_cache(job: &Job) {
    if let SourceStorage::Cached { dir } = &job.storage {
        if let Err(e) = std::fs::remove_dir_all(dir) {
            tracing::warn!(id = %job.id, error = %e, "could not delete cached copies");
        }
    }
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use localdrop_core::KdfParams;
    use localdrop_store::{Jobs, KnownDevice, KnownDevices, MemoryStore};

    use super::*;

    fn node(
        store: Arc<MemoryStore>,
        storage: OutboxStorage,
    ) -> (Node, mpsc::UnboundedReceiver<NodeEvent>) {
        let group = GroupConfig::new("home").unwrap();
        let key = GroupKey::derive(&group, "pw", KdfParams::INSECURE_TEST).unwrap();
        let mut config = NodeConfig::new("test");
        config.outbox_storage = storage;
        Node::new(config, DeviceIdentity::generate(), group, key, store)
    }

    #[tokio::test]
    async fn change_password_checks_the_current_one_and_saves_the_new_key() {
        let dir = StateDir::new(
            std::env::temp_dir().join(format!("localdrop-pw-{}", localdrop_core::JobId::random())),
        );
        dir.init(
            "home",
            "old-password",
            |g| Settings::new("pc", g.name()),
            KdfParams::INSECURE_TEST,
        )
        .unwrap();
        let (node, _rx) = Node::open(dir.clone(), Arc::new(MemoryStore::new())).unwrap();
        let before = node.group_info().fingerprint;

        let e = node
            .change_password("wrong-password".into(), "new-password-1".into())
            .await
            .unwrap_err();
        assert!(matches!(e, Error::InvalidPassword(m) if m.contains("current")));
        let e = node
            .change_password("old-password".into(), "short".into())
            .await
            .unwrap_err();
        assert!(matches!(e, Error::InvalidPassword(_)));
        assert_eq!(node.group_info().fingerprint, before);

        let info = node
            .change_password("old-password".into(), "new-password-1".into())
            .await
            .unwrap();
        assert_ne!(info.fingerprint, before);
        let expected = GroupKey::derive(
            &GroupConfig::new("home").unwrap(),
            "new-password-1",
            KdfParams::INSECURE_TEST,
        )
        .unwrap();
        assert!(dir.load().unwrap().key.same_as(&expected));
        assert_eq!(info.fingerprint, expected.fingerprint());
        let _ = std::fs::remove_dir_all(dir.path());
    }

    #[tokio::test]
    async fn leave_group_forgets_the_key_and_optionally_queue_and_devices() {
        let dir = StateDir::new(std::env::temp_dir().join(format!(
            "localdrop-leave-{}",
            localdrop_core::JobId::random()
        )));
        dir.init(
            "home",
            "pw",
            |g| Settings::new("pc", g.name()),
            KdfParams::INSECURE_TEST,
        )
        .unwrap();
        let store = Arc::new(MemoryStore::new());
        let (node, _rx) = Node::open(dir.clone(), store.clone()).unwrap();
        let peer = known(&store);
        let file =
            std::env::temp_dir().join(format!("ld-leave-{}.txt", localdrop_core::JobId::random()));
        std::fs::write(&file, b"hi").unwrap();
        let job = node
            .queue_send(SendRequest {
                target: peer,
                sources: vec![file.clone()],
                destination: Destination::Inbox,
            })
            .unwrap();

        node.leave_group(false, true).await.unwrap();
        assert!(!dir.is_joined());
        assert!(store.devices().unwrap().is_empty());
        assert_eq!(store.job(&job).unwrap().unwrap().state, JobState::Cancelled);
        assert!(matches!(node.start().await, Err(Error::InvalidState)));
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir_all(dir.path());
    }

    #[test]
    fn receive_settings_survive_a_restart() {
        let dir = StateDir::new(std::env::temp_dir().join(format!(
            "localdrop-recv-{}",
            localdrop_core::JobId::random()
        )));
        dir.init(
            "home",
            "pw",
            |g| Settings::new("pc", g.name()),
            KdfParams::INSECURE_TEST,
        )
        .unwrap();
        let store = Arc::new(MemoryStore::new());
        let peer = known(&store);
        let other = DeviceId([9; 16]);
        {
            // No folder picked yet: the platform's default (the app passes it on Android).
            let (node, _rx) =
                Node::open(dir.clone().with_default_inbox("/platform"), store.clone()).unwrap();
            assert_eq!(node.inbox_dir(), PathBuf::from("/platform"));
        }
        {
            let (node, _rx) = Node::open(dir.clone(), store.clone()).unwrap();
            assert_eq!(node.default_accept(), AcceptPolicy::AutoAccept);
            node.set_default_accept(AcceptPolicy::Ask).unwrap();
            node.set_inbox_dir(PathBuf::from("/in")).unwrap();
            node.set_deferred_inbox_dir(Some(PathBuf::from("/queued")))
                .unwrap();
            node.set_device_folders(DeviceFolders {
                device: peer,
                inbox_dir: Some(PathBuf::from("/phone")),
                deferred_inbox_dir: None,
            })
            .unwrap();
            assert!(
                node.set_device_folders(DeviceFolders {
                    device: other,
                    inbox_dir: Some(PathBuf::from("/x")),
                    deferred_inbox_dir: None,
                })
                .is_err()
            );
            let mut prefs = node.app_prefs();
            assert!(prefs.run_in_background && prefs.notify.incoming);
            prefs.theme = ThemeMode::Dark;
            prefs.notify.finished = false;
            node.set_app_prefs(prefs).unwrap();
        }
        // A picked folder wins over the platform's default.
        let (node, _rx) =
            Node::open(dir.clone().with_default_inbox("/platform"), store.clone()).unwrap();
        assert_eq!(node.inbox_dir(), PathBuf::from("/in"));
        assert_eq!(node.default_accept(), AcceptPolicy::Ask);
        assert_eq!(node.deferred_inbox_dir(), Some(PathBuf::from("/queued")));
        assert_eq!(node.app_prefs().theme, ThemeMode::Dark);
        assert!(!node.app_prefs().notify.finished);
        let cfg = node.shared.recv_cfg.lock().unwrap().clone();
        assert_eq!(cfg.base_dir(&peer, false), PathBuf::from("/phone"));
        // The app's folder for offline queues wins over the device's own inbox.
        assert_eq!(cfg.base_dir(&peer, true), PathBuf::from("/queued"));
        assert_eq!(cfg.base_dir(&other, false), PathBuf::from("/in"));

        node.set_deferred_inbox_dir(None).unwrap();
        let cfg = node.shared.recv_cfg.lock().unwrap().clone();
        assert_eq!(cfg.base_dir(&peer, true), PathBuf::from("/phone"));
        assert_eq!(cfg.base_dir(&other, true), PathBuf::from("/in"));

        node.forget_device(peer).unwrap();
        assert!(node.settings().device_folders.is_empty());
        assert_eq!(node.device_folders(peer).inbox_dir, None);
        let _ = std::fs::remove_dir_all(dir.path());
    }

    fn known(store: &MemoryStore) -> DeviceId {
        let pk = DeviceIdentity::generate().public_key();
        store
            .upsert_device(KnownDevice {
                id: pk.device_id(),
                public_key: pk,
                name: "phone".into(),
                last_seen_unix: 0,
                accept_override: None,
                platform: String::new(),
                form_factor: String::new(),
            })
            .unwrap();
        pk.device_id()
    }

    fn req(target: DeviceId, sources: Vec<PathBuf>) -> SendRequest {
        SendRequest {
            target,
            sources,
            destination: Destination::Inbox,
        }
    }

    #[test]
    fn queue_requires_known_device() {
        let (n, _) = node(Arc::new(MemoryStore::new()), OutboxStorage::Reference);
        let err = n.queue_send(req(DeviceId([1; 16]), vec![])).unwrap_err();
        assert!(matches!(err, Error::UnknownDevice(_)));
    }

    #[test]
    fn queue_folder_by_reference() {
        let store = Arc::new(MemoryStore::new());
        let target = known(&store);
        let (n, mut events) = node(store, OutboxStorage::Reference);
        let dir = manifest::tests::tempdir();
        std::fs::create_dir_all(dir.join("Photos/2024")).unwrap();
        std::fs::write(dir.join("Photos/2024/a.jpg"), b"hello").unwrap();

        let id = n.send(req(target, vec![dir.join("Photos")])).unwrap();
        let jobs = n.jobs().unwrap();
        assert_eq!(jobs.len(), 1);
        let j = &jobs[0];
        assert_eq!((j.id, j.name.as_str()), (id, "Photos"));
        assert_eq!((j.files_total, j.bytes_total), (1, 5));
        assert_eq!(j.state, JobState::Waiting);
        assert!(j.deferred);
        assert!(matches!(events.try_recv(), Ok(NodeEvent::JobAdded { .. })));
        assert_eq!(n.devices().unwrap()[0].queued_jobs, 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn cached_copies_are_dropped_on_cancel() {
        let store = Arc::new(MemoryStore::new());
        let target = known(&store);
        let dir = manifest::tests::tempdir();
        let (n, _) = node(store, OutboxStorage::CopyToCache(dir.join("cache")));
        std::fs::write(dir.join("f.txt"), b"x").unwrap();

        let id = n.queue_send(req(target, vec![dir.join("f.txt")])).unwrap();
        let cached = dir.join("cache").join(id.to_string()).join("f.txt");
        assert!(cached.exists());
        n.job_action(id, JobAction::Cancel).unwrap();
        assert!(!cached.exists());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn job_actions_follow_states() {
        let store = Arc::new(MemoryStore::new());
        let target = known(&store);
        let (n, _) = node(store, OutboxStorage::Reference);
        let dir = manifest::tests::tempdir();
        std::fs::write(dir.join("a"), b"a").unwrap();
        std::fs::write(dir.join("b"), b"b").unwrap();
        let a = n.queue_send(req(target, vec![dir.join("a")])).unwrap();
        let b = n.queue_send(req(target, vec![dir.join("b")])).unwrap();

        n.job_action(b, JobAction::MoveToTop).unwrap();
        assert_eq!(n.jobs().unwrap()[0].id, b);

        n.job_action(a, JobAction::Pause).unwrap();
        assert!(matches!(
            n.job_action(a, JobAction::Pause),
            Err(Error::InvalidState)
        ));
        n.job_action(a, JobAction::Resume).unwrap();
        assert!(matches!(
            n.job_action(a, JobAction::Clear),
            Err(Error::InvalidState)
        ));
        n.job_action(a, JobAction::Cancel).unwrap();
        n.job_action(a, JobAction::Clear).unwrap();
        assert_eq!(n.jobs().unwrap().len(), 1);

        n.forget_device(target).unwrap();
        assert_eq!(n.jobs().unwrap()[0].state, JobState::Cancelled);
        assert!(n.devices().unwrap().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn group_info_and_accept_override() {
        let store = Arc::new(MemoryStore::new());
        let target = known(&store);
        let (n, _) = node(store, OutboxStorage::Reference);
        assert_eq!(n.group_info().name, "home");
        assert_eq!(n.group_info().fingerprint.len(), 9);
        n.set_device_accept(target, Some(AcceptPolicy::Ask))
            .unwrap();
        assert_eq!(
            n.devices().unwrap()[0].accept_override,
            Some(AcceptPolicy::Ask)
        );
        assert!(n.set_device_accept(DeviceId([7; 16]), None).is_err());
    }
}

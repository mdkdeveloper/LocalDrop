//! Persistent settings and the state directory (desktop / CLI).
//!
//! On desktop the node keeps its state in one folder:
//!
//! | File | Content |
//! |---|---|
//! | `identity.key` | 32-byte Ed25519 secret of this device |
//! | `group.key` | derived group keys (`postcard`); the password is never stored |
//! | `settings.json` | [`Settings`] |
//!
//! Both key files are written with mode `0600` on Unix. With a [`SecretStore`] (the
//! desktop app uses the system's: Credential Manager / DPAPI, Keychain, Secret Service,
//! feature `system-keys`) the keys live there instead; key files found from before are
//! moved into it, and if the store fails the keys stay in files (docs/security.md#keys).

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use localdrop_core::{DeviceIdentity, Error, GroupConfig, GroupKey, KdfParams, Result};
use localdrop_discovery::{NetworkKey, NetworkKind};
use serde::{Deserialize, Serialize};

use crate::api::NetworkTrust;

/// Which trusted networks discovery uses (the network menu).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum NetworkSelection {
    /// Every connected trusted network.
    #[default]
    TrustedNetworks,
    /// Only this one.
    Only(NetworkKey),
}

/// What to do when connected to a network that isn't trusted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum OnNewNetwork {
    /// Ask once per network ("Trust “Office-5G”?").
    #[default]
    AskToTrust,
    /// Ask nothing; trust from the network menu or settings.
    StaySilent,
}

/// *Settings › Networks* (docs/networks.md#trusted-networks).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NetworkSettings {
    /// Every Wi-Fi/Ethernet network counts as trusted ("not recommended").
    pub trust_every_network: bool,
    /// Network menu selection.
    pub selection: NetworkSelection,
    /// Whether the discovery switch starts on.
    pub discover_at_launch: bool,
    /// Ask to trust new networks.
    pub on_new_network: OnNewNetwork,
    /// Virtual or VPN interfaces (by OS name) added by hand.
    pub include_interfaces: Vec<String>,
}

impl Default for NetworkSettings {
    fn default() -> Self {
        Self {
            trust_every_network: false,
            selection: NetworkSelection::TrustedNetworks,
            discover_at_launch: true,
            on_new_network: OnNewNetwork::AskToTrust,
            include_interfaces: Vec::new(),
        }
    }
}

/// A network this device has seen and the user decided about.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KnownNetwork {
    /// Fingerprint.
    pub key: NetworkKey,
    /// User-editable label (defaults to the Wi-Fi name or "Ethernet 192.168.1.x").
    pub label: String,
    /// Wi-Fi or Ethernet.
    pub kind: NetworkKind,
    /// Trust decision.
    pub trust: NetworkTrust,
    /// Known only by subnet and gateway IP.
    pub weak: bool,
    /// Unix seconds.
    pub last_seen_unix: u64,
}

/// Another device's shares as this device saw them at the last connection, for uploads
/// queued while it is offline (`docs/deferred-send.md#rules`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PeerShares {
    /// The other device.
    pub device: localdrop_core::DeviceId,
    /// Its shares visible to this device, with this device's permissions there.
    pub shares: Vec<localdrop_protocol::ShareInfo>,
    /// When the list was fetched (Unix seconds).
    pub fetched_unix: u64,
}

/// Where one device's files land, overriding the app-wide folders (`d-device`, *Where its
/// files go*). `None` = like the app setting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceFolders {
    /// The sending device.
    pub device: localdrop_core::DeviceId,
    /// Its pushed files.
    #[serde(default)]
    pub inbox_dir: Option<PathBuf>,
    /// Files from its offline queue.
    #[serde(default)]
    pub deferred_inbox_dir: Option<PathBuf>,
}

/// Light, dark or like the system.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum ThemeMode {
    /// Follow the system.
    #[default]
    System,
    /// Always light.
    Light,
    /// Always dark.
    Dark,
}

/// Desktop: what closing the window does (`d-close`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum CloseAction {
    /// Ask every time, with *Remember my choice*.
    #[default]
    Ask,
    /// Hide the window; LocalDrop keeps running in the tray / menu bar.
    Tray,
    /// Quit LocalDrop.
    Quit,
}

/// Which system notifications the app shows (`notifs`, `d-tray`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[allow(clippy::struct_excessive_bools)]
pub struct NotifyPrefs {
    /// A device wants to send files (accept policy *Ask*).
    pub incoming: bool,
    /// A job finished (sent or received).
    pub finished: bool,
    /// A job failed or was declined.
    pub failed: bool,
    /// Connected to a network that isn't trusted.
    pub untrusted_network: bool,
    /// A device with queued files is back.
    pub device_back: bool,
}

impl Default for NotifyPrefs {
    fn default() -> Self {
        Self {
            incoming: true,
            finished: true,
            failed: true,
            untrusted_network: true,
            device_back: true,
        }
    }
}

/// Settings only the app uses, kept in the same file so there is one place to back up
/// (`docs/node-api.md#app-settings`). The node stores them and does not act on them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppPrefs {
    /// Theme.
    #[serde(default)]
    pub theme: ThemeMode,
    /// Desktop: start with the system login.
    #[serde(default)]
    pub launch_at_login: bool,
    /// Desktop: closing the window keeps LocalDrop in the tray / menu bar; mobile: run
    /// in the background (Android foreground service).
    #[serde(default = "yes")]
    pub run_in_background: bool,
    /// System notifications.
    #[serde(default)]
    pub notify: NotifyPrefs,
    /// Desktop: what closing the window does.
    #[serde(default)]
    pub close_action: CloseAction,
}

fn yes() -> bool {
    true
}

impl Default for AppPrefs {
    fn default() -> Self {
        Self {
            theme: ThemeMode::System,
            launch_at_login: false,
            run_in_background: true,
            notify: NotifyPrefs::default(),
            close_action: CloseAction::Ask,
        }
    }
}

/// Everything persisted besides the keys.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    /// Name other devices see.
    pub device_name: String,
    /// Normalized group name.
    pub group_name: String,
    /// QUIC port; 0 = random at every start (default, avoids linking announcements).
    pub listen_port: u16,
    /// *Visible to your group*: announce, or only browse.
    pub visible: bool,
    /// Network settings.
    pub networks: NetworkSettings,
    /// Remembered networks.
    pub known_networks: Vec<KnownNetwork>,
    /// *Connect by address* entries with *Remember this address* (`host:port`), tried
    /// again at every start.
    #[serde(default)]
    pub remembered_addresses: Vec<String>,
    /// Argon2id parameters the group key was derived with (needed to check the current
    /// password when changing it).
    #[serde(default)]
    pub kdf: KdfParams,
    /// Where pushed files land; `None` = the platform default (`Downloads/LocalDrop`).
    #[serde(default)]
    pub inbox_dir: Option<std::path::PathBuf>,
    /// Where files from senders' offline queues land; `None` = like `inbox_dir`.
    #[serde(default)]
    pub deferred_inbox_dir: Option<std::path::PathBuf>,
    /// Accept policy for devices without their own (*Accepting files*).
    #[serde(default)]
    pub accept_default: localdrop_core::AcceptPolicy,
    /// Per-device receive folders.
    #[serde(default)]
    pub device_folders: Vec<DeviceFolders>,
    /// Settings of the app around the node.
    #[serde(default)]
    pub app: AppPrefs,
    /// Shared folders and their app-wide defaults (`docs/shares.md`).
    #[serde(default)]
    pub shares: localdrop_fs::ShareConfig,
    /// Other devices' shares from the last connection (send ahead into shares).
    #[serde(default)]
    pub peer_shares: Vec<PeerShares>,
    /// How the app's views were left (sidebar, columns), as the app's own JSON. The
    /// node only keeps it.
    #[serde(default)]
    pub ui_layout: String,
}

impl Settings {
    /// Defaults for a device that just joined `group_name`.
    pub fn new(device_name: impl Into<String>, group_name: impl Into<String>) -> Self {
        Self {
            device_name: device_name.into(),
            group_name: group_name.into(),
            listen_port: 0,
            visible: true,
            networks: NetworkSettings::default(),
            known_networks: Vec::new(),
            remembered_addresses: Vec::new(),
            kdf: KdfParams::V1,
            inbox_dir: None,
            deferred_inbox_dir: None,
            accept_default: localdrop_core::AcceptPolicy::default(),
            device_folders: Vec::new(),
            app: AppPrefs::default(),
            shares: localdrop_fs::ShareConfig::default(),
            peer_shares: Vec::new(),
            ui_layout: String::new(),
        }
    }

    /// The remembered network with this key.
    pub fn network(&self, key: &NetworkKey) -> Option<&KnownNetwork> {
        self.known_networks.iter().find(|n| &n.key == key)
    }

    /// Records a trust decision, adding the network if it's new.
    pub fn set_trust(
        &mut self,
        key: NetworkKey,
        label: &str,
        kind: NetworkKind,
        weak: bool,
        trust: NetworkTrust,
    ) {
        let now = now_unix();
        match self.known_networks.iter_mut().find(|n| n.key == key) {
            Some(n) => {
                n.trust = trust;
                n.last_seen_unix = now;
            }
            None => self.known_networks.push(KnownNetwork {
                key,
                label: label.to_owned(),
                kind,
                trust,
                weak,
                last_seen_unix: now,
            }),
        }
    }
}

/// What [`StateDir::load`] returns.
#[derive(Debug)]
pub struct Joined {
    /// This device's key.
    pub identity: DeviceIdentity,
    /// Group name.
    pub group: GroupConfig,
    /// Group key.
    pub key: GroupKey,
    /// Settings.
    pub settings: Settings,
}

/// Somewhere safer than a file for the two keys. `name` is `identity.key` or
/// `group.key`; implementations scope it to the state folder themselves.
pub trait SecretStore: Send + Sync {
    /// The secret, or `None` if there is none.
    fn get(&self, name: &str) -> Result<Option<Vec<u8>>>;
    /// Stores or replaces the secret.
    fn set(&self, name: &str, secret: &[u8]) -> Result<()>;
    /// Deletes the secret; missing is fine.
    fn delete(&self, name: &str) -> Result<()>;
}

/// The folder holding this device's state.
#[derive(Clone)]
pub struct StateDir {
    root: PathBuf,
    vault: Option<std::sync::Arc<dyn SecretStore>>,
    inbox: Option<PathBuf>,
}

impl std::fmt::Debug for StateDir {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StateDir")
            .field("root", &self.root)
            .field("secret_store", &self.vault.is_some())
            .field("default_inbox", &self.inbox)
            .finish()
    }
}

const IDENTITY: &str = "identity.key";
const GROUP: &str = "group.key";
const SETTINGS: &str = "settings.json";

impl StateDir {
    /// `$LOCALDROP_HOME`, or the platform's per-user config folder:
    /// `%APPDATA%\LocalDrop`, `~/Library/Application Support/LocalDrop`,
    /// `$XDG_CONFIG_HOME/localdrop` (or `~/.config/localdrop`).
    pub fn default_location() -> PathBuf {
        if let Some(p) = std::env::var_os("LOCALDROP_HOME") {
            return PathBuf::from(p);
        }
        let home = || {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|| ".".into())
        };
        if cfg!(windows) {
            std::env::var_os("APPDATA")
                .map(PathBuf::from)
                .unwrap_or_else(home)
                .join("LocalDrop")
        } else if cfg!(target_os = "macos") {
            home().join("Library/Application Support/LocalDrop")
        } else {
            std::env::var_os("XDG_CONFIG_HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|| home().join(".config"))
                .join("localdrop")
        }
    }

    /// A state folder at `root` (created on [`init`](Self::init)).
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            vault: None,
            inbox: None,
        }
    }

    /// The platform's receive folder, used while the user hasn't picked one (the app
    /// passes it on Android, where there is no usable home folder).
    pub fn with_default_inbox(mut self, dir: impl Into<PathBuf>) -> Self {
        self.inbox = Some(dir.into());
        self
    }

    /// Where pushed files land when the settings name no folder: the one given to
    /// [`with_default_inbox`](Self::with_default_inbox), else `Downloads/LocalDrop` in
    /// the home folder.
    pub fn default_inbox(&self) -> PathBuf {
        self.inbox
            .clone()
            .unwrap_or_else(crate::config::default_inbox)
    }

    /// Keeps the keys in `store` instead of files.
    pub fn with_secret_store(mut self, store: std::sync::Arc<dyn SecretStore>) -> Self {
        self.vault = Some(store);
        self
    }

    /// Keeps the keys in the system's secure storage (Windows Credential Manager, which
    /// encrypts with DPAPI; macOS / iOS Keychain; Secret Service on Linux).
    #[cfg(all(feature = "system-keys", not(target_os = "android")))]
    pub fn with_system_keys(self) -> Self {
        let store = crate::keys::SystemKeys::new(&self.root);
        self.with_secret_store(std::sync::Arc::new(store))
    }

    /// Keeps the keys in `<name>.sealed` files encrypted with `key`, which the app holds
    /// wrapped by the Android Keystore. Key files from before are moved in on first use.
    pub fn with_sealed_keys(self, key: &[u8; 32]) -> Self {
        let store = crate::sealed::SealedFiles::new(&self.root, key);
        self.with_secret_store(std::sync::Arc::new(store))
    }

    /// Whether the keys are kept in a secret store (`false`: files, or the store failed
    /// and the keys fell back to files).
    pub fn keys_in_store(&self) -> bool {
        self.vault.is_some()
            && !self.root.join(IDENTITY).exists()
            && !self.root.join(GROUP).exists()
    }

    /// The folder.
    pub fn path(&self) -> &Path {
        &self.root
    }

    /// Whether this device has joined a group.
    pub fn is_joined(&self) -> bool {
        self.root.join(SETTINGS).exists() && self.has_secret(GROUP)
    }

    /// Joins (or re-joins) a group: derives the key, keeps the existing device identity
    /// or creates one, and writes everything. The password is not stored.
    pub fn init(
        &self,
        group_name: &str,
        password: &str,
        settings: impl FnOnce(&GroupConfig) -> Settings,
        kdf: KdfParams,
    ) -> Result<Joined> {
        let group = GroupConfig::new(group_name)?;
        let key = GroupKey::derive(&group, password, kdf)?;
        std::fs::create_dir_all(&self.root)?;
        let identity = match self.read_identity() {
            Ok(id) => id,
            Err(_) => {
                let id = DeviceIdentity::generate();
                self.write_secret(IDENTITY, &id.secret_bytes())?;
                id
            }
        };
        self.save_key(&key)?;
        let mut settings = settings(&group);
        settings.kdf = kdf;
        self.save_settings(&settings)?;
        Ok(Joined {
            identity,
            group,
            key,
            settings,
        })
    }

    /// Loads a joined state.
    pub fn load(&self) -> Result<Joined> {
        let identity = self.read_identity()?;
        let key: GroupKey = postcard::from_bytes(&self.read_secret(GROUP)?)
            .map_err(|e| Error::Protocol(format!("group.key: {e}")))?;
        let settings: Settings = serde_json::from_slice(&std::fs::read(self.root.join(SETTINGS))?)
            .map_err(|e| Error::Protocol(format!("settings.json: {e}")))?;
        let group = GroupConfig::new(&settings.group_name)?;
        Ok(Joined {
            identity,
            group,
            key,
            settings,
        })
    }

    /// Writes the settings (atomically: temp file, then rename).
    pub fn save_settings(&self, settings: &Settings) -> Result<()> {
        let json =
            serde_json::to_vec_pretty(settings).map_err(|e| Error::Protocol(e.to_string()))?;
        write_atomic(&self.root.join(SETTINGS), &json, false)
    }

    /// Replaces the stored group key (after a password change).
    pub fn save_key(&self, key: &GroupKey) -> Result<()> {
        let bytes = postcard::to_stdvec(key).map_err(|e| Error::Protocol(e.to_string()))?;
        self.write_secret(GROUP, &bytes)
    }

    /// Deletes the group key (leaving the group); identity and settings stay.
    pub fn forget_group(&self) -> Result<()> {
        if let Some(v) = &self.vault {
            v.delete(GROUP)?;
        }
        match std::fs::remove_file(self.root.join(GROUP)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
            _ => Ok(()),
        }
    }

    fn read_identity(&self) -> Result<DeviceIdentity> {
        let bytes = self.read_secret(IDENTITY)?;
        let secret: [u8; 32] = bytes.as_slice().try_into().map_err(|_| Error::InvalidKey)?;
        Ok(DeviceIdentity::from_secret_bytes(&secret))
    }
}

impl StateDir {
    fn has_secret(&self, name: &str) -> bool {
        self.root.join(name).exists()
            || self
                .vault
                .as_ref()
                .is_some_and(|v| matches!(v.get(name), Ok(Some(_))))
    }

    /// From the store; a key file left from before is moved into it first.
    fn read_secret(&self, name: &str) -> Result<Vec<u8>> {
        let file = self.root.join(name);
        let Some(v) = &self.vault else {
            return Ok(std::fs::read(file)?);
        };
        match v.get(name) {
            Ok(Some(bytes)) if !file.exists() => Ok(bytes),
            Ok(_) => {
                let bytes = std::fs::read(&file)?;
                self.move_into_store(v.as_ref(), name, &bytes);
                Ok(bytes)
            }
            Err(e) => {
                tracing::warn!("secret store unavailable, reading {name} from a file: {e}");
                Ok(std::fs::read(file)?)
            }
        }
    }

    fn write_secret(&self, name: &str, bytes: &[u8]) -> Result<()> {
        match &self.vault {
            Some(v) => {
                self.move_into_store(v.as_ref(), name, bytes);
                if self.root.join(name).exists() {
                    write_private(&self.root.join(name), bytes)?;
                }
                Ok(())
            }
            None => write_private(&self.root.join(name), bytes),
        }
    }

    /// Stores `bytes`, reads them back, then removes the file. On any failure the key
    /// stays in (or goes to) the file.
    fn move_into_store(&self, v: &dyn SecretStore, name: &str, bytes: &[u8]) {
        let file = self.root.join(name);
        let stored = v
            .set(name, bytes)
            .and_then(|()| v.get(name))
            .is_ok_and(|b| b.as_deref() == Some(bytes));
        if stored {
            if let Err(e) = std::fs::remove_file(&file)
                && e.kind() != std::io::ErrorKind::NotFound
            {
                tracing::warn!("couldn't remove {name} after moving it: {e}");
            }
        } else {
            tracing::warn!("secret store refused {name}; keeping it in a file");
            if let Err(e) = write_private(&file, bytes) {
                tracing::warn!("couldn't write {name}: {e}");
            }
        }
    }
}

fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    write_atomic(path, bytes, true)
}

pub(crate) fn write_atomic(path: &Path, bytes: &[u8], private: bool) -> Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        if private {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        #[cfg(not(unix))]
        let _ = private;
        let mut f = opts.open(&tmp)?;
        std::io::Write::write_all(&mut f, bytes)?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}

pub(crate) fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir() -> StateDir {
        StateDir::new(std::env::temp_dir().join(format!(
            "localdrop-state-{}",
            localdrop_core::JobId::random()
        )))
    }

    #[test]
    fn init_load_and_rejoin_keep_identity() {
        let d = dir();
        assert!(!d.is_joined());
        let a = d
            .init(
                "Home",
                "pw-1234567890",
                |g| Settings::new("laptop", g.name()),
                KdfParams::INSECURE_TEST,
            )
            .unwrap();
        assert!(d.is_joined());
        let loaded = d.load().unwrap();
        assert_eq!(loaded.identity.device_id(), a.identity.device_id());
        assert_eq!(loaded.key.fingerprint(), a.key.fingerprint());
        assert_eq!(loaded.settings.group_name, "home");
        assert_eq!(loaded.group.name(), "home");

        // Joining another group keeps the device identity.
        let b = d
            .init(
                "office",
                "other-password",
                |g| Settings::new("laptop", g.name()),
                KdfParams::INSECURE_TEST,
            )
            .unwrap();
        assert_eq!(b.identity.device_id(), a.identity.device_id());
        assert_ne!(b.key.fingerprint(), a.key.fingerprint());

        let mut s = b.settings;
        let key = NetworkKey([5; 32]);
        s.set_trust(key, "Home", NetworkKind::WiFi, false, NetworkTrust::Trusted);
        s.set_trust(
            key,
            "Home",
            NetworkKind::WiFi,
            false,
            NetworkTrust::NeverAsk,
        );
        d.save_settings(&s).unwrap();
        let back = d.load().unwrap().settings;
        assert_eq!(back.known_networks.len(), 1);
        assert_eq!(back.network(&key).unwrap().trust, NetworkTrust::NeverAsk);

        d.forget_group().unwrap();
        assert!(!d.is_joined());
        std::fs::remove_dir_all(d.path()).unwrap();
    }

    #[derive(Default)]
    struct MemStore {
        map: std::sync::Mutex<std::collections::HashMap<String, Vec<u8>>>,
        broken: std::sync::atomic::AtomicBool,
    }

    impl SecretStore for MemStore {
        fn get(&self, name: &str) -> Result<Option<Vec<u8>>> {
            if self.broken.load(std::sync::atomic::Ordering::Relaxed) {
                return Err(Error::Protocol("locked".into()));
            }
            Ok(self.map.lock().unwrap().get(name).cloned())
        }
        fn set(&self, name: &str, secret: &[u8]) -> Result<()> {
            if self.broken.load(std::sync::atomic::Ordering::Relaxed) {
                return Err(Error::Protocol("locked".into()));
            }
            self.map
                .lock()
                .unwrap()
                .insert(name.to_owned(), secret.to_vec());
            Ok(())
        }
        fn delete(&self, name: &str) -> Result<()> {
            self.map.lock().unwrap().remove(name);
            Ok(())
        }
    }

    #[test]
    fn keys_move_into_a_secret_store_and_back_out_on_failure() {
        let files = dir();
        let joined = files
            .init(
                "home",
                "pw",
                |g| Settings::new("x", g.name()),
                KdfParams::INSECURE_TEST,
            )
            .unwrap();
        assert!(files.path().join(GROUP).exists());

        // Opening with a store moves both key files into it.
        let store = std::sync::Arc::new(MemStore::default());
        let d = StateDir::new(files.path()).with_secret_store(store.clone());
        let loaded = d.load().unwrap();
        assert_eq!(loaded.identity.device_id(), joined.identity.device_id());
        assert!(d.keys_in_store());
        assert!(!d.path().join(IDENTITY).exists() && !d.path().join(GROUP).exists());
        assert!(d.is_joined());
        let again = d.load().unwrap();
        assert_eq!(again.key.fingerprint(), joined.key.fingerprint());

        // A password change goes to the store; leaving deletes it there.
        let key = GroupKey::derive(
            &GroupConfig::new("home").unwrap(),
            "new-pw",
            KdfParams::INSECURE_TEST,
        )
        .unwrap();
        d.save_key(&key).unwrap();
        assert!(!d.path().join(GROUP).exists());
        assert_eq!(d.load().unwrap().key.fingerprint(), key.fingerprint());
        d.forget_group().unwrap();
        assert!(!d.is_joined());

        // A store that fails keeps new keys in files.
        store
            .broken
            .store(true, std::sync::atomic::Ordering::Relaxed);
        d.save_key(&key).unwrap();
        assert!(d.path().join(GROUP).exists());
        assert!(!d.keys_in_store());
        std::fs::remove_dir_all(d.path()).unwrap();
    }

    #[test]
    fn sealed_keys_replace_the_key_files() {
        let files = dir();
        let joined = files
            .init(
                "home",
                "pw",
                |g| Settings::new("x", g.name()),
                KdfParams::INSECURE_TEST,
            )
            .unwrap();
        let d = StateDir::new(files.path()).with_sealed_keys(&[3; 32]);
        let loaded = d.load().unwrap();
        assert_eq!(loaded.identity.device_id(), joined.identity.device_id());
        assert!(d.keys_in_store());
        assert!(d.path().join("group.key.sealed").exists());
        assert!(!d.path().join(GROUP).exists());
        // Another file key can't read them.
        assert!(
            StateDir::new(files.path())
                .with_sealed_keys(&[4; 32])
                .load()
                .is_err()
        );
        std::fs::remove_dir_all(d.path()).unwrap();
    }

    /// Uses the real system store; run by hand on a desktop:
    /// `cargo test -p localdrop-node --features system-keys -- --ignored system_keys`.
    #[cfg(all(feature = "system-keys", not(target_os = "android")))]
    #[test]
    #[ignore = "touches the user's real credential store"]
    fn system_keys_round_trip() {
        let d = dir().with_system_keys();
        let a = d
            .init(
                "home",
                "pw",
                |g| Settings::new("x", g.name()),
                KdfParams::INSECURE_TEST,
            )
            .unwrap();
        assert!(d.keys_in_store(), "keys fell back to files");
        let b = d.load().unwrap();
        assert_eq!(a.identity.device_id(), b.identity.device_id());
        d.forget_group().unwrap();
        assert!(!d.is_joined());
        crate::keys::SystemKeys::new(d.path())
            .delete(IDENTITY)
            .unwrap();
        std::fs::remove_dir_all(d.path()).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn key_files_are_private() {
        use std::os::unix::fs::PermissionsExt;
        let d = dir();
        d.init(
            "home",
            "pw",
            |g| Settings::new("x", g.name()),
            KdfParams::INSECURE_TEST,
        )
        .unwrap();
        for f in [IDENTITY, GROUP] {
            let mode = std::fs::metadata(d.path().join(f))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600, "{f}");
        }
        std::fs::remove_dir_all(d.path()).unwrap();
    }
}

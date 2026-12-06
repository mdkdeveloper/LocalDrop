//! What the Flutter app calls (docs/node-api.md). `flutter_rust_bridge_codegen generate`
//! turns this module into `app/lib/src/rust/api/node.dart`.
//!
//! The node needs a tokio runtime; FRB's own executor is not one, so every call runs on
//! [`RT`]. Types crossing the bridge are flat DTOs with hex-string ids and plain enums
//! (no enums with fields, which would need `freezed` on the Dart side).

use std::str::FromStr;
use std::sync::{Arc, LazyLock, Mutex};

use anyhow::{Context, Result, anyhow};
use flutter_rust_bridge::frb;
use localdrop_core::{DeviceId, JobId, KdfParams};
use localdrop_node::{
    self as ln, Destination, Direction, JobState, NetworkSelection, NetworkTrust, Node, NodeEvent,
    OnNewNetwork, Presence, StateDir,
};
use tokio::sync::mpsc::UnboundedReceiver;

use crate::frb_generated::StreamSink;

static RT: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("localdrop")
        .enable_all()
        .build()
        .expect("tokio runtime")
});

/// Runs `f` on the node's runtime and waits for it from any executor.
async fn on_rt<T: Send + 'static>(
    f: impl std::future::Future<Output = Result<T>> + Send + 'static,
) -> Result<T> {
    RT.spawn(f).await.context("node task failed")?
}

#[frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
    let fmt = tracing_subscriber::fmt().with_env_filter(
        tracing_subscriber::EnvFilter::try_from_default_env()
            .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
    );
    #[cfg(target_os = "android")]
    let fmt = fmt.with_ansi(false).without_time().with_writer(|| Logcat);
    let _ = fmt.try_init();
    // Laptop or desktop, where the core can't find out by itself.
    if let Some(battery) = crate::power::has_battery() {
        localdrop_node::set_form_factor(Some(if battery { "laptop" } else { "desktop" }.into()));
    }
}

/// Lines of the node's log to logcat (`adb logcat -s localdrop`), through the logger
/// flutter_rust_bridge sets up.
#[cfg(target_os = "android")]
struct Logcat;

#[cfg(target_os = "android")]
impl std::io::Write for Logcat {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        for line in String::from_utf8_lossy(buf).lines() {
            log::info!(target: "localdrop", "{line}");
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

// -- DTOs ---------------------------------------------------------------------------------

pub struct GroupInfoDto {
    pub name: String,
    pub fingerprint: String,
}

impl From<ln::GroupInfo> for GroupInfoDto {
    fn from(g: ln::GroupInfo) -> Self {
        Self {
            name: g.name,
            fingerprint: g.fingerprint,
        }
    }
}

pub enum PresenceDto {
    Online,
    Found,
    Offline,
}

pub enum AcceptPolicyDto {
    AutoAccept,
    Ask,
}

/// A device's own receive folders; `None` = like the app setting.
pub struct DeviceFoldersDto {
    pub inbox_dir: Option<String>,
    pub deferred_inbox_dir: Option<String>,
}

pub enum ThemeModeDto {
    System,
    Light,
    Dark,
}

/// Desktop: what closing the window does.
pub enum CloseActionDto {
    Ask,
    Tray,
    Quit,
}

/// Settings of the app kept in the node's settings file (theme, startup, notifications).
pub struct AppPrefsDto {
    pub theme: ThemeModeDto,
    pub launch_at_login: bool,
    pub run_in_background: bool,
    pub notify_incoming: bool,
    pub notify_finished: bool,
    pub notify_failed: bool,
    pub notify_untrusted_network: bool,
    pub notify_device_back: bool,
    pub close_action: CloseActionDto,
}

impl From<ln::AppPrefs> for AppPrefsDto {
    fn from(p: ln::AppPrefs) -> Self {
        Self {
            theme: match p.theme {
                ln::ThemeMode::System => ThemeModeDto::System,
                ln::ThemeMode::Light => ThemeModeDto::Light,
                ln::ThemeMode::Dark => ThemeModeDto::Dark,
            },
            launch_at_login: p.launch_at_login,
            run_in_background: p.run_in_background,
            notify_incoming: p.notify.incoming,
            notify_finished: p.notify.finished,
            notify_failed: p.notify.failed,
            notify_untrusted_network: p.notify.untrusted_network,
            notify_device_back: p.notify.device_back,
            close_action: match p.close_action {
                ln::CloseAction::Ask => CloseActionDto::Ask,
                ln::CloseAction::Tray => CloseActionDto::Tray,
                ln::CloseAction::Quit => CloseActionDto::Quit,
            },
        }
    }
}

impl From<AppPrefsDto> for ln::AppPrefs {
    fn from(p: AppPrefsDto) -> Self {
        Self {
            theme: match p.theme {
                ThemeModeDto::System => ln::ThemeMode::System,
                ThemeModeDto::Light => ln::ThemeMode::Light,
                ThemeModeDto::Dark => ln::ThemeMode::Dark,
            },
            launch_at_login: p.launch_at_login,
            run_in_background: p.run_in_background,
            notify: ln::NotifyPrefs {
                incoming: p.notify_incoming,
                finished: p.notify_finished,
                failed: p.notify_failed,
                untrusted_network: p.notify_untrusted_network,
                device_back: p.notify_device_back,
            },
            close_action: match p.close_action {
                CloseActionDto::Ask => ln::CloseAction::Ask,
                CloseActionDto::Tray => ln::CloseAction::Tray,
                CloseActionDto::Quit => ln::CloseAction::Quit,
            },
        }
    }
}

fn accept_in(p: AcceptPolicyDto) -> localdrop_core::AcceptPolicy {
    match p {
        AcceptPolicyDto::AutoAccept => localdrop_core::AcceptPolicy::AutoAccept,
        AcceptPolicyDto::Ask => localdrop_core::AcceptPolicy::Ask,
    }
}

fn path_out(p: Option<std::path::PathBuf>) -> Option<String> {
    p.map(|p| p.to_string_lossy().into_owned())
}

pub struct DeviceDto {
    pub id: String,
    pub name: String,
    pub presence: PresenceDto,
    pub last_seen_unix: u64,
    pub accept_override: Option<AcceptPolicyDto>,
    pub queued_jobs: u32,
    /// `windows`, `macos`, `linux`, `linux:<distro>`, `android`, `ios`; empty = unknown.
    pub platform: String,
    /// `phone`, `tablet`, `laptop`, `desktop`; empty = unknown.
    pub form_factor: String,
}

pub enum DirectionDto {
    Outgoing,
    Incoming,
}

pub enum JobStateDto {
    Waiting,
    AwaitingAccept,
    AwaitingConflictDecision,
    LowSpace,
    InProgress,
    Paused,
    SourceChanged,
    NoAnswer,
    Completed,
    CompletedWithErrors,
    Rejected,
    Failed,
    Cancelled,
    Expired,
}

fn job_state(s: JobState) -> JobStateDto {
    match s {
        JobState::Waiting => JobStateDto::Waiting,
        JobState::AwaitingAccept => JobStateDto::AwaitingAccept,
        JobState::AwaitingConflictDecision => JobStateDto::AwaitingConflictDecision,
        JobState::LowSpace => JobStateDto::LowSpace,
        JobState::InProgress => JobStateDto::InProgress,
        JobState::Paused => JobStateDto::Paused,
        JobState::SourceChanged => JobStateDto::SourceChanged,
        JobState::NoAnswer => JobStateDto::NoAnswer,
        JobState::Completed => JobStateDto::Completed,
        JobState::CompletedWithErrors => JobStateDto::CompletedWithErrors,
        JobState::Rejected => JobStateDto::Rejected,
        JobState::Failed => JobStateDto::Failed,
        JobState::Cancelled => JobStateDto::Cancelled,
        JobState::Expired => JobStateDto::Expired,
    }
}

/// `Destination`: `share_id` empty = the inbox. `share_name` is the share's name as
/// last known, empty when unknown.
pub struct DestinationDto {
    pub share_id: String,
    pub share_name: String,
    pub path: String,
}

fn destination(d: &Destination, share_name: String) -> DestinationDto {
    match d {
        Destination::Inbox => DestinationDto {
            share_id: String::new(),
            share_name: String::new(),
            path: String::new(),
        },
        Destination::Share { share_id, path } => DestinationDto {
            share_id: share_id.to_string(),
            share_name,
            path: path.clone(),
        },
    }
}

pub struct JobDto {
    pub id: String,
    pub peer: String,
    pub direction: DirectionDto,
    pub name: String,
    pub destination: DestinationDto,
    pub deferred: bool,
    pub files_total: u32,
    pub bytes_total: u64,
    pub bytes_done: u64,
    pub state: JobStateDto,
    pub created_unix: u64,
    /// Send ahead: dropped if it hasn't started by then (Unix seconds).
    pub expires_unix: Option<u64>,
}

impl From<ln::JobView> for JobDto {
    fn from(j: ln::JobView) -> Self {
        Self {
            id: j.id.to_string(),
            peer: j.peer.to_string(),
            direction: match j.direction {
                Direction::Outgoing => DirectionDto::Outgoing,
                Direction::Incoming => DirectionDto::Incoming,
            },
            name: j.name,
            destination: destination(&j.destination, j.share_name),
            deferred: j.deferred,
            files_total: j.files_total,
            bytes_total: j.bytes_total,
            bytes_done: j.bytes_done,
            state: job_state(j.state),
            created_unix: j.created_unix,
            expires_unix: j.expires_unix,
        }
    }
}

pub enum ConflictModeDto {
    KeepExisting,
    KeepBoth,
    ReplaceWithBackup,
    ReplaceConflicting,
    Mirror,
}

fn conflict_mode(m: ln::ConflictMode) -> ConflictModeDto {
    match m {
        ln::ConflictMode::KeepExisting => ConflictModeDto::KeepExisting,
        ln::ConflictMode::KeepBoth => ConflictModeDto::KeepBoth,
        ln::ConflictMode::ReplaceWithBackup => ConflictModeDto::ReplaceWithBackup,
        ln::ConflictMode::ReplaceConflicting => ConflictModeDto::ReplaceConflicting,
        ln::ConflictMode::Mirror => ConflictModeDto::Mirror,
    }
}

// -- shares, remote browsing, backups (M4) ------------------------------------------------

pub enum DeleteModeDto {
    Deny,
    Trash,
    Permanent,
}

fn delete_mode(d: ln::DeleteMode) -> DeleteModeDto {
    match d {
        ln::DeleteMode::Deny => DeleteModeDto::Deny,
        ln::DeleteMode::Trash => DeleteModeDto::Trash,
        ln::DeleteMode::Permanent => DeleteModeDto::Permanent,
    }
}

fn delete_mode_in(d: DeleteModeDto) -> ln::DeleteMode {
    match d {
        DeleteModeDto::Deny => ln::DeleteMode::Deny,
        DeleteModeDto::Trash => ln::DeleteMode::Trash,
        DeleteModeDto::Permanent => ln::DeleteMode::Permanent,
    }
}

fn conflict_mode_in(m: ConflictModeDto) -> ln::ConflictMode {
    match m {
        ConflictModeDto::KeepExisting => ln::ConflictMode::KeepExisting,
        ConflictModeDto::KeepBoth => ln::ConflictMode::KeepBoth,
        ConflictModeDto::ReplaceWithBackup => ln::ConflictMode::ReplaceWithBackup,
        ConflictModeDto::ReplaceConflicting => ln::ConflictMode::ReplaceConflicting,
        ConflictModeDto::Mirror => ln::ConflictMode::Mirror,
    }
}

/// Permissions with every field set (effective, or the app defaults).
pub struct PermsDto {
    pub browse: bool,
    pub download: bool,
    pub upload: bool,
    pub delete: DeleteModeDto,
}

/// A share's own settings: `None` = like the app default.
pub struct OverridesDto {
    pub browse: Option<bool>,
    pub download: Option<bool>,
    pub upload: Option<bool>,
    pub delete: Option<DeleteModeDto>,
    /// `conflicts_set` false = the app's policy; otherwise `conflicts_auto` (None = Ask).
    pub conflicts_set: bool,
    pub conflicts_auto: Option<ConflictModeDto>,
    /// Backup retention; `retention_set` false = the app's.
    pub retention_set: bool,
    pub keep_days: u32,
    pub keep_mb: u64,
}

/// One of this device's shared folders.
pub struct ShareDto {
    pub id: String,
    pub name: String,
    pub root: String,
    /// Empty = all group members.
    pub devices: Vec<String>,
    pub overrides: OverridesDto,
    /// With the defaults filled in.
    pub effective: PermsDto,
}

/// App-wide defaults for shares (`d-defaults`).
pub struct ShareDefaultsDto {
    pub perms: PermsDto,
    /// None = Ask.
    pub conflicts_auto: Option<ConflictModeDto>,
    /// 0 = no limit.
    pub keep_days: u32,
    pub keep_mb: u64,
}

/// A share of another device, with this device's permissions there.
pub struct RemoteShareDto {
    pub id: String,
    pub name: String,
    pub perms: PermsDto,
}

fn remote_share(s: ln::ShareInfo) -> RemoteShareDto {
    RemoteShareDto {
        id: s.share_id.to_string(),
        name: s.name,
        perms: PermsDto {
            browse: s.permissions.browse,
            download: s.permissions.download,
            upload: s.permissions.upload,
            delete: delete_mode(s.permissions.delete),
        },
    }
}

/// A queued file that changed since it was queued.
pub struct ChangedFileDto {
    pub path: String,
    pub size_before: u64,
    pub size_now: u64,
}

/// What changed in a queued job's files (`changed` / `d-changed`).
pub struct SourceChangesDto {
    pub changed: Vec<ChangedFileDto>,
    pub missing: Vec<String>,
    pub unchanged: u32,
}

fn changed_files(v: Vec<ln::ChangedFile>) -> Vec<ChangedFileDto> {
    v.into_iter()
        .map(|f| ChangedFileDto {
            path: f.path,
            size_before: f.size_before,
            size_now: f.size_now,
        })
        .collect()
}

/// The sender's answer to "files changed since you queued them".
pub enum SourceChangedChoiceDto {
    SendCurrent,
    SkipChanged,
    Cancel,
    Later,
}

/// Files and total size of what is about to be queued.
pub struct MeasureDto {
    pub files: u32,
    pub bytes: u64,
}

pub enum EntryKindDto {
    File,
    Dir,
    Symlink,
}

pub struct DirEntryDto {
    pub name: String,
    pub kind: EntryKindDto,
    pub size: u64,
    pub mtime_unix_ms: i64,
}

/// One answer of [`LdNode::stat_remote`].
pub struct StatDto {
    pub path: String,
    pub entry: Option<DirEntryDto>,
}

pub struct DirPageDto {
    pub entries: Vec<DirEntryDto>,
    /// Pass back for the next page; `None` on the last.
    pub next: Option<Vec<u8>>,
}

pub struct SearchHitDto {
    pub share_id: String,
    pub path: String,
    pub kind: EntryKindDto,
    pub size: u64,
    pub mtime_unix_ms: i64,
}

pub struct SearchPageDto {
    pub hits: Vec<SearchHitDto>,
    pub next: Option<Vec<u8>>,
}

pub struct PathResultDto {
    pub path: String,
    /// `None` = deleted.
    pub error: Option<String>,
}

pub struct BackupSetDto {
    pub share_id: String,
    pub share_name: String,
    pub name: String,
    /// App trash rather than a backup set.
    pub trash: bool,
    pub created_unix: u64,
    pub from: Option<String>,
    pub files: u32,
    pub bytes: u64,
}

pub struct BackupFileDto {
    pub path: String,
    pub size: u64,
}

pub struct RestoredDto {
    pub files: u32,
    /// `path: why` for files that could not be put back.
    pub errors: Vec<String>,
}

fn kind(k: ln::EntryKind) -> EntryKindDto {
    match k {
        ln::EntryKind::File => EntryKindDto::File,
        ln::EntryKind::Dir => EntryKindDto::Dir,
        ln::EntryKind::Symlink => EntryKindDto::Symlink,
    }
}

fn perms(p: ln::Permissions) -> PermsDto {
    PermsDto {
        browse: p.browse,
        download: p.download,
        upload: p.upload,
        delete: delete_mode(p.delete),
    }
}

fn retention_in(days: u32, mb: u64) -> ln::Retention {
    ln::Retention {
        max_days: (days > 0).then_some(days),
        max_bytes: (mb > 0).then_some(mb * 1_000_000),
    }
}

fn share_id(s: &str) -> Result<localdrop_core::ShareId> {
    localdrop_core::ShareId::from_str(s).map_err(|_| anyhow!("bad share id {s}"))
}

fn set_kind(trash: bool) -> ln::SetKind {
    if trash {
        ln::SetKind::Trash
    } else {
        ln::SetKind::Backup
    }
}

pub enum FileStateDto {
    Waiting,
    Done,
    Failed,
    Skipped,
}

/// One file in the transfer details. `reason` is empty, or why it failed or was skipped:
/// `corrupted`, `locked`, `write`, `changed`, `missing`, `read`.
pub struct FileDto {
    pub index: u32,
    pub path: String,
    pub size: u64,
    pub state: FileStateDto,
    pub reason: String,
}

impl From<ln::FileView> for FileDto {
    fn from(f: ln::FileView) -> Self {
        use ln::{FileFailReason as F, SkipReason as S};
        let (state, reason) = match f.state {
            ln::FileState::Waiting => (FileStateDto::Waiting, ""),
            ln::FileState::Done => (FileStateDto::Done, ""),
            ln::FileState::Kept => (FileStateDto::Done, "kept"),
            ln::FileState::Failed(r) => (
                FileStateDto::Failed,
                match r {
                    F::HashMismatch => "corrupted",
                    F::TargetLocked => "locked",
                    F::WriteError => "write",
                },
            ),
            ln::FileState::Skipped(r) => (
                FileStateDto::Skipped,
                match r {
                    S::SourceChanged => "changed",
                    S::SourceLocked => "locked",
                    S::SourceMissing => "missing",
                    S::ReadError => "read",
                },
            ),
        };
        Self {
            index: f.index,
            path: f.path,
            size: f.size,
            state,
            reason: reason.to_owned(),
        }
    }
}

pub enum NetworkTrustDto {
    Trusted,
    NotTrusted,
    NeverAsk,
}

pub enum NetworkKindDto {
    WiFi,
    Ethernet,
}

pub struct NetworkDto {
    pub key: String,
    pub label: String,
    pub kind: NetworkKindDto,
    pub address: Option<String>,
    pub last_seen_unix: u64,
    pub connected: bool,
    pub active: bool,
    pub trust: NetworkTrustDto,
    pub weak_identity: bool,
}

pub struct NetworkSettingsDto {
    pub discover_at_launch: bool,
    pub ask_on_new_network: bool,
    pub trust_every_network: bool,
    /// Network menu: `None` = every trusted network.
    pub only_network: Option<String>,
}

pub enum JobActionDto {
    Pause,
    Resume,
    MoveToTop,
    Cancel,
    RetryFailed,
    OfferAgain,
    Clear,
}

pub enum EventKind {
    DiscoveryChanged,
    UntrustedNetwork,
    PeerFound,
    PeerOnline,
    PeerOffline,
    KeyMismatch,
    VersionMismatch,
    JobAdded,
    JobStateChanged,
    JobProgress,
    JobRemoved,
    IncomingRequest,
    ConflictAsked,
    DecisionMade,
    LowSpace,
    /// Queued files changed: `count` unchanged, `paths` missing, `changed` the rest.
    SourceChanged,
    /// A job's destination or expiry changed: replace the row with `job`.
    JobUpdated,
    Error,
    /// A newer event this app version doesn't know; ignore it.
    Other,
}

/// One `NodeEvent`, flattened: which fields are set depends on [`EventKind`].
pub struct EventDto {
    pub kind: EventKind,
    /// DiscoveryChanged.
    pub on: bool,
    /// DiscoveryChanged: active networks; IncomingRequest: files; ConflictAsked: conflicts.
    pub count: u32,
    /// Network key, device id or job id.
    pub id: String,
    /// Device id of the sender (IncomingRequest).
    pub from: String,
    /// Label, device name, job name or error message.
    pub text: String,
    pub job: Option<JobDto>,
    pub state: Option<JobStateDto>,
    /// JobProgress: done/total/speed; IncomingRequest: bytes in `a`;
    /// LowSpace: free in `a`, needed in `b`; VersionMismatch: theirs in `a`, ours in `b`.
    pub a: u64,
    pub b: u64,
    pub c: u64,
    pub destination: Option<DestinationDto>,
    /// ConflictAsked: the modes that may be chosen.
    pub modes: Vec<ConflictModeDto>,
    /// ConflictAsked: the first files `Mirror` would remove (their count is in `a`);
    /// SourceChanged: the missing files.
    pub paths: Vec<String>,
    /// SourceChanged: the changed files.
    pub changed: Vec<ChangedFileDto>,
    /// PeerOnline: its platform and form factor (see `DeviceDto`).
    pub platform: String,
    pub form_factor: String,
}

impl EventDto {
    fn new(kind: EventKind) -> Self {
        Self {
            kind,
            on: false,
            count: 0,
            id: String::new(),
            from: String::new(),
            text: String::new(),
            job: None,
            state: None,
            a: 0,
            b: 0,
            c: 0,
            destination: None,
            modes: Vec::new(),
            paths: Vec::new(),
            changed: Vec::new(),
            platform: String::new(),
            form_factor: String::new(),
        }
    }
}

fn event(e: NodeEvent) -> EventDto {
    use EventKind as K;
    match e {
        NodeEvent::DiscoveryChanged {
            on,
            active_networks,
        } => EventDto {
            on,
            count: active_networks,
            ..EventDto::new(K::DiscoveryChanged)
        },
        NodeEvent::UntrustedNetwork { key, label } => EventDto {
            id: key,
            text: label,
            ..EventDto::new(K::UntrustedNetwork)
        },
        NodeEvent::PeerFound { device } => EventDto {
            id: device.to_string(),
            ..EventDto::new(K::PeerFound)
        },
        NodeEvent::PeerOnline {
            device,
            name,
            platform,
            form_factor,
        } => EventDto {
            id: device.to_string(),
            text: name,
            platform,
            form_factor,
            ..EventDto::new(K::PeerOnline)
        },
        NodeEvent::PeerOffline { device } => EventDto {
            id: device.to_string(),
            ..EventDto::new(K::PeerOffline)
        },
        NodeEvent::KeyMismatch { device, name } => EventDto {
            id: device.to_string(),
            text: name,
            ..EventDto::new(K::KeyMismatch)
        },
        NodeEvent::VersionMismatch {
            device,
            name,
            theirs,
            ours,
        } => EventDto {
            id: device.to_string(),
            text: name,
            a: theirs.into(),
            b: ours.into(),
            ..EventDto::new(K::VersionMismatch)
        },
        NodeEvent::JobAdded { job } => EventDto {
            id: job.id.to_string(),
            job: Some(job.into()),
            ..EventDto::new(K::JobAdded)
        },
        NodeEvent::JobStateChanged { id, state } => EventDto {
            id: id.to_string(),
            state: Some(job_state(state)),
            ..EventDto::new(K::JobStateChanged)
        },
        NodeEvent::JobProgress {
            id,
            bytes_done,
            bytes_total,
            speed_bps,
        } => EventDto {
            id: id.to_string(),
            a: bytes_done,
            b: bytes_total,
            c: speed_bps,
            ..EventDto::new(K::JobProgress)
        },
        NodeEvent::JobRemoved { id } => EventDto {
            id: id.to_string(),
            ..EventDto::new(K::JobRemoved)
        },
        NodeEvent::IncomingRequest {
            id,
            from,
            name,
            files,
            bytes,
            destination: d,
        } => EventDto {
            id: id.to_string(),
            from: from.to_string(),
            text: name,
            count: files,
            a: bytes,
            destination: Some(destination(&d, String::new())),
            ..EventDto::new(K::IncomingRequest)
        },
        NodeEvent::ConflictAsked {
            id,
            conflicts,
            allowed_modes,
            removes_total,
            removes,
        } => EventDto {
            id: id.to_string(),
            count: conflicts,
            a: u64::from(removes_total),
            modes: allowed_modes.into_iter().map(conflict_mode).collect(),
            paths: removes,
            ..EventDto::new(K::ConflictAsked)
        },
        NodeEvent::DecisionMade { id } => EventDto {
            id: id.to_string(),
            ..EventDto::new(K::DecisionMade)
        },
        NodeEvent::LowSpace { id, free, needed } => EventDto {
            id: id.to_string(),
            a: free,
            b: needed,
            ..EventDto::new(K::LowSpace)
        },
        NodeEvent::SourceChanged {
            id,
            changed,
            missing,
            unchanged,
        } => EventDto {
            id: id.to_string(),
            count: unchanged,
            paths: missing,
            changed: changed_files(changed),
            ..EventDto::new(K::SourceChanged)
        },
        NodeEvent::JobUpdated { job } => EventDto {
            id: job.id.to_string(),
            job: Some(job.into()),
            ..EventDto::new(K::JobUpdated)
        },
        NodeEvent::Error { message } => EventDto {
            text: message,
            ..EventDto::new(K::Error)
        },
        _ => EventDto::new(K::Other),
    }
}

fn device_id(s: &str) -> Result<DeviceId> {
    DeviceId::from_str(s).map_err(|_| anyhow!("bad device id {s}"))
}

fn job_id(s: &str) -> Result<JobId> {
    s.parse().map_err(|_| anyhow!("bad job id {s}"))
}

// -- Joining ------------------------------------------------------------------------------

/// The per-user state folder (`$LOCALDROP_HOME` or the platform default).
#[frb(sync)]
pub fn default_home() -> String {
    StateDir::default_location().to_string_lossy().into_owned()
}

/// Free and total bytes of the volume `path` is on, for the drive rows of the desktop
/// split view (`d-split`); `None` if they can't be read.
#[frb(sync)]
pub fn disk_space(path: String) -> Option<Vec<u64>> {
    let free = fs4::available_space(&path).ok()?;
    let total = fs4::total_space(&path).ok()?;
    Some(vec![free, total])
}

/// Android: the key that seals the device and group keys, unwrapped by the Android
/// Keystore in Kotlin and passed in before anything opens the state folder.
static FILE_KEY: std::sync::OnceLock<[u8; 32]> = std::sync::OnceLock::new();

/// Gives the node the key for sealed key files (Android). Call once, before
/// [`is_joined`], [`join_group`] or [`LdNode::open`]; later calls are ignored.
#[frb(sync)]
pub fn set_file_key(key: Vec<u8>) -> Result<(), String> {
    let key: [u8; 32] = key
        .try_into()
        .map_err(|_| "the file key must be 32 bytes".to_owned())?;
    let _ = FILE_KEY.set(key);
    Ok(())
}

/// The Wi-Fi name the phone is on, or `None` when it's unknown (no Wi-Fi, or the
/// location permission isn't granted). Identifies the network better than the router's
/// address.
#[frb(sync)]
pub fn set_wifi_name(name: Option<String>) {
    localdrop_node::set_wifi_name(name);
}

/// This device's platform as other devices see it (`windows`, `linux:ubuntu`, …).
#[frb(sync)]
pub fn local_platform() -> String {
    localdrop_node::local_platform()
}

/// This device's form factor as other devices see it (`laptop`, `phone`, …; empty =
/// unknown).
#[frb(sync)]
pub fn local_form_factor() -> String {
    localdrop_node::local_form_factor()
}

/// The form factor this device reports to others: `phone` or `tablet` (the app tells
/// them apart by the screen), `laptop` or `desktop`; `None` = the core's own guess.
#[frb(sync)]
pub fn set_form_factor(form: Option<String>) {
    localdrop_node::set_form_factor(form);
}

/// The state folder with the keys in the system's secure storage, or (Android) in files
/// sealed with the [`set_file_key`] key.
fn state_dir(home: String) -> StateDir {
    let dir = StateDir::new(home);
    #[cfg(not(target_os = "android"))]
    let dir = dir.with_system_keys();
    match FILE_KEY.get() {
        Some(key) => dir.with_sealed_keys(key),
        None => dir,
    }
}

/// Whether this device has joined a group in `home`.
#[frb(sync)]
pub fn is_joined(home: String) -> bool {
    state_dir(home).is_joined()
}

/// The join form: derives the key (Argon2id, ~0.5 s) and saves the state.
pub async fn join_group(
    home: String,
    group_name: String,
    password: String,
    device_name: String,
    trust_this_network: bool,
) -> Result<GroupInfoDto> {
    on_rt(async move {
        tokio::task::spawn_blocking(move || {
            ln::join_group(
                &state_dir(home),
                &group_name,
                &password,
                &device_name,
                trust_this_network,
                KdfParams::V1,
            )
            .map(|(g, _)| g.into())
            .map_err(anyhow::Error::from)
        })
        .await?
    })
    .await
}

// -- The node -----------------------------------------------------------------------------

/// A node opened from a joined state folder.
#[frb(opaque)]
pub struct LdNode {
    node: Arc<Node>,
    events: Mutex<Option<UnboundedReceiver<NodeEvent>>>,
}

impl LdNode {
    /// Opens the node of a joined state folder (not started yet). `default_inbox` is the
    /// platform's receive folder while the user hasn't picked one (Android); `None`
    /// keeps `Downloads/LocalDrop` in the home folder.
    pub async fn open(home: String, default_inbox: Option<String>) -> Result<LdNode> {
        let mut dir = state_dir(home);
        if let Some(inbox) = default_inbox {
            dir = dir.with_default_inbox(inbox);
        }
        // Node::open spawns nothing; it only needs the runtime later for `start`.
        let (node, rx) = Node::open_persistent(dir)?;
        Ok(LdNode {
            node: Arc::new(node),
            events: Mutex::new(Some(rx)),
        })
    }

    /// All node events, in order. Can be called once.
    pub fn events(&self, sink: StreamSink<EventDto>) -> Result<()> {
        let mut rx = self
            .events
            .lock()
            .map_err(|_| anyhow!("poisoned"))?
            .take()
            .ok_or_else(|| anyhow!("events already taken"))?;
        RT.spawn(async move {
            while let Some(e) = rx.recv().await {
                if sink.add(event(e)).is_err() {
                    break;
                }
            }
        });
        Ok(())
    }

    #[frb(sync)]
    pub fn device_id(&self) -> String {
        self.node.device_id().to_string()
    }

    #[frb(sync)]
    pub fn device_name(&self) -> String {
        self.node.settings().device_name
    }

    #[frb(sync)]
    pub fn group_info(&self) -> GroupInfoDto {
        self.node.group_info().into()
    }

    pub async fn start(&self) -> Result<()> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.start().await?) }).await
    }

    pub async fn stop(&self) -> Result<()> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.stop().await?) }).await
    }

    #[frb(sync)]
    pub fn discovery_on(&self) -> bool {
        self.node.discovery_on()
    }

    pub async fn set_discovery(&self, on: bool) -> Result<()> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.set_discovery(on).await?) }).await
    }

    pub async fn change_password(&self, current: String, new: String) -> Result<GroupInfoDto> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.change_password(current, new).await?.into()) }).await
    }

    pub async fn leave_group(&self, keep_queue: bool, forget_devices: bool) -> Result<()> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.leave_group(keep_queue, forget_devices).await?) }).await
    }

    // -- this device --

    #[frb(sync)]
    pub fn set_device_name(&self, name: String) -> Result<()> {
        Ok(self.node.set_device_name(name)?)
    }

    /// *Visible to your group*.
    #[frb(sync)]
    pub fn visible(&self) -> bool {
        self.node.settings().visible
    }

    pub async fn set_visible(&self, visible: bool) -> Result<()> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.set_visible(visible).await?) }).await
    }

    /// Fixed listening port, 0 = random at every start.
    #[frb(sync)]
    pub fn fixed_port(&self) -> u16 {
        self.node.fixed_port()
    }

    pub async fn set_fixed_port(&self, port: u16) -> Result<()> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.set_fixed_port(port).await?) }).await
    }

    /// The port in use now, if running.
    #[frb(sync)]
    pub fn listen_port(&self) -> Option<u16> {
        self.node.listen_port()
    }

    // -- devices --

    /// `None` = like the app default.
    #[frb(sync)]
    pub fn set_device_accept(&self, device: String, policy: Option<AcceptPolicyDto>) -> Result<()> {
        Ok(self
            .node
            .set_device_accept(device_id(&device)?, policy.map(accept_in))?)
    }

    /// A device's own receive folders.
    #[frb(sync)]
    pub fn device_folders(&self, device: String) -> Result<DeviceFoldersDto> {
        let f = self.node.device_folders(device_id(&device)?);
        Ok(DeviceFoldersDto {
            inbox_dir: path_out(f.inbox_dir),
            deferred_inbox_dir: path_out(f.deferred_inbox_dir),
        })
    }

    #[frb(sync)]
    pub fn set_device_folders(&self, device: String, folders: DeviceFoldersDto) -> Result<()> {
        Ok(self.node.set_device_folders(ln::DeviceFolders {
            device: device_id(&device)?,
            inbox_dir: folders.inbox_dir.map(Into::into),
            deferred_inbox_dir: folders.deferred_inbox_dir.map(Into::into),
        })?)
    }

    /// Forgets a device and its pinned key; its queued jobs are cancelled.
    #[frb(sync)]
    pub fn forget_device(&self, device: String) -> Result<()> {
        Ok(self.node.forget_device(device_id(&device)?)?)
    }

    #[frb(sync)]
    pub fn devices(&self) -> Result<Vec<DeviceDto>> {
        Ok(self
            .node
            .devices()?
            .into_iter()
            .map(|d| DeviceDto {
                id: d.id.to_string(),
                name: d.name,
                presence: match d.presence {
                    Presence::Online => PresenceDto::Online,
                    Presence::Found => PresenceDto::Found,
                    Presence::Offline => PresenceDto::Offline,
                },
                last_seen_unix: d.last_seen_unix,
                accept_override: d.accept_override.map(|p| match p {
                    localdrop_core::AcceptPolicy::AutoAccept => AcceptPolicyDto::AutoAccept,
                    localdrop_core::AcceptPolicy::Ask => AcceptPolicyDto::Ask,
                }),
                queued_jobs: d.queued_jobs,
                platform: d.platform,
                form_factor: d.form_factor,
            })
            .collect())
    }

    /// *Connect by address*; returns the device id that answered.
    pub async fn connect_address(&self, address: String, remember: bool) -> Result<String> {
        let n = self.node.clone();
        on_rt(async move { Ok(n.connect_address(address, remember).await?.to_string()) }).await
    }

    /// Round trip in milliseconds.
    pub async fn ping(&self, device: String) -> Result<f64> {
        let n = self.node.clone();
        let id = device_id(&device)?;
        on_rt(async move { Ok(n.ping(id).await?.as_secs_f64() * 1000.0) }).await
    }

    // -- networks --

    #[frb(sync)]
    pub fn networks(&self) -> Result<Vec<NetworkDto>> {
        Ok(self
            .node
            .networks()?
            .into_iter()
            .map(|n| NetworkDto {
                key: n.key,
                label: n.label,
                kind: match n.kind {
                    ln::api::NetworkKind::WiFi => NetworkKindDto::WiFi,
                    ln::api::NetworkKind::Ethernet => NetworkKindDto::Ethernet,
                },
                address: n.address,
                last_seen_unix: n.last_seen_unix,
                connected: n.connected,
                active: n.active,
                trust: match n.trust {
                    NetworkTrust::Trusted => NetworkTrustDto::Trusted,
                    NetworkTrust::NotTrusted => NetworkTrustDto::NotTrusted,
                    NetworkTrust::NeverAsk => NetworkTrustDto::NeverAsk,
                },
                weak_identity: n.weak_identity,
            })
            .collect())
    }

    pub async fn set_network_trust(&self, key: String, trust: NetworkTrustDto) -> Result<()> {
        let n = self.node.clone();
        let t = match trust {
            NetworkTrustDto::Trusted => NetworkTrust::Trusted,
            NetworkTrustDto::NotTrusted => NetworkTrust::NotTrusted,
            NetworkTrustDto::NeverAsk => NetworkTrust::NeverAsk,
        };
        on_rt(async move { Ok(n.set_network_trust(key, t).await?) }).await
    }

    #[frb(sync)]
    pub fn rename_network(&self, key: String, label: String) -> Result<()> {
        Ok(self.node.rename_network(key, label)?)
    }

    #[frb(sync)]
    pub fn forget_network(&self, key: String) -> Result<()> {
        Ok(self.node.forget_network(key)?)
    }

    #[frb(sync)]
    pub fn network_settings(&self) -> NetworkSettingsDto {
        let s = self.node.network_settings();
        NetworkSettingsDto {
            discover_at_launch: s.discover_at_launch,
            ask_on_new_network: s.on_new_network == OnNewNetwork::AskToTrust,
            trust_every_network: s.trust_every_network,
            only_network: match s.selection {
                NetworkSelection::TrustedNetworks => None,
                NetworkSelection::Only(k) => Some(k.0.iter().map(|b| format!("{b:02x}")).collect()),
            },
        }
    }

    pub async fn set_network_settings(&self, settings: NetworkSettingsDto) -> Result<()> {
        let n = self.node.clone();
        // The menu selection refers to a connected network's full key.
        let only = match &settings.only_network {
            None => None,
            Some(k) => Some(
                n.networks()?
                    .into_iter()
                    .find(|v| v.key.starts_with(k.as_str()))
                    .map(|v| v.key)
                    .ok_or_else(|| anyhow!("no such network"))?,
            ),
        };
        on_rt(async move {
            n.set_network_settings(move |s| {
                s.discover_at_launch = settings.discover_at_launch;
                s.on_new_network = if settings.ask_on_new_network {
                    OnNewNetwork::AskToTrust
                } else {
                    OnNewNetwork::StaySilent
                };
                s.trust_every_network = settings.trust_every_network;
                s.selection = match only.as_deref().and_then(parse_network_key) {
                    Some(k) => NetworkSelection::Only(k),
                    None => NetworkSelection::TrustedNetworks,
                };
            })
            .await?;
            Ok(())
        })
        .await
    }

    // -- own shares (M4) --

    #[frb(sync)]
    pub fn shares(&self) -> Vec<ShareDto> {
        self.node
            .shares()
            .into_iter()
            .map(|(s, eff)| ShareDto {
                id: s.id.to_string(),
                name: s.name,
                root: s
                    .root
                    .to_string_lossy()
                    .trim_start_matches(r"\\?\")
                    .to_owned(),
                devices: match s.audience {
                    ln::Audience::AllMembers => vec![],
                    ln::Audience::Devices(d) => d.iter().map(ToString::to_string).collect(),
                },
                overrides: OverridesDto {
                    browse: s.permissions.browse,
                    download: s.permissions.download,
                    upload: s.permissions.upload,
                    delete: s.permissions.delete.map(delete_mode),
                    conflicts_set: s.conflicts.is_some(),
                    conflicts_auto: match s.conflicts {
                        Some(ln::ConflictPolicy::Auto(m)) => Some(conflict_mode(m)),
                        _ => None,
                    },
                    retention_set: s.backups.is_some(),
                    keep_days: s.backups.and_then(|r| r.max_days).unwrap_or(0),
                    keep_mb: s
                        .backups
                        .and_then(|r| r.max_bytes)
                        .map_or(0, |b| b / 1_000_000),
                },
                effective: perms(eff),
            })
            .collect()
    }

    fn share_parts(
        &self,
        devices: Vec<String>,
        o: OverridesDto,
    ) -> Result<(
        ln::Audience,
        ln::PermissionOverrides,
        Option<ln::ConflictPolicy>,
        Option<ln::Retention>,
    )> {
        let audience = if devices.is_empty() {
            ln::Audience::AllMembers
        } else {
            ln::Audience::Devices(
                devices
                    .iter()
                    .map(|d| device_id(d))
                    .collect::<Result<_>>()?,
            )
        };
        let p = ln::PermissionOverrides {
            browse: o.browse,
            download: o.download,
            upload: o.upload,
            delete: o.delete.map(delete_mode_in),
        };
        let c = o.conflicts_set.then(|| match o.conflicts_auto {
            Some(m) => ln::ConflictPolicy::Auto(conflict_mode_in(m)),
            None => ln::ConflictPolicy::Ask,
        });
        let r = o
            .retention_set
            .then(|| retention_in(o.keep_days, o.keep_mb));
        Ok((audience, p, c, r))
    }

    /// Adds a folder to the whitelist; returns its id.
    #[frb(sync)]
    pub fn add_share(
        &self,
        name: String,
        root: String,
        devices: Vec<String>,
        overrides: OverridesDto,
    ) -> Result<String> {
        let (audience, p, c, r) = self.share_parts(devices, overrides)?;
        let id = self.node.add_share(name, root.into(), audience, p)?;
        if c.is_some() || r.is_some() {
            let mut s = self
                .node
                .shares()
                .into_iter()
                .map(|(s, _)| s)
                .find(|s| s.id == id)
                .ok_or_else(|| anyhow!("share vanished"))?;
            s.conflicts = c;
            s.backups = r;
            self.node.update_share(s)?;
        }
        Ok(id.to_string())
    }

    /// Changes a share's name, audience and settings (not its folder).
    #[frb(sync)]
    pub fn update_share(
        &self,
        id: String,
        name: String,
        devices: Vec<String>,
        overrides: OverridesDto,
    ) -> Result<()> {
        let id = share_id(&id)?;
        let (audience, permissions, conflicts, backups) = self.share_parts(devices, overrides)?;
        let mut s = self
            .node
            .shares()
            .into_iter()
            .map(|(s, _)| s)
            .find(|s| s.id == id)
            .ok_or_else(|| anyhow!("no such share"))?;
        s.name = name;
        s.audience = audience;
        s.permissions = permissions;
        s.conflicts = conflicts;
        s.backups = backups;
        self.node.update_share(s)?;
        Ok(())
    }

    #[frb(sync)]
    pub fn remove_share(&self, id: String) -> Result<()> {
        Ok(self.node.remove_share(share_id(&id)?)?)
    }

    #[frb(sync)]
    pub fn share_defaults(&self) -> ShareDefaultsDto {
        let (p, c) = self.node.share_defaults();
        let r = self.node.settings().shares.backups;
        ShareDefaultsDto {
            perms: perms(p),
            conflicts_auto: match c {
                ln::ConflictPolicy::Auto(m) => Some(conflict_mode(m)),
                ln::ConflictPolicy::Ask => None,
            },
            keep_days: r.max_days.unwrap_or(0),
            keep_mb: r.max_bytes.map_or(0, |b| b / 1_000_000),
        }
    }

    #[frb(sync)]
    pub fn set_share_defaults(&self, d: ShareDefaultsDto) -> Result<()> {
        let p = ln::Permissions {
            browse: d.perms.browse,
            download: d.perms.download,
            upload: d.perms.upload,
            delete: delete_mode_in(d.perms.delete),
        };
        let c = match d.conflicts_auto {
            Some(m) => ln::ConflictPolicy::Auto(conflict_mode_in(m)),
            None => ln::ConflictPolicy::Ask,
        };
        self.node.set_share_defaults(p, c)?;
        Ok(self
            .node
            .set_backup_retention(None, Some(retention_in(d.keep_days, d.keep_mb)))?)
    }

    // -- other devices' shares (M4) --

    pub async fn remote_shares(&self, device: String) -> Result<Vec<RemoteShareDto>> {
        let node = Arc::clone(&self.node);
        let peer = device_id(&device)?;
        on_rt(async move {
            Ok(node
                .remote_shares(peer)
                .await?
                .into_iter()
                .map(remote_share)
                .collect())
        })
        .await
    }

    pub async fn list_dir(
        &self,
        device: String,
        share: String,
        path: String,
        cursor: Option<Vec<u8>>,
    ) -> Result<DirPageDto> {
        let node = Arc::clone(&self.node);
        let (peer, share) = (device_id(&device)?, share_id(&share)?);
        on_rt(async move {
            let (entries, next) = node.list_dir(peer, share, path, cursor).await?;
            Ok(DirPageDto {
                entries: entries
                    .into_iter()
                    .map(|e| DirEntryDto {
                        name: e.name,
                        kind: kind(e.kind),
                        size: e.size,
                        mtime_unix_ms: e.mtime_unix_ms,
                    })
                    .collect(),
                next,
            })
        })
        .await
    }

    pub async fn search(
        &self,
        device: String,
        query: String,
        cursor: Option<Vec<u8>>,
    ) -> Result<SearchPageDto> {
        let node = Arc::clone(&self.node);
        let peer = device_id(&device)?;
        on_rt(async move {
            let (hits, next) = node.search(peer, vec![], query, cursor).await?;
            Ok(SearchPageDto {
                hits: hits
                    .into_iter()
                    .map(|h| SearchHitDto {
                        share_id: h.share_id.to_string(),
                        path: h.path,
                        kind: kind(h.kind),
                        size: h.size,
                        mtime_unix_ms: h.mtime_unix_ms,
                    })
                    .collect(),
                next,
            })
        })
        .await
    }

    /// Downloads from a device's share into `to`; returns the job id.
    pub async fn download(
        &self,
        device: String,
        share: String,
        paths: Vec<String>,
        to: String,
    ) -> Result<String> {
        let node = Arc::clone(&self.node);
        let (peer, share) = (device_id(&device)?, share_id(&share)?);
        on_rt(async move {
            Ok(node
                .download(peer, share, paths, to.into())
                .await?
                .to_string())
        })
        .await
    }

    pub async fn delete_remote(
        &self,
        device: String,
        share: String,
        paths: Vec<String>,
    ) -> Result<Vec<PathResultDto>> {
        let node = Arc::clone(&self.node);
        let (peer, share) = (device_id(&device)?, share_id(&share)?);
        on_rt(async move {
            Ok(node
                .delete_remote(peer, share, paths)
                .await?
                .into_iter()
                .map(|(path, error)| PathResultDto { path, error })
                .collect())
        })
        .await
    }

    pub async fn make_dir(&self, device: String, share: String, path: String) -> Result<()> {
        let node = Arc::clone(&self.node);
        let (peer, share) = (device_id(&device)?, share_id(&share)?);
        on_rt(async move { Ok(node.make_dir(peer, share, path).await?) }).await
    }

    /// Renames a file or folder in a device's share (`d-remote-folder` › Rename).
    pub async fn rename_remote(
        &self,
        device: String,
        share: String,
        path: String,
        new_name: String,
    ) -> Result<()> {
        let node = Arc::clone(&self.node);
        let (peer, share) = (device_id(&device)?, share_id(&share)?);
        on_rt(async move { Ok(node.rename_remote(peer, share, path, new_name).await?) }).await
    }

    /// Metadata of some paths in a device's share; `None` where there is none.
    pub async fn stat_remote(
        &self,
        device: String,
        share: String,
        paths: Vec<String>,
    ) -> Result<Vec<StatDto>> {
        let node = Arc::clone(&self.node);
        let (peer, share) = (device_id(&device)?, share_id(&share)?);
        on_rt(async move {
            Ok(node
                .stat_remote(peer, share, paths)
                .await?
                .into_iter()
                .map(|(path, e)| StatDto {
                    path,
                    entry: e.map(|e| DirEntryDto {
                        name: e.name,
                        kind: kind(e.kind),
                        size: e.size,
                        mtime_unix_ms: e.mtime_unix_ms,
                    }),
                })
                .collect())
        })
        .await
    }

    /// Uploads files and folders into a device's share (`path` inside it).
    pub async fn send_to_share(
        &self,
        device: String,
        share: String,
        path: String,
        paths: Vec<String>,
    ) -> Result<String> {
        let node = Arc::clone(&self.node);
        let target = device_id(&device)?;
        let share_id = share_id(&share)?;
        on_rt(async move {
            tokio::task::spawn_blocking(move || {
                node.send(ln::SendRequest {
                    target,
                    sources: paths.into_iter().map(Into::into).collect(),
                    destination: Destination::Share { share_id, path },
                })
                .map(|id| id.to_string())
                .map_err(|e| anyhow!("{e}"))
            })
            .await
            .context("send task failed")?
        })
        .await
    }

    // -- backups (M4c) --

    /// Backup sets and app-trash entries; `share` None = all folders.
    #[frb(sync)]
    pub fn backups(&self, share: Option<String>) -> Result<Vec<BackupSetDto>> {
        let id = share.map(|s| share_id(&s)).transpose()?;
        Ok(self
            .node
            .backups(id)
            .into_iter()
            .map(|b| BackupSetDto {
                share_id: b.share_id.to_string(),
                share_name: b.share_name,
                name: b.name,
                trash: b.kind == ln::SetKind::Trash,
                created_unix: b.created_unix,
                from: b.from,
                files: b.files,
                bytes: b.bytes,
            })
            .collect())
    }

    #[frb(sync)]
    pub fn backup_files(
        &self,
        share: String,
        trash: bool,
        set: String,
    ) -> Result<Vec<BackupFileDto>> {
        Ok(self
            .node
            .backup_files(share_id(&share)?, set_kind(trash), set)?
            .into_iter()
            .map(|(path, size)| BackupFileDto { path, size })
            .collect())
    }

    /// Restores a set (or `only` these paths; empty = all); the current versions go to
    /// the trash.
    pub async fn restore_backup(
        &self,
        share: String,
        trash: bool,
        set: String,
        only: Vec<String>,
        keep_set: bool,
    ) -> Result<RestoredDto> {
        let node = Arc::clone(&self.node);
        let share = share_id(&share)?;
        on_rt(async move {
            tokio::task::spawn_blocking(move || {
                let only = (!only.is_empty()).then_some(only);
                node.restore_backup(share, set_kind(trash), set, only, keep_set)
                    .map(|r| RestoredDto {
                        files: r.files,
                        errors: r
                            .errors
                            .into_iter()
                            .map(|(p, e)| format!("{p}: {e}"))
                            .collect(),
                    })
                    .map_err(|e| anyhow!("{e}"))
            })
            .await
            .context("restore task failed")?
        })
        .await
    }

    #[frb(sync)]
    pub fn delete_backup(&self, share: String, trash: bool, set: String) -> Result<()> {
        Ok(self
            .node
            .delete_backup(share_id(&share)?, set_kind(trash), set)?)
    }

    /// Deletes all backup sets (`trash` = empties the app trash instead) of one folder
    /// or all, for good. Returns how many sets went.
    #[frb(sync)]
    pub fn clear_backups(&self, share: Option<String>, trash: bool) -> Result<u32> {
        let id = share.map(|s| share_id(&s)).transpose()?;
        Ok(self.node.clear_backups(id, set_kind(trash))?)
    }

    // -- jobs --

    /// Sends files and folders to a device's inbox: live if it is online, otherwise
    /// queued until it is. Returns the job id. Scanning a big folder takes a moment, so
    /// it runs off the UI thread.
    pub async fn send(&self, device: String, paths: Vec<String>) -> Result<String> {
        let node = Arc::clone(&self.node);
        let target = device_id(&device)?;
        on_rt(async move {
            tokio::task::spawn_blocking(move || {
                node.send(ln::SendRequest {
                    target,
                    sources: paths.into_iter().map(Into::into).collect(),
                    destination: Destination::Inbox,
                })
                .map(|id| id.to_string())
                .map_err(|e| anyhow!("{e}"))
            })
            .await
            .context("send task failed")?
        })
        .await
    }

    /// The files of a job and how each one went (transfer details).
    #[frb(sync)]
    pub fn job_files(&self, id: String) -> Result<Vec<FileDto>> {
        Ok(self
            .node
            .job_files(job_id(&id)?)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Where the finished files of an incoming job landed.
    #[frb(sync)]
    pub fn received_paths(&self, id: String) -> Result<Vec<String>> {
        Ok(self
            .node
            .received_paths(job_id(&id)?)?
            .into_iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect())
    }

    /// Where received files land.
    #[frb(sync)]
    pub fn inbox_dir(&self) -> String {
        self.node.inbox_dir().to_string_lossy().into_owned()
    }

    #[frb(sync)]
    pub fn set_inbox_dir(&self, dir: String) -> Result<()> {
        Ok(self.node.set_inbox_dir(dir.into())?)
    }

    /// Where files from senders' offline queues land; `None` = like the inbox.
    #[frb(sync)]
    pub fn deferred_inbox_dir(&self) -> Option<String> {
        path_out(self.node.deferred_inbox_dir())
    }

    #[frb(sync)]
    pub fn set_deferred_inbox_dir(&self, dir: Option<String>) -> Result<()> {
        Ok(self.node.set_deferred_inbox_dir(dir.map(Into::into))?)
    }

    /// Accept policy for devices without their own.
    #[frb(sync)]
    pub fn default_accept(&self) -> AcceptPolicyDto {
        match self.node.default_accept() {
            localdrop_core::AcceptPolicy::AutoAccept => AcceptPolicyDto::AutoAccept,
            localdrop_core::AcceptPolicy::Ask => AcceptPolicyDto::Ask,
        }
    }

    #[frb(sync)]
    pub fn set_default_accept(&self, policy: AcceptPolicyDto) -> Result<()> {
        Ok(self.node.set_default_accept(accept_in(policy))?)
    }

    #[frb(sync)]
    pub fn app_prefs(&self) -> AppPrefsDto {
        self.node.app_prefs().into()
    }

    #[frb(sync)]
    pub fn set_app_prefs(&self, prefs: AppPrefsDto) -> Result<()> {
        Ok(self.node.set_app_prefs(prefs.into())?)
    }

    /// The app's saved view layout (JSON; empty if never saved).
    #[frb(sync)]
    pub fn ui_layout(&self) -> String {
        self.node.ui_layout()
    }

    #[frb(sync)]
    pub fn set_ui_layout(&self, layout: String) -> Result<()> {
        Ok(self.node.set_ui_layout(layout)?)
    }

    #[frb(sync)]
    pub fn jobs(&self) -> Result<Vec<JobDto>> {
        Ok(self.node.jobs()?.into_iter().map(Into::into).collect())
    }

    #[frb(sync)]
    pub fn job_action(&self, id: String, action: JobActionDto) -> Result<()> {
        let a = match action {
            JobActionDto::Pause => ln::JobAction::Pause,
            JobActionDto::Resume => ln::JobAction::Resume,
            JobActionDto::MoveToTop => ln::JobAction::MoveToTop,
            JobActionDto::Cancel => ln::JobAction::Cancel,
            JobActionDto::RetryFailed => ln::JobAction::RetryFailed,
            JobActionDto::OfferAgain => ln::JobAction::OfferAgain,
            JobActionDto::Clear => ln::JobAction::Clear,
        };
        Ok(self.node.job_action(job_id(&id)?, a)?)
    }

    /// Answers a conflict dialog (either side; the first answer wins); `None` cancels.
    #[frb(sync)]
    pub fn answer_conflict(&self, id: String, mode: Option<ConflictModeDto>) -> Result<()> {
        let mode = mode.map(|m| match m {
            ConflictModeDto::KeepExisting => ln::ConflictMode::KeepExisting,
            ConflictModeDto::KeepBoth => ln::ConflictMode::KeepBoth,
            ConflictModeDto::ReplaceWithBackup => ln::ConflictMode::ReplaceWithBackup,
            ConflictModeDto::ReplaceConflicting => ln::ConflictMode::ReplaceConflicting,
            ConflictModeDto::Mirror => ln::ConflictMode::Mirror,
        });
        Ok(self.node.answer_conflict(job_id(&id)?, mode)?)
    }

    // -- send ahead (M5) --

    /// A device's shares as of its last connection: where an upload queued while it is
    /// offline may go (those with `upload`).
    #[frb(sync)]
    pub fn cached_shares(&self, device: String) -> Result<Vec<RemoteShareDto>> {
        Ok(self
            .node
            .cached_shares(device_id(&device)?)
            .into_iter()
            .map(remote_share)
            .collect())
    }

    /// Whether queued files are copied into the app cache (mobile): then ask before
    /// copying a lot.
    #[frb(sync)]
    pub fn copies_to_outbox(&self) -> bool {
        self.node.copies_to_outbox()
    }

    /// Files and total size of files and folders (metadata only).
    pub async fn measure_sources(&self, paths: Vec<String>) -> Result<MeasureDto> {
        let node = Arc::clone(&self.node);
        tokio::task::spawn_blocking(move || {
            node.measure_sources(paths.into_iter().map(Into::into).collect())
                .map(|(files, bytes)| MeasureDto { files, bytes })
                .map_err(|e| anyhow!("{e}"))
        })
        .await
        .context("measure task failed")?
    }

    /// What changed in a queued job's files, checked now.
    #[frb(sync)]
    pub fn source_changes(&self, id: String) -> Result<SourceChangesDto> {
        let c = self.node.source_changes(job_id(&id)?)?;
        Ok(SourceChangesDto {
            changed: changed_files(c.changed),
            missing: c.missing,
            unchanged: c.unchanged,
        })
    }

    #[frb(sync)]
    pub fn answer_source_changed(&self, id: String, choice: SourceChangedChoiceDto) -> Result<()> {
        let c = match choice {
            SourceChangedChoiceDto::SendCurrent => ln::SourceChangedChoice::SendCurrent,
            SourceChangedChoiceDto::SkipChanged => ln::SourceChangedChoice::SkipChanged,
            SourceChangedChoiceDto::Cancel => ln::SourceChangedChoice::Cancel,
            SourceChangedChoiceDto::Later => ln::SourceChangedChoice::Later,
        };
        Ok(self.node.answer_source_changed(job_id(&id)?, c)?)
    }

    /// *Change destination* of a waiting job: `share` None = the inbox.
    #[frb(sync)]
    pub fn change_destination(
        &self,
        id: String,
        share: Option<String>,
        path: String,
    ) -> Result<()> {
        let dest = match share {
            None => Destination::Inbox,
            Some(s) => Destination::Share {
                share_id: share_id(&s)?,
                path,
            },
        };
        Ok(self.node.change_destination(job_id(&id)?, dest)?)
    }

    /// Drops the job if it hasn't started by `expires_unix`; `None` = never.
    #[frb(sync)]
    pub fn set_job_expiry(&self, id: String, expires_unix: Option<u64>) -> Result<()> {
        Ok(self.node.set_job_expiry(job_id(&id)?, expires_unix)?)
    }

    /// Accept / decline an incoming job; `always` accepts this device without asking.
    #[frb(sync)]
    pub fn answer_request(&self, id: String, accept: bool, always: bool) -> Result<()> {
        Ok(self
            .node
            .answer_request(job_id(&id)?, ln::AcceptAnswer { accept, always })?)
    }
}

fn parse_network_key(hex: &str) -> Option<localdrop_node::NetworkKey> {
    if hex.len() != 64 {
        return None;
    }
    let mut k = [0u8; 32];
    for (i, b) in k.iter_mut().enumerate() {
        *b = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(localdrop_node::NetworkKey(k))
}

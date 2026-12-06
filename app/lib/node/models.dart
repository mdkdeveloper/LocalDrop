// Dart side of the node API (docs/node-api.md). Mirrors the Rust types in
// localdrop-node so the flutter_rust_bridge bindings (M2) can replace the fake
// node without touching the UI. Ids are 32-character hex strings.

enum Presence { online, found, offline }

enum Direction { outgoing, incoming }

enum AcceptPolicy { autoAccept, ask }

/// `JobState` in localdrop-store.
enum JobState {
  waiting,
  awaitingAccept,
  awaitingConflictDecision,
  lowSpace,
  inProgress,
  paused,
  sourceChanged,
  noAnswer,
  completed,
  completedWithErrors,
  rejected,
  failed,
  cancelled,
  expired;

  bool get isActive => switch (this) {
    waiting ||
    awaitingAccept ||
    awaitingConflictDecision ||
    lowSpace ||
    inProgress ||
    paused ||
    sourceChanged => true,
    _ => false,
  };

  bool get needsDecision =>
      this == awaitingAccept ||
      this == awaitingConflictDecision ||
      this == sourceChanged;
}

enum ConflictMode {
  keepExisting,
  keepBoth,
  replaceWithBackup,
  replaceConflicting,
  mirror,
}

enum JobAction {
  pause,
  resume,
  moveToTop,
  cancel,
  retryFailed,
  offerAgain,
  clear,
}

/// What happened to one file of a job (`FileState` in localdrop-node).
enum FileState { waiting, done, failed, skipped }

/// One file in the transfer details (`FileView` in localdrop-node).
class JobFile {
  const JobFile({
    required this.index,
    required this.path,
    required this.size,
    required this.state,
    this.reason = '',
  });

  final int index;

  /// Relative path inside the job, `/`-separated.
  final String path;
  final int size;
  final FileState state;

  /// Why it failed or was skipped: `corrupted`, `locked`, `write`, `changed`,
  /// `missing`, `read`; empty otherwise.
  final String reason;
}

/// `Destination` in localdrop-protocol.
sealed class Destination {
  const Destination();
}

class InboxDestination extends Destination {
  const InboxDestination();
}

class ShareDestination extends Destination {
  const ShareDestination(this.shareId, this.shareName, this.path);
  final String shareId;
  final String shareName;
  final String path;
}

/// `NetworkTrust` in localdrop-node.
enum NetworkTrust { trusted, notTrusted, neverAsk }

/// `NetworkKind` in localdrop-discovery.
enum NetworkKind { wifi, ethernet }

/// A connected or remembered network (`NetworkView` in localdrop-node).
class NetworkView {
  const NetworkView({
    required this.key,
    required this.label,
    required this.kind,
    this.address,
    this.lastSeenUnix = 0,
    required this.connected,
    required this.active,
    required this.trust,
    this.weakIdentity = false,
  });

  /// Fingerprint, hex. Events may carry only its first 8 characters.
  final String key;
  final String label;
  final NetworkKind kind;

  /// This device's address while connected, e.g. `192.168.1.23/24`.
  final String? address;
  final int lastSeenUnix;
  final bool connected;

  /// Discovery runs on it now.
  final bool active;
  final NetworkTrust trust;

  /// Known only by subnet and gateway, so other networks may look the same.
  final bool weakIdentity;

  bool matches(String keyOrPrefix) =>
      keyOrPrefix.length >= 4 && key.startsWith(keyOrPrefix);

  NetworkView copyWith({
    String? label,
    bool? connected,
    bool? active,
    NetworkTrust? trust,
    String? address,
  }) => NetworkView(
    key: key,
    label: label ?? this.label,
    kind: kind,
    address: address ?? this.address,
    lastSeenUnix: lastSeenUnix,
    connected: connected ?? this.connected,
    active: active ?? this.active,
    trust: trust ?? this.trust,
    weakIdentity: weakIdentity,
  );
}

/// *Settings › Networks* (`NetworkSettings` in localdrop-node).
class NetworkSettings {
  const NetworkSettings({
    this.discoverAtLaunch = true,
    this.askOnNewNetwork = true,
    this.trustEveryNetwork = false,
    this.onlyNetwork,
  });

  final bool discoverAtLaunch;

  /// `OnNewNetwork::AskToTrust`; false = stay silent.
  final bool askOnNewNetwork;
  final bool trustEveryNetwork;

  /// Network menu: `null` = every trusted network, else only this key.
  final String? onlyNetwork;

  NetworkSettings copyWith({
    bool? discoverAtLaunch,
    bool? askOnNewNetwork,
    bool? trustEveryNetwork,
    String? Function()? onlyNetwork,
  }) => NetworkSettings(
    discoverAtLaunch: discoverAtLaunch ?? this.discoverAtLaunch,
    askOnNewNetwork: askOnNewNetwork ?? this.askOnNewNetwork,
    trustEveryNetwork: trustEveryNetwork ?? this.trustEveryNetwork,
    onlyNetwork: onlyNetwork != null ? onlyNetwork() : this.onlyNetwork,
  );
}

/// This device, as Settings › General shows it.
class ThisDevice {
  const ThisDevice({
    required this.id,
    required this.name,
    this.visible = true,
    this.fixedPort = 0,
    this.port,
    this.platform = '',
    this.formFactor = '',
  });

  final String id;
  final String name;

  /// What other devices see: see [DeviceView.platform] and [DeviceView.formFactor].
  final String platform;
  final String formFactor;

  /// *Visible to your group*: announce, or only browse.
  final bool visible;

  /// Fixed listening port; 0 = a random one at every start.
  final int fixedPort;

  /// Port in use now, if running.
  final int? port;
}

class GroupInfo {
  const GroupInfo(this.name, this.fingerprint);
  final String name;
  final String fingerprint;
}

class DeviceView {
  const DeviceView({
    required this.id,
    required this.name,
    this.presence = Presence.offline,
    this.lastSeenUnix = 0,
    this.acceptOverride,
    this.queuedJobs = 0,
    this.platform = '',
    this.formFactor = '',
  });

  final String id;
  final String name;
  final Presence presence;
  final int lastSeenUnix;
  final AcceptPolicy? acceptOverride;
  final int queuedJobs;

  /// The platform it last announced: `windows`, `macos`, `linux`, `linux:<distro>`,
  /// `android`, `ios`; empty = unknown. Picks the logo in its icon.
  final String platform;

  /// `phone`, `tablet`, `laptop`, `desktop`; empty = unknown. Picks the icon's shape.
  final String formFactor;

  DeviceView copyWith({
    String? name,
    Presence? presence,
    int? lastSeenUnix,
    int? queuedJobs,
    AcceptPolicy? Function()? acceptOverride,
    String? platform,
    String? formFactor,
  }) => DeviceView(
    id: id,
    platform: platform ?? this.platform,
    formFactor: formFactor ?? this.formFactor,
    name: name ?? this.name,
    presence: presence ?? this.presence,
    lastSeenUnix: lastSeenUnix ?? this.lastSeenUnix,
    acceptOverride: acceptOverride != null
        ? acceptOverride()
        : this.acceptOverride,
    queuedJobs: queuedJobs ?? this.queuedJobs,
  );
}

class JobView {
  const JobView({
    required this.id,
    required this.peer,
    required this.direction,
    required this.name,
    this.destination = const InboxDestination(),
    this.deferred = false,
    required this.filesTotal,
    required this.bytesTotal,
    this.bytesDone = 0,
    this.speedBps = 0,
    this.state = JobState.waiting,
    required this.createdUnix,
    this.expiresUnix,
  });

  final String id;
  final String peer;
  final Direction direction;
  final String name;
  final Destination destination;
  final bool deferred;
  final int filesTotal;
  final int bytesTotal;
  final int bytesDone;
  final int speedBps;
  final JobState state;
  final int createdUnix;

  /// Send ahead: dropped if it hasn't started by then (Unix seconds).
  final int? expiresUnix;

  /// Waiting for an offline device, not started: destination and expiry can change.
  bool get editable =>
      direction == Direction.outgoing &&
      bytesDone == 0 &&
      (state == JobState.waiting ||
          state == JobState.paused ||
          state == JobState.sourceChanged);

  double get fraction =>
      bytesTotal == 0 ? 0 : (bytesDone / bytesTotal).clamp(0, 1);

  JobView copyWith({int? bytesDone, int? speedBps, JobState? state}) => JobView(
    id: id,
    peer: peer,
    direction: direction,
    name: name,
    destination: destination,
    deferred: deferred,
    filesTotal: filesTotal,
    bytesTotal: bytesTotal,
    bytesDone: bytesDone ?? this.bytesDone,
    speedBps: speedBps ?? this.speedBps,
    state: state ?? this.state,
    createdUnix: createdUnix,
    expiresUnix: expiresUnix,
  );

  /// The row from `JobUpdated`, keeping the speed shown now.
  JobView updatedFrom(JobView j) => JobView(
    id: j.id,
    peer: j.peer,
    direction: j.direction,
    name: j.name,
    destination: j.destination,
    deferred: j.deferred,
    filesTotal: j.filesTotal,
    bytesTotal: j.bytesTotal,
    bytesDone: j.bytesDone,
    speedBps: speedBps,
    state: j.state,
    createdUnix: j.createdUnix,
    expiresUnix: j.expiresUnix,
  );
}

/// A queued file that changed since it was queued.
class ChangedFile {
  const ChangedFile(this.path, this.sizeBefore, this.sizeNow);
  final String path;
  final int sizeBefore;
  final int sizeNow;
}

/// What changed in a queued job's files (`changed` / `d-changed`).
class SourceChanges {
  const SourceChanges({
    this.changed = const [],
    this.missing = const [],
    this.unchanged = 0,
  });
  final List<ChangedFile> changed;
  final List<String> missing;
  final int unchanged;

  int get total => changed.length + missing.length;
}

/// The answer to "files changed since you queued them".
enum SourceChangedChoice { sendCurrent, skipChanged, cancel, later }

/// `NodeEvent` in localdrop-node. Unknown future variants must be ignored.
sealed class NodeEvent {
  const NodeEvent();
}

class DiscoveryChanged extends NodeEvent {
  const DiscoveryChanged(this.on, this.activeNetworks);
  final bool on;
  final int activeNetworks;
}

class UntrustedNetwork extends NodeEvent {
  const UntrustedNetwork(this.key, this.label);
  final String key;
  final String label;
}

class PeerFound extends NodeEvent {
  const PeerFound(this.device);
  final String device;
}

class PeerOnline extends NodeEvent {
  const PeerOnline(
    this.device,
    this.name, {
    this.platform = '',
    this.formFactor = '',
  });
  final String device;
  final String name;

  /// As in [DeviceView]; empty if it didn't say.
  final String platform;
  final String formFactor;
}

class PeerOffline extends NodeEvent {
  const PeerOffline(this.device);
  final String device;
}

class KeyMismatch extends NodeEvent {
  const KeyMismatch(this.device, this.name);
  final String device;
  final String name;
}

/// A group member speaks another protocol version; they can't connect until the
/// older LocalDrop is updated.
class VersionMismatch extends NodeEvent {
  const VersionMismatch(this.device, this.name, this.theirs, this.ours);
  final String device;
  final String name;
  final int theirs;
  final int ours;

  /// The other device runs the older LocalDrop (else this one does).
  bool get theirsIsOlder => theirs < ours;
}

class JobAdded extends NodeEvent {
  const JobAdded(this.job);
  final JobView job;
}

class JobStateChanged extends NodeEvent {
  const JobStateChanged(this.id, this.state);
  final String id;
  final JobState state;
}

class JobProgress extends NodeEvent {
  const JobProgress(this.id, this.bytesDone, this.bytesTotal, this.speedBps);
  final String id;
  final int bytesDone;
  final int bytesTotal;
  final int speedBps;
}

/// A job's destination or expiry changed; replace the row.
class JobUpdated extends NodeEvent {
  const JobUpdated(this.job);
  final JobView job;
}

/// Files of a queued job changed before it started; the sender decides.
class SourceChanged extends NodeEvent {
  const SourceChanged(this.id, this.changes);
  final String id;
  final SourceChanges changes;
}

class JobRemoved extends NodeEvent {
  const JobRemoved(this.id);
  final String id;
}

class IncomingRequest extends NodeEvent {
  const IncomingRequest(
    this.id,
    this.from,
    this.name,
    this.files,
    this.bytes, [
    this.destination = const InboxDestination(),
  ]);
  final String id;
  final String from;
  final String name;
  final int files;
  final int bytes;
  final Destination destination;
}

class ConflictAsked extends NodeEvent {
  const ConflictAsked(
    this.id,
    this.conflicts,
    this.allowedModes, {
    this.removesTotal = 0,
    this.removes = const [],
  });
  final String id;
  final int conflicts;
  final List<ConflictMode> allowedModes;

  /// How many files *Replace the whole folder* would remove, and the first of them.
  final int removesTotal;
  final List<String> removes;
}

class DecisionMade extends NodeEvent {
  const DecisionMade(this.id);
  final String id;
}

class LowSpace extends NodeEvent {
  const LowSpace(this.id, this.free, this.needed);
  final String id;
  final int free;
  final int needed;
}

class NodeError extends NodeEvent {
  const NodeError(this.message);
  final String message;
}

// -- shares, remote browsing, backups (M4) ------------------------------------------------

/// `DeleteMode` in localdrop-protocol.
enum DeleteMode { deny, trash, permanent }

/// Permissions with every field set: effective, or the app defaults.
class Perms {
  const Perms({
    this.browse = true,
    this.download = true,
    this.upload = false,
    this.delete = DeleteMode.deny,
  });
  final bool browse;
  final bool download;
  final bool upload;
  final DeleteMode delete;
}

/// A share's own settings; `null` = like the app default.
class ShareOverrides {
  const ShareOverrides({
    this.browse,
    this.download,
    this.upload,
    this.delete,
    this.conflictsSet = false,
    this.conflictsAuto,
    this.retentionSet = false,
    this.keepDays = 0,
    this.keepMb = 0,
  });
  final bool? browse;
  final bool? download;
  final bool? upload;
  final DeleteMode? delete;

  /// `false` = the app's conflict policy; otherwise [conflictsAuto] (`null` = Ask).
  final bool conflictsSet;
  final ConflictMode? conflictsAuto;

  /// `false` = the app's backup retention; otherwise these (0 = no limit).
  final bool retentionSet;
  final int keepDays;
  final int keepMb;
}

/// One of this device's shared folders.
class OwnShare {
  const OwnShare({
    required this.id,
    required this.name,
    required this.root,
    this.devices = const [],
    this.overrides = const ShareOverrides(),
    this.effective = const Perms(),
  });
  final String id;
  final String name;
  final String root;

  /// Empty = all group members.
  final List<String> devices;
  final ShareOverrides overrides;
  final Perms effective;
}

/// App-wide defaults the shares inherit (`d-defaults`).
class ShareDefaults {
  const ShareDefaults({
    this.perms = const Perms(),
    this.conflictsAuto,
    this.keepDays = 0,
    this.keepMb = 0,
  });
  final Perms perms;

  /// `null` = Ask.
  final ConflictMode? conflictsAuto;
  final int keepDays;
  final int keepMb;
}

/// A share of another device and what this device may do there.
class RemoteShare {
  const RemoteShare(this.id, this.name, this.perms);
  final String id;
  final String name;
  final Perms perms;
}

enum EntryKind { file, dir, symlink }

/// A file or folder in another device's share (or a search hit).
class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.kind,
    this.size = 0,
    this.mtimeMs = 0,
    this.shareId = '',
    this.path = '',
  });

  /// Name (one component). For a search hit, the last component of [path].
  final String name;
  final EntryKind kind;
  final int size;
  final int mtimeMs;

  /// Search hits: the share and the path inside it.
  final String shareId;
  final String path;
}

/// One page of a listing or of search results; [next] continues it.
class EntryPage {
  const EntryPage(this.entries, this.next);
  final List<RemoteEntry> entries;
  final List<int>? next;
}

/// A backup set or app-trash entry (`d-backups`).
class BackupSet {
  const BackupSet({
    required this.shareId,
    required this.shareName,
    required this.name,
    this.trash = false,
    required this.createdUnix,
    this.from,
    required this.files,
    required this.bytes,
  });
  final String shareId;
  final String shareName;
  final String name;

  /// App trash (deleted files) rather than replaced versions.
  final bool trash;
  final int createdUnix;
  final String? from;
  final int files;
  final int bytes;
}

// -- app settings (M6) ---------------------------------------------------------------

/// `ThemeMode` in localdrop-node's settings.
enum ThemePref { system, light, dark }

/// Desktop: what closing the window does (`d-close`, Settings › General).
enum CloseAction { ask, tray, quit }

/// Which system notifications to show (`NotifyPrefs`).
class NotifyPrefs {
  const NotifyPrefs({
    this.incoming = true,
    this.finished = true,
    this.failed = true,
    this.untrustedNetwork = true,
    this.deviceBack = true,
  });

  /// A device wants to send files (accept policy *Ask*).
  final bool incoming;

  /// A job finished.
  final bool finished;

  /// A job failed, was declined or expired.
  final bool failed;
  final bool untrustedNetwork;

  /// A device with queued files is back.
  final bool deviceBack;

  NotifyPrefs copyWith({
    bool? incoming,
    bool? finished,
    bool? failed,
    bool? untrustedNetwork,
    bool? deviceBack,
  }) => NotifyPrefs(
    incoming: incoming ?? this.incoming,
    finished: finished ?? this.finished,
    failed: failed ?? this.failed,
    untrustedNetwork: untrustedNetwork ?? this.untrustedNetwork,
    deviceBack: deviceBack ?? this.deviceBack,
  );
}

/// Settings of the app kept in the node's settings file (`AppPrefs`).
class AppPrefs {
  const AppPrefs({
    this.theme = ThemePref.system,
    this.launchAtLogin = false,
    this.runInBackground = true,
    this.notify = const NotifyPrefs(),
    this.closeAction = CloseAction.ask,
  });

  final ThemePref theme;

  /// Desktop: start with the system login.
  final bool launchAtLogin;

  /// Desktop: keep running in the tray when the window closes; Android: foreground
  /// service.
  final bool runInBackground;
  final NotifyPrefs notify;

  /// Desktop: ask, keep running in the tray, or quit when the window is closed.
  final CloseAction closeAction;

  AppPrefs copyWith({
    ThemePref? theme,
    bool? launchAtLogin,
    bool? runInBackground,
    NotifyPrefs? notify,
    CloseAction? closeAction,
  }) => AppPrefs(
    theme: theme ?? this.theme,
    launchAtLogin: launchAtLogin ?? this.launchAtLogin,
    runInBackground: runInBackground ?? this.runInBackground,
    notify: notify ?? this.notify,
    closeAction: closeAction ?? this.closeAction,
  );
}

/// A device's own receive folders; `null` = like the app setting.
class DeviceFolders {
  const DeviceFolders({this.inboxDir, this.deferredInboxDir});
  final String? inboxDir;
  final String? deferredInboxDir;
}

/// A file or folder picked with the Android system picker or shared by another app
/// (*Share › LocalDrop*): only its name and size are known until it is imported.
class PickedFile {
  const PickedFile(
    this.uri,
    this.name,
    this.size, {
    this.count = 1,
    this.folder = false,
  });

  /// `content://` URI (a document tree for a folder).
  final String uri;
  final String name;

  /// Bytes; `null` when the provider doesn't say.
  final int? size;

  /// Files in it (1 for a file).
  final int count;
  final bool folder;
}

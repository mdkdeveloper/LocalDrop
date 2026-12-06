import 'models.dart';

/// What the UI needs from a node: [FakeNode] (scripted demo) or [RustNode]
/// (`localdrop-node` through flutter_rust_bridge), see docs/node-api.md.
abstract class NodeClient {
  /// All node events, in order. Listened to once by the app state.
  Stream<NodeEvent> get events;

  /// If this device already joined a group, opens it and returns the group and this
  /// device's name; otherwise `null` (the app shows the join screen).
  Future<({GroupInfo group, String deviceName})?> restore();

  /// Derives the group key (slow: Argon2id) and joins. Returns name + fingerprint.
  Future<GroupInfo> join({
    required String groupName,
    required String password,
    required String deviceName,
    required bool trustThisNetwork,
  });

  /// Known devices for the first load; later changes arrive as events.
  Future<List<DeviceView>> devices();

  /// Jobs for the first load; later changes arrive as events.
  Future<List<JobView>> jobs();

  /// Starts discovery and queue delivery; events follow on [events].
  Future<void> start();

  Future<void> setDiscovery(bool on);

  /// Sends files and folders (absolute paths) to a device's inbox: now if it is
  /// online, otherwise when it is back. Returns the job id; the job arrives as
  /// `JobAdded`.
  Future<String> send(String device, List<String> paths);

  /// The files of a job with their state (transfer details).
  Future<List<JobFile>> jobFiles(String id);

  /// Where the finished files of an incoming job landed (Android indexes them).
  Future<List<String>> receivedPaths(String id);

  /// Where received files land.
  Future<String> inboxDir();

  /// Free and total bytes of the volume [path] is on (`d-split` drive rows); `null`
  /// if they can't be read.
  Future<(int, int)?> diskSpace(String path);

  Future<void> setInboxDir(String dir);

  /// Where files from senders' offline queues land; `null` = like the inbox.
  Future<String?> deferredInboxDir();

  Future<void> setDeferredInboxDir(String? dir);

  /// Accept policy for devices without their own (*Accepting files*).
  Future<AcceptPolicy> defaultAccept();

  Future<void> setDefaultAccept(AcceptPolicy policy);

  /// Theme, startup and notification settings (stored by the node).
  Future<AppPrefs> appPrefs();

  Future<void> setAppPrefs(AppPrefs prefs);

  /// How the views were left (sidebar, columns), as the app's own JSON; empty if never
  /// saved. Kept by the node with the other settings.
  Future<String> uiLayout();

  Future<void> setUiLayout(String json);

  Future<void> jobAction(String id, JobAction action);

  Future<void> answerRequest(
    String id, {
    required bool accept,
    required bool always,
  });

  /// `null` cancels the job.
  Future<void> answerConflict(String id, ConflictMode? mode);

  /// Connected networks (trusted or not), then remembered ones.
  Future<List<NetworkView>> networks();

  /// Trusts or distrusts a connected or remembered network (key or 8-char prefix).
  Future<void> setNetworkTrust(String key, NetworkTrust trust);

  Future<void> renameNetwork(String key, String label);

  /// Forgets a remembered network; it is asked about again next time.
  Future<void> forgetNetwork(String key);

  Future<NetworkSettings> networkSettings();

  Future<void> setNetworkSettings(NetworkSettings settings);

  /// *Connect by address*: `host` is an IP or name, `port` null = the default port.
  /// Completes when the device answered; throws with a readable message otherwise.
  Future<void> connectAddress(String host, {int? port, required bool remember});

  // -- this device and the group (Settings › General) --

  Future<ThisDevice> thisDevice();

  Future<void> setDeviceName(String name);

  Future<void> setVisible(bool visible);

  /// 0 = a random port at every start.
  Future<void> setFixedPort(int port);

  /// Checks [current], switches to [newPassword] (10+ characters). Throws with a
  /// readable message (wrong current password, too short). Returns the new group info.
  Future<GroupInfo> changePassword(String current, String newPassword);

  /// Leaves the group; the node can't be used afterwards (join again).
  Future<void> leaveGroup({
    required bool keepQueue,
    required bool forgetDevices,
  });

  // -- known devices --

  /// `null` = like the app default.
  Future<void> setDeviceAccept(String device, AcceptPolicy? policy);

  /// A device's own receive folders (*Where its files go*).
  Future<DeviceFolders> deviceFolders(String device);

  Future<void> setDeviceFolders(String device, DeviceFolders folders);

  /// Forgets a device and its pinned key; its queued jobs are cancelled.
  Future<void> forgetDevice(String device);

  // -- this device's shared folders (M4) --

  Future<List<OwnShare>> shares();

  /// Adds a folder; [devices] empty = all members. Returns its id.
  Future<String> addShare(
    String name,
    String root,
    List<String> devices,
    ShareOverrides overrides,
  );

  Future<void> updateShare(
    String id,
    String name,
    List<String> devices,
    ShareOverrides overrides,
  );

  /// Stops sharing; files are not touched.
  Future<void> removeShare(String id);

  Future<ShareDefaults> shareDefaults();

  Future<void> setShareDefaults(ShareDefaults defaults);

  // -- other devices' shares (M4) --

  Future<List<RemoteShare>> remoteShares(String device);

  Future<EntryPage> listDir(
    String device,
    String share,
    String path, {
    List<int>? cursor,
  });

  /// Name search in all shares of [device] it may browse.
  Future<EntryPage> search(String device, String query, {List<int>? cursor});

  /// Downloads into [to]; returns the job id (it arrives as `JobAdded`).
  Future<String> download(
    String device,
    String share,
    List<String> paths,
    String to,
  );

  /// Per path: `null` = deleted, otherwise why not.
  Future<Map<String, String?>> deleteRemote(
    String device,
    String share,
    List<String> paths,
  );

  Future<void> makeDir(String device, String share, String path);

  /// Renames a file or folder in its folder (needs *Upload* and *Delete* there).
  Future<void> renameRemote(
    String device,
    String share,
    String path,
    String newName,
  );

  /// Metadata of some paths of a share (`''` = its root); `null` where there is none.
  Future<Map<String, RemoteEntry?>> statRemote(
    String device,
    String share,
    List<String> paths,
  );

  /// Uploads files and folders into [path] of a device's share.
  Future<String> sendToShare(
    String device,
    String share,
    String path,
    List<String> paths,
  );

  // -- send ahead (M5) --

  /// [device]'s shares as of its last connection: where an upload queued while it
  /// is offline may go (those with `upload`).
  Future<List<RemoteShare>> cachedShares(String device);

  /// Whether queued files are copied into the app cache (mobile): then the size is
  /// shown and confirmed before queuing.
  Future<bool> copiesToOutbox();

  /// Number of files and total size (metadata only).
  Future<(int, int)> measureSources(List<String> paths);

  /// What changed in a queued job's files, checked now.
  Future<SourceChanges> sourceChanges(String id);

  Future<void> answerSourceChanged(String id, SourceChangedChoice choice);

  /// [share] null = the inbox.
  Future<void> changeDestination(String id, {String? share, String path = ''});

  /// [expiresUnix] null = never.
  Future<void> setJobExpiry(String id, int? expiresUnix);

  // -- backups and the app trash (M4c) --

  /// Newest first; [share] null = all folders.
  Future<List<BackupSet>> backups({String? share});

  Future<List<(String, int)>> backupFiles(BackupSet set);

  /// Restores [only] these paths (empty = all); the current versions go to the trash.
  /// Returns files restored and errors.
  Future<(int, List<String>)> restoreBackup(
    BackupSet set, {
    List<String> only = const [],
    required bool keepSet,
  });

  Future<void> deleteBackup(BackupSet set);

  /// Deletes all backup sets of one folder or all, for good. Returns how many.
  Future<int> clearBackups({String? share});

  Future<void> dispose();
}

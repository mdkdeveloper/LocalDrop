import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;

import '../src/rust/api/node.dart' as rs;
import '../src/rust/frb_generated.dart';
import 'models.dart';
import 'node_client.dart';

/// The real node: `localdrop-node` through flutter_rust_bridge (`app/rust`).
///
/// Errors from Rust arrive as [AnyhowException]; they are rethrown as [StateError] with
/// the node's message, like the fake node does, so the UI shows them as they are.
class RustNode implements NodeClient {
  RustNode({String? home, this.defaultInbox}) : home = home ?? rs.defaultHome();

  /// State folder (identity, group key, settings).
  final String home;

  /// The platform's receive folder while the user hasn't picked one (Android).
  final String? defaultInbox;

  rs.LdNode? _node;
  StreamSubscription<rs.EventDto>? _sub;
  final _events = StreamController<NodeEvent>.broadcast();

  /// Loads the native library. Call once before creating a [RustNode].
  static Future<void> init() => RustLib.init();

  /// Android: the Keystore-wrapped key that seals the device and group keys. Before
  /// anything opens the state folder.
  static void setFileKey(List<int> key) => rs.setFileKey(key: key);

  /// Android: the Wi-Fi name the phone is on (`null`: unknown).
  static void setWifiName(String? name) => rs.setWifiName(name: name);

  /// Phones and tablets: which one this is (the core can't tell them apart).
  static void setFormFactor(String? form) => rs.setFormFactor(form: form);

  rs.LdNode get _n => _node ?? (throw StateError('Not in a group yet'));

  @override
  Stream<NodeEvent> get events => _events.stream;

  Future<T> _guard<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on AnyhowException catch (e) {
      throw StateError(e.message.split('\n').first);
    }
  }

  T _sync<T>(T Function() f) {
    try {
      return f();
    } on AnyhowException catch (e) {
      throw StateError(e.message.split('\n').first);
    }
  }

  /// Stops listening to the node's events. Not awaited: the cancel completes only
  /// once the Rust side closes the stream, which happens when the node is dropped,
  /// so awaiting it before [rs.LdNode.dispose] never returns.
  void _dropEvents() {
    unawaited(_sub?.cancel());
    _sub = null;
  }

  Future<void> _open() async {
    _dropEvents();
    _node?.dispose();
    _node = await _guard(
      () => rs.LdNode.open(home: home, defaultInbox: defaultInbox),
    );
    _sub = _n.events().listen((e) {
      final m = _event(e);
      if (m != null && !_events.isClosed) _events.add(m);
    });
  }

  GroupInfo _group() {
    final g = _n.groupInfo();
    return GroupInfo(g.name, g.fingerprint);
  }

  @override
  Future<({GroupInfo group, String deviceName})?> restore() async {
    if (!rs.isJoined(home: home)) return null;
    await _open();
    return (group: _group(), deviceName: _n.deviceName());
  }

  @override
  Future<GroupInfo> join({
    required String groupName,
    required String password,
    required String deviceName,
    required bool trustThisNetwork,
  }) async {
    await _guard(
      () => rs.joinGroup(
        home: home,
        groupName: groupName,
        password: password,
        deviceName: deviceName,
        trustThisNetwork: trustThisNetwork,
      ),
    );
    await _open();
    return _group();
  }

  @override
  Future<List<DeviceView>> devices() async =>
      _sync(() => _n.devices()).map(_device).toList();

  @override
  Future<List<JobView>> jobs() async =>
      _sync(() => _n.jobs()).map(_job).toList();

  @override
  Future<void> start() => _guard(() => _n.start());

  @override
  Future<void> setDiscovery(bool on) => _guard(() => _n.setDiscovery(on_: on));

  @override
  Future<String> send(String device, List<String> paths) =>
      _guard(() => _n.send(device: device, paths: paths));

  @override
  Future<List<String>> receivedPaths(String id) async =>
      _sync(() => _n.receivedPaths(id: id));

  @override
  Future<List<JobFile>> jobFiles(String id) async =>
      _sync(() => _n.jobFiles(id: id))
          .map(
            (f) => JobFile(
              index: f.index,
              path: f.path,
              size: f.size.toInt(),
              state: FileState.values.byName(f.state.name),
              reason: f.reason,
            ),
          )
          .toList();

  @override
  Future<String> inboxDir() async => _sync(() => _n.inboxDir());

  @override
  Future<(int, int)?> diskSpace(String path) async {
    final v = rs.diskSpace(path: path);
    return v == null || v.length < 2 ? null : (v[0].toInt(), v[1].toInt());
  }

  @override
  Future<void> setInboxDir(String dir) async =>
      _sync(() => _n.setInboxDir(dir: dir));

  @override
  Future<String?> deferredInboxDir() async =>
      _sync(() => _n.deferredInboxDir());

  @override
  Future<void> setDeferredInboxDir(String? dir) async =>
      _sync(() => _n.setDeferredInboxDir(dir: dir));

  @override
  Future<AcceptPolicy> defaultAccept() async =>
      AcceptPolicy.values.byName(_sync(() => _n.defaultAccept()).name);

  @override
  Future<void> setDefaultAccept(AcceptPolicy policy) async => _sync(
    () => _n.setDefaultAccept(
      policy: rs.AcceptPolicyDto.values.byName(policy.name),
    ),
  );

  @override
  Future<AppPrefs> appPrefs() async {
    final p = _sync(() => _n.appPrefs());
    return AppPrefs(
      theme: ThemePref.values.byName(p.theme.name),
      launchAtLogin: p.launchAtLogin,
      runInBackground: p.runInBackground,
      notify: NotifyPrefs(
        incoming: p.notifyIncoming,
        finished: p.notifyFinished,
        failed: p.notifyFailed,
        untrustedNetwork: p.notifyUntrustedNetwork,
        deviceBack: p.notifyDeviceBack,
      ),
      closeAction: CloseAction.values.byName(p.closeAction.name),
    );
  }

  @override
  Future<void> setAppPrefs(AppPrefs p) async => _sync(
    () => _n.setAppPrefs(
      prefs: rs.AppPrefsDto(
        theme: rs.ThemeModeDto.values.byName(p.theme.name),
        launchAtLogin: p.launchAtLogin,
        runInBackground: p.runInBackground,
        notifyIncoming: p.notify.incoming,
        notifyFinished: p.notify.finished,
        notifyFailed: p.notify.failed,
        notifyUntrustedNetwork: p.notify.untrustedNetwork,
        notifyDeviceBack: p.notify.deviceBack,
        closeAction: rs.CloseActionDto.values.byName(p.closeAction.name),
      ),
    ),
  );

  @override
  Future<String> uiLayout() async => _sync(() => _n.uiLayout());

  @override
  Future<void> setUiLayout(String json) async =>
      _sync(() => _n.setUiLayout(layout: json));

  @override
  Future<DeviceFolders> deviceFolders(String device) async {
    final f = _sync(() => _n.deviceFolders(device: device));
    return DeviceFolders(
      inboxDir: f.inboxDir,
      deferredInboxDir: f.deferredInboxDir,
    );
  }

  @override
  Future<void> setDeviceFolders(String device, DeviceFolders f) async => _sync(
    () => _n.setDeviceFolders(
      device: device,
      folders: rs.DeviceFoldersDto(
        inboxDir: f.inboxDir,
        deferredInboxDir: f.deferredInboxDir,
      ),
    ),
  );

  @override
  Future<void> jobAction(String id, JobAction action) async => _sync(
    () => _n.jobAction(
      id: id,
      action: rs.JobActionDto.values.byName(action.name),
    ),
  );

  @override
  Future<void> answerRequest(
    String id, {
    required bool accept,
    required bool always,
  }) async =>
      _sync(() => _n.answerRequest(id: id, accept: accept, always: always));

  @override
  Future<void> answerConflict(String id, ConflictMode? mode) async => _sync(
    () => _n.answerConflict(
      id: id,
      mode: mode == null ? null : rs.ConflictModeDto.values.byName(mode.name),
    ),
  );

  @override
  Future<List<NetworkView>> networks() async =>
      _sync(() => _n.networks()).map(_network).toList();

  @override
  Future<void> setNetworkTrust(String key, NetworkTrust trust) => _guard(
    () => _n.setNetworkTrust(
      key: key,
      trust: rs.NetworkTrustDto.values.byName(trust.name),
    ),
  );

  @override
  Future<void> renameNetwork(String key, String label) async =>
      _sync(() => _n.renameNetwork(key: key, label: label));

  @override
  Future<void> forgetNetwork(String key) async =>
      _sync(() => _n.forgetNetwork(key: key));

  @override
  Future<NetworkSettings> networkSettings() async {
    final s = _n.networkSettings();
    return NetworkSettings(
      discoverAtLaunch: s.discoverAtLaunch,
      askOnNewNetwork: s.askOnNewNetwork,
      trustEveryNetwork: s.trustEveryNetwork,
      onlyNetwork: s.onlyNetwork,
    );
  }

  @override
  Future<void> setNetworkSettings(NetworkSettings settings) => _guard(
    () => _n.setNetworkSettings(
      settings: rs.NetworkSettingsDto(
        discoverAtLaunch: settings.discoverAtLaunch,
        askOnNewNetwork: settings.askOnNewNetwork,
        trustEveryNetwork: settings.trustEveryNetwork,
        onlyNetwork: settings.onlyNetwork,
      ),
    ),
  );

  @override
  Future<void> connectAddress(
    String host, {
    int? port,
    required bool remember,
  }) => _guard(
    () => _n.connectAddress(
      address: port == null ? host.trim() : '${host.trim()}:$port',
      remember: remember,
    ),
  );

  @override
  Future<ThisDevice> thisDevice() async => ThisDevice(
    id: _n.deviceId(),
    name: _n.deviceName(),
    visible: _n.visible(),
    fixedPort: _n.fixedPort(),
    port: _n.listenPort(),
    platform: rs.localPlatform(),
    formFactor: rs.localFormFactor(),
  );

  @override
  Future<void> setDeviceName(String name) async =>
      _sync(() => _n.setDeviceName(name: name));

  @override
  Future<void> setVisible(bool visible) =>
      _guard(() => _n.setVisible(visible: visible));

  @override
  Future<void> setFixedPort(int port) =>
      _guard(() => _n.setFixedPort(port: port));

  @override
  Future<GroupInfo> changePassword(String current, String newPassword) async {
    final g = await _guard(
      () => _n.changePassword(current: current, new_: newPassword),
    );
    return GroupInfo(g.name, g.fingerprint);
  }

  @override
  Future<void> leaveGroup({
    required bool keepQueue,
    required bool forgetDevices,
  }) async {
    await _guard(
      () => _n.leaveGroup(keepQueue: keepQueue, forgetDevices: forgetDevices),
    );
    _dropEvents();
    _node?.dispose();
    _node = null;
  }

  @override
  Future<void> setDeviceAccept(String device, AcceptPolicy? policy) async =>
      _sync(
        () => _n.setDeviceAccept(
          device: device,
          policy: switch (policy) {
            AcceptPolicy.autoAccept => rs.AcceptPolicyDto.autoAccept,
            AcceptPolicy.ask => rs.AcceptPolicyDto.ask,
            null => null,
          },
        ),
      );

  @override
  Future<void> forgetDevice(String device) async =>
      _sync(() => _n.forgetDevice(device: device));

  // -- shares (M4) --

  Perms _perms(rs.PermsDto p) => Perms(
    browse: p.browse,
    download: p.download,
    upload: p.upload,
    delete: DeleteMode.values.byName(p.delete.name),
  );

  rs.OverridesDto _overrides(ShareOverrides o) => rs.OverridesDto(
    browse: o.browse,
    download: o.download,
    upload: o.upload,
    delete: o.delete == null
        ? null
        : rs.DeleteModeDto.values.byName(o.delete!.name),
    conflictsSet: o.conflictsSet,
    conflictsAuto: o.conflictsAuto == null
        ? null
        : rs.ConflictModeDto.values.byName(o.conflictsAuto!.name),
    retentionSet: o.retentionSet,
    keepDays: o.keepDays,
    keepMb: BigInt.from(o.keepMb),
  );

  RemoteEntry _entry(
    String name,
    rs.EntryKindDto kind,
    BigInt size,
    int mtime, {
    String shareId = '',
    String path = '',
  }) => RemoteEntry(
    name: name,
    kind: EntryKind.values.byName(kind.name),
    size: size.toInt(),
    mtimeMs: mtime,
    shareId: shareId,
    path: path,
  );

  @override
  Future<List<OwnShare>> shares() async => _sync(() => _n.shares())
      .map(
        (s) => OwnShare(
          id: s.id,
          name: s.name,
          root: s.root,
          devices: s.devices,
          overrides: ShareOverrides(
            browse: s.overrides.browse,
            download: s.overrides.download,
            upload: s.overrides.upload,
            delete: s.overrides.delete == null
                ? null
                : DeleteMode.values.byName(s.overrides.delete!.name),
            conflictsSet: s.overrides.conflictsSet,
            conflictsAuto: s.overrides.conflictsAuto == null
                ? null
                : ConflictMode.values.byName(s.overrides.conflictsAuto!.name),
            retentionSet: s.overrides.retentionSet,
            keepDays: s.overrides.keepDays,
            keepMb: s.overrides.keepMb.toInt(),
          ),
          effective: _perms(s.effective),
        ),
      )
      .toList();

  @override
  Future<String> addShare(
    String name,
    String root,
    List<String> devices,
    ShareOverrides overrides,
  ) async => _sync(
    () => _n.addShare(
      name: name,
      root: root,
      devices: devices,
      overrides: _overrides(overrides),
    ),
  );

  @override
  Future<void> updateShare(
    String id,
    String name,
    List<String> devices,
    ShareOverrides overrides,
  ) async => _sync(
    () => _n.updateShare(
      id: id,
      name: name,
      devices: devices,
      overrides: _overrides(overrides),
    ),
  );

  @override
  Future<void> removeShare(String id) async =>
      _sync(() => _n.removeShare(id: id));

  @override
  Future<ShareDefaults> shareDefaults() async {
    final d = _sync(() => _n.shareDefaults());
    return ShareDefaults(
      perms: _perms(d.perms),
      conflictsAuto: d.conflictsAuto == null
          ? null
          : ConflictMode.values.byName(d.conflictsAuto!.name),
      keepDays: d.keepDays,
      keepMb: d.keepMb.toInt(),
    );
  }

  @override
  Future<void> setShareDefaults(ShareDefaults d) async => _sync(
    () => _n.setShareDefaults(
      d: rs.ShareDefaultsDto(
        perms: rs.PermsDto(
          browse: d.perms.browse,
          download: d.perms.download,
          upload: d.perms.upload,
          delete: rs.DeleteModeDto.values.byName(d.perms.delete.name),
        ),
        conflictsAuto: d.conflictsAuto == null
            ? null
            : rs.ConflictModeDto.values.byName(d.conflictsAuto!.name),
        keepDays: d.keepDays,
        keepMb: BigInt.from(d.keepMb),
      ),
    ),
  );

  @override
  Future<List<RemoteShare>> remoteShares(String device) => _guard(
    () async =>
        (await _n.remoteShares(device: device))
            .map((s) => RemoteShare(s.id, s.name, _perms(s.perms)))
            .toList(),
  );

  @override
  Future<EntryPage> listDir(
    String device,
    String share,
    String path, {
    List<int>? cursor,
  }) => _guard(() async {
    final p = await _n.listDir(
      device: device,
      share: share,
      path: path,
      cursor: cursor == null ? null : Uint8List.fromList(cursor),
    );
    return EntryPage([
      for (final e in p.entries)
        _entry(
          e.name,
          e.kind,
          e.size,
          e.mtimeUnixMs.toInt(),
          shareId: share,
          path: path.isEmpty ? e.name : '$path/${e.name}',
        ),
    ], p.next);
  });

  @override
  Future<EntryPage> search(String device, String query, {List<int>? cursor}) =>
      _guard(() async {
        final p = await _n.search(
          device: device,
          query: query,
          cursor: cursor == null ? null : Uint8List.fromList(cursor),
        );
        return EntryPage([
          for (final h in p.hits)
            _entry(
              h.path.split('/').last,
              h.kind,
              h.size,
              h.mtimeUnixMs.toInt(),
              shareId: h.shareId,
              path: h.path,
            ),
        ], p.next);
      });

  @override
  Future<String> download(
    String device,
    String share,
    List<String> paths,
    String to,
  ) => _guard(
    () => _n.download(device: device, share: share, paths: paths, to: to),
  );

  @override
  Future<Map<String, String?>> deleteRemote(
    String device,
    String share,
    List<String> paths,
  ) => _guard(() async {
    final r = await _n.deleteRemote(device: device, share: share, paths: paths);
    return {for (final x in r) x.path: x.error};
  });

  @override
  Future<void> makeDir(String device, String share, String path) =>
      _guard(() => _n.makeDir(device: device, share: share, path: path));

  @override
  Future<void> renameRemote(
    String device,
    String share,
    String path,
    String newName,
  ) => _guard(
    () => _n.renameRemote(
      device: device,
      share: share,
      path: path,
      newName: newName,
    ),
  );

  @override
  Future<Map<String, RemoteEntry?>> statRemote(
    String device,
    String share,
    List<String> paths,
  ) => _guard(() async {
    final v = await _n.statRemote(device: device, share: share, paths: paths);
    return {
      for (final s in v)
        s.path: switch (s.entry) {
          final e? => _entry(
            e.name,
            e.kind,
            e.size,
            e.mtimeUnixMs.toInt(),
            shareId: share,
            path: s.path,
          ),
          null => null,
        },
    };
  });

  @override
  Future<String> sendToShare(
    String device,
    String share,
    String path,
    List<String> paths,
  ) => _guard(
    () =>
        _n.sendToShare(device: device, share: share, path: path, paths: paths),
  );

  // -- send ahead (M5) --

  @override
  Future<List<RemoteShare>> cachedShares(String device) async =>
      _sync(() => _n.cachedShares(device: device))
          .map((s) => RemoteShare(s.id, s.name, _perms(s.perms)))
          .toList();

  @override
  Future<bool> copiesToOutbox() async => _n.copiesToOutbox();

  @override
  Future<(int, int)> measureSources(List<String> paths) => _guard(() async {
    final m = await _n.measureSources(paths: paths);
    return (m.files, m.bytes.toInt());
  });

  @override
  Future<SourceChanges> sourceChanges(String id) async {
    final c = _sync(() => _n.sourceChanges(id: id));
    return SourceChanges(
      changed: _changed(c.changed),
      missing: c.missing,
      unchanged: c.unchanged,
    );
  }

  @override
  Future<void> answerSourceChanged(
    String id,
    SourceChangedChoice choice,
  ) async => _sync(
    () => _n.answerSourceChanged(
      id: id,
      choice: rs.SourceChangedChoiceDto.values.byName(choice.name),
    ),
  );

  @override
  Future<void> changeDestination(
    String id, {
    String? share,
    String path = '',
  }) async =>
      _sync(() => _n.changeDestination(id: id, share: share, path: path));

  @override
  Future<void> setJobExpiry(String id, int? expiresUnix) async => _sync(
    () => _n.setJobExpiry(
      id: id,
      expiresUnix: expiresUnix == null ? null : BigInt.from(expiresUnix),
    ),
  );

  static List<ChangedFile> _changed(List<rs.ChangedFileDto> v) => v
      .map((f) => ChangedFile(f.path, f.sizeBefore.toInt(), f.sizeNow.toInt()))
      .toList();

  // -- backups (M4c) --

  @override
  Future<List<BackupSet>> backups({String? share}) async =>
      _sync(() => _n.backups(share: share))
          .map(
            (b) => BackupSet(
              shareId: b.shareId,
              shareName: b.shareName,
              name: b.name,
              trash: b.trash,
              createdUnix: b.createdUnix.toInt(),
              from: b.from,
              files: b.files,
              bytes: b.bytes.toInt(),
            ),
          )
          .toList();

  @override
  Future<List<(String, int)>> backupFiles(BackupSet set) async => _sync(
    () => _n.backupFiles(share: set.shareId, trash: set.trash, set_: set.name),
  ).map((f) => (f.path, f.size.toInt())).toList();

  @override
  Future<(int, List<String>)> restoreBackup(
    BackupSet set, {
    List<String> only = const [],
    required bool keepSet,
  }) => _guard(() async {
    final r = await _n.restoreBackup(
      share: set.shareId,
      trash: set.trash,
      set_: set.name,
      only: only,
      keepSet: keepSet,
    );
    return (r.files, r.errors);
  });

  @override
  Future<void> deleteBackup(BackupSet set) async => _sync(
    () => _n.deleteBackup(share: set.shareId, trash: set.trash, set_: set.name),
  );

  @override
  Future<int> clearBackups({String? share}) async =>
      _sync(() => _n.clearBackups(share: share, trash: false));

  @override
  Future<void> dispose() async {
    _dropEvents();
    final n = _node;
    if (n != null) {
      try {
        await n.stop();
      } catch (_) {}
      n.dispose();
    }
    await _events.close();
  }

  // -- mapping ---------------------------------------------------------------------

  static DeviceView _device(rs.DeviceDto d) => DeviceView(
    id: d.id,
    name: d.name,
    presence: Presence.values.byName(d.presence.name),
    lastSeenUnix: d.lastSeenUnix.toInt(),
    acceptOverride: switch (d.acceptOverride) {
      rs.AcceptPolicyDto.autoAccept => AcceptPolicy.autoAccept,
      rs.AcceptPolicyDto.ask => AcceptPolicy.ask,
      null => null,
    },
    queuedJobs: d.queuedJobs,
    platform: d.platform,
    formFactor: d.formFactor,
  );

  static Destination _destination(rs.DestinationDto d) => d.shareId.isEmpty
      ? const InboxDestination()
      : ShareDestination(d.shareId, d.shareName, d.path);

  static JobState _state(rs.JobStateDto s) => JobState.values.byName(s.name);

  static JobView _job(rs.JobDto j) => JobView(
    id: j.id,
    peer: j.peer,
    direction: Direction.values.byName(j.direction.name),
    name: j.name,
    destination: _destination(j.destination),
    deferred: j.deferred_,
    filesTotal: j.filesTotal,
    bytesTotal: j.bytesTotal.toInt(),
    bytesDone: j.bytesDone.toInt(),
    state: _state(j.state),
    createdUnix: j.createdUnix.toInt(),
    expiresUnix: j.expiresUnix?.toInt(),
  );

  static NetworkView _network(rs.NetworkDto n) => NetworkView(
    key: n.key,
    label: n.label,
    kind: n.kind == rs.NetworkKindDto.wiFi
        ? NetworkKind.wifi
        : NetworkKind.ethernet,
    address: n.address,
    lastSeenUnix: n.lastSeenUnix.toInt(),
    connected: n.connected,
    active: n.active,
    trust: NetworkTrust.values.byName(n.trust.name),
    weakIdentity: n.weakIdentity,
  );

  static NodeEvent? _event(rs.EventDto e) => switch (e.kind) {
    rs.EventKind.discoveryChanged => DiscoveryChanged(e.on_, e.count),
    rs.EventKind.untrustedNetwork => UntrustedNetwork(e.id, e.text),
    rs.EventKind.peerFound => PeerFound(e.id),
    rs.EventKind.peerOnline => PeerOnline(
      e.id,
      e.text,
      platform: e.platform,
      formFactor: e.formFactor,
    ),
    rs.EventKind.peerOffline => PeerOffline(e.id),
    rs.EventKind.keyMismatch => KeyMismatch(e.id, e.text),
    rs.EventKind.versionMismatch => VersionMismatch(
      e.id,
      e.text,
      e.a.toInt(),
      e.b.toInt(),
    ),
    rs.EventKind.jobAdded => e.job == null ? null : JobAdded(_job(e.job!)),
    rs.EventKind.jobStateChanged =>
      e.state == null ? null : JobStateChanged(e.id, _state(e.state!)),
    rs.EventKind.jobProgress => JobProgress(
      e.id,
      e.a.toInt(),
      e.b.toInt(),
      e.c.toInt(),
    ),
    rs.EventKind.jobRemoved => JobRemoved(e.id),
    rs.EventKind.jobUpdated => e.job == null ? null : JobUpdated(_job(e.job!)),
    rs.EventKind.sourceChanged => SourceChanged(
      e.id,
      SourceChanges(
        changed: _changed(e.changed),
        missing: e.paths,
        unchanged: e.count,
      ),
    ),
    rs.EventKind.incomingRequest => IncomingRequest(
      e.id,
      e.from,
      e.text,
      e.count,
      e.a.toInt(),
      e.destination == null
          ? const InboxDestination()
          : _destination(e.destination!),
    ),
    rs.EventKind.conflictAsked => ConflictAsked(
      e.id,
      e.count,
      [for (final m in e.modes) ConflictMode.values.byName(m.name)],
      removesTotal: e.a.toInt(),
      removes: e.paths,
    ),
    rs.EventKind.decisionMade => DecisionMade(e.id),
    rs.EventKind.lowSpace => LowSpace(e.id, e.a.toInt(), e.b.toInt()),
    rs.EventKind.error => NodeError(e.text),
    rs.EventKind.other => null,
  };
}

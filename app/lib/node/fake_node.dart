import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'models.dart';
import 'node_client.dart';

/// Ids shared with the Rust fake node (`localdrop_node::fake::ids`).
abstract final class FakeIds {
  static const laptop = '11111111111111111111111111111111';
  static const phone = '22222222222222222222222222222222';
  static const desktop = '33333333333333333333333333333333';
  static const photos = 'a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1';
  static const scans = 'a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2';
  static const project = 'a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3';

  /// This device.
  static const me = 'ffffffffffffffffffffffffffffffff';

  /// Appears after a successful *Connect by address*.
  static const deskPc = '44444444444444444444444444444444';

  // Network fingerprints (64 hex); events use the first 8 characters.
  static const home =
      'c41e7b2093d4c0aa51f2e8b6a7d90c3e1b5f4a2d6e8c0b9a7f3d2e1c4b5a6978';
  static const office =
      '5f0c9a1e7d3b2c4a6e8f0d1b3a5c7e9f2b4d6a8c0e1f3a5b7d9c2e4f6a8b0c1d';
  static const parents =
      '9b2d4f6a8c0e1a3b5d7f9e2c4a6b8d0f1e3a5c7b9d2f4e6a8c0b1d3f5e7a9c2b';
  static const cafe =
      'e7a9c2b4d6f8a0c1e3b5d7f9a2c4e6b8d0f1a3c5e7b9d2f4a6c8e0b1d3f5a7c9';
}

/// A node without a network: plays the same story as `localdrop_node::fake::demo`
/// and reacts to the UI's commands, so every screen can be built and tried out.
///
/// Running jobs advance on a timer at a fixed speed. [speed] > 1 plays faster;
/// 0 plays the script without delays and stops the timer (tests).
class FakeNode implements NodeClient {
  FakeNode({this.speed = 1});

  final int speed;
  final _events = StreamController<NodeEvent>.broadcast();
  final _jobs = <String, JobView>{};
  final _timers = <Timer>[];
  Timer? _ticker;
  bool _discovery = true;
  bool _started = false;
  var _settings = const NetworkSettings();
  final _networks = <NetworkView>[
    const NetworkView(
      key: FakeIds.home,
      label: 'Home',
      kind: NetworkKind.wifi,
      address: '192.168.1.23/24',
      lastSeenUnix: _created,
      connected: true,
      active: true,
      trust: NetworkTrust.trusted,
    ),
    const NetworkView(
      key: FakeIds.parents,
      label: 'Parents’ Wi-Fi',
      kind: NetworkKind.wifi,
      lastSeenUnix: _created - 21 * 86400,
      connected: false,
      active: false,
      trust: NetworkTrust.trusted,
      weakIdentity: true,
    ),
    const NetworkView(
      key: FakeIds.cafe,
      label: 'Café Wi-Fi',
      kind: NetworkKind.wifi,
      lastSeenUnix: _created - 86400,
      connected: false,
      active: false,
      trust: NetworkTrust.neverAsk,
    ),
  ];

  static const _bytesPerSecond = 11400000;
  static const _created = 1763200000;

  @override
  Stream<NodeEvent> get events => _events.stream;

  /// The demo always starts at the join screen.
  @override
  Future<({GroupInfo group, String deviceName})?> restore() async => null;

  @override
  Future<GroupInfo> join({
    required String groupName,
    required String password,
    required String deviceName,
    required bool trustThisNetwork,
  }) async {
    await _wait(600); // Argon2id takes ~0.3–1 s on the real node.
    final name = groupName.trim().toLowerCase();
    _group = name;
    _password = password;
    _me = ThisDevice(id: FakeIds.me, name: deviceName.trim());
    return GroupInfo(name, _fakeFingerprint('$name\u0000$password'));
  }

  String _group = '';
  String _password = '';
  var _me = const ThisDevice(id: FakeIds.me, name: 'This device');

  ThisDevice _meWith({String? name, bool? visible, int? fixedPort}) =>
      ThisDevice(
        id: _me.id,
        name: name ?? _me.name,
        visible: visible ?? _me.visible,
        fixedPort: fixedPort ?? _me.fixedPort,
      );

  @override
  Future<ThisDevice> thisDevice() async => ThisDevice(
    id: _me.id,
    name: _me.name,
    visible: _me.visible,
    fixedPort: _me.fixedPort,
    port: _me.fixedPort == 0 ? 52814 : _me.fixedPort,
    platform: 'windows',
    formFactor: 'desktop',
  );

  @override
  Future<void> setDeviceName(String name) async {
    final n = name.trim();
    if (n.isEmpty) throw StateError('The device needs a name');
    _me = _meWith(name: n);
  }

  @override
  Future<void> setVisible(bool visible) async =>
      _me = _meWith(visible: visible);

  @override
  Future<void> setFixedPort(int port) async {
    if (port != 0 && (port < 1024 || port > 65535)) {
      throw StateError('Use a port from 1024 to 65535, or Auto');
    }
    _me = _meWith(fixedPort: port);
  }

  @override
  Future<GroupInfo> changePassword(String current, String newPassword) async {
    await _wait(600);
    if (current != _password) {
      throw StateError('The current password is wrong');
    }
    if (newPassword.length < 10) {
      throw StateError('Use at least 10 characters');
    }
    if (newPassword == current) {
      throw StateError('The new password is the same');
    }
    _password = newPassword;
    return GroupInfo(_group, _fakeFingerprint('$_group\u0000$newPassword'));
  }

  @override
  Future<void> leaveGroup({
    required bool keepQueue,
    required bool forgetDevices,
  }) async {
    for (final t in _timers) {
      t.cancel();
    }
    _ticker?.cancel();
    _started = false;
    if (!keepQueue) {
      for (final j in _jobs.values.toList()) {
        if (j.direction == Direction.outgoing && j.state.isActive) {
          _jobs[j.id] = j.copyWith(state: JobState.cancelled);
        }
      }
    }
    if (forgetDevices) _devices.clear();
  }

  @override
  Future<void> setDeviceAccept(String device, AcceptPolicy? policy) async {
    final d = _devices[device] ?? (throw StateError('Unknown device'));
    _devices[device] = d.copyWith(acceptOverride: () => policy);
  }

  @override
  Future<void> forgetDevice(String device) async {
    if (_devices.remove(device) == null) throw StateError('Unknown device');
    for (final j in _jobs.values.toList()) {
      if (j.peer == device && j.state.isActive) {
        _setState(j.id, JobState.cancelled);
      }
    }
  }

  @override
  Future<List<DeviceView>> devices() async => _devices.values.toList();

  final _devices = <String, DeviceView>{
    FakeIds.laptop: const DeviceView(
      id: FakeIds.laptop,
      name: 'Work laptop',
      lastSeenUnix: _created,
      platform: 'macos',
      formFactor: 'laptop',
    ),
    FakeIds.phone: const DeviceView(
      id: FakeIds.phone,
      name: 'Pixel 8',
      lastSeenUnix: _created,
      acceptOverride: AcceptPolicy.ask,
      platform: 'android',
      formFactor: 'phone',
    ),
    FakeIds.desktop: const DeviceView(
      id: FakeIds.desktop,
      name: 'Living room PC',
      lastSeenUnix: _created - 7200,
      platform: 'linux:steamos',
      formFactor: 'desktop',
    ),
  };

  @override
  Future<List<JobView>> jobs() async => _jobs.values.toList();

  /// Starts the story.
  @override
  Future<void> start() async {
    if (_started) return;
    _started = true;
    if (speed > 0) {
      _ticker = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => _tick(0.25 * speed),
      );
    }
    _script([
      (0, const DiscoveryChanged(true, 1)),
      (800, const PeerFound(FakeIds.laptop)),
      (300, const PeerOnline(FakeIds.laptop, 'Work laptop', platform: 'macos')),
      (600, const PeerOnline(FakeIds.phone, 'Pixel 8', platform: 'android')),
      (
        1000,
        JobAdded(
          _job(
            FakeIds.photos,
            FakeIds.laptop,
            Direction.outgoing,
            'Holiday photos',
            1820,
            3200000000,
            JobState.waiting,
          ),
        ),
      ),
      (200, const JobStateChanged(FakeIds.photos, JobState.inProgress)),
      (
        2500,
        JobAdded(
          _job(
            FakeIds.scans,
            FakeIds.phone,
            Direction.incoming,
            'Scans',
            12,
            48000000,
            JobState.awaitingAccept,
          ),
        ),
      ),
      (
        0,
        const IncomingRequest(
          FakeIds.scans,
          FakeIds.phone,
          'Scans',
          12,
          48000000,
        ),
      ),
      (6000, const LowSpace(FakeIds.photos, 1200000000, 3400000000)),
      (0, const JobStateChanged(FakeIds.photos, JobState.lowSpace)),
      (4000, const PeerOffline(FakeIds.phone)),
      (
        500,
        JobAdded(
          _job(
            FakeIds.project,
            FakeIds.desktop,
            Direction.outgoing,
            'Project files',
            340,
            2000000000,
            JobState.waiting,
            deferred: true,
          ),
        ),
      ),
      (1500, const UntrustedNetwork('5f0c9a1e', 'Office-5G')),
    ]);
  }

  @override
  Future<void> setDiscovery(bool on) async {
    _discovery = on;
    _emit(DiscoveryChanged(on, _activeCount));
    for (final j in _jobs.values.where(
      (j) => j.state == JobState.inProgress && !on,
    )) {
      _setState(j.id, JobState.waiting);
    }
  }

  var _inbox = 'C:/Users/me/Downloads/LocalDrop';
  var _sent = 0;

  @override
  Future<String> send(String device, List<String> paths) =>
      _send(device, paths, const InboxDestination());

  Future<String> _send(
    String device,
    List<String> paths,
    Destination destination,
  ) async {
    if (paths.isEmpty) throw StateError('nothing to send');
    final names = [
      for (final p in paths)
        p.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).last,
    ];
    final id = (++_sent).toRadixString(16).padLeft(32, 'e');
    final online = _devices[device]?.presence == Presence.online;
    final job = _job(
      id,
      device,
      Direction.outgoing,
      names.length == 1
          ? names.first
          : '${names.first} and ${names.length - 1} more',
      names.length * 3,
      names.length * 24000000,
      JobState.waiting,
      deferred: !online,
      destination: destination,
    );
    _sentNames[id] = names;
    _emit(JobAdded(job));
    if (_canRun(job)) _setState(id, JobState.inProgress);
    return id;
  }

  /// Names sent by each outgoing job: they show up in the laptop's folder once done.
  final _sentNames = <String, List<String>>{};

  /// Tests: [id] sends or receives its last byte now.
  @visibleForTesting
  void finishJob(String id) {
    final j = _jobs[id];
    if (j == null) return;
    _jobs[id] = j.copyWith(bytesDone: j.bytesTotal);
    _emit(JobProgress(id, j.bytesTotal, j.bytesTotal, 0));
    _setState(id, JobState.completed);
  }

  /// A finished upload into one of the laptop's folders: its items are there now.
  void _landInRemote(String id) {
    final j = _jobs[id];
    final d = j?.destination;
    final names = _sentNames.remove(id);
    if (j == null || d is! ShareDestination || names == null) return;
    final list = _remoteTree['${d.shareId}/${d.path}'];
    if (list == null) return;
    for (final n in names) {
      if (list.any((e) => e.name == n)) continue;
      list.add(
        RemoteEntry(
          name: n,
          kind: EntryKind.file,
          size: j.bytesTotal ~/ names.length,
          mtimeMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
  }

  @override
  Future<List<String>> receivedPaths(String id) async => [
    for (final f in await jobFiles(id))
      if (f.state == FileState.done) '/fake/inbox/${f.path}',
  ];

  @override
  Future<List<JobFile>> jobFiles(String id) async {
    final j = _jobs[id];
    if (j == null) throw StateError('no such job');
    final each = j.filesTotal == 0 ? 0 : j.bytesTotal ~/ j.filesTotal;
    final doneCount = each == 0 ? 0 : j.bytesDone ~/ each;
    return [
      for (var i = 0; i < j.filesTotal; i++)
        JobFile(
          index: i,
          path: '${j.name}/file ${i + 1}.jpg',
          size: each,
          state: j.state == JobState.completed || i < doneCount
              ? FileState.done
              : j.state == JobState.completedWithErrors && i == j.filesTotal - 1
              ? FileState.skipped
              : FileState.waiting,
          reason:
              j.state == JobState.completedWithErrors && i == j.filesTotal - 1
              ? 'changed'
              : '',
        ),
    ];
  }

  @override
  Future<String> inboxDir() async => _inbox;

  /// The same made-up drive everywhere: 212 GB free of 512 GB.
  @override
  Future<(int, int)?> diskSpace(String path) async =>
      (212 * 1000 * 1000 * 1000, 512 * 1000 * 1000 * 1000);

  @override
  Future<void> setInboxDir(String dir) async => _inbox = dir;

  String? _deferredInbox;
  var _acceptDefault = AcceptPolicy.autoAccept;
  var _prefs = const AppPrefs();
  final _folders = <String, DeviceFolders>{};

  @override
  Future<String?> deferredInboxDir() async => _deferredInbox;

  @override
  Future<void> setDeferredInboxDir(String? dir) async => _deferredInbox = dir;

  @override
  Future<AcceptPolicy> defaultAccept() async => _acceptDefault;

  @override
  Future<void> setDefaultAccept(AcceptPolicy policy) async =>
      _acceptDefault = policy;

  @override
  Future<AppPrefs> appPrefs() async => _prefs;

  @override
  Future<void> setAppPrefs(AppPrefs prefs) async => _prefs = prefs;

  String _uiLayout = '';

  @override
  Future<String> uiLayout() async => _uiLayout;

  @override
  Future<void> setUiLayout(String json) async => _uiLayout = json;

  @override
  Future<DeviceFolders> deviceFolders(String device) async =>
      _folders[device] ?? const DeviceFolders();

  @override
  Future<void> setDeviceFolders(String device, DeviceFolders folders) async {
    if (!_devices.containsKey(device)) throw StateError('Unknown device');
    _folders[device] = folders;
  }

  @override
  Future<void> jobAction(String id, JobAction action) async {
    final job = _jobs[id];
    if (job == null) throw StateError('no such job');
    switch (action) {
      case JobAction.pause
          when job.state.isActive && job.state != JobState.paused:
        _setState(id, JobState.paused);
      case JobAction.resume when job.state == JobState.paused:
        _setState(id, _canRun(job) ? JobState.inProgress : JobState.waiting);
      case JobAction.cancel
          when job.state.isActive || job.state == JobState.noAnswer:
        _setState(id, JobState.cancelled);
      case JobAction.clear when !job.state.isActive:
        _jobs.remove(id);
        _emit(JobRemoved(id));
      case JobAction.moveToTop || JobAction.retryFailed || JobAction.offerAgain:
        break; // order and retries only matter with a real engine
      default:
        throw StateError(
          '${action.name} is not possible while ${job.state.name}',
        );
    }
  }

  @override
  Future<void> answerRequest(
    String id, {
    required bool accept,
    required bool always,
  }) async {
    _emit(DecisionMade(id));
    if (!accept) {
      _setState(id, JobState.rejected);
      return;
    }
    _setState(id, JobState.awaitingConflictDecision);
    _script([
      (
        400,
        ConflictAsked(id, 3, const [
          ConflictMode.keepBoth,
          ConflictMode.keepExisting,
          ConflictMode.replaceWithBackup,
        ]),
      ),
    ]);
  }

  @override
  Future<void> answerConflict(String id, ConflictMode? mode) async {
    _emit(DecisionMade(id));
    _setState(id, mode == null ? JobState.cancelled : JobState.inProgress);
  }

  @override
  Future<List<NetworkView>> networks() async => [
    ..._networks.where((n) => n.connected),
    ..._networks.where((n) => !n.connected),
  ];

  @override
  Future<void> setNetworkTrust(String key, NetworkTrust trust) async {
    final i = _network(key);
    _networks[i] = _networks[i].copyWith(trust: trust);
    _replan();
  }

  @override
  Future<void> renameNetwork(String key, String label) async {
    final name = label.trim();
    if (name.isEmpty) throw StateError('A network needs a name');
    final i = _network(key);
    _networks[i] = _networks[i].copyWith(label: name);
  }

  @override
  Future<void> forgetNetwork(String key) async {
    final i = _network(key);
    if (_networks[i].connected) {
      // Connected networks stay listed, but the decision is gone.
      _networks[i] = _networks[i].copyWith(trust: NetworkTrust.notTrusted);
    } else {
      _networks.removeAt(i);
    }
    _replan();
  }

  @override
  Future<NetworkSettings> networkSettings() async => _settings;

  @override
  Future<void> setNetworkSettings(NetworkSettings settings) async {
    _settings = settings;
    _replan();
  }

  /// Succeeds for `192.168.1.*` and `*.local`, as if "Desk PC" answered there.
  @override
  Future<void> connectAddress(
    String host, {
    int? port,
    required bool remember,
  }) async {
    final h = host.trim();
    if (h.isEmpty) throw StateError('Enter an address');
    await _wait(800);
    if (!h.startsWith('192.168.1.') && !h.endsWith('.local')) {
      throw StateError(
        'No LocalDrop device answered at $h:${port ?? defaultPort}. '
        'Check the address and that LocalDrop is open there.',
      );
    }
    _emit(const PeerFound(FakeIds.deskPc));
    _emit(
      const PeerOnline(
        FakeIds.deskPc,
        'Desk PC',
        platform: 'windows',
        formFactor: 'desktop',
      ),
    );
  }

  /// Port shown as "Auto" in *Connect by address*.
  static const defaultPort = 47474;

  // -- shares, remote browsing, backups (M4) --

  final _shares = <OwnShare>[];
  var _defaults = const ShareDefaults();
  var _nextShare = 0;

  /// A fixed "now" for the made-up modification times (2026-03-12 09:12 UTC).
  static const _fakeTime = 1773306720000;
  static const _day = 86400000;

  /// The laptop's shares: id → (name, permissions).
  static const _remoteShares = {
    'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1': (
      'Photos',
      Perms(upload: true, delete: DeleteMode.trash),
    ),
    'b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2': ('Projects', Perms()),
  };

  /// `share/path` → entries of that folder.
  final _remoteTree = <String, List<RemoteEntry>>{
    'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1/': [
      const RemoteEntry(
        name: '2023',
        kind: EntryKind.dir,
        mtimeMs: _fakeTime - 3 * _day,
      ),
      const RemoteEntry(name: '2024', kind: EntryKind.dir, mtimeMs: _fakeTime),
      const RemoteEntry(
        name: 'cover.jpg',
        kind: EntryKind.file,
        size: 412000,
        mtimeMs: _fakeTime - 40 * _day,
      ),
    ],
    'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1/2024': [
      const RemoteEntry(
        name: 'Italy',
        kind: EntryKind.dir,
        mtimeMs: _fakeTime - 2 * _day,
      ),
      const RemoteEntry(
        name: 'IMG_0001.jpg',
        kind: EntryKind.file,
        size: 4100000,
        mtimeMs: _fakeTime - 266 * _day,
      ),
      const RemoteEntry(
        name: 'IMG_0002.jpg',
        kind: EntryKind.file,
        size: 3800000,
        mtimeMs: _fakeTime - 5 * _day,
      ),
      const RemoteEntry(
        name: 'VID_0003.mp4',
        kind: EntryKind.file,
        size: 812000000,
        mtimeMs: _fakeTime - _day,
      ),
    ],
    'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1/2024/Italy': [
      const RemoteEntry(
        name: 'pisa.jpg',
        kind: EntryKind.file,
        size: 2900000,
        mtimeMs: _fakeTime - 268 * _day,
      ),
    ],
    'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1/2023': [],
    'b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2/': [
      const RemoteEntry(
        name: 'plan.md',
        kind: EntryKind.file,
        size: 12000,
        mtimeMs: _fakeTime - 268 * _day,
      ),
    ],
  };

  final _backupSets = <BackupSet>[
    const BackupSet(
      shareId: 'c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1',
      shareName: 'Camera',
      name: '2026-11-30_14-02-00_job1',
      createdUnix: _created + 86400,
      from: 'Work laptop',
      files: 3,
      bytes: 69100000,
    ),
    const BackupSet(
      shareId: 'c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1',
      shareName: 'Camera',
      name: '2026-11-20_09-12-00_job2',
      createdUnix: _created,
      from: 'Pixel 8',
      files: 1,
      bytes: 4200000,
    ),
  ];

  void _needOnline(String device) {
    if (_devices[device]?.presence != Presence.online) {
      throw StateError('connection failed: the device is not connected');
    }
  }

  @override
  Future<List<OwnShare>> shares() async => List.of(_shares);

  Perms _effective(ShareOverrides o) => Perms(
    browse: o.browse ?? _defaults.perms.browse,
    download: o.download ?? _defaults.perms.download,
    upload: o.upload ?? _defaults.perms.upload,
    delete: o.delete ?? _defaults.perms.delete,
  );

  @override
  Future<String> addShare(
    String name,
    String root,
    List<String> devices,
    ShareOverrides overrides,
  ) async {
    if (name.trim().isEmpty) throw StateError('give the folder a name');
    final id = (++_nextShare).toRadixString(16).padLeft(32, 'd');
    _shares.add(
      OwnShare(
        id: id,
        name: name.trim(),
        root: root,
        devices: devices,
        overrides: overrides,
        effective: _effective(overrides),
      ),
    );
    return id;
  }

  @override
  Future<void> updateShare(
    String id,
    String name,
    List<String> devices,
    ShareOverrides overrides,
  ) async {
    final i = _shares.indexWhere((s) => s.id == id);
    if (i < 0) throw StateError('no such folder');
    _shares[i] = OwnShare(
      id: id,
      name: name,
      root: _shares[i].root,
      devices: devices,
      overrides: overrides,
      effective: _effective(overrides),
    );
  }

  @override
  Future<void> removeShare(String id) async =>
      _shares.removeWhere((s) => s.id == id);

  @override
  Future<ShareDefaults> shareDefaults() async => _defaults;

  @override
  Future<void> setShareDefaults(ShareDefaults defaults) async {
    _defaults = defaults;
    for (var i = 0; i < _shares.length; i++) {
      final s = _shares[i];
      _shares[i] = OwnShare(
        id: s.id,
        name: s.name,
        root: s.root,
        devices: s.devices,
        overrides: s.overrides,
        effective: _effective(s.overrides),
      );
    }
  }

  @override
  Future<List<RemoteShare>> remoteShares(String device) async {
    _needOnline(device);
    if (device != FakeIds.laptop) return [];
    return [
      for (final MapEntry(key: id, value: (name, p)) in _remoteShares.entries)
        RemoteShare(id, name, p),
    ];
  }

  @override
  Future<EntryPage> listDir(
    String device,
    String share,
    String path, {
    List<int>? cursor,
  }) async {
    _needOnline(device);
    final entries = _remoteTree['$share/$path'];
    if (entries == null) throw StateError('not found');
    return EntryPage([
      for (final e in entries)
        RemoteEntry(
          name: e.name,
          kind: e.kind,
          size: e.size,
          mtimeMs: e.mtimeMs,
          shareId: share,
          path: path.isEmpty ? e.name : '$path/${e.name}',
        ),
    ], null);
  }

  @override
  Future<EntryPage> search(
    String device,
    String query, {
    List<int>? cursor,
  }) async {
    _needOnline(device);
    final q = query.trim().toLowerCase();
    final hits = <RemoteEntry>[];
    if (q.isEmpty) return const EntryPage([], null);
    for (final MapEntry(key: key, value: entries) in _remoteTree.entries) {
      final slash = key.indexOf('/');
      final share = key.substring(0, slash);
      final dir = key.substring(slash + 1);
      for (final e in entries.where((e) => e.name.toLowerCase().contains(q))) {
        hits.add(
          RemoteEntry(
            name: e.name,
            kind: e.kind,
            size: e.size,
            shareId: share,
            path: dir.isEmpty ? e.name : '$dir/${e.name}',
          ),
        );
      }
    }
    return EntryPage(hits, null);
  }

  @override
  Future<String> download(
    String device,
    String share,
    List<String> paths,
    String to,
  ) async {
    _needOnline(device);
    final id = (++_sent).toRadixString(16).padLeft(32, 'a');
    final job = _job(
      id,
      device,
      Direction.incoming,
      paths.length == 1
          ? paths.first.split('/').last
          : '${paths.first.split('/').last} and ${paths.length - 1} more',
      paths.length,
      paths.length * 3000000,
      JobState.inProgress,
    );
    _emit(JobAdded(job));
    return id;
  }

  @override
  Future<Map<String, String?>> deleteRemote(
    String device,
    String share,
    List<String> paths,
  ) async {
    _needOnline(device);
    final (_, p) = _remoteShares[share]!;
    final out = <String, String?>{};
    for (final path in paths) {
      if (p.delete == DeleteMode.deny) {
        out[path] = 'not allowed';
        continue;
      }
      final cut = path.lastIndexOf('/');
      final dir = cut < 0 ? '' : path.substring(0, cut);
      final name = path.substring(cut + 1);
      _remoteTree['$share/$dir']?.removeWhere((e) => e.name == name);
      out[path] = null;
    }
    return out;
  }

  @override
  Future<void> renameRemote(
    String device,
    String share,
    String path,
    String newName,
  ) async {
    _needOnline(device);
    final (_, p) = _remoteShares[share]!;
    if (!p.upload || p.delete == DeleteMode.deny) {
      throw StateError("the other device doesn't allow this");
    }
    final cut = path.lastIndexOf('/');
    final dir = cut < 0 ? '' : path.substring(0, cut);
    final name = path.substring(cut + 1);
    final list = _remoteTree['$share/$dir'];
    if (list == null) throw StateError('not found');
    if (list.any((e) => e.name == newName)) {
      throw StateError('a file or folder has that name');
    }
    final i = list.indexWhere((e) => e.name == name);
    if (i < 0) throw StateError('not found');
    final e = list[i];
    list[i] = RemoteEntry(
      name: newName,
      kind: e.kind,
      size: e.size,
      mtimeMs: e.mtimeMs,
    );
    final to = dir.isEmpty ? newName : '$dir/$newName';
    for (final k in _remoteTree.keys.toList()) {
      if (k == '$share/$path' || k.startsWith('$share/$path/')) {
        _remoteTree['$share/$to${k.substring('$share/$path'.length)}'] =
            _remoteTree.remove(k)!;
      }
    }
  }

  @override
  Future<Map<String, RemoteEntry?>> statRemote(
    String device,
    String share,
    List<String> paths,
  ) async {
    _needOnline(device);
    RemoteEntry? find(String path) {
      if (path.isEmpty) {
        return _remoteTree.containsKey('$share/')
            ? RemoteEntry(
                name: _remoteShares[share]?.$1 ?? '',
                kind: EntryKind.dir,
                mtimeMs: _fakeTime,
              )
            : null;
      }
      final cut = path.lastIndexOf('/');
      final dir = cut < 0 ? '' : path.substring(0, cut);
      return _remoteTree['$share/$dir']
          ?.where((e) => e.name == path.substring(cut + 1))
          .firstOrNull;
    }

    return {for (final p in paths) p: find(p)};
  }

  @override
  Future<void> makeDir(String device, String share, String path) async {
    _needOnline(device);
    final (_, p) = _remoteShares[share]!;
    if (!p.upload) throw StateError("the other device doesn't allow this");
    final cut = path.lastIndexOf('/');
    final dir = cut < 0 ? '' : path.substring(0, cut);
    _remoteTree['$share/$dir']?.insert(
      0,
      RemoteEntry(name: path.substring(cut + 1), kind: EntryKind.dir),
    );
    _remoteTree['$share/$path'] = [];
  }

  @override
  Future<String> sendToShare(
    String device,
    String share,
    String path,
    List<String> paths,
  ) => _send(
    device,
    paths,
    ShareDestination(share, _shareName(device, share), path),
  );

  // -- send ahead (M5) --

  /// What the offline desktop shared at its last connection.
  static const _desktopShares = [
    RemoteShare(
      'd1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1',
      'Projects',
      Perms(
        browse: true,
        download: true,
        upload: true,
        delete: DeleteMode.trash,
      ),
    ),
    RemoteShare(
      'd2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2',
      'Music',
      Perms(browse: true, download: true),
    ),
  ];

  String _shareName(String device, String share) =>
      (device == FakeIds.desktop ? _desktopShares : const <RemoteShare>[])
          .where((s) => s.id == share)
          .firstOrNull
          ?.name ??
      _remoteShares[share]?.$1 ??
      'Shared folder';

  @override
  Future<List<RemoteShare>> cachedShares(String device) async {
    if (device == FakeIds.desktop) return _desktopShares;
    if (device == FakeIds.laptop) return remoteShares(device);
    return [];
  }

  @override
  Future<bool> copiesToOutbox() async => false;

  @override
  Future<(int, int)> measureSources(List<String> paths) async =>
      (paths.length * 3, paths.length * 24000000);

  @override
  Future<SourceChanges> sourceChanges(String id) async {
    final j = _jobs[id];
    if (j == null) throw StateError('no such job');
    return SourceChanges(
      changed: [
        ChangedFile('${j.name}/IMG_0204.jpg', 4100000, 4600000),
        ChangedFile('${j.name}/IMG_0207.jpg', 3200000, 3300000),
      ],
      missing: ['${j.name}/IMG_0211.jpg'],
      unchanged: max(0, j.filesTotal - 3),
    );
  }

  /// Demo and tests: [id]'s files changed before it started, as the real node
  /// reports when the device comes back.
  Future<void> simulateSourceChanged(String id) async {
    _setState(id, JobState.sourceChanged);
    _emit(SourceChanged(id, await sourceChanges(id)));
  }

  @override
  Future<void> answerSourceChanged(
    String id,
    SourceChangedChoice choice,
  ) async {
    final j = _jobs[id];
    if (j == null || j.state != JobState.sourceChanged) {
      throw StateError('not possible in the current state');
    }
    switch (choice) {
      case SourceChangedChoice.later:
        break;
      case SourceChangedChoice.cancel:
        _setState(id, JobState.cancelled);
      case SourceChangedChoice.sendCurrent || SourceChangedChoice.skipChanged:
        _setState(id, _canRun(j) ? JobState.inProgress : JobState.waiting);
    }
  }

  @override
  Future<void> changeDestination(
    String id, {
    String? share,
    String path = '',
  }) async {
    final j = _jobs[id];
    if (j == null || !j.editable) {
      throw StateError('not possible in the current state');
    }
    if (share != null &&
        !(await cachedShares(j.peer))
            .any((s) => s.id == share && s.perms.upload)) {
      throw StateError("the other device doesn't allow this");
    }
    _update(
      j,
      destination: share == null
          ? const InboxDestination()
          : ShareDestination(share, _shareName(j.peer, share), path),
    );
  }

  @override
  Future<void> setJobExpiry(String id, int? expiresUnix) async {
    final j = _jobs[id];
    if (j == null || !j.editable) {
      throw StateError('not possible in the current state');
    }
    _update(j, expiresUnix: expiresUnix, clearExpiry: expiresUnix == null);
  }

  void _update(
    JobView j, {
    Destination? destination,
    int? expiresUnix,
    bool clearExpiry = false,
  }) => _emit(
    JobUpdated(
      JobView(
        id: j.id,
        peer: j.peer,
        direction: j.direction,
        name: j.name,
        destination: destination ?? j.destination,
        deferred: j.deferred,
        filesTotal: j.filesTotal,
        bytesTotal: j.bytesTotal,
        bytesDone: j.bytesDone,
        state: j.state,
        createdUnix: j.createdUnix,
        expiresUnix: clearExpiry ? null : expiresUnix ?? j.expiresUnix,
      ),
    ),
  );

  @override
  Future<List<BackupSet>> backups({String? share}) async => [
    for (final b in _backupSets)
      if (share == null || b.shareId == share) b,
  ];

  @override
  Future<List<(String, int)>> backupFiles(BackupSet set) async => [
    for (var i = 0; i < set.files; i++)
      (
        '2024/IMG_${(144 + i).toString().padLeft(4, '0')}.jpg',
        set.bytes ~/ set.files,
      ),
  ];

  @override
  Future<(int, List<String>)> restoreBackup(
    BackupSet set, {
    List<String> only = const [],
    required bool keepSet,
  }) async {
    if (!keepSet && only.isEmpty) {
      _backupSets.removeWhere((b) => b.name == set.name);
    }
    return (only.isEmpty ? set.files : only.length, <String>[]);
  }

  @override
  Future<void> deleteBackup(BackupSet set) async =>
      _backupSets.removeWhere((b) => b.name == set.name);

  @override
  Future<int> clearBackups({String? share}) async {
    final before = _backupSets.length;
    _backupSets.removeWhere(
      (b) => !b.trash && (share == null || b.shareId == share),
    );
    return before - _backupSets.length;
  }

  @override
  Future<void> dispose() async {
    _ticker?.cancel();
    for (final t in _timers) {
      t.cancel();
    }
    await _events.close();
  }

  // -- internals -------------------------------------------------------------------

  bool _canRun(JobView j) => _discovery && j.peer != FakeIds.desktop;

  int _network(String key) {
    final i = _networks.indexWhere((n) => n.matches(key));
    if (i < 0) throw StateError('No such network');
    return i;
  }

  bool _isActive(NetworkView n) =>
      n.connected &&
      (_settings.trustEveryNetwork || n.trust == NetworkTrust.trusted) &&
      (_settings.onlyNetwork == null || n.matches(_settings.onlyNetwork!));

  int get _activeCount =>
      _discovery ? _networks.where((n) => n.active).length : 0;

  /// Applies trust rules and the network menu, like `network::plan` in Rust.
  void _replan() {
    for (var i = 0; i < _networks.length; i++) {
      _networks[i] = _networks[i].copyWith(active: _isActive(_networks[i]));
    }
    _emit(DiscoveryChanged(_discovery, _activeCount));
  }

  void _tick(double seconds) {
    for (final j in _jobs.values.toList()) {
      if (j.state != JobState.inProgress) continue;
      final done = (j.bytesDone + _bytesPerSecond * seconds).round().clamp(
        0,
        j.bytesTotal,
      );
      _jobs[j.id] = j.copyWith(bytesDone: done, speedBps: _bytesPerSecond);
      _emit(JobProgress(j.id, done, j.bytesTotal, _bytesPerSecond));
      if (done >= j.bytesTotal) _setState(j.id, JobState.completed);
    }
  }

  void _setState(String id, JobState state) {
    final j = _jobs[id];
    if (j == null || j.state == state) return;
    _jobs[id] = j.copyWith(state: state);
    if (state == JobState.completed) _landInRemote(id);
    _emit(JobStateChanged(id, state));
  }

  void _emit(NodeEvent e) {
    if (e is JobAdded) _jobs[e.job.id] = e.job;
    if (e is JobUpdated) _jobs[e.job.id] = e.job;
    // Presence, so that a reload of the device list keeps who is online.
    if (e is PeerOnline) {
      _devices[e.device] =
          (_devices[e.device] ?? DeviceView(id: e.device, name: e.name))
              .copyWith(presence: Presence.online, name: e.name);
    }
    if (e is PeerFound && _devices[e.device]?.presence == Presence.offline) {
      _devices[e.device] = _devices[e.device]!.copyWith(
        presence: Presence.found,
      );
    }
    if (e is PeerOffline && _devices[e.device] != null) {
      _devices[e.device] = _devices[e.device]!.copyWith(
        presence: Presence.offline,
        lastSeenUnix: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
    }
    if (e is UntrustedNetwork && !_networks.any((n) => n.matches(e.key))) {
      // A second network came up next to Home; it isn't trusted yet.
      _networks.insert(
        1,
        NetworkView(
          key: FakeIds.office,
          label: e.label,
          kind: NetworkKind.wifi,
          address: '10.20.1.57/22',
          lastSeenUnix: _created,
          connected: true,
          active: false,
          trust: NetworkTrust.notTrusted,
        ),
      );
    }
    if (e is JobStateChanged) {
      final j = _jobs[e.id];
      if (j == null) return;
      _jobs[e.id] = j.copyWith(state: e.state);
    }
    if (!_events.isClosed) _events.add(e);
  }

  void _script(List<(int, NodeEvent)> steps) {
    if (speed == 0) {
      for (final (_, e) in steps) {
        _emit(e);
      }
      return;
    }
    var at = 0;
    for (final (ms, e) in steps) {
      at += ms;
      _timers.add(Timer(Duration(milliseconds: at ~/ speed), () => _emit(e)));
    }
  }

  Future<void> _wait(int ms) => speed == 0
      ? Future.value()
      : Future.delayed(Duration(milliseconds: ms ~/ speed));

  static JobView _job(
    String id,
    String peer,
    Direction dir,
    String name,
    int files,
    int bytes,
    JobState state, {
    bool deferred = false,
    Destination destination = const InboxDestination(),
  }) => JobView(
    id: id,
    peer: peer,
    direction: dir,
    name: name,
    destination: destination,
    deferred: deferred,
    filesTotal: files,
    bytesTotal: bytes,
    state: state,
    createdUnix: _created,
  );

  /// Looks like a real fingerprint (`3fa2-91c0`) and is stable for the same input,
  /// but is NOT the real derivation; that comes from the Rust core.
  static String _fakeFingerprint(String input) {
    var h = 0x811c9dc5;
    for (final c in input.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    final hex = h.toRadixString(16).padLeft(8, '0');
    return '${hex.substring(0, 4)}-${hex.substring(4)}';
  }
}

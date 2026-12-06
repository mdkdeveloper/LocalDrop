import 'dart:async';

import 'package:flutter/foundation.dart';

import '../node/models.dart';
import '../node/node_client.dart';
import 'notifications.dart';
import 'view_layout.dart';

export 'notifications.dart';

/// A dialog the node asked for. Shown once; closed by the answer or by [DecisionMade].
sealed class PendingDecision {
  const PendingDecision();
  String get jobId;
}

class RequestDecision extends PendingDecision {
  const RequestDecision(this.request);
  final IncomingRequest request;
  @override
  String get jobId => request.id;
}

class ConflictDecision extends PendingDecision {
  const ConflictDecision(this.conflict);
  final ConflictAsked conflict;
  @override
  String get jobId => conflict.id;
}

/// Queued files changed before the job started (`changed` / `d-changed`).
class SourceChangedDecision extends PendingDecision {
  const SourceChangedDecision(this.id, this.changes);
  final String id;
  final SourceChanges changes;
  @override
  String get jobId => id;
}

/// What the platform integration around the app can do. The desktop (M6b), Android
/// (M6c) and iOS (M6d) integrations turn these on as they land; settings rows for
/// what is off are hidden.
class PlatformCaps {
  const PlatformCaps({
    required this.isDesktop,
    this.loginItem = false,
    this.background = false,
    this.permissions = false,
    this.deviceName,
  });

  PlatformCaps.detect()
    : this(
        isDesktop: switch (defaultTargetPlatform) {
          TargetPlatform.windows ||
          TargetPlatform.linux ||
          TargetPlatform.macOS => true,
          _ => false,
        },
      );

  final bool isDesktop;

  /// *Launch at login* works.
  final bool loginItem;

  /// The app keeps running without a window (tray, menu bar, foreground service).
  final bool background;

  /// Runtime permissions to ask for after joining (`perms`, mobile).
  final bool permissions;

  /// The platform's name for this device ("Pixel 8"); `null`: the host name.
  final String? deviceName;
}

/// Something outside the window (tray menu) asks the shell to show.
enum ShellRequest { transfers, settings, sendFiles }

/// Everything the screens show, rebuilt from [NodeEvent]s.
class AppState extends ChangeNotifier {
  AppState(this.node, {PlatformCaps? platform})
    : platform = platform ?? PlatformCaps.detect();

  final NodeClient node;
  final PlatformCaps platform;
  StreamSubscription<NodeEvent>? _sub;

  GroupInfo? group;
  String deviceName = '';
  ThisDevice? me;
  bool discoveryOn = false;
  int activeNetworks = 0;
  final devices = <String, DeviceView>{};
  final jobs = <String, JobView>{};
  final decisions = <PendingDecision>[];
  final lowSpace = <String, LowSpace>{};
  UntrustedNetwork? untrustedNetwork;
  var networks = <NetworkView>[];
  var networkSettings = const NetworkSettings();
  final keyMismatches = <KeyMismatch>[];

  /// Devices that need an update before they can connect, until dismissed or online.
  final versionMismatches = <VersionMismatch>[];
  String? lastError;

  /// Theme, startup and notification settings.
  AppPrefs get prefs => _prefs;
  var _prefs = const AppPrefs();

  /// Just the theme, so the app root rebuilds only when it changes.
  final theme = ValueNotifier(ThemePref.system);

  set prefs(AppPrefs p) {
    _prefs = p;
    theme.value = p.theme;
  }

  /// Accept policy for devices without their own.
  var defaultAccept = AcceptPolicy.autoAccept;

  /// Desktop sidebar, browse mode and columns; saved with the node's settings.
  final layout = ViewLayout();
  Timer? _layoutSave;

  void _saveLayout() {
    if (group == null) return;
    _layoutSave?.cancel();
    // Dragging a column edge changes the layout many times a second.
    _layoutSave = Timer(const Duration(milliseconds: 600), () {
      final json = layout.toJson();
      node.setUiLayout(json).catchError((Object _) {});
    });
  }

  /// Saves a layout change still waiting for its timer (before quitting).
  Future<void> flushLayout() async {
    if (!(_layoutSave?.isActive ?? false)) return;
    _layoutSave!.cancel();
    try {
      await node.setUiLayout(layout.toJson());
    } catch (_) {}
  }

  final _notifications = StreamController<AppNotification>.broadcast();

  /// System notifications to show, already filtered by [AppPrefs.notify].
  Stream<AppNotification> get notifications => _notifications.stream;

  /// A notification the user clicked (or pressed *Review* / *Open* on): the shell
  /// shows the matching screen and calls [clearFocus].
  AppNotification? focus;

  bool get joined => group != null;

  /// Joins the group and starts listening to the node.
  Future<void> join({
    required String groupName,
    required String password,
    required String deviceName,
    required bool trustThisNetwork,
  }) async {
    final info = await node.join(
      groupName: groupName,
      password: password,
      deviceName: deviceName,
      trustThisNetwork: trustThisNetwork,
    );
    this.deviceName = deviceName;
    askPermissions = platform.permissions;
    await _open(info);
  }

  /// Just joined on a phone: the `perms` screen comes before the shell.
  bool askPermissions = false;

  /// *Continue* or *Skip for now* on the `perms` screen.
  void permissionsDone() {
    askPermissions = false;
    notifyListeners();
  }

  /// What another app shared with LocalDrop and the user hasn't sent or dismissed yet
  /// (the `share` screen shows over the shell while it isn't empty).
  List<PickedFile> get shared => _shared;
  var _shared = const <PickedFile>[];

  /// *Share › LocalDrop*: replaces what was shared before.
  void share(List<PickedFile> items) {
    _shared = List.unmodifiable(items);
    notifyListeners();
  }

  /// Sent, or *Cancel* on the `share` screen.
  void clearShared() {
    _shared = const [];
    notifyListeners();
  }

  /// Opens the group this device already joined, if any. Returns whether it did.
  Future<bool> restore() async {
    final r = await node.restore();
    if (r == null) return false;
    deviceName = r.deviceName;
    await _open(r.group);
    return true;
  }

  Future<void> _open(GroupInfo info) async {
    for (final d in await node.devices()) {
      devices[d.id] = d;
    }
    for (final j in await node.jobs()) {
      jobs[j.id] = j;
    }
    networks = await node.networks();
    networkSettings = await node.networkSettings();
    prefs = await node.appPrefs();
    layout.removeListener(_saveLayout);
    layout.load(await node.uiLayout());
    layout.addListener(_saveLayout);
    defaultAccept = await node.defaultAccept();
    _sub = node.events.listen(apply);
    group = info;
    await node.start();
    me = await node.thisDevice();
    deviceName = me!.name;
    notifyListeners();
  }

  /// Applies one event. Public so tests can drive the state directly.
  void apply(NodeEvent e) {
    final note = notificationFor(
      e,
      prefs: prefs.notify,
      jobs: jobs,
      devices: devices,
    );
    _applyState(e);
    _recountQueues();
    notifyListeners();
    if (note != null && !_notifications.isClosed) _notifications.add(note);
  }

  void _applyState(NodeEvent e) {
    switch (e) {
      case DiscoveryChanged(:final on, :final activeNetworks):
        discoveryOn = on;
        this.activeNetworks = activeNetworks;
        _refreshNetworks();
      case UntrustedNetwork():
        untrustedNetwork = e;
        _refreshNetworks();
      case PeerFound(:final device):
        // Only sent for a device that isn't connected: seen again, or its
        // connection closed while it is still announced.
        _device(device, (d) => d.copyWith(presence: Presence.found));
      case PeerOnline(
        :final device,
        :final name,
        :final platform,
        :final formFactor,
      ):
        versionMismatches.removeWhere((v) => v.device == device);
        devices[device] =
            (devices[device] ?? DeviceView(id: device, name: name)).copyWith(
              name: name,
              presence: Presence.online,
              // A device that didn't say keeps what it said before.
              platform: platform.isEmpty ? null : platform,
              formFactor: formFactor.isEmpty ? null : formFactor,
            );
      case PeerOffline(:final device):
        _device(
          device,
          (d) => d.copyWith(
            presence: Presence.offline,
            lastSeenUnix: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ),
        );
      case KeyMismatch(:final device):
        if (!keyMismatches.any((k) => k.device == device)) keyMismatches.add(e);
      case VersionMismatch(:final device):
        versionMismatches
          ..removeWhere((v) => v.device == device)
          ..add(e);
      case JobAdded(:final job):
        jobs[job.id] = job;
      case JobStateChanged(:final id, :final state):
        final j = jobs[id];
        if (j != null) jobs[id] = j.copyWith(state: state);
        if (state != JobState.lowSpace) lowSpace.remove(id);
        if (state != JobState.sourceChanged) {
          decisions.removeWhere(
            (d) => d is SourceChangedDecision && d.jobId == id,
          );
        }
      case JobUpdated(:final job):
        final j = jobs[job.id];
        jobs[job.id] = j == null ? job : j.updatedFrom(job);
      case SourceChanged(:final id, :final changes):
        decisions.removeWhere((d) => d is SourceChangedDecision && d.id == id);
        decisions.add(SourceChangedDecision(id, changes));
      case JobProgress(:final id, :final bytesDone, :final speedBps):
        final j = jobs[id];
        if (j != null) {
          jobs[id] = j.copyWith(bytesDone: bytesDone, speedBps: speedBps);
        }
      case JobRemoved(:final id):
        jobs.remove(id);
      case IncomingRequest():
        decisions.add(RequestDecision(e));
      case ConflictAsked():
        decisions.add(ConflictDecision(e));
      case DecisionMade(:final id):
        decisions.removeWhere((d) => d.jobId == id);
      case LowSpace(:final id):
        lowSpace[id] = e;
      case NodeError(:final message):
        lastError = message;
    }
  }

  // -- commands ----------------------------------------------------------------------

  Future<void> setDiscovery(bool on) => _run(() => node.setDiscovery(on));

  Future<void> jobAction(String id, JobAction action) =>
      _run(() => node.jobAction(id, action));

  /// Shows [message] like a failed command.
  void reportError(String message) {
    lastError = message;
    notifyListeners();
  }

  /// Sends files or folders to [device]; errors land in [lastError].
  Future<void> send(String device, List<String> paths) =>
      _run(() => node.send(device, paths));

  Future<void> answerRequest(
    String id, {
    required bool accept,
    bool always = false,
  }) {
    decisions.removeWhere((d) => d.jobId == id);
    notifyListeners();
    return _run(() => node.answerRequest(id, accept: accept, always: always));
  }

  Future<void> answerConflict(String id, ConflictMode? mode) {
    decisions.removeWhere((d) => d.jobId == id);
    notifyListeners();
    return _run(() => node.answerConflict(id, mode));
  }

  // -- send ahead --

  /// Answers "files changed since you queued them"; *Later* only closes the dialog
  /// (the job keeps waiting for an answer, [reviewSourceChanges] asks again).
  Future<void> answerSourceChanged(String id, SourceChangedChoice choice) {
    decisions.removeWhere((d) => d is SourceChangedDecision && d.id == id);
    notifyListeners();
    return _run(() => node.answerSourceChanged(id, choice));
  }

  /// Opens the "files changed" question again for a job in `sourceChanged`.
  Future<void> reviewSourceChanges(String id) => _run(() async {
    final changes = await node.sourceChanges(id);
    decisions.removeWhere((d) => d is SourceChangedDecision && d.id == id);
    decisions.add(SourceChangedDecision(id, changes));
    notifyListeners();
  });

  /// [share] null = the device's inbox.
  Future<void> changeDestination(
    String id, {
    String? share,
    String path = '',
  }) => _run(() => node.changeDestination(id, share: share, path: path));

  /// [expiresUnix] null = never.
  Future<void> setJobExpiry(String id, int? expiresUnix) =>
      _run(() => node.setJobExpiry(id, expiresUnix));

  /// Shares of [device] as of its last connection.
  Future<List<RemoteShare>> cachedShares(String device) =>
      node.cachedShares(device);

  /// Uploads into a share of [device] (online or not).
  Future<void> sendToShare(
    String device,
    String share,
    String path,
    List<String> paths,
  ) => _run(() => node.sendToShare(device, share, path, paths));

  /// Answers "Trust “Office-5G”?": Trust this network / Not now / Never ask.
  Future<void> answerNetwork({required bool trust, bool neverAsk = false}) {
    final net = untrustedNetwork;
    untrustedNetwork = null;
    notifyListeners();
    if (net == null) return Future.value();
    return setNetworkTrust(
      net.key,
      trust
          ? NetworkTrust.trusted
          : neverAsk
          ? NetworkTrust.neverAsk
          : NetworkTrust.notTrusted,
    );
  }

  Future<void> setNetworkTrust(String key, NetworkTrust trust) {
    if (untrustedNetwork != null &&
        networkFor(untrustedNetwork!.key)?.matches(key) == true) {
      untrustedNetwork = null; // answered from the menu or settings instead
    }
    return _run(() async {
      await node.setNetworkTrust(key, trust);
      await _refreshNetworks();
    });
  }

  Future<void> renameNetwork(String key, String label) => _run(() async {
    await node.renameNetwork(key, label);
    await _refreshNetworks();
  });

  Future<void> forgetNetwork(String key) => _run(() async {
    await node.forgetNetwork(key);
    await _refreshNetworks();
  });

  Future<void> setNetworkSettings(NetworkSettings settings) {
    networkSettings = settings;
    notifyListeners();
    return _run(() async {
      await node.setNetworkSettings(settings);
      networkSettings = await node.networkSettings();
      await _refreshNetworks();
    });
  }

  /// Throws with the node's message, so the form can show it next to the field.
  Future<void> connectAddress(
    String host, {
    int? port,
    required bool remember,
  }) => node.connectAddress(host, port: port, remember: remember);

  // -- app settings and notifications --

  /// Saves theme, startup or notification settings.
  Future<void> setPrefs(AppPrefs p) {
    prefs = p;
    notifyListeners();
    return _run(() => node.setAppPrefs(p));
  }

  Future<void> setDefaultAccept(AcceptPolicy policy) {
    defaultAccept = policy;
    notifyListeners();
    return _run(() => node.setDefaultAccept(policy));
  }

  /// A presenter reports what the user did with a notification.
  Future<void> notificationAction(AppNotification n, NotifyAction action) {
    switch (action) {
      case NotifyAction.decline:
        return answerRequest(n.jobId!, accept: false);
      case NotifyAction.trust:
        return answerNetwork(trust: true);
      case NotifyAction.notNow:
        return answerNetwork(trust: false);
      case NotifyAction.review || NotifyAction.open:
        focus = n;
        notifyListeners();
        return Future.value();
    }
  }

  void clearFocus() {
    focus = null;
    notifyListeners();
  }

  /// Set by the tray menu; the shell shows it and calls [clearShellRequest].
  ShellRequest? shellRequest;

  void requestShell(ShellRequest r) {
    shellRequest = r;
    notifyListeners();
  }

  void clearShellRequest() {
    shellRequest = null;
  }

  /// *Pause all transfers* (tray): pauses every job that is running or waiting.
  Future<void> pauseAll() => _run(() async {
    for (final j in jobs.values.toList()) {
      if (j.state == JobState.inProgress || j.state == JobState.waiting) {
        await node.jobAction(j.id, JobAction.pause);
      }
    }
  });

  /// Jobs that are running, for the tray: `(job, peer name)`.
  List<JobView> get runningJobs =>
      jobs.values.where((j) => j.state == JobState.inProgress).toList()
        ..sort((a, b) => a.createdUnix.compareTo(b.createdUnix));

  // -- this device and the group --

  Future<void> _refreshMe() async {
    me = await node.thisDevice();
    deviceName = me!.name;
    notifyListeners();
  }

  Future<void> setDeviceName(String name) => _run(() async {
    await node.setDeviceName(name);
    await _refreshMe();
  });

  Future<void> setVisible(bool visible) => _run(() async {
    await node.setVisible(visible);
    await _refreshMe();
  });

  Future<void> setFixedPort(int port) => _run(() async {
    await node.setFixedPort(port);
    await _refreshMe();
  });

  /// Throws with the node's message, so the form can show it next to the field.
  Future<GroupInfo> changePassword(String current, String newPassword) async {
    final info = await node.changePassword(current, newPassword);
    group = info;
    notifyListeners();
    return info;
  }

  /// Leaves the group; afterwards the app shows the join screen.
  Future<void> leaveGroup({
    required bool keepQueue,
    required bool forgetDevices,
  }) => _run(() async {
    await node.leaveGroup(keepQueue: keepQueue, forgetDevices: forgetDevices);
    // Reset right away; the old subscription may take a moment to cancel.
    unawaited(_sub?.cancel());
    _sub = null;
    group = null;
    me = null;
    devices.clear();
    jobs.clear();
    decisions.clear();
    lowSpace.clear();
    keyMismatches.clear();
    versionMismatches.clear();
    untrustedNetwork = null;
    networks = [];
    discoveryOn = false;
    activeNetworks = 0;
    notifyListeners();
  });

  // -- known devices --

  Future<void> _reloadDevices() async {
    final list = await node.devices();
    devices
      ..clear()
      ..addEntries(list.map((d) => MapEntry(d.id, d)));
    for (final j in await node.jobs()) {
      jobs[j.id] = j;
    }
    _recountQueues();
    notifyListeners();
  }

  Future<void> setDeviceAccept(String device, AcceptPolicy? policy) =>
      _run(() async {
        await node.setDeviceAccept(device, policy);
        await _reloadDevices();
      });

  Future<void> forgetDevice(String device) => _run(() async {
    await node.forgetDevice(device);
    keyMismatches.removeWhere((k) => k.device == device);
    await _reloadDevices();
  });

  void dismissKeyMismatch(String device) {
    keyMismatches.removeWhere((k) => k.device == device);
    notifyListeners();
  }

  void dismissVersionMismatch(String device) {
    versionMismatches.removeWhere((v) => v.device == device);
    notifyListeners();
  }

  void clearError() {
    lastError = null;
    notifyListeners();
  }

  // -- views -------------------------------------------------------------------------

  List<DeviceView> get onlineDevices =>
      devices.values.where((d) => d.presence != Presence.offline).toList()
        ..sort((a, b) => a.name.compareTo(b.name));

  List<DeviceView> get offlineDevices =>
      devices.values.where((d) => d.presence == Presence.offline).toList()
        ..sort((a, b) => b.lastSeenUnix.compareTo(a.lastSeenUnix));

  List<JobView> activeJobs(Direction direction) =>
      jobs.values
          .where((j) => j.direction == direction && j.state.isActive)
          .toList()
        ..sort((a, b) => a.createdUnix.compareTo(b.createdUnix));

  List<JobView> get finishedJobs =>
      jobs.values.where((j) => !j.state.isActive).toList()
        ..sort((a, b) => b.createdUnix.compareTo(a.createdUnix));

  int get runningCount =>
      jobs.values.where((j) => j.state == JobState.inProgress).length;

  int get waitingCount => jobs.values
      .where((j) => j.state.isActive && j.state != JobState.inProgress)
      .length;

  String nameOf(String id) => devices[id]?.name ?? 'Unknown device';

  List<NetworkView> get connectedNetworks =>
      networks.where((n) => n.connected).toList();

  List<NetworkView> get rememberedNetworks => networks
      .where((n) => n.trust != NetworkTrust.notTrusted || !n.connected)
      .toList();

  /// Networks discovery runs on right now (empty while the switch is off).
  List<NetworkView> get searchingOn =>
      discoveryOn ? networks.where((n) => n.active).toList() : const [];

  /// "Home", "Home + Office LAN"; null when discovery runs nowhere.
  String? get searchingLabel {
    final on = searchingOn;
    return on.isEmpty ? null : on.map((n) => n.label).join(' + ');
  }

  /// No trusted network is connected, so the ask takes the main area (or a sheet)
  /// instead of a banner (`new-net`, `d-new-net`).
  bool get askProminently =>
      untrustedNetwork != null && !networks.any((n) => n.active);

  NetworkView? networkFor(String keyOrPrefix) =>
      networks.where((n) => n.matches(keyOrPrefix)).firstOrNull;

  // -- internals ---------------------------------------------------------------------

  void _device(String id, DeviceView Function(DeviceView) f) {
    final d = devices[id];
    if (d != null) devices[id] = f(d);
  }

  void _recountQueues() {
    for (final d in devices.values.toList()) {
      final n = jobs.values
          .where(
            (j) =>
                j.peer == d.id &&
                j.direction == Direction.outgoing &&
                j.state.isActive,
          )
          .length;
      if (n != d.queuedJobs) devices[d.id] = d.copyWith(queuedJobs: n);
    }
  }

  Future<void> _refreshNetworks() async {
    try {
      final list = await node.networks();
      if (_disposed) return;
      networks = list;
      notifyListeners();
    } catch (_) {
      // The next change refreshes again.
    }
  }

  Future<void> _run(Future<void> Function() f) async {
    try {
      await f();
    } catch (e) {
      lastError = e is StateError ? e.message : '$e';
      notifyListeners();
    }
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _layoutSave?.cancel();
    _sub?.cancel();
    _notifications.close();
    theme.dispose();
    layout.dispose();
    node.dispose();
    super.dispose();
  }
}

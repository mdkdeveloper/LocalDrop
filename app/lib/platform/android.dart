import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../node/models.dart';
import '../state/app_state.dart';
import '../ui/format.dart' show formatBytes, formatEta;
import 'notifier.dart';

/// Whether this is an Android build with the M6c integrations.
bool get androidIntegrations =>
    debugAndroidIntegrations ?? (!kIsWeb && Platform.isAndroid);

/// Tests set it to see the Android screens without a phone.
@visibleForTesting
bool? debugAndroidIntegrations;

/// Channel to `android/app/src/main/kotlin/.../AndroidBridge.kt`.
const _channel = MethodChannel('localdrop/android');

/// Folders and names only the Android side knows.
class AndroidInfo {
  const AndroidInfo({
    required this.home,
    required this.inbox,
    required this.deviceName,
    required this.sdk,
    required this.fileKey,
  });

  /// App-private state folder (settings, keys, job store).
  final String home;

  /// The platform's receive folder (`Download/LocalDrop`).
  final String inbox;

  /// The phone's name ("Pixel 8").
  final String deviceName;
  final int sdk;

  /// Seals the device and group keys (`FileKey.kt`, wrapped by the Android Keystore).
  final Uint8List fileKey;

  static Future<AndroidInfo> load() async {
    final m = (await _channel.invokeMapMethod<String, Object?>('info'))!;
    return AndroidInfo(
      home: m['home']! as String,
      inbox: m['inbox']! as String,
      deviceName: m['deviceName']! as String,
      sdk: m['sdk']! as int,
      fileKey: m['fileKey']! as Uint8List,
    );
  }
}

List<PickedFile> _picked(List<Object?>? list) => [
  for (final m in (list ?? const []).cast<Map<Object?, Object?>>())
    PickedFile(
      m['uri']! as String,
      m['name']! as String,
      m['size'] as int?,
      count: m['count'] as int? ?? 1,
      folder: m['folder'] as bool? ?? false,
    ),
];

/// Files to send from any provider (`ACTION_OPEN_DOCUMENT`). Unlike file_selector, the
/// files are not loaded into memory.
Future<List<PickedFile>> pickAndroidFiles() async =>
    _picked(await _channel.invokeListMethod<Object?>('pickFiles'));

/// A folder to send (`ACTION_OPEN_DOCUMENT_TREE`), measured: size and file count.
Future<PickedFile?> pickAndroidFolder() async {
  final list = _picked(await _channel.invokeListMethod<Object?>('pickFolder'));
  return list.isEmpty ? null : list.single;
}

/// A phone storage or SD card volume (`/storage/emulated/0`, `/storage/1A2B-3C4D`).
class AndroidVolume {
  const AndroidVolume(this.path, this.label, {this.removable = false});
  final String path;

  /// "Internal shared storage", "SD card"…
  final String label;
  final bool removable;
}

/// The volumes that are mounted now.
Future<List<AndroidVolume>> androidVolumes() async {
  final list = await _channel.invokeListMethod<Object?>('volumes') ?? const [];
  return [
    for (final m in list.cast<Map<Object?, Object?>>())
      AndroidVolume(
        m['path']! as String,
        m['label'] as String? ?? 'Storage',
        removable: m['removable'] as bool? ?? false,
      ),
  ];
}

/// A folder from the folder picker as a path (`null` if cancelled). Throws a
/// [PlatformException] for folders that have no path (online storage, other apps).
Future<String?> pickAndroidPath() => _channel.invokeMethod<String>('pickPath');

/// Where Android lets LocalDrop create, change and delete files by path: `Download/`
/// and `Documents/` of each volume (docs/platforms.md#android). Elsewhere (DCIM,
/// Pictures, Music…) it can only read other apps' media, so shares there are read-only.
bool androidWritable(String path) =>
    RegExp(r'^/storage/(emulated/\d+|[^/]+)/(Download|Documents)(/|$)')
        .hasMatch(path);

/// Streams picked files and folders into the outbox; the node moves them into the job
/// from there.
Future<List<String>> importAndroidFiles(List<PickedFile> files) async =>
    await _channel.invokeListMethod<String>('importFiles', [
      for (final f in files) f.uri,
    ]) ??
    const [];

/// What Android can do, for [AppState.platform].
PlatformCaps androidCaps(AndroidInfo info) => PlatformCaps(
  isDesktop: false,
  background: true,
  permissions: true,
  deviceName: info.deviceName,
);

/// Keeps the Android side in step with the state: the multicast lock while discovery
/// runs, the foreground service while jobs are running or queued, and system
/// notifications while the app is not in front (docs/platforms.md#android).
///
/// Also: *Share › LocalDrop* into [AppState.share], the Wi-Fi name into the node
/// ([wifiName]), and received files into MediaStore.
class AndroidShell with WidgetsBindingObserver {
  AndroidShell._(this.state, this.wifiName);

  final AppState state;

  /// Tells the node the Wi-Fi name (`null`: unknown).
  final void Function(String? name) wifiName;
  late final _notes = SystemNotifier(
    state,
    inFront: () =>
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    // A click or button already opens the app (`showsUserInterface`).
    bringToFront: () {},
  );
  bool? _multicast;
  ServiceContent? _service;
  Timer? _timer;

  /// Incoming jobs whose files went to MediaStore (or were finished before launch).
  final _indexed = <String>{};

  static Future<AndroidShell?> start(
    AppState state, {
    required void Function(String? name) wifiName,
  }) async {
    if (!androidIntegrations) return null;
    final shell = AndroidShell._(state, wifiName);
    shell._indexed.addAll([
      for (final j in state.jobs.values)
        if (_over.contains(j.state)) j.id,
    ]);
    // Before `takeShared`: a share that lands in between still pings.
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'pauseAll':
          await state.pauseAll();
        case 'shared':
          await shell._takeShared();
        case 'wifi':
          wifiName(call.arguments as String?);
      }
    });
    await shell._notes.start();
    WidgetsBinding.instance.addObserver(shell);
    state.addListener(shell._onState);
    shell._sync();
    await _channel.invokeMethod<void>('watchWifi');
    await shell._takeShared();
    return shell;
  }

  Future<void> _takeShared() async {
    final items = _picked(
      await _channel.invokeListMethod<Object?>('takeShared'),
    );
    if (items.isNotEmpty) state.share(items);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back in front, maybe from the permission dialog or settings: a callback started
    // before the location permission keeps getting the Wi-Fi name hidden.
    if (state == AppLifecycleState.resumed) {
      unawaited(_channel.invokeMethod<void>('watchWifi'));
    }
    // Leaving: start the service while Android still allows it from here.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _sync();
    }
  }

  void _onState() {
    // Progress arrives ~4/s; the notification is updated at most once a second.
    _timer ??= Timer(const Duration(seconds: 1), () {
      _timer = null;
      _sync();
    });
  }

  void _sync() {
    _index();
    final multicast = state.joined && state.discoveryOn;
    if (multicast != _multicast) {
      _multicast = multicast;
      unawaited(_channel.invokeMethod<void>('multicast', multicast));
    }
    final want = serviceContent(state);
    if (want == _service) return;
    final wasRunning = _service != null;
    _service = want;
    if (want == null && !wasRunning) return;
    unawaited(_setService(want));
  }

  /// Received files go to MediaStore once their job is over, so Files, Photos and the
  /// pickers of other apps see them.
  void _index() {
    for (final j in state.jobs.values) {
      final skip =
          j.direction != Direction.incoming ||
          _indexed.contains(j.id) ||
          !_over.contains(j.state);
      if (skip) continue;
      _indexed.add(j.id);
      unawaited(_scan(j.id));
    }
  }

  static const _over = {
    JobState.completed,
    JobState.completedWithErrors,
    JobState.cancelled,
    JobState.failed,
  };

  Future<void> _scan(String id) async {
    try {
      final paths = await state.node.receivedPaths(id);
      await _channel.invokeMethod<void>('scan', paths);
    } on Object catch (e) {
      debugPrint('MediaStore scan: $e');
    }
  }

  Future<void> _setService(ServiceContent? c) async {
    try {
      final ok = await _channel.invokeMethod<bool>('service', c?.toMap());
      // Refused (in the background, not exempt from battery optimisation): try again
      // on the next change.
      if (ok == false && _service == c) _service = null;
    } on PlatformException catch (e) {
      debugPrint('transfer service: $e');
      _service = null;
    }
  }

  /// Jobs that keep the service: running, or waiting for a device, an answer or space.
  static const _active = {
    JobState.inProgress,
    JobState.waiting,
    JobState.awaitingAccept,
    JobState.awaitingConflictDecision,
    JobState.lowSpace,
    JobState.noAnswer,
  };

  /// What the ongoing notification shows (`notifs`), or `null` when nothing is left
  /// or the user turned *Run in background* off.
  @visibleForTesting
  static ServiceContent? serviceContent(AppState s) {
    if (!s.joined || !s.prefs.runInBackground) return null;
    final active = s.jobs.values.where((j) => _active.contains(j.state));
    if (active.isEmpty) return null;
    final canPause = active.any(
      (j) => j.state == JobState.inProgress || j.state == JobState.waiting,
    );
    final running = s.runningJobs;
    if (running.isNotEmpty) {
      final j = running.first;
      final peer = s.nameOf(j.peer);
      final left = j.bytesTotal - j.bytesDone;
      final eta = formatEta(left, j.speedBps);
      final more = running.length - 1;
      return ServiceContent(
        title: j.direction == Direction.outgoing
            ? 'Sending ${j.name} to $peer'
            : 'Receiving ${j.name} from $peer',
        text: [
          '${formatBytes(j.bytesDone)} of ${formatBytes(j.bytesTotal)}',
          if (eta.isNotEmpty) eta,
          if (more > 0) '$more more',
        ].join(' · '),
        progress: (j.fraction * 100).round(),
        canPause: canPause,
      );
    }
    final peers = {for (final j in active) s.nameOf(j.peer)}.toList()..sort();
    final n = active.length;
    return ServiceContent(
      title: n == 1 ? '1 transfer waiting' : '$n transfers waiting',
      text: peers.length == 1
          ? 'For ${peers.single} · goes out when it is back'
          : 'For ${peers.join(', ')}',
      progress: null,
      canPause: canPause,
    );
  }
}

/// The service notification's content (`TransferService.kt`, `ServiceContent`).
@immutable
class ServiceContent {
  const ServiceContent({
    required this.title,
    required this.text,
    required this.progress,
    required this.canPause,
  });

  final String title;
  final String text;

  /// 0–100, or `null` for no bar.
  final int? progress;
  final bool canPause;

  Map<String, Object?> toMap() => {
    'title': title,
    'text': text,
    'progress': progress,
    'canPause': canPause,
  };

  @override
  bool operator ==(Object other) =>
      other is ServiceContent &&
      other.title == title &&
      other.text == text &&
      other.progress == progress &&
      other.canPause == canPause;

  @override
  int get hashCode => Object.hash(title, text, progress, canPause);
}

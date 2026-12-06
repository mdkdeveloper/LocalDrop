import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../node/node_client.dart';
import '../platform/open_file.dart';
import '../state/app_state.dart' show AppState;
import '../state/view_layout.dart';
import '../theme/theme.dart';
import 'device_screen.dart' show DeviceScreen, SendButton;
import 'devices_screen.dart' show DevicesScreen;
import 'drop.dart';
import 'folders_screen.dart' show PermChips;
import 'format.dart';
import 'networks.dart' show DiscoveryOffCard, PausedBar, showConnectByAddress;
import 'settings_screen.dart' show openNetworksPage;
import 'transfers_screen.dart' show TransferBar;
import 'widgets.dart';

export '../state/view_layout.dart' show BrowseMode;

/// Which pane the copy bar's *Delete* and the keyboard act on.
enum _Side { local, remote }

/// What is dragged from one pane to the other.
class PaneDrag {
  const PaneDrag({required this.fromRemote, required this.paths});
  final bool fromRemote;

  /// Local absolute paths, or paths inside the remote pane's share.
  final List<String> paths;
}

// -- freshness ----------------------------------------------------------------------

/// How long a listing counts as fresh when its pane is shown again.
const revisitAfter = Duration(minutes: 1);

/// When a pane last read its folder and whether a transfer changed that folder
/// since: the browsers read it again when a transfer lands in it, and when the pane
/// is shown again after [revisitAfter] (at once if a transfer changed it meanwhile).
mixin _Fresh on ChangeNotifier {
  DateTime? _readAt;
  bool _stale = false;
  bool _busy = false;
  bool _again = false;
  bool _gone = false;

  Future<void> refresh();

  /// Whether it may refresh by itself now.
  bool get _canAuto => true;

  /// Called by `load` once the folder shown was read (or failed to be).
  void _read() {
    _readAt = DateTime.now();
    _stale = false;
  }

  /// A transfer changed the folder shown: read it now if the pane is [shown],
  /// otherwise as soon as it is shown again.
  void transferred({required bool shown}) {
    if (shown && _canAuto) {
      _auto();
    } else {
      _stale = true;
    }
  }

  /// The pane is in view again.
  void revisit() {
    final at = _readAt;
    if (!_canAuto || at == null) return;
    if (_stale || DateTime.now().difference(at) >= revisitAfter) _auto();
  }

  /// One refresh at a time; asks made meanwhile make one more.
  Future<void> _auto() async {
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    try {
      do {
        _again = false;
        if (_gone) return;
        await refresh();
      } while (_again);
    } finally {
      _busy = false;
    }
  }

  @override
  void notifyListeners() {
    if (!_gone) super.notifyListeners();
  }

  @override
  void dispose() {
    _gone = true;
    super.dispose();
  }
}

/// Local folder of each download started from a browser, by job id: where it lands.
final _downloadDirs = <String, String>{};

/// A path with `/` separators and no trailing one, case-folded on Windows.
String _norm(String path) {
  var p = path.replaceAll('\\', '/');
  while (p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  return Platform.isWindows ? p.toLowerCase() : p;
}

/// Whether [target] is the folder [shown] or inside it (`/`-separated paths).
bool _within(String shown, String target) =>
    shown.isEmpty || target == shown || target.startsWith('$shown/');

/// Job ends after which files may have landed.
const _landing = {
  JobState.completed,
  JobState.completedWithErrors,
  JobState.failed,
  JobState.cancelled,
};

// -- remote pane --------------------------------------------------------------------

/// Where the remote pane is: the device's list of shares (`share == null`), or a folder
/// in one of them.
class RemoteLoc {
  const RemoteLoc.root() : share = null, path = '';
  const RemoteLoc(RemoteShare this.share, this.path);
  final RemoteShare? share;
  final String path;
}

/// The remote pane's place, history, listing and selection.
class RemotePane extends ChangeNotifier with _Fresh {
  RemotePane(this.node, this.device);
  final NodeClient node;
  final String device;

  RemoteLoc loc = const RemoteLoc.root();
  final _back = <RemoteLoc>[];
  final _forward = <RemoteLoc>[];
  List<RemoteShare>? shares;
  List<RemoteEntry>? entries;
  List<int>? next;
  String? error;
  final selected = <String>{};

  /// Share id → modification time of its folder (root list, Modified column).
  final shareTimes = <String, int>{};

  /// A search on the device (`d-search`), shown instead of the folders while set.
  String? query;
  List<RemoteEntry>? hits;
  List<int>? hitsNext;
  String? scope;

  /// Selected hits, as `share/path`.
  final hitsSelected = <String>{};

  bool get canBack => _back.isNotEmpty;
  bool get canForward => _forward.isNotEmpty;

  /// Results of a search stay as they are.
  @override
  bool get _canAuto => query == null;

  List<RemoteEntry> get scopedHits => [
    for (final h in hits ?? const <RemoteEntry>[])
      if (scope == null || h.shareId == scope) h,
  ];

  Future<void> search(String q, {bool more = false}) async {
    query = q;
    if (!more) {
      hits = null;
      hitsNext = null;
      hitsSelected.clear();
      error = null;
    }
    notifyListeners();
    try {
      final page = await node.search(device, q, cursor: more ? hitsNext : null);
      if (query != q) return;
      hits = [if (more) ...?hits, ...page.entries];
      hitsNext = page.next;
    } catch (e) {
      if (query != q) return;
      hits = const [];
      error = e is StateError ? e.message : '$e';
    }
    notifyListeners();
  }

  void clearSearch() {
    query = null;
    hits = null;
    hitsNext = null;
    scope = null;
    hitsSelected.clear();
    error = null;
    notifyListeners();
  }

  void setScope(String? share) {
    scope = share;
    hitsSelected.clear();
    notifyListeners();
  }

  void toggleHit(RemoteEntry h, bool on) {
    final key = '${h.shareId}/${h.path}';
    on ? hitsSelected.add(key) : hitsSelected.remove(key);
    notifyListeners();
  }

  /// Upload target here: a share folder with *Upload*, or the device's inbox at the root.
  bool get canReceive => loc.share == null || loc.share!.perms.upload;

  /// Size of the selected files (folders count as nothing: their size isn't listed).
  int get selectedBytes => (entries ?? const <RemoteEntry>[])
      .where((e) => selected.contains(e.path))
      .fold(0, (a, e) => a + e.size);

  Future<void> load({bool more = false}) async {
    final here = loc;
    try {
      if (here.share == null) {
        final list = await node.remoteShares(device);
        if (!identical(here, loc)) return;
        shares = list;
        entries = null;
        for (final sh in list) {
          try {
            final st = await node.statRemote(device, sh.id, const ['']);
            final t = st['']?.mtimeMs ?? 0;
            if (t > 0) shareTimes[sh.id] = t;
          } catch (_) {
            // No time is fine: the column shows a dash.
          }
        }
      } else {
        final page = await node.listDir(
          device,
          here.share!.id,
          here.path,
          cursor: more ? next : null,
        );
        if (!identical(here, loc)) return;
        entries = [if (more) ...?entries, ...page.entries];
        next = page.next;
      }
      error = null;
    } catch (e) {
      if (!identical(here, loc)) return;
      error = e is StateError ? e.message : '$e';
    }
    if (!more) _read();
    notifyListeners();
  }

  void _go(RemoteLoc to) {
    loc = to;
    entries = null;
    next = null;
    error = null;
    selected.clear();
    notifyListeners();
    load();
  }

  void open(RemoteLoc to) {
    _back.add(loc);
    _forward.clear();
    _go(to);
  }

  void back() {
    if (_back.isEmpty) return;
    _forward.add(loc);
    _go(_back.removeLast());
  }

  void forward() {
    if (_forward.isEmpty) return;
    _back.add(loc);
    _go(_forward.removeLast());
  }

  /// One level up: the parent folder, the share's root, then the list of shares.
  void up() {
    final share = loc.share;
    if (share == null) return;
    if (loc.path.isEmpty) return open(const RemoteLoc.root());
    final cut = loc.path.lastIndexOf('/');
    open(RemoteLoc(share, cut < 0 ? '' : loc.path.substring(0, cut)));
  }

  /// *Home*: the device's list of shared folders.
  void home() {
    if (loc.share == null) return;
    open(const RemoteLoc.root());
  }

  /// *Refresh* (F5): reads this folder again; the selection keeps what still exists.
  @override
  Future<void> refresh() async {
    if (query != null) return search(query!);
    next = null;
    await load();
    final names = {for (final e in entries ?? const <RemoteEntry>[]) e.path};
    if (loc.share != null) selected.retainAll(names);
    notifyListeners();
  }

  void toggle(String path, bool on) {
    on ? selected.add(path) : selected.remove(path);
    notifyListeners();
  }
}

// -- local pane ---------------------------------------------------------------------

/// Where the local pane is: the overview (`dir == null`, [sharesList] false), the list
/// of this device's shared folders, or a folder.
class LocalLoc {
  const LocalLoc.root() : dir = null, sharesList = false;
  const LocalLoc.shares() : dir = null, sharesList = true;
  const LocalLoc(String this.dir) : sharesList = false;
  final String? dir;
  final bool sharesList;
}

/// A file or folder on this computer.
class LocalEntry {
  const LocalEntry(this.name, this.path, this.isDir, this.size, this.modified);
  final String name;
  final String path;
  final bool isDir;
  final int size;
  final DateTime modified;
}

/// Names LocalDrop keeps to itself (a share's `.localdrop`, unfinished downloads).
bool _internal(String name) {
  final n = name.toLowerCase();
  return n == '.localdrop' || n.endsWith('.ldpart');
}

/// The local pane's place, history, listing and selection.
class LocalPane extends ChangeNotifier with _Fresh {
  LocalPane(this.node);
  final NodeClient node;

  LocalLoc loc = const LocalLoc.root();
  final _back = <LocalLoc>[];
  final _forward = <LocalLoc>[];
  List<LocalEntry>? entries;
  List<OwnShare>? shares;
  String? error;
  final selected = <String>{};

  /// Free and total bytes per drive, for the overview.
  final space = <String, (int, int)>{};

  bool get canBack => _back.isNotEmpty;
  bool get canForward => _forward.isNotEmpty;

  int get selectedBytes => (entries ?? const <LocalEntry>[])
      .where((e) => !e.isDir && selected.contains(e.path))
      .fold(0, (a, e) => a + e.size);

  Future<void> load() async {
    final here = loc;
    try {
      shares ??= await node.shares();
      if (here.dir == null && !here.sharesList) {
        for (final (_, path) in _drives()) {
          final v = await node.diskSpace(path);
          if (v != null) space[path] = v;
        }
      }
      final dir = here.dir;
      if (dir != null) {
        final list = <LocalEntry>[];
        await for (final e in Directory(dir).list(followLinks: false)) {
          final name = _lastName(e.path);
          if (_internal(name)) continue;
          final st = await e.stat();
          list.add(
            LocalEntry(
              name,
              e.path,
              st.type == FileSystemEntityType.directory,
              st.size,
              st.modified,
            ),
          );
        }
        list.sort(
          (a, b) => a.isDir != b.isDir
              ? (a.isDir ? -1 : 1)
              : a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        if (!identical(here, loc)) return;
        entries = list;
      }
      error = null;
    } on FileSystemException catch (e) {
      if (!identical(here, loc)) return;
      error = e.osError?.message ?? e.message;
    }
    _read();
    notifyListeners();
  }

  void _go(LocalLoc to) {
    loc = to;
    entries = null;
    error = null;
    selected.clear();
    notifyListeners();
    load();
  }

  void open(LocalLoc to) {
    _back.add(loc);
    _forward.clear();
    _go(to);
  }

  void back() {
    if (_back.isEmpty) return;
    _forward.add(loc);
    _go(_back.removeLast());
  }

  void forward() {
    if (_forward.isEmpty) return;
    _back.add(loc);
    _go(_forward.removeLast());
  }

  void up() {
    final dir = loc.dir;
    if (dir == null) {
      if (loc.sharesList) open(const LocalLoc.root());
      return;
    }
    final parent = Directory(dir).parent.path;
    open(parent == dir ? const LocalLoc.root() : LocalLoc(parent));
  }

  /// *Home*: This PC's overview (drives, places, shared folders).
  void home() {
    if (loc.dir == null && !loc.sharesList) return;
    open(const LocalLoc.root());
  }

  /// Re-reads the folder (*Refresh*, F5, or after a download finished into it); also
  /// the list of shared folders and the free space of the drives.
  @override
  Future<void> refresh() async {
    shares = null;
    await load();
    selected.retainAll({
      for (final e in entries ?? const <LocalEntry>[]) e.path,
    });
    notifyListeners();
  }

  void toggle(String path, bool on) {
    on ? selected.add(path) : selected.remove(path);
    notifyListeners();
  }

  (String, DateTime)? _lastTap;

  /// Whether this tap on [path] is the second of a double click. Not a
  /// double-tap recognizer: that would hold every single click back until the
  /// double-click time is over.
  bool secondTap(String path) {
    final now = DateTime.now();
    final last = _lastTap;
    final second =
        last != null &&
        last.$1 == path &&
        now.difference(last.$2) < const Duration(milliseconds: 500);
    _lastTap = second ? null : (path, now);
    return second;
  }
}

/// Android's shared storage (`/storage/emulated/0`).
const _androidStorage = '/storage/emulated/0';

/// Drives of this computer: letters on Windows, `/` elsewhere; on Android the internal
/// storage and SD cards (`files-local` › Storage).
List<(String, String)> _drives() {
  if (Platform.isAndroid) {
    final cards = <(String, String)>[];
    try {
      for (final d in Directory('/storage').listSync().whereType<Directory>()) {
        final n = _lastName(d.path);
        if (n != 'emulated' && n != 'self') cards.add(('SD card ($n)', d.path));
      }
    } on FileSystemException {
      // Not readable: only the internal storage.
    }
    return [('Internal storage', _androidStorage), ...cards];
  }
  if (Platform.isWindows) {
    return [
      for (final l in 'CDEFGHIJKLMNOPQRSTUVWXYZ'.split(''))
        if (Directory('$l:\\').existsSync()) ('Drive ($l:)', '$l:\\'),
    ];
  }
  return [
    ('Computer', '/'),
    if (Platform.isMacOS && Directory('/Volumes').existsSync())
      for (final v in Directory('/Volumes').listSync().whereType<Directory>())
        (v.uri.pathSegments.lastWhere((x) => x.isNotEmpty), v.path),
  ];
}

/// The usual folders of the user, those that exist.
List<(String, String)> _places(String? inbox) {
  if (Platform.isAndroid) {
    return [
      for (final (n, p) in const [
        ('Downloads', 'Download'),
        ('DCIM / Camera', 'DCIM/Camera'),
        ('Documents', 'Documents'),
        ('Pictures', 'Pictures'),
      ])
        if (Directory('$_androidStorage/$p').existsSync())
          (n, '$_androidStorage/$p'),
      if (inbox != null) ('LocalDrop inbox', inbox),
    ];
  }
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
  final sep = Platform.pathSeparator;
  return [
    if (home != null) ...[
      for (final n in ['Desktop', 'Downloads', 'Documents', 'Pictures'])
        if (Directory('$home$sep$n').existsSync()) (n, '$home$sep$n'),
      ('Home', home),
    ],
    if (inbox != null) ('LocalDrop inbox', inbox),
  ];
}

// -- the browser --------------------------------------------------------------------

/// An online device on desktop: its folders, alone or next to this computer's
/// (`d-remote`, `d-remote-folder`, `d-split`). Everything opens in place.
class DeviceBrowser extends StatefulWidget {
  const DeviceBrowser(this.device, {super.key});
  final String device;

  @override
  State<DeviceBrowser> createState() => _DeviceBrowserState();
}

/// What both browsers do with the two panes: copy either way, delete, rename, make
/// a folder (`d-split`, `files-remote`).
mixin _PaneActions<T extends StatefulWidget> on State<T> {
  String get _device;
  RemotePane get _remote;
  LocalPane get _local;
  String? get _inbox;

  /// The device's pane, if there is one now.
  RemotePane? get _remoteNow;

  /// Whether [side]'s pane is in the layout now (tab, split or not).
  bool _shows(_Side side);

  String _err(Object e) => e is StateError ? e.message : '$e';

  // -- keeping the listings fresh ----------------------------------------------------

  AppState? _app;
  AppLifecycleListener? _life;
  bool _routeShown = true;

  /// Last state and bytes of each job, to see it move and end.
  final _seen = <String, (JobState, int)>{};

  /// Files of a running job seen done, and when they were last asked for.
  final _filesDone = <String, int>{};
  final _polled = <String, DateTime>{};

  /// Jobs made before the browser opened that ended before it saw them don't count.
  final _since = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// The app is in front and no other page or dialog covers the browser.
  bool get _foreground {
    final life = WidgetsBinding.instance.lifecycleState;
    return _routeShown && (life == null || life == AppLifecycleState.resumed);
  }

  bool _inView(_Side side) => _foreground && _shows(side);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shown = ModalRoute.of(context)?.isCurrent ?? true;
    final back = shown && !_routeShown;
    _routeShown = shown;
    if (back) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revisit());
    }
  }

  /// Call once the panes exist: follows the transfers and the app coming back.
  void _startWatching() {
    _app = AppScope.of(context)..addListener(_onJobs);
    _life = AppLifecycleListener(onResume: _revisit);
    _onJobs();
  }

  @override
  void dispose() {
    _app?.removeListener(_onJobs);
    _life?.dispose();
    super.dispose();
  }

  /// The panes in view are shown again: read them if they're old or a transfer
  /// changed them meanwhile.
  void _revisit() {
    if (!mounted || !_foreground) return;
    final remote = _remoteNow;
    if (remote != null && _shows(_Side.remote)) remote.revisit();
    if (_shows(_Side.local)) _local.revisit();
  }

  void _onJobs() {
    final app = _app;
    if (!mounted || app == null) return;
    for (final j in app.jobs.values) {
      final prev = _seen[j.id];
      _seen[j.id] = (j.state, j.bytesDone);
      final ended =
          _landing.contains(j.state) &&
          (prev == null ? j.createdUnix >= _since : prev.$1.isActive);
      if (ended) {
        _filesDone.remove(j.id);
        _polled.remove(j.id);
        _landed(j);
      } else if (j.state == JobState.inProgress &&
          j.filesTotal > 1 &&
          prev != null &&
          prev.$2 != j.bytesDone) {
        _poll(j);
      }
    }
    _seen.removeWhere((id, _) => !app.jobs.containsKey(id));
  }

  /// While a job of several files runs into the folder shown: refresh when one
  /// more of its files is done (complete and in place), asking at most every 2 s.
  Future<void> _poll(JobView j) async {
    if (!_lands(j)) return;
    final now = DateTime.now();
    final last = _polled[j.id];
    if (last != null && now.difference(last) < const Duration(seconds: 2)) {
      return;
    }
    _polled[j.id] = now;
    final List<JobFile> files;
    try {
      files = await _app!.node.jobFiles(j.id);
    } catch (_) {
      return;
    }
    if (!mounted) return;
    final done = files.where((f) => f.state == FileState.done).length;
    if (done > (_filesDone[j.id] ?? 0)) {
      _filesDone[j.id] = done;
      _landed(j);
    }
  }

  /// Whether [j] writes into the folder one of the panes shows (or inside it).
  bool _lands(JobView j) => _paneOf(j) != null;

  _Fresh? _paneOf(JobView j) {
    if (j.direction == Direction.outgoing) {
      final remote = _remoteNow;
      final d = j.destination;
      if (remote == null || j.peer != remote.device || d is! ShareDestination) {
        return null;
      }
      final here = remote.loc;
      if (here.share?.id != d.shareId || !_within(here.path, d.path)) {
        return null;
      }
      return remote;
    }
    final dir = _downloadDirs[j.id] ?? _incomingDir(j);
    final here = _local.loc.dir;
    if (dir == null || here == null || !_within(_norm(here), _norm(dir))) {
      return null;
    }
    return _local;
  }

  /// Where an incoming job that isn't a download from here lands: the inbox, or a
  /// folder in one of this device's shares.
  String? _incomingDir(JobView j) => switch (j.destination) {
    InboxDestination() => _inbox,
    ShareDestination(:final shareId, :final path) => () {
      final root = (_local.shares ?? const <OwnShare>[])
          .where((x) => x.id == shareId)
          .firstOrNull
          ?.root;
      if (root == null || path.isEmpty) return root;
      return '$root/$path';
    }(),
  };

  /// Files of [j] landed: the pane showing their folder reads it again, now if it
  /// is in view, otherwise when it is shown again.
  void _landed(JobView j) {
    final pane = _paneOf(j);
    if (pane == null) return;
    final side = identical(pane, _local) ? _Side.local : _Side.remote;
    pane.transferred(shown: _inView(side));
  }

  /// Remembers where download [id] goes; a short one may already be over.
  void _downloading(String id, String to) {
    _downloadDirs[id] = to;
    final j = _app?.jobs[id];
    if (j != null && _landing.contains(j.state)) _landed(j);
  }

  /// Remote items into a local folder (`Download to This PC`).
  Future<void> _download(List<String> paths, String to) async {
    final s = AppScope.of(context);
    final share = _remote.loc.share;
    if (share == null || paths.isEmpty) return;
    try {
      _downloading(await s.node.download(_device, share.id, paths, to), to);
      _remote.selected.clear();
      setState(() {});
    } catch (e) {
      s.reportError(_err(e));
    }
  }

  /// Local items into the remote pane's folder, or its inbox at the root.
  Future<void> _send(List<String> paths) async {
    final s = AppScope.of(context);
    if (paths.isEmpty) return;
    final share = _remote.loc.share;
    if (share != null && !share.perms.upload) {
      s.reportError("${s.nameOf(_device)} doesn't allow uploads here.");
      return;
    }
    if (share == null) {
      await s.send(_device, paths);
    } else {
      await s.sendToShare(_device, share.id, _remote.loc.path, paths);
    }
    _local.selected.clear();
    setState(() {});
  }

  /// Remote-only mode: download to a folder picked with the system dialog.
  Future<void> _downloadPicked() async {
    final s = AppScope.of(context);
    final inbox = _inbox ?? await s.node.inboxDir();
    String? to;
    try {
      to = await getDirectoryPath(
        initialDirectory: inbox,
        confirmButtonText: 'Download here',
      );
    } on UnimplementedError {
      to = inbox;
    }
    if (to != null) await _download(_remote.selected.toList(), to);
  }

  Future<void> _delete() async {
    final s = AppScope.of(context);
    final share = _remote.loc.share;
    if (share == null || _remote.selected.isEmpty) return;
    final n = _remote.selected.length;
    final where = share.perms.delete == DeleteMode.trash
        ? 'They go to the Trash on ${s.nameOf(_device)}.'
        : 'They are deleted permanently on ${s.nameOf(_device)}.';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete $n item${n == 1 ? '' : 's'}?'),
        content: Text(where),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.ld.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final r = await s.node.deleteRemote(
        _device,
        share.id,
        _remote.selected.toList(),
      );
      final failed = r.entries.where((e) => e.value != null).toList();
      if (failed.isNotEmpty) {
        s.reportError(
          '${failed.length} not deleted: ${failed.first.key} (${failed.first.value})',
        );
      }
    } catch (e) {
      s.reportError(_err(e));
    }
    _remote.selected.clear();
    await _remote.load();
  }

  Future<void> _newFolder() async {
    final s = AppScope.of(context);
    final share = _remote.loc.share;
    if (share == null) return;
    final name = await askText(
      context,
      title: 'New folder',
      label: 'Name',
      initial: '',
      action: 'Create',
    );
    if (name == null || name.trim().isEmpty) return;
    final path = _remote.loc.path.isEmpty
        ? name.trim()
        : '${_remote.loc.path}/${name.trim()}';
    try {
      await s.node.makeDir(_device, share.id, path);
      await _remote.load();
    } catch (e) {
      s.reportError(_err(e));
    }
  }

  Future<void> _uploadPicked() async {
    final List<String> paths;
    try {
      paths = [
        for (final f in await openFiles(confirmButtonText: 'Upload')) f.path,
      ];
    } on UnimplementedError {
      return;
    }
    await _send(paths);
  }

  Future<void> _rename() async {
    final s = AppScope.of(context);
    final share = _remote.loc.share;
    if (share == null || _remote.selected.length != 1) return;
    final path = _remote.selected.single;
    final old = _lastName(path);
    final name = await askText(
      context,
      title: 'Rename',
      label: 'Name',
      initial: old,
      action: 'Rename',
    );
    if (name == null || name.trim().isEmpty || name.trim() == old) return;
    try {
      await s.node.renameRemote(_device, share.id, path, name.trim());
      _remote.selected.clear();
      await _remote.load();
    } catch (e) {
      s.reportError(_err(e));
    }
  }
}

class _DeviceBrowserState extends State<DeviceBrowser>
    with _PaneActions<DeviceBrowser> {
  @override
  late RemotePane _remote;
  @override
  late LocalPane _local;
  @override
  String get _device => widget.device;
  _Side _active = _Side.remote;
  @override
  String? _inbox;
  final _q = TextEditingController();
  final _keys = FocusNode(debugLabel: 'device browser');
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    final node = AppScope.of(context).node;
    _remote = RemotePane(node, widget.device)..load();
    _local = LocalPane(node)..load();
    node.inboxDir().then((d) {
      if (mounted) setState(() => _inbox = d);
    });
    _startWatching();
  }

  @override
  RemotePane? get _remoteNow => _remote;

  @override
  bool _shows(_Side side) =>
      side == _Side.remote || _app?.layout.browseMode == BrowseMode.split;

  @override
  void didUpdateWidget(DeviceBrowser old) {
    super.didUpdateWidget(old);
    if (old.device != widget.device) {
      _remote.dispose();
      _remote = RemotePane(AppScope.of(context).node, widget.device)..load();
      _active = _Side.remote;
    }
  }

  @override
  void dispose() {
    _q.dispose();
    _keys.dispose();
    _remote.dispose();
    _local.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _q.clear();
    _remote.clearSearch();
  }

  RemoteShare? _shareOf(RemoteEntry h) =>
      (_remote.shares ?? const <RemoteShare>[])
          .where((x) => x.id == h.shareId)
          .firstOrNull;

  /// Leaves the results for the folder a hit is in (a folder hit: the folder itself).
  void _showInFolder(RemoteEntry h, {bool itself = false}) {
    final share = _shareOf(h);
    if (share == null) return;
    final cut = h.path.lastIndexOf('/');
    final folder = itself ? h.path : (cut < 0 ? '' : h.path.substring(0, cut));
    _clearSearch();
    _remote.open(RemoteLoc(share, folder));
    setState(() => _active = _Side.remote);
  }

  List<RemoteEntry> get _selectedHits => [
    for (final h in _remote.scopedHits)
      if (_remote.hitsSelected.contains('${h.shareId}/${h.path}')) h,
  ];

  /// Downloads the selected hits into the receive folder, one request per share.
  Future<void> _downloadHits() async {
    final s = AppScope.of(context);
    final to = _inbox ?? await s.node.inboxDir();
    final byShare = <String, List<String>>{};
    for (final h in _selectedHits) {
      byShare.putIfAbsent(h.shareId, () => []).add(h.path);
    }
    try {
      for (final MapEntry(key: share, value: paths) in byShare.entries) {
        _downloading(
          await s.node.download(widget.device, share, paths, to),
          to,
        );
      }
      _remote.hitsSelected.clear();
      setState(() {});
    } catch (e) {
      s.reportError(_err(e));
    }
  }

  /// `d-search`: what the search found, instead of the folders.
  Widget _searchView(BuildContext context, String name) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final all = _remote.hits;
    final hits = _remote.scopedHits;
    final shares = _remote.shares ?? const <RemoteShare>[];
    final q = _remote.query ?? '';
    String folderOf(RemoteEntry h) {
      final cut = h.path.lastIndexOf('/');
      return [
        _shareOf(h)?.name ?? '',
        if (cut > 0) ...h.path.substring(0, cut).split('/'),
      ].join(' / ');
    }

    final Widget list;
    if (all == null) {
      list = const Center(child: CircularProgressIndicator());
    } else if (hits.isEmpty) {
      list = EmptyState(
        icon: Icons.search_off,
        title: _remote.error == null ? 'Nothing found' : 'Search failed',
        body:
            _remote.error ??
            'No file or folder name in the folders $name shares with you contains “$q”.',
      );
    } else {
      list = ListView(
        children: [
          const _HeaderRow([('Folder', 220), ('Size', 84), ('Modified', 116)]),
          for (final h in hits)
            _Row(
              key: Key('hit-${h.path}'),
              icon: h.kind == EntryKind.dir
                  ? Icons.folder_outlined
                  : Icons.description_outlined,
              accent: h.kind == EntryKind.dir,
              title: h.name,
              selected: _remote.hitsSelected.contains('${h.shareId}/${h.path}'),
              onSelect: (on) => _remote.toggleHit(h, on),
              cells: [
                (folderOf(h), 220),
                (h.kind == EntryKind.dir ? '—' : formatBytes(h.size), 84),
                (
                  _formatDay(
                    h.mtimeMs == 0
                        ? null
                        : DateTime.fromMillisecondsSinceEpoch(h.mtimeMs),
                  ),
                  116,
                ),
              ],
              onOpen: h.kind == EntryKind.dir
                  ? () => _showInFolder(h, itself: true)
                  : null,
            ),
          if (_remote.hitsNext != null)
            ListTile(
              title: Text('Show more', style: TextStyle(color: c.accent)),
              onTap: () => _remote.search(q, more: true),
            ),
        ],
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Wrap(
              spacing: 16,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      all == null
                          ? 'Searching for “$q”…'
                          : '${hits.length} result${hits.length == 1 ? '' : 's'} for “$q”',
                      style: t.titleLarge,
                    ),
                    Text(
                      'In folders shared with you · names only',
                      style: t.bodySmall,
                    ),
                  ],
                ),
                Wrap(
                  spacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('All folders'),
                      selected: _remote.scope == null,
                      onSelected: (_) => _remote.setScope(null),
                    ),
                    for (final sh in shares.where((x) => x.perms.browse))
                      ChoiceChip(
                        label: Text(sh.name),
                        selected: _remote.scope == sh.id,
                        onSelected: (_) => _remote.setScope(sh.id),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.line),
          Expanded(child: list),
        ],
      ),
    );
  }

  /// `d-search` actions.
  Widget _searchBar(BuildContext context, String name) {
    final t = Theme.of(context).textTheme;
    final sel = _selectedHits;
    final canDownload =
        sel.isNotEmpty &&
        sel.every((h) => _shareOf(h)?.perms.download ?? false) &&
        _inbox != null;
    return Row(
      children: [
        Expanded(
          child: Text(
            sel.isEmpty
                ? 'The search runs on $name. Folders it doesn’t share with you are '
                      'never searched.'
                : '${sel.length} selected · '
                      '${formatBytes(sel.fold(0, (a, h) => a + h.size))}',
            style: sel.isEmpty
                ? t.bodySmall
                : t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        OutlinedButton(
          key: const Key('show-in-folder'),
          onPressed: sel.length == 1 ? () => _showInFolder(sel.single) : null,
          child: const Text('Show in folder'),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: const Key('search-download'),
          onPressed: canDownload ? _downloadHits : null,
          child: const Text('Download'),
        ),
      ],
    );
  }

  /// *Refresh* / F5: both panes read their folders again.
  Future<void> _refresh() async {
    final layout = AppScope.of(context).layout;
    await Future.wait([
      _remote.refresh(),
      if (layout.browseMode == BrowseMode.split) _local.refresh(),
    ]);
  }

  /// The Delete key: like the *Delete* button, on the selection of the device's pane
  /// (with the same confirmation). This PC's files aren't deleted from here.
  void _deleteKey() {
    final split = AppScope.of(context).layout.browseMode == BrowseMode.split;
    final share = _remote.loc.share;
    if (_remote.query != null || (split && _active != _Side.remote)) return;
    if (share == null || share.perms.delete == DeleteMode.deny) return;
    if (_remote.selected.isEmpty) return;
    _delete();
  }

  @override
  Widget build(BuildContext context) {
    final layout = AppScope.of(context).layout;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f5): _refresh,
        const SingleActivator(LogicalKeyboardKey.delete): _deleteKey,
      },
      child: Focus(
        focusNode: _keys,
        autofocus: true,
        child: ListenableBuilder(
          listenable: Listenable.merge([layout, _remote, _local]),
          builder: (context, _) => _layout(context, layout.browseMode),
        ),
      ),
    );
  }

  Widget _layout(BuildContext context, BrowseMode mode) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final name = s.nameOf(widget.device);
    final split = mode == BrowseMode.split;
    final searching = _remote.query != null;
    final toolbar = Row(
      children: [
        if (split) ...[
          Text('This PC', style: t.titleMedium),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text('⇄', style: t.titleMedium?.copyWith(color: c.mute)),
          ),
          Flexible(
            child: Text(
              name,
              style: t.titleMedium,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ] else
          Expanded(child: _deviceHead(context)),
        if (split) const Spacer(),
        SizedBox(
          width: split ? 200 : 240,
          child: TextField(
            key: const Key('browse-search'),
            controller: _q,
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Search $name',
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _remote.query == null
                  ? null
                  : IconButton(
                      key: const Key('search-clear'),
                      tooltip: 'Clear search',
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: _clearSearch,
                    ),
            ),
            onSubmitted: (v) =>
                v.trim().isEmpty ? _clearSearch() : _remote.search(v.trim()),
          ),
        ),
        const SizedBox(width: 8),
        SegmentedButton<BrowseMode>(
          key: const Key('browse-mode'),
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(
              value: BrowseMode.remote,
              icon: Icon(Icons.web_asset_outlined, size: 18),
              label: Text('Remote'),
            ),
            ButtonSegment(
              value: BrowseMode.split,
              icon: Icon(Icons.vertical_split_outlined, size: 18),
              label: Text('Split'),
            ),
          ],
          selected: {mode},
          onSelectionChanged: (v) {
            s.layout.browseMode = v.first;
            if (v.first == BrowseMode.remote) _active = _Side.remote;
            if (v.first == BrowseMode.split && _foreground) _local.revisit();
          },
        ),
      ],
    );
    final remotePane = _pane(
      side: _Side.remote,
      child: _RemotePaneView(
        pane: _remote,
        deviceName: name,
        draggable: split,
        onRefresh: _refresh,
        columns: ColumnsKey(
          mode: mode,
          remote: true,
          sidebarCollapsed: s.layout.sidebarCollapsed,
        ),
        onNewFolder: _newFolder,
        onUpload: _uploadPicked,
        onDropFiles: _send,
        onDrag: (d) {
          if (!d.fromRemote) _send(d.paths);
        },
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          toolbar,
          const SizedBox(height: 12),
          Expanded(
            child: searching
                ? _searchView(context, name)
                : split
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: _pane(
                          side: _Side.local,
                          child: _LocalPaneView(
                            pane: _local,
                            inbox: _inbox,
                            onRefresh: _refresh,
                            columns: ColumnsKey(
                              mode: mode,
                              remote: false,
                              sidebarCollapsed: s.layout.sidebarCollapsed,
                            ),
                            onDrag: (d) {
                              final dir = _local.loc.dir;
                              if (d.fromRemote && dir != null) {
                                _download(d.paths, dir);
                              }
                            },
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(child: remotePane),
                    ],
                  )
                : remotePane,
          ),
          const SizedBox(height: 12),
          searching
              ? _searchBar(context, name)
              : split
              ? _copyBar(context, name)
              : _remoteBar(context),
          const TransferBar(),
        ],
      ),
    );
  }

  Widget _deviceHead(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final d = s.devices[widget.device];
    final n = _remote.shares?.length;
    return Row(
      children: [
        if (d != null) DeviceAvatar(d, size: 40),
        const SizedBox(width: 12),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                s.nameOf(widget.device),
                style: t.titleLarge,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                n == null
                    ? 'Online'
                    : 'Online · shares $n folder${n == 1 ? '' : 's'} with you',
                style: t.bodySmall,
              ),
            ],
          ),
        ),
        const SizedBox(width: 16),
        SendButton(device: widget.device, online: true),
      ],
    );
  }

  /// A pane's frame; the active one has the darker outline.
  Widget _pane({required _Side side, required Widget child}) {
    final c = context.ld;
    final active = _active == side;
    return Listener(
      onPointerDown: (_) {
        // The panes take the keyboard (F5, Delete) from the search field.
        if (!_keys.hasPrimaryFocus) _keys.requestFocus();
        if (_active != side) setState(() => _active = side);
      },
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: active ? c.ink : c.line,
            width: active ? 1.5 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }

  /// `d-split` copy bar: download into the left folder, send into the right one, delete.
  Widget _copyBar(BuildContext context, String name) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final share = _remote.loc.share;
    final localDir = _local.loc.dir;
    final canDownload =
        share != null &&
        share.perms.download &&
        _remote.selected.isNotEmpty &&
        localDir != null;
    final canSend = _local.selected.isNotEmpty && _remote.canReceive;
    final canDelete =
        _active == _Side.remote &&
        share != null &&
        share.perms.delete != DeleteMode.deny &&
        _remote.selected.isNotEmpty;
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        Tooltip(
          message: localDir == null
              ? 'Open a folder on the left first'
              : 'Into ${_lastName(localDir)}',
          child: FilledButton.icon(
            key: const Key('download-here'),
            onPressed: canDownload
                ? () => _download(_remote.selected.toList(), localDir)
                : null,
            icon: const Icon(Icons.chevron_left),
            label: const Text('Download to This PC'),
          ),
        ),
        Text(
          'Drag between panes to copy · Del deletes, as the folder’s setting says',
          style: t.bodySmall?.copyWith(color: c.mute),
        ),
        OutlinedButton.icon(
          key: const Key('send-there'),
          onPressed: canSend ? () => _send(_local.selected.toList()) : null,
          icon: const Icon(Icons.chevron_right),
          iconAlignment: IconAlignment.end,
          label: Text('Send to $name'),
        ),
        OutlinedButton(
          key: const Key('delete-remote'),
          onPressed: canDelete ? _delete : null,
          child: const Text('Delete'),
        ),
      ],
    );
  }

  /// `d-remote` / `d-remote-folder` actions: delete, download to a picked folder, or
  /// download into the receive folder.
  Widget _remoteBar(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final share = _remote.loc.share;
    final n = _remote.selected.length;
    // *Open*: the one selected folder.
    final openable = n == 1
        ? (_remote.entries ?? const <RemoteEntry>[])
              .where(
                (e) =>
                    e.path == _remote.selected.single &&
                    e.kind == EntryKind.dir,
              )
              .firstOrNull
              ?.path
        : null;
    final where = share == null
        ? ''
        : [
            share.name,
            ..._remote.loc.path.split('/').where((x) => x.isNotEmpty),
          ].join(' / ');
    return Row(
      children: [
        Expanded(
          child: Text(
            share == null
                ? 'Only folders this device shares with you are listed. Drop files on '
                      'Inbox or on a folder you can upload to.'
                : n > 0
                ? '$n selected · ${formatBytes(_remote.selectedBytes)}'
                : share.perms.upload
                ? 'Drop files here to upload into $where. Downloads go to your '
                      'receive folder unless you pick another.'
                : 'Downloads go to your receive folder unless you pick another.',
            style: n > 0
                ? t.bodyMedium?.copyWith(fontWeight: FontWeight.w600)
                : t.bodySmall,
          ),
        ),
        if (share != null) ...[
          OutlinedButton(
            key: const Key('open-remote'),
            onPressed: openable == null
                ? null
                : () => _remote.open(RemoteLoc(share, openable)),
            child: const Text('Open'),
          ),
          const SizedBox(width: 8),
        ],
        if (share != null &&
            share.perms.upload &&
            share.perms.delete != DeleteMode.deny) ...[
          OutlinedButton(
            key: const Key('rename-remote'),
            onPressed: n == 1 ? _rename : null,
            child: const Text('Rename'),
          ),
          const SizedBox(width: 8),
        ],
        if (share != null && share.perms.delete != DeleteMode.deny) ...[
          OutlinedButton(
            key: const Key('delete-remote'),
            onPressed: n > 0 ? _delete : null,
            child: const Text('Delete'),
          ),
          const SizedBox(width: 8),
        ],
        if (share != null && share.perms.download) ...[
          OutlinedButton(
            key: const Key('download-to'),
            onPressed: n > 0 ? _downloadPicked : null,
            child: const Text('Download to…'),
          ),
          const SizedBox(width: 8),
          FilledButton(
            key: const Key('download'),
            onPressed: n > 0 && _inbox != null
                ? () => _download(_remote.selected.toList(), _inbox!)
                : null,
            child: const Text('Download'),
          ),
        ],
      ],
    );
  }
}

String _lastName(String path) {
  final parts = path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

// -- pane views ---------------------------------------------------------------------

/// Back, forward, up, home, refresh and the place, at the top of a pane.
class _PaneHead extends StatelessWidget {
  const _PaneHead({
    required this.crumbs,
    required this.onBack,
    required this.onForward,
    required this.onUp,
    this.onHome,
    this.onRefresh,
    this.actions = const [],
    this.compact = false,
  });
  final List<String> crumbs;
  final VoidCallback? onBack;
  final VoidCallback? onForward;
  final VoidCallback? onUp;

  /// The device's top level: its shared folders, or This PC's overview.
  final VoidCallback? onHome;

  /// Reads the folders again (F5); `null` hides the button.
  final VoidCallback? onRefresh;
  final List<Widget> actions;

  /// Phone path bar (`path_bar`): only *Up*.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 8, 6),
      child: Row(
        children: [
          if (!compact) ...[
            IconButton(
              tooltip: 'Back',
              icon: const Icon(Icons.arrow_back, size: 18),
              onPressed: onBack,
            ),
            IconButton(
              tooltip: 'Forward',
              icon: const Icon(Icons.arrow_forward, size: 18),
              onPressed: onForward,
            ),
          ],
          IconButton(
            tooltip: 'Up',
            icon: const Icon(Icons.arrow_upward, size: 18),
            onPressed: onUp,
          ),
          if (!compact) ...[
            IconButton(
              key: const Key('pane-home'),
              tooltip: 'Home',
              icon: const Icon(Icons.home_outlined, size: 18),
              onPressed: onHome,
            ),
            if (onRefresh != null)
              IconButton(
                key: const Key('pane-refresh'),
                tooltip: 'Refresh (F5)',
                icon: const Icon(Icons.refresh, size: 18),
                onPressed: onRefresh,
              ),
          ],
          const SizedBox(width: 4),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  for (final (i, part) in crumbs.indexed) ...[
                    if (i > 0)
                      TextSpan(
                        text: '  ›  ',
                        style: TextStyle(color: c.faint),
                      ),
                    TextSpan(
                      text: part,
                      style: i == crumbs.length - 1
                          ? const TextStyle(fontWeight: FontWeight.w600)
                          : TextStyle(color: c.mute),
                    ),
                  ],
                ],
              ),
              style: t.bodyMedium,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          ...actions,
        ],
      ),
    );
  }
}

/// A row in a pane: optional checkbox, icon, name, details; folders open on a click.
class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.selected,
    this.onSelect,
    this.onOpen,
    this.onMenu,
    this.accent = false,
    this.cells,
  });
  final IconData icon;
  final String title;
  final Widget? subtitle;
  final Widget? trailing;
  final bool? selected;
  final ValueChanged<bool>? onSelect;
  final VoidCallback? onOpen;

  /// The row's menu at a position: right click, or a long press on phones.
  final void Function(Offset at)? onMenu;
  final bool accent;

  /// Detail columns: text and width.
  final List<(String, double)>? cells;

  @override
  Widget build(BuildContext context) {
    final c = context.ld;
    final sel = selected;
    final menu = onMenu;
    final row = Material(
      color: sel == true ? c.accentSoft : Colors.transparent,
      child: InkWell(
        onTap: onOpen ?? (sel == null ? null : () => onSelect?.call(!sel)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              SizedBox(
                width: 40,
                child: sel == null
                    ? null
                    : Checkbox(
                        value: sel,
                        onChanged: (v) => onSelect?.call(v == true),
                      ),
              ),
              Icon(icon, size: 20, color: accent ? c.accent : c.mute),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, overflow: TextOverflow.ellipsis),
                    ?subtitle,
                  ],
                ),
              ),
              if (trailing != null) ...[const SizedBox(width: 8), trailing!],
              for (final (text, width) in cells ?? const <(String, double)>[])
                SizedBox(
                  width: width,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: Text(
                      text,
                      style: Theme.of(context).textTheme.bodySmall,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              if (onOpen != null)
                Icon(Icons.chevron_right, size: 18, color: c.faint)
              else if (cells != null)
                const SizedBox(width: 18),
            ],
          ),
        ),
      ),
    );
    if (menu == null) return row;
    return GestureDetector(
      onSecondaryTapUp: (d) => menu(d.globalPosition),
      onLongPressStart: (d) => menu(d.globalPosition),
      child: row,
    );
  }
}

/// The detail columns of one file list as shown: which, how wide, and where the
/// choice is kept (`d-columns`: right-click the titles, drag their edges).
class _Columns {
  _Columns(
    this.shown,
    this.widths, {
    this.key,
    this.layout,
    this.deviceName = '',
  });

  /// Shown columns; *Name* is always there and takes the rest of the row.
  final List<FileColumn> shown;

  /// Their widths as drawn (a narrow pane squeezes them, the saved widths stay).
  final List<double> widths;

  /// Where the layout is saved; `null` on phones (fixed columns, no menu).
  final ColumnsKey? key;
  final ViewLayout? layout;
  final String deviceName;

  /// The title row; desktop keeps it with every column hidden, for the menu.
  bool get header => shown.isNotEmpty || key != null;

  static _Columns of(
    BuildContext context,
    ColumnsKey? key,
    double paneWidth,
    String deviceName,
  ) {
    if (key == null) {
      final shown = const ColumnPrefs().shown(paneWidth);
      return _Columns(shown, [for (final c in shown) c.width]);
    }
    final layout = AppScope.of(context).layout;
    final prefs = layout.columns(key);
    final shown = prefs.shown(paneWidth);
    var widths = [for (final c in shown) prefs.widthOf(c)];
    // Name keeps at least 140 px (row padding, checkbox and icon, chevron aside).
    final room = paneWidth - 16 - 70 - 18 - 140;
    final sum = widths.fold(0.0, (a, w) => a + w);
    if (sum > room && sum > 0) {
      final k = (room / sum).clamp(0.0, 1.0);
      widths = [for (final w in widths) w * k];
    }
    return _Columns(
      shown,
      widths,
      key: key,
      layout: layout,
      deviceName: deviceName,
    );
  }

  /// Drags the left edge of column [i] by [dx]: right makes it narrower.
  void resize(int i, double dx) {
    final key = this.key, layout = this.layout;
    if (key == null || layout == null) return;
    layout.setColumns(
      key,
      layout.columns(key).withWidth(shown[i], widths[i] - dx),
    );
  }

  void toggle(FileColumn c) {
    final key = this.key, layout = this.layout;
    if (key == null || layout == null) return;
    final on = shown.contains(c);
    layout.setColumns(
      key,
      layout.columns(key).withVisible([
        for (final x in shown)
          if (x != c) x,
        if (!on) c,
      ]),
    );
  }
}

/// The column titles above a file list. With [columns] (desktop) their edges drag to
/// change the widths and a right click opens the columns menu (`d-columns`).
class _HeaderRow extends StatelessWidget {
  const _HeaderRow(this.cols) : columns = null;

  /// Title and width of each detail column.
  final List<(String, double)> cols;
  final _Columns? columns;

  _HeaderRow.of(_Columns c)
    : cols = [for (final (i, col) in c.shown.indexed) (col.title, c.widths[i])],
      columns = c;

  Future<void> _menu(BuildContext context, Offset at) async {
    final cols = columns!;
    final key = cols.key!;
    final t = Theme.of(context).textTheme;
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        PopupMenuItem(
          enabled: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Columns',
                style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              Text(key.describe(cols.deviceName), style: t.bodySmall),
            ],
          ),
        ),
        const PopupMenuDivider(),
        const CheckedPopupMenuItem(
          enabled: false,
          checked: true,
          child: Text('Name'),
        ),
        for (final c in FileColumn.values)
          CheckedPopupMenuItem(
            key: Key('column-${c.name}'),
            value: c.name,
            checked: cols.shown.contains(c),
            child: Text(c.title),
          ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          key: Key('columns-reset'),
          value: 'reset',
          child: Text('Reset widths and columns'),
        ),
      ],
    );
    if (picked == null) return;
    if (picked == 'reset') {
      cols.layout?.resetColumns(key);
    } else {
      cols.toggle(FileColumn.values.byName(picked));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ld;
    final style = Theme.of(context).textTheme.labelSmall
        ?.copyWith(color: c.mute, fontWeight: FontWeight.w600);
    final cols = columns;
    final resizable = cols?.key != null;
    Widget grip(int i) => MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        key: Key('column-grip-${cols!.shown[i].name}'),
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => cols.resize(i, d.delta.dx),
        child: SizedBox(
          width: 12,
          height: 20,
          child: Center(child: Container(width: 1, height: 14, color: c.line)),
        ),
      ),
    );
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
      child: Row(
        children: [
          const SizedBox(width: 70),
          Expanded(child: Text('Name', style: style)),
          for (final (i, (title, width)) in this.cols.indexed)
            SizedBox(
              width: width,
              child: Row(
                children: [
                  if (resizable) grip(i) else const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      style: style,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(width: 18),
        ],
      ),
    );
    if (!resizable) return row;
    return GestureDetector(
      key: const Key('columns-header'),
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: (d) => _menu(context, d.globalPosition),
      child: row,
    );
  }
}

/// What kind of file a name is, for the Type column.
String _typeOf(String name, {required bool dir}) {
  if (dir) return 'Folder';
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return 'File';
  final ext = name.substring(dot + 1).toLowerCase();
  return switch (ext) {
    'jpg' || 'jpeg' => 'JPEG image',
    'png' => 'PNG image',
    'gif' => 'GIF image',
    'heic' => 'HEIC image',
    'webp' => 'WebP image',
    'mp4' => 'MP4 video',
    'mov' => 'MOV video',
    'mkv' => 'MKV video',
    'mp3' => 'MP3 audio',
    'wav' => 'WAV audio',
    'flac' => 'FLAC audio',
    'pdf' => 'PDF document',
    'txt' => 'Text',
    'md' => 'Markdown',
    'doc' || 'docx' => 'Word document',
    'xls' || 'xlsx' => 'Excel sheet',
    'zip' => 'ZIP archive',
    '7z' => '7z archive',
    'rar' => 'RAR archive',
    'exe' || 'msi' => 'Application',
    'apk' => 'Android package',
    _ => '${ext.toUpperCase()} file',
  };
}

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// "Today, 09:12", "Yesterday", "12 Mar", "3 Jan 2023".
String _formatDay(DateTime? d, {DateTime? now}) {
  if (d == null) return '—';
  final n = now ?? DateTime.now();
  final day = DateTime(d.year, d.month, d.day);
  final today = DateTime(n.year, n.month, n.day);
  String two(int x) => x.toString().padLeft(2, '0');
  if (day == today) return 'Today, ${two(d.hour)}:${two(d.minute)}';
  if (day == today.subtract(const Duration(days: 1))) return 'Yesterday';
  final short = '${d.day} ${_months[d.month - 1]}';
  return d.year == n.year ? short : '$short ${d.year}';
}

/// "4.1 MB · 12 Mar" under a name where there is no room for columns.
Widget _detailLine(
  BuildContext context, {
  required bool dir,
  required int size,
  required DateTime? modified,
}) => Text(
  [
    dir ? 'Folder' : formatBytes(size),
    if (modified != null) _formatDay(modified),
  ].join(' · '),
  style: Theme.of(context).textTheme.bodySmall,
);

/// The cells of one row for the columns shown.
List<(String, double)> _cellsFor(
  _Columns cols, {
  required String name,
  required bool dir,
  required int size,
  required DateTime? modified,
}) => [
  for (final (i, col) in cols.shown.indexed)
    (
      switch (col) {
        FileColumn.size => dir ? '—' : formatBytes(size),
        FileColumn.type => _typeOf(name, dir: dir),
        FileColumn.modified => _formatDay(modified),
      },
      cols.widths[i],
    ),
];

/// Makes [child] draggable to the other pane, carrying the selection (or just this
/// item if it isn't selected).
Widget _draggable({
  required bool enabled,
  required bool fromRemote,
  required String path,
  required Set<String> selected,
  required Widget child,
}) {
  if (!enabled) return child;
  final paths = selected.contains(path) ? selected.toList() : [path];
  return Draggable<PaneDrag>(
    data: PaneDrag(fromRemote: fromRemote, paths: paths),
    dragAnchorStrategy: pointerDragAnchorStrategy,
    feedback: Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Text(
          paths.length == 1 ? _lastName(paths.single) : '${paths.length} items',
        ),
      ),
    ),
    child: child,
  );
}

/// Accepts items dragged from the other pane.
class _PaneDropTarget extends StatelessWidget {
  const _PaneDropTarget({
    required this.acceptFromRemote,
    required this.enabled,
    required this.label,
    required this.onDrop,
    required this.child,
  });
  final bool acceptFromRemote;
  final bool enabled;
  final String label;
  final void Function(PaneDrag) onDrop;
  final Widget child;

  @override
  Widget build(BuildContext context) => DragTarget<PaneDrag>(
    onWillAcceptWithDetails: (d) =>
        enabled && d.data.fromRemote == acceptFromRemote,
    onAcceptWithDetails: (d) => onDrop(d.data),
    builder: (context, candidates, _) => Stack(
      children: [
        child,
        if (candidates.isNotEmpty)
          Positioned.fill(
            child: DropLayer(title: label, hint: ''),
          ),
      ],
    ),
  );
}

class _RemotePaneView extends StatelessWidget {
  const _RemotePaneView({
    required this.pane,
    required this.deviceName,
    required this.draggable,
    required this.onNewFolder,
    required this.onUpload,
    required this.onDropFiles,
    required this.onDrag,
    this.onRefresh,
    this.columns,
    this.compact = false,
  });
  final RemotePane pane;
  final String deviceName;
  final bool draggable;

  /// Desktop: *Refresh* in the head (both panes).
  final VoidCallback? onRefresh;

  /// Desktop: whose saved columns the file list uses; `null` on phones.
  final ColumnsKey? columns;

  /// The right tab on phones: a path bar with *Up* only.
  final bool compact;
  final VoidCallback onNewFolder;
  final VoidCallback onUpload;
  final void Function(List<String>) onDropFiles;
  final void Function(PaneDrag) onDrag;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final share = pane.loc.share;
    final crumbs = [
      deviceName,
      ?share?.name,
      ...pane.loc.path.split('/').where((x) => x.isNotEmpty),
    ];
    final where = share == null ? 'its Inbox' : crumbs.skip(1).join(' / ');
    final body = _body(context);
    final count = share == null
        ? '${pane.shares?.length ?? 0} shared folders'
        : '${pane.entries?.length ?? 0} items'
              // Phones show the selection in the command bar instead.
              '${pane.selected.isEmpty || compact ? '' : ' · ${pane.selected.length} selected · ${formatBytes(pane.selectedBytes)}'}';
    return FileDropZone(
      enabled: pane.canReceive,
      onDrop: (paths, _) => onDropFiles(paths),
      overlay: (context, _) =>
          DropLayer(title: 'Drop to send into $where', hint: 'On $deviceName'),
      child: _PaneDropTarget(
        acceptFromRemote: false,
        enabled: pane.canReceive,
        label: 'Send into $where',
        onDrop: onDrag,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Phones show the device above the list at its root (`files-root`).
            if (!compact || share != null)
              _PaneHead(
                crumbs: crumbs,
                onBack: pane.canBack ? pane.back : null,
                onForward: pane.canForward ? pane.forward : null,
                onUp: share == null ? null : pane.up,
                onHome: share == null ? null : pane.home,
                onRefresh: onRefresh,
                compact: compact,
                actions: [
                  if (share != null && share.perms.upload) ...[
                    IconButton(
                      key: const Key('remote-new-folder'),
                      tooltip: 'New folder',
                      icon: const Icon(Icons.create_new_folder_outlined),
                      onPressed: onNewFolder,
                    ),
                    IconButton(
                      tooltip: 'Upload files here',
                      icon: const Icon(Icons.upload_outlined),
                      onPressed: onUpload,
                    ),
                  ],
                ],
              ),
            if (share != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                child: Row(
                  children: [
                    Text('Your access: ', style: t.bodySmall),
                    Expanded(child: PermChips(share.perms)),
                  ],
                ),
              ),
            Divider(height: 1, color: c.line),
            Expanded(child: body),
            Divider(height: 1, color: c.line),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
              child: Text(count, style: t.bodySmall),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final share = pane.loc.share;
    if (pane.error != null) {
      return EmptyState(
        icon: Icons.error_outline,
        title: 'Can’t open this folder',
        body: pane.error!,
      );
    }
    if (share == null) {
      final shares = pane.shares;
      if (shares == null) {
        return const Center(child: CircularProgressIndicator());
      }
      // `d-remote` table: Name, Your access, Modified; a narrow pane puts the access
      // under the name.
      return LayoutBuilder(
        builder: (context, box) {
          final table = box.maxWidth >= 640;
          // Phones: name and access only (`files-root`).
          final narrow = compact || box.maxWidth < 400;
          String modified(RemoteShare sh) =>
              _formatDay(switch (pane.shareTimes[sh.id]) {
                final ms? => DateTime.fromMillisecondsSinceEpoch(ms),
                null => null,
              });
          Widget access(Widget chips) => table
              ? SizedBox(width: 300, child: chips)
              : const SizedBox.shrink();
          return ListView(
            children: [
              if (!narrow)
                _HeaderRow([
                  if (table) ('Your access', 300 - 12),
                  ('Modified', FileColumn.modified.width),
                ]),
              _Row(
                key: const Key('remote-inbox'),
                icon: Icons.move_to_inbox_outlined,
                accent: true,
                title: 'Inbox',
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Files you send land in its Downloads/LocalDrop',
                      style: t.bodySmall,
                    ),
                    if (!table)
                      const Padding(
                        padding: EdgeInsets.only(top: 4),
                        child: StateChip('Upload only'),
                      ),
                  ],
                ),
                trailing: table
                    ? access(
                        const Align(
                          alignment: Alignment.centerLeft,
                          child: StateChip('Upload only'),
                        ),
                      )
                    : null,
                cells: narrow ? null : [('—', FileColumn.modified.width)],
              ),
              for (final sh in shares)
                _Row(
                  key: Key('remote-share-${sh.name}'),
                  icon: Icons.folder_outlined,
                  accent: true,
                  title: sh.name,
                  subtitle: table
                      ? null
                      : Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: PermChips(sh.perms),
                        ),
                  trailing: table ? access(PermChips(sh.perms)) : null,
                  cells: narrow
                      ? null
                      : [(modified(sh), FileColumn.modified.width)],
                  onOpen: sh.perms.browse
                      ? () => pane.open(RemoteLoc(sh, ''))
                      : null,
                ),
              if (shares.isEmpty)
                EmptyState(
                  icon: Icons.folder_off_outlined,
                  title: 'It doesn’t share any folders with this PC',
                  body:
                      'You can still send files to its Inbox. To browse its files, add a '
                      'shared folder on it (Settings › Shared folders) for all members or '
                      'for this PC.',
                ),
            ],
          );
        },
      );
    }
    final entries = pane.entries;
    if (entries == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (entries.isEmpty) {
      return const EmptyState(
        icon: Icons.folder_open,
        title: 'This folder is empty',
        body: 'Nothing here yet.',
      );
    }
    final selectable =
        share.perms.download || share.perms.delete != DeleteMode.deny;
    return LayoutBuilder(
      builder: (context, box) => _remoteList(
        context,
        share,
        entries,
        selectable,
        _Columns.of(context, columns, box.maxWidth, deviceName),
      ),
    );
  }

  Widget _remoteList(
    BuildContext context,
    RemoteShare share,
    List<RemoteEntry> entries,
    bool selectable,
    _Columns cols,
  ) {
    final c = context.ld;
    return ListView(
      children: [
        if (cols.header) _HeaderRow.of(cols),
        for (final e in entries)
          _draggable(
            enabled: draggable && share.perms.download,
            fromRemote: true,
            path: e.path,
            selected: pane.selected,
            child: _Row(
              key: Key('entry-${e.name}'),
              icon: switch (e.kind) {
                EntryKind.dir => Icons.folder_outlined,
                EntryKind.symlink => Icons.link,
                EntryKind.file => Icons.description_outlined,
              },
              accent: e.kind == EntryKind.dir,
              title: e.name,
              subtitle: cols.shown.isEmpty
                  ? _detailLine(
                      context,
                      dir: e.kind == EntryKind.dir,
                      size: e.size,
                      modified: e.mtimeMs == 0
                          ? null
                          : DateTime.fromMillisecondsSinceEpoch(e.mtimeMs),
                    )
                  : null,
              selected: selectable ? pane.selected.contains(e.path) : null,
              onSelect: (on) => pane.toggle(e.path, on),
              cells: _cellsFor(
                cols,
                name: e.name,
                dir: e.kind == EntryKind.dir,
                size: e.size,
                modified: e.mtimeMs == 0
                    ? null
                    : DateTime.fromMillisecondsSinceEpoch(e.mtimeMs),
              ),
              onOpen: e.kind == EntryKind.dir
                  ? () => pane.open(RemoteLoc(share, e.path))
                  : null,
            ),
          ),
        if (pane.next != null)
          ListTile(
            title: Text('Show more', style: TextStyle(color: c.accent)),
            onTap: () => pane.load(more: true),
          ),
      ],
    );
  }
}

class _LocalPaneView extends StatelessWidget {
  const _LocalPaneView({
    required this.pane,
    required this.inbox,
    required this.onDrag,
    this.onRefresh,
    this.columns,
    this.phone = false,
  });
  final LocalPane pane;
  final String? inbox;
  final void Function(PaneDrag) onDrag;
  final VoidCallback? onRefresh;
  final ColumnsKey? columns;

  /// The left tab on phones (`files-local`): no dragging, *This phone*, *Storage*.
  final bool phone;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final dir = pane.loc.dir;
    final crumbs = [
      phone ? 'This phone' : 'This PC',
      if (pane.loc.sharesList) 'Shared folders',
      if (dir != null) _lastName(dir),
    ];
    final count = dir == null
        ? ''
        : '${pane.entries?.length ?? 0} items'
              '${pane.selected.isEmpty || phone ? '' : ' · ${pane.selected.length} selected · ${formatBytes(pane.selectedBytes)}'}';
    return _PaneDropTarget(
      acceptFromRemote: true,
      enabled: dir != null,
      label: dir == null ? '' : 'Download into ${_lastName(dir)}',
      onDrop: onDrag,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _PaneHead(
            crumbs: crumbs,
            onBack: pane.canBack ? pane.back : null,
            onForward: pane.canForward ? pane.forward : null,
            onUp: dir == null && !pane.loc.sharesList ? null : pane.up,
            onHome: dir == null && !pane.loc.sharesList ? null : pane.home,
            onRefresh: onRefresh,
            compact: phone,
          ),
          Divider(height: 1, color: c.line),
          Expanded(child: _body(context)),
          Divider(height: 1, color: c.line),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
            child: Text(
              dir == null
                  ? phone
                        ? 'This phone'
                        : '${_drives().length} drives · ${_places(inbox).length} places'
                  : count,
              style: t.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _section(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
    child: Text(
      title.toUpperCase(),
      style: Theme.of(context).textTheme.labelSmall
          ?.copyWith(color: context.ld.mute, letterSpacing: 0.6),
    ),
  );

  Widget _body(BuildContext context) {
    final t = Theme.of(context).textTheme;
    if (pane.error != null) {
      return EmptyState(
        icon: Icons.error_outline,
        title: 'Can’t open this folder',
        body: pane.error!,
      );
    }
    final dir = pane.loc.dir;
    final shares = pane.shares ?? const <OwnShare>[];
    if (pane.loc.sharesList) {
      return ListView(
        children: [
          for (final sh in shares)
            _Row(
              key: Key('local-share-${sh.name}'),
              icon: Icons.folder_shared_outlined,
              accent: true,
              title: sh.name,
              subtitle: Text(sh.root, style: t.bodySmall),
              onOpen: () => pane.open(LocalLoc(sh.root)),
            ),
          if (shares.isEmpty)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'You don’t share any folders yet.',
                style: t.bodySmall,
              ),
            ),
        ],
      );
    }
    if (dir == null) {
      return ListView(
        children: [
          _section(context, 'Shared with your group'),
          _Row(
            key: const Key('local-shared'),
            icon: Icons.folder_shared_outlined,
            accent: true,
            title: 'Shared folders',
            subtitle: Text(
              shares.isEmpty
                  ? 'None yet'
                  : '${shares.length} folder${shares.length == 1 ? '' : 's'} · '
                        '${shares.map((s) => s.name).join(', ')}',
              style: t.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
            onOpen: () => pane.open(const LocalLoc.shares()),
          ),
          _section(context, phone ? 'Storage' : 'Drives'),
          for (final (name, path) in _drives())
            _Row(
              key: Key('local-drive-$path'),
              icon: Icons.storage_outlined,
              title: name,
              subtitle: switch (pane.space[path]) {
                (final free, final total) when total > 0 => Padding(
                  padding: const EdgeInsets.only(top: 2, bottom: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${formatBytes(free)} free of ${formatBytes(total)}',
                        style: t.bodySmall,
                      ),
                      const SizedBox(height: 4),
                      SizedBox(
                        width: 220,
                        child: LinearProgressIndicator(
                          value: 1 - free / total,
                          minHeight: 4,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ],
                  ),
                ),
                _ => null,
              },
              onOpen: () => pane.open(LocalLoc(path)),
            ),
          _section(context, 'Places'),
          for (final (name, path) in _places(inbox))
            _Row(
              key: Key('local-place-$name'),
              icon: name == 'LocalDrop inbox'
                  ? Icons.move_to_inbox_outlined
                  : Icons.folder_outlined,
              title: name,
              onOpen: () => pane.open(LocalLoc(path)),
            ),
        ],
      );
    }
    final entries = pane.entries;
    if (entries == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (entries.isEmpty) {
      return const EmptyState(
        icon: Icons.folder_open,
        title: 'This folder is empty',
        body: 'Drag files here from the other device to download them.',
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final cols = _Columns.of(context, columns, box.maxWidth, 'This PC');
        return ListView(
          children: [
            if (cols.header) _HeaderRow.of(cols),
            for (final e in entries)
              _draggable(
                enabled: !phone,
                fromRemote: false,
                path: e.path,
                selected: pane.selected,
                child: _Row(
                  key: Key('local-entry-${e.name}'),
                  icon: e.isDir
                      ? Icons.folder_outlined
                      : Icons.description_outlined,
                  accent: e.isDir,
                  title: e.name,
                  subtitle: cols.shown.isEmpty
                      ? _detailLine(
                          context,
                          dir: e.isDir,
                          size: e.size,
                          modified: e.modified,
                        )
                      : null,
                  selected: pane.selected.contains(e.path),
                  onSelect: (on) {
                    // Desktop: a double click opens the file in its app.
                    if (!phone && !e.isDir && pane.secondTap(e.path)) {
                      pane.toggle(e.path, true);
                      openFileFor(context, e.path);
                    } else {
                      pane.toggle(e.path, on);
                    }
                  },
                  cells: _cellsFor(
                    cols,
                    name: e.name,
                    dir: e.isDir,
                    size: e.size,
                    modified: e.modified,
                  ),
                  onOpen: e.isDir ? () => pane.open(LocalLoc(e.path)) : null,
                  onMenu: e.isDir
                      ? null
                      : (at) => showFileMenu(context, at, e.path),
                ),
              ),
          ],
        );
      },
    );
  }
}

// -- phone --------------------------------------------------------------------------

/// Phone *Files* tab (`files-local`, `files-root`, `files-remote`, `files-offline`):
/// this phone and one device as two tabs, the two panes of the desktop browser. The
/// device is picked from a sheet (`devices`); its folders open in place.
class PhoneBrowser extends StatefulWidget {
  const PhoneBrowser({
    super.key,
    required this.device,
    required this.onDevice,
    required this.onTransfers,
  });

  /// The device on the right tab; `null` = the first one online.
  final String? device;
  final ValueChanged<String> onDevice;
  final VoidCallback onTransfers;

  @override
  State<PhoneBrowser> createState() => _PhoneBrowserState();
}

class _PhoneBrowserState extends State<PhoneBrowser>
    with _PaneActions<PhoneBrowser> {
  late LocalPane _localPane;
  RemotePane? _remotePane;
  String? _remoteFor;
  String? _inboxDir;
  String _id = '';

  /// 0: this phone (left), 1: the device (right).
  int _tab = 1;
  bool _started = false;

  @override
  String get _device => _id;
  @override
  RemotePane get _remote => _remotePane!;
  @override
  LocalPane get _local => _localPane;
  @override
  String? get _inbox => _inboxDir;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    final node = AppScope.of(context).node;
    _localPane = LocalPane(node)..load();
    node.inboxDir().then((d) {
      if (mounted) setState(() => _inboxDir = d);
    });
    _startWatching();
  }

  @override
  RemotePane? get _remoteNow => _remotePane;

  @override
  bool _shows(_Side side) => _tab == (side == _Side.local ? 0 : 1);

  /// Shows tab [i] (0: this phone, 1: the device); its pane may need reading.
  void _showTab(int i) {
    if (_tab == i) return;
    setState(() => _tab = i);
    _revisit();
  }

  @override
  void dispose() {
    _remotePane?.dispose();
    _localPane.dispose();
    super.dispose();
  }

  /// The right tab's pane follows the device and whether it is online.
  void _follow(String id, bool online) {
    final want = online ? id : null;
    if (_remoteFor == want) return;
    _remotePane?.dispose();
    _remotePane = want == null
        ? null
        : (RemotePane(AppScope.of(context).node, want)..load());
    _remoteFor = want;
  }

  Future<void> _pickDevice() async {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    Widget tile(BuildContext ctx, DeviceView d) => ListTile(
      key: Key('pick-${d.name}'),
      leading: DeviceAvatar(d),
      title: Text(d.name),
      subtitle: Text(
        d.presence == Presence.offline
            ? 'Last seen ${formatAgo(d.lastSeenUnix).toLowerCase()}'
            : 'Online',
        style: t.bodySmall,
      ),
      trailing: d.id == _id
          ? Icon(Icons.radio_button_checked, color: ctx.ld.accent)
          : d.queuedJobs > 0
          ? StateChip('${d.queuedJobs} queued')
          : null,
      onTap: () {
        Navigator.of(ctx).pop();
        widget.onDevice(d.id);
        _showTab(1);
      },
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: Text('Choose device', style: t.titleLarge)),
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('Close'),
                  ),
                ],
              ),
              if (s.onlineDevices.isNotEmpty) ...[
                const SectionLabel('Online'),
                for (final d in s.onlineDevices) tile(ctx, d),
              ],
              if (s.offlineDevices.isNotEmpty) ...[
                const SectionLabel('Known · offline'),
                for (final d in s.offlineDevices) tile(ctx, d),
              ],
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: ctx.ld.line),
                ),
                child: Text(
                  'To add a device, join the same group on it (name, password, '
                  'fingerprint ${s.group?.fingerprint}).',
                  style: t.bodySmall,
                ),
              ),
              TextButton(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  showConnectByAddress(context);
                },
                child: const Text('Connect by address…'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final first =
        s.onlineDevices.firstOrNull?.id ?? s.offlineDevices.firstOrNull?.id;
    final id = (widget.device != null && s.devices.containsKey(widget.device))
        ? widget.device!
        : first;
    if (id == null) {
      return DevicesScreen(
        onOpen: widget.onDevice,
        onTransfers: widget.onTransfers,
      );
    }
    final d = s.devices[id]!;
    final online = d.presence == Presence.online;
    _id = id;
    _follow(id, online);
    return ListenableBuilder(
      listenable: Listenable.merge([_localPane, ?_remotePane]),
      builder: (context, _) => _build(context, d, online),
    );
  }

  Widget _build(BuildContext context, DeviceView d, bool online) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    // [trailing] sits at the tab's right edge, outside the part that selects
    // the tab, so it keeps its place whatever the label's length.
    Widget tab(int i, Widget label, String sub, {Widget? trailing}) {
      final on = _tab == i;
      return Expanded(
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: on ? c.accent : Colors.transparent,
                width: 3,
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: InkWell(
                  key: Key(i == 0 ? 'tab-left' : 'tab-right'),
                  onTap: () => _showTab(i),
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8, left: 4, right: 4),
                    child: Column(
                      children: [
                        DefaultTextStyle.merge(
                          style: TextStyle(
                            fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                            color: on ? null : c.mute,
                          ),
                          child: label,
                        ),
                        Text(
                          sub,
                          style: t.labelSmall?.copyWith(color: c.mute),
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 6),
                      ],
                    ),
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
        ),
      );
    }

    final header = Container(
      color: c.surface,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
            // The pill needs more room than a phone's width leaves beside the title.
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: 'LocalDrop  ',
                        style: t.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      TextSpan(text: s.group?.name ?? '', style: t.bodySmall),
                    ],
                  ),
                ),
                DiscoveryPill(onOpen: () => openNetworksPage(context)),
              ],
            ),
          ),
          Row(
            children: [
              tab(0, const Text('This phone'), 'Left'),
              tab(
                1,
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    StatusDot(d.presence),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(d.name, overflow: TextOverflow.ellipsis),
                    ),
                  ],
                ),
                online
                    ? 'Right · online'
                    : 'Right · offline'
                          '${d.queuedJobs > 0 ? ' · ${d.queuedJobs} queued' : ''}',
                trailing: Padding(
                  padding: const EdgeInsets.fromLTRB(2, 4, 4, 4),
                  child: Tooltip(
                    message: 'Choose device',
                    child: Material(
                      color: c.accentSoft,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(
                          color: c.accent.withValues(alpha: 0.25),
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const Key('pick-device'),
                        onTap: _pickDevice,
                        child: SizedBox.square(
                          dimension: 40,
                          child: Icon(
                            Icons.unfold_more,
                            size: 22,
                            color: c.accent,
                            semanticLabel: 'Choose device',
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Divider(height: 1, color: c.line),
        ],
      ),
    );

    final Widget body;
    if (_tab == 0) {
      body = _LocalPaneView(
        pane: _localPane,
        inbox: _inboxDir,
        onDrag: (_) {},
        phone: true,
      );
    } else if (!s.discoveryOn) {
      body = ListView(
        padding: const EdgeInsets.all(16),
        children: const [DiscoveryOffCard(compact: true)],
      );
    } else if (!online) {
      body = DeviceScreen(d.id);
    } else {
      final n = _remote.shares?.length;
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_remote.loc.share == null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  DeviceAvatar(d, size: 36),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(d.name, style: t.titleSmall),
                        Text(
                          n == null
                              ? 'Online'
                              : 'Online · $n shared folder${n == 1 ? '' : 's'}',
                          style: t.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  SendButton(device: d.id, online: true),
                ],
              ),
            ),
          Expanded(
            child: _RemotePaneView(
              pane: _remote,
              deviceName: d.name,
              draggable: false,
              compact: true,
              onNewFolder: _newFolder,
              onUpload: _uploadPicked,
              onDropFiles: _send,
              onDrag: (_) {},
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        Expanded(child: body),
        _commands(context, d, online),
      ],
    );
  }

  /// The one file selected on *This phone* (`null`: none, several, or a folder).
  String? get _singleLocalFile {
    final sel = _localPane.selected;
    if (sel.length != 1) return null;
    final e = _localPane.entries
        ?.where((e) => e.path == sel.single)
        .firstOrNull;
    return e == null || e.isDir ? null : e.path;
  }

  /// `cmd_bar`: what the selection can do, else the transfer in flight.
  Widget _commands(BuildContext context, DeviceView d, bool online) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final left = _tab == 0;
    final remote = online ? _remotePane : null;
    final share = remote?.loc.share;
    final n = left ? _localPane.selected.length : remote?.selected.length ?? 0;
    if (n == 0) {
      // `disc-off` has the paused bar at the bottom instead.
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: AppScope.of(context).discoveryOn
            ? const TransferBar()
            : Padding(
                padding: const EdgeInsets.only(top: 8),
                child: PausedBar(onView: widget.onTransfers),
              ),
      );
    }
    final bytes = left ? _localPane.selectedBytes : remote!.selectedBytes;
    Widget cmd(String key, IconData icon, String label, VoidCallback? on) =>
        Expanded(
          child: InkWell(
            key: Key(key),
            onTap: on,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, color: on == null ? c.faint : c.accent),
                  const SizedBox(height: 4),
                  Text(
                    label,
                    style: t.labelSmall?.copyWith(
                      color: on == null ? c.faint : null,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
    final localDir = _localPane.loc.dir;
    return Container(
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(top: BorderSide(color: c.line)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '$n selected · ${formatBytes(bytes)}',
                    style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    left
                        ? _localPane.selected.clear()
                        : remote!.selected.clear();
                  }),
                  child: const Text('Clear'),
                ),
              ],
            ),
          ),
          Row(
            children: left
                ? [
                    if (_singleLocalFile case final f?)
                      cmd(
                        'open-local',
                        isApk(f) ? Icons.install_mobile : Icons.open_in_new,
                        isApk(f) ? 'Install' : 'Open',
                        () => openFileFor(context, f),
                      ),
                    cmd(
                      'copy-right',
                      Icons.arrow_forward,
                      'Copy → ${d.name}',
                      online && !(remote?.canReceive ?? true)
                          ? null
                          : () => online
                                ? _send(_localPane.selected.toList())
                                : AppScope.of(context)
                                      .send(d.id, _localPane.selected.toList())
                                      .then((_) {
                                        _localPane.selected.clear();
                                        setState(() {});
                                      }),
                    ),
                  ]
                : [
                    cmd(
                      'copy-left',
                      Icons.arrow_back,
                      'Copy ← left',
                      share != null && share.perms.download
                          ? () => _download(
                              remote!.selected.toList(),
                              localDir ?? _inboxDir ?? '',
                            )
                          : null,
                    ),
                    cmd(
                      'delete-remote',
                      Icons.delete_outline,
                      'Delete',
                      share != null && share.perms.delete != DeleteMode.deny
                          ? _delete
                          : null,
                    ),
                    cmd(
                      'rename-remote',
                      Icons.drive_file_rename_outline,
                      'Rename',
                      n == 1 &&
                              share != null &&
                              share.perms.upload &&
                              share.perms.delete != DeleteMode.deny
                          ? _rename
                          : null,
                    ),
                  ],
          ),
        ],
      ),
    );
  }
}

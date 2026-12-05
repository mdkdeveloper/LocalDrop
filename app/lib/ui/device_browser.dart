import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../node/node_client.dart';
import '../theme/theme.dart';
import 'device_screen.dart' show SendButton;
import 'drop.dart';
import 'folders_screen.dart' show PermChips;
import 'format.dart';
import 'remote_browser.dart' show RemoteSearchScreen;
import 'widgets.dart';

/// How an online device's folders are shown on desktop: only its folders
/// (`d-remote`), or this computer on the left and the device on the right (`d-split`).
enum BrowseMode { remote, split }

/// The mode last chosen; kept while the app runs, for every device.
final browseMode = ValueNotifier(BrowseMode.split);

/// Which pane the copy bar's *Delete* and the keyboard act on.
enum _Side { local, remote }

/// What is dragged from one pane to the other.
class PaneDrag {
  const PaneDrag({required this.fromRemote, required this.paths});
  final bool fromRemote;

  /// Local absolute paths, or paths inside the remote pane's share.
  final List<String> paths;
}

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
class RemotePane extends ChangeNotifier {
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

  bool get canBack => _back.isNotEmpty;
  bool get canForward => _forward.isNotEmpty;

  /// Upload target here: a share folder with *Upload*, or the device's inbox at the root.
  bool get canReceive => loc.share == null || loc.share!.perms.upload;

  Future<void> load({bool more = false}) async {
    final here = loc;
    try {
      if (here.share == null) {
        final list = await node.remoteShares(device);
        if (!identical(here, loc)) return;
        shares = list;
        entries = null;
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
class LocalPane extends ChangeNotifier {
  LocalPane(this.node);
  final NodeClient node;

  LocalLoc loc = const LocalLoc.root();
  final _back = <LocalLoc>[];
  final _forward = <LocalLoc>[];
  List<LocalEntry>? entries;
  List<OwnShare>? shares;
  String? error;
  final selected = <String>{};

  bool get canBack => _back.isNotEmpty;
  bool get canForward => _forward.isNotEmpty;

  Future<void> load() async {
    final here = loc;
    try {
      shares ??= await node.shares();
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

  /// Re-reads the folder (after a download finished into it, say).
  Future<void> refresh() => load();

  void toggle(String path, bool on) {
    on ? selected.add(path) : selected.remove(path);
    notifyListeners();
  }
}

/// Drives of this computer: letters on Windows, `/` elsewhere.
List<(String, String)> _drives() {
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

class _DeviceBrowserState extends State<DeviceBrowser> {
  late RemotePane _remote;
  late LocalPane _local;
  _Side _active = _Side.remote;
  String? _inbox;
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
  }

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
    _remote.dispose();
    _local.dispose();
    super.dispose();
  }

  String _err(Object e) => e is StateError ? e.message : '$e';

  /// Remote items into a local folder (`Download to This PC`).
  Future<void> _download(List<String> paths, String to) async {
    final s = AppScope.of(context);
    final share = _remote.loc.share;
    if (share == null || paths.isEmpty) return;
    try {
      await s.node.download(widget.device, share.id, paths, to);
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
      s.reportError("${s.nameOf(widget.device)} doesn't allow uploads here.");
      return;
    }
    if (share == null) {
      await s.send(widget.device, paths);
    } else {
      await s.sendToShare(widget.device, share.id, _remote.loc.path, paths);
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
        ? 'They go to the Trash on ${s.nameOf(widget.device)}.'
        : 'They are deleted permanently on ${s.nameOf(widget.device)}.';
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
        widget.device,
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
      await s.node.makeDir(widget.device, share.id, path);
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

  void _search() {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: 560,
          height: 520,
          child: RemoteSearchScreen(
            device: widget.device,
            onOpen: (share, folder) {
              _remote.open(RemoteLoc(share, folder));
              setState(() => _active = _Side.remote);
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: browseMode,
    builder: (context, mode, _) => ListenableBuilder(
      listenable: Listenable.merge([_remote, _local]),
      builder: (context, _) => _layout(context, mode),
    ),
  );

  Widget _layout(BuildContext context, BrowseMode mode) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final name = s.nameOf(widget.device);
    final split = mode == BrowseMode.split;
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
        IconButton(
          key: const Key('browse-search'),
          tooltip: 'Search $name',
          icon: const Icon(Icons.search),
          onPressed: _search,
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
            browseMode.value = v.first;
            if (v.first == BrowseMode.remote) _active = _Side.remote;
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
            child: split
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: _pane(
                          side: _Side.local,
                          child: _LocalPaneView(
                            pane: _local,
                            inbox: _inbox,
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
          split ? _copyBar(context, name) : _remoteBar(context),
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
          'Drag between panes to copy · Delete follows the folder’s setting',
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

  /// `d-remote` actions: download to a picked folder, delete.
  Widget _remoteBar(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final share = _remote.loc.share;
    final n = _remote.selected.length;
    return Row(
      children: [
        Expanded(
          child: Text(
            share == null
                ? 'Only folders this device shares with you are listed.'
                : '$n selected',
            style: t.bodySmall,
          ),
        ),
        if (share != null && share.perms.delete != DeleteMode.deny)
          OutlinedButton(
            key: const Key('delete-remote'),
            onPressed: n > 0 ? _delete : null,
            child: const Text('Delete'),
          ),
        const SizedBox(width: 8),
        if (share == null || share.perms.download)
          FilledButton(
            key: const Key('download'),
            onPressed: n > 0 ? _downloadPicked : null,
            child: const Text('Download'),
          ),
      ],
    );
  }
}

String _lastName(String path) {
  final parts = path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

// -- pane views ---------------------------------------------------------------------

/// Back, forward, up and the place, at the top of a pane.
class _PaneHead extends StatelessWidget {
  const _PaneHead({
    required this.crumbs,
    required this.onBack,
    required this.onForward,
    required this.onUp,
    this.actions = const [],
  });
  final List<String> crumbs;
  final VoidCallback? onBack;
  final VoidCallback? onForward;
  final VoidCallback? onUp;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 8, 6),
      child: Row(
        children: [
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
          IconButton(
            tooltip: 'Up',
            icon: const Icon(Icons.arrow_upward, size: 18),
            onPressed: onUp,
          ),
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
    this.accent = false,
  });
  final IconData icon;
  final String title;
  final Widget? subtitle;
  final Widget? trailing;
  final bool? selected;
  final ValueChanged<bool>? onSelect;
  final VoidCallback? onOpen;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final c = context.ld;
    final sel = selected;
    return Material(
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
              if (onOpen != null)
                Icon(Icons.chevron_right, size: 18, color: c.faint),
            ],
          ),
        ),
      ),
    );
  }
}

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
  });
  final RemotePane pane;
  final String deviceName;
  final bool draggable;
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
              '${pane.selected.isEmpty ? '' : ' · ${pane.selected.length} selected'}';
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
            _PaneHead(
              crumbs: crumbs,
              onBack: pane.canBack ? pane.back : null,
              onForward: pane.canForward ? pane.forward : null,
              onUp: share == null ? null : pane.up,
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
    final c = context.ld;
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
      return ListView(
        children: [
          _Row(
            key: const Key('remote-inbox'),
            icon: Icons.move_to_inbox_outlined,
            accent: true,
            title: 'Inbox',
            subtitle: Text(
              'Files you send land in its Downloads/LocalDrop',
              style: t.bodySmall,
            ),
            trailing: const StateChip('Upload only'),
          ),
          for (final sh in shares)
            _Row(
              key: Key('remote-share-${sh.name}'),
              icon: Icons.folder_outlined,
              accent: true,
              title: sh.name,
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 4),
                child: PermChips(sh.perms),
              ),
              onOpen: sh.perms.browse
                  ? () => pane.open(RemoteLoc(sh, ''))
                  : null,
            ),
          if (shares.isEmpty)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'It doesn’t share any folders with you. You can still send to its Inbox.',
                style: t.bodySmall,
              ),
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
        body: 'Nothing here yet.',
      );
    }
    final selectable =
        share.perms.download || share.perms.delete != DeleteMode.deny;
    return ListView(
      children: [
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
              selected: selectable ? pane.selected.contains(e.path) : null,
              onSelect: (on) => pane.toggle(e.path, on),
              trailing: e.kind == EntryKind.file
                  ? Text(formatBytes(e.size), style: t.bodySmall)
                  : null,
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
  });
  final LocalPane pane;
  final String? inbox;
  final void Function(PaneDrag) onDrag;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final dir = pane.loc.dir;
    final crumbs = [
      'This PC',
      if (pane.loc.sharesList) 'Shared folders',
      if (dir != null) _lastName(dir),
    ];
    final count = dir == null
        ? ''
        : '${pane.entries?.length ?? 0} items'
              '${pane.selected.isEmpty ? '' : ' · ${pane.selected.length} selected'}';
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
          ),
          Divider(height: 1, color: c.line),
          Expanded(child: _body(context)),
          Divider(height: 1, color: c.line),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
            child: Text(
              dir == null ? 'This computer' : count,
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
          _section(context, 'Drives'),
          for (final (name, path) in _drives())
            _Row(
              key: Key('local-drive-$path'),
              icon: Icons.storage_outlined,
              title: name,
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
    return ListView(
      children: [
        for (final e in entries)
          _draggable(
            enabled: true,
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
              selected: pane.selected.contains(e.path),
              onSelect: (on) => pane.toggle(e.path, on),
              trailing: e.isDir
                  ? null
                  : Text(formatBytes(e.size), style: t.bodySmall),
              onOpen: e.isDir ? () => pane.open(LocalLoc(e.path)) : null,
            ),
          ),
      ],
    );
  }
}

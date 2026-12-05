import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../state/app_state.dart';
import '../theme/theme.dart';
import 'send_ahead.dart' show QueueTarget, inboxTarget;
import 'widgets.dart';

/// Where a drop on [FileDropZone] goes: a target with a global rectangle, or the
/// zone's default.
class DropSpot {
  DropSpot(this.target) : key = GlobalKey();
  final QueueTarget target;
  final GlobalKey key;

  bool contains(Offset global) {
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return false;
    return (box.localToGlobal(Offset.zero) & box.size).contains(global);
  }
}

/// Files dragged from the system onto [child] (desktop). While something is dragged
/// over it, [overlay] is drawn on top; the drop calls [onDrop] with the paths and the
/// pointer's global position.
class FileDropZone extends StatefulWidget {
  const FileDropZone({
    super.key,
    required this.child,
    required this.onDrop,
    required this.overlay,
    this.enabled = true,
  });

  final Widget child;
  final void Function(List<String> paths, Offset global) onDrop;
  final Widget Function(BuildContext context, Offset? pointer) overlay;
  final bool enabled;

  @override
  State<FileDropZone> createState() => _FileDropZoneState();
}

class _FileDropZoneState extends State<FileDropZone> {
  bool _over = false;
  Offset? _pointer;

  @override
  Widget build(BuildContext context) => DropTarget(
    enable: widget.enabled,
    onDragEntered: (d) => setState(() {
      _over = true;
      _pointer = d.globalPosition;
    }),
    onDragUpdated: (d) => setState(() => _pointer = d.globalPosition),
    onDragExited: (_) => setState(() => _over = false),
    onDragDone: (d) {
      setState(() => _over = false);
      final paths = [for (final f in d.files) f.path];
      if (paths.isNotEmpty) widget.onDrop(paths, d.globalPosition);
    },
    child: Stack(
      children: [
        widget.child,
        if (_over) Positioned.fill(child: widget.overlay(context, _pointer)),
      ],
    ),
  );
}

/// The dimmed layer with a title and drop targets (`d-drop`).
class DropLayer extends StatelessWidget {
  const DropLayer({
    super.key,
    required this.title,
    required this.hint,
    this.spots = const [],
    this.pointer,
  });

  final String title;
  final String hint;
  final List<(DropSpot, String, bool)> spots;
  final Offset? pointer;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return ColoredBox(
      color: Colors.black.withValues(alpha: 0.6),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                textAlign: TextAlign.center,
                style: t.headlineSmall?.copyWith(color: Colors.white),
              ),
              const SizedBox(height: 16),
              for (final (spot, sub, ok) in spots)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Container(
                    key: spot.key,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: pointer != null && spot.contains(pointer!)
                            ? c.accent
                            : c.line,
                        width: 2,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          spot.target.share == null
                              ? Icons.inbox_outlined
                              : Icons.folder_shared_outlined,
                          color: ok ? c.accent : c.faint,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(spot.target.shareName, style: t.titleSmall),
                              Text(sub, style: t.bodySmall),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 6),
              Text(
                hint,
                textAlign: TextAlign.center,
                style: t.bodyMedium?.copyWith(color: Colors.white70),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Drop onto a device page: its Inbox, or a shared folder that takes uploads (the
/// live list when online, the one from the last connection when offline).
class DeviceDropZone extends StatefulWidget {
  const DeviceDropZone({
    super.key,
    required this.device,
    required this.child,
    this.fallback = inboxTarget,
  });

  final String device;
  final Widget child;

  /// Where a drop outside the targets goes (the queue target on an offline page).
  final QueueTarget fallback;

  @override
  State<DeviceDropZone> createState() => _DeviceDropZoneState();
}

class _DeviceDropZoneState extends State<DeviceDropZone> {
  final _inbox = DropSpot(inboxTarget);
  List<DropSpot> _shares = const [];
  String? _loadedFor;

  Future<void> _loadShares() async {
    if (_loadedFor == widget.device) return;
    _loadedFor = widget.device;
    final s = AppScope.of(context);
    final online = s.devices[widget.device]?.presence == Presence.online;
    List<RemoteShare> list;
    try {
      list = online
          ? await s.node.remoteShares(widget.device)
          : await s.cachedShares(widget.device);
    } catch (_) {
      list = const [];
    }
    if (!mounted) return;
    setState(() {
      _shares = [
        for (final r in list.where((r) => r.perms.upload))
          DropSpot((share: r.id, shareName: r.name, path: '')),
      ];
    });
  }

  @override
  void didUpdateWidget(DeviceDropZone old) {
    super.didUpdateWidget(old);
    if (old.device != widget.device) _shares = const [];
  }

  Future<void> _drop(List<String> paths, Offset global) async {
    final s = AppScope.of(context);
    final spot = [_inbox, ..._shares].where((x) => x.contains(global));
    final target = spot.isEmpty ? widget.fallback : spot.first.target;
    await sendTo(s, widget.device, target, paths);
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final name = s.nameOf(widget.device);
    final online = s.devices[widget.device]?.presence == Presence.online;
    return FileDropZone(
      onDrop: _drop,
      overlay: (context, pointer) {
        _loadShares();
        return DropLayer(
          title: online ? 'Drop to send to $name' : 'Drop to queue for $name',
          hint:
              'Drop on the window: ${widget.fallback.shareName} · on a folder: into that folder',
          pointer: pointer,
          spots: [
            (
              _inbox,
              online ? 'Its receive folder' : 'Sent when it is back',
              true,
            ),
            for (final x in _shares) (x, 'You can upload here', true),
          ],
        );
      },
      child: widget.child,
    );
  }
}

/// Sends to the inbox or uploads into a share; errors go to the snackbar.
Future<void> sendTo(
  AppState s,
  String device,
  QueueTarget target,
  List<String> paths,
) {
  final share = target.share;
  return share == null
      ? s.send(device, paths)
      : s.sendToShare(device, share, target.path, paths);
}

/// Tray › *Send files…* (`d-send`): pick files, then the device.
Future<void> sendFilesAnywhere(BuildContext context) async {
  final s = AppScope.of(context);
  final List<String> paths;
  try {
    paths = [
      for (final f in await openFiles(confirmButtonText: 'Next')) f.path,
    ];
  } on UnimplementedError {
    s.reportError("This platform can't pick files here.");
    return;
  }
  if (paths.isEmpty || !context.mounted) return;
  final device = await pickDevice(
    context,
    title: paths.length == 1
        ? 'Send 1 item to…'
        : 'Send ${paths.length} items to…',
  );
  if (device == null) return;
  await s.send(device, paths);
}

/// Lists the devices, online first; offline ones get the files when they are back.
Future<String?> pickDevice(BuildContext context, {required String title}) {
  final s = AppScope.of(context);
  final devices = [...s.onlineDevices, ...s.offlineDevices];
  return showDialog<String>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text(title),
      children: [
        if (devices.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'No devices yet. Join the group on another device first.',
            ),
          ),
        for (final d in devices)
          SimpleDialogOption(
            key: Key('pick-${d.id}'),
            onPressed: () => Navigator.of(ctx).pop(d.id),
            child: Row(
              children: [
                DeviceAvatar(d, size: 32),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(d.name),
                      Text(
                        d.presence == Presence.online
                            ? 'Online'
                            : 'Offline · gets them when it is back',
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    ),
  );
}

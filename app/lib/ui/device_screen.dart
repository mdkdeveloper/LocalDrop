import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../state/app_state.dart' show AppState;
import '../platform/android.dart'
    show
        androidIntegrations,
        importAndroidFiles,
        pickAndroidFiles,
        pickAndroidFolder;
import '../theme/theme.dart';
import 'device_browser.dart';
import 'dialogs.dart' show isWide;
import 'drop.dart';
import 'format.dart';
import 'remote_browser.dart';
import 'send_ahead.dart';
import 'transfers_screen.dart' show TransferBar;
import 'widgets.dart';

/// One device: on desktop while it is online, [DeviceBrowser] (`d-remote`, `d-split`);
/// otherwise what's queued for it and its shared folders (`files-root`, `d-offline`,
/// `files-offline`).
class DeviceScreen extends StatefulWidget {
  const DeviceScreen(this.id, {super.key});
  final String id;

  @override
  State<DeviceScreen> createState() => _DeviceScreenState();
}

class _DeviceScreenState extends State<DeviceScreen> {
  /// Where files queued from here go while the device is offline.
  QueueTarget target = inboxTarget;

  @override
  void didUpdateWidget(DeviceScreen old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id) target = inboxTarget;
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.id;
    final s = AppScope.of(context);
    final d = s.devices[id];
    if (d == null) return const SizedBox.shrink();
    final queued = s
        .activeJobs(Direction.outgoing)
        .where((j) => j.peer == id)
        .toList();
    final online = d.presence == Presence.online;
    // Desktop: its folders open in place, next to this computer's (`d-split`).
    if (online && isWide(context)) return DeviceBrowser(id);

    return DeviceDropZone(
      device: id,
      fallback: online ? inboxTarget : target,
      child: isWide(context)
          ? Column(
              children: [
                Expanded(child: _body(context, d, queued, online)),
                const Padding(
                  padding: EdgeInsets.fromLTRB(24, 0, 24, 16),
                  child: TransferBar(),
                ),
              ],
            )
          : _body(context, d, queued, online),
    );
  }

  Widget _body(
    BuildContext context,
    DeviceView d,
    List<JobView> queued,
    bool online,
  ) {
    final id = widget.id;
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
      children: [
        Row(
          children: [
            if (isWide(context)) ...[
              const SidebarToggle(),
              const SizedBox(width: 8),
            ],
            DeviceAvatar(d, size: 48),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(d.name, style: t.headlineSmall),
                  Text(
                    online
                        ? 'Online'
                        : 'Offline · last seen ${formatAgo(d.lastSeenUnix).toLowerCase()}',
                    style: t.bodySmall?.copyWith(fontSize: 13),
                  ),
                ],
              ),
            ),
            SendButton(
              device: id,
              online: online,
              target: online ? inboxTarget : target,
            ),
          ],
        ),
        if (!online) ...[
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.accentSoft,
              borderRadius: BorderRadius.circular(LdSize.cardRadius),
            ),
            child: Row(
              children: [
                Icon(Icons.schedule, color: c.accent),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "${d.name} is offline, so its folders aren't available.",
                        style: t.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Files you queue here are sent automatically when ${d.name} and this '
                        'device are on the same network. Destination: Inbox, or a shared '
                        'folder you could upload to last time.',
                        style: t.bodyMedium,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          SectionLabel('Waiting to send · ${queued.length}'),
          OfflineQueue(device: id, jobs: queued),
          const SizedBox(height: 12),
          // `d-offline` drop zone: the whole page takes drops, this says where they go.
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.faint, width: 1.5),
            ),
            child: Column(
              children: [
                Icon(Icons.file_download_outlined, size: 32, color: c.mute),
                const SizedBox(height: 8),
                Text(
                  isWide(context)
                      ? 'Drop files or folders to queue them for ${d.name}'
                      : 'Queue files or folders for ${d.name}',
                  style: t.titleSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 10),
                QueueTargetPicker(
                  device: id,
                  value: target,
                  onChanged: (v) => setState(() => target = v),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.info_outline, size: 18, color: c.mute),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Keep LocalDrop open (or allow background activity) so the queue can '
                  'start when ${d.name} appears.',
                  style: t.bodySmall,
                ),
              ),
            ],
          ),
        ] else ...[
          const SectionLabel('Queued for this device'),
          if (queued.isEmpty)
            Text('Nothing queued.', style: t.bodySmall)
          else
            GroupCard(children: [for (final j in queued) JobTile(j)]),
          const SectionLabel('Shared folders'),
          RemoteSharesSection(id),
        ],
      ],
    );
  }
}

/// *Send files…* / *Send folder…* (`send` / `d-send`): picks with the system dialog and
/// sends to the device's inbox, or queues for it while it is offline.
class SendButton extends StatelessWidget {
  const SendButton({
    super.key,
    required this.device,
    required this.online,
    this.target = inboxTarget,
  });
  final String device;
  final bool online;

  /// Inbox, or a share of the device (queued uploads while it is offline).
  final QueueTarget target;

  /// On mobile, queued files are copied into the app cache first: show the size and
  /// ask (`docs/deferred-send.md#copies-on-mobile`).
  Future<bool> _confirmCopy(
    BuildContext context, {
    List<String>? paths,
    (int, int)? measured,
  }) async {
    final s = AppScope.of(context);
    if (online || !await s.node.copiesToOutbox()) return true;
    final (files, bytes) = measured ?? await s.node.measureSources(paths!);
    if (!context.mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Copy ${formatBytes(bytes)} to send later?'),
        content: Text(
          '$files ${files == 1 ? 'file is' : 'files are'} copied into LocalDrop until '
          '${s.nameOf(device)} is back, then deleted. Make sure there is room for them.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Copy and queue'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _pick(BuildContext context, {required bool folder}) async {
    final s = AppScope.of(context);
    if (androidIntegrations) return _pickOnAndroid(context, folder: folder);
    final List<String> paths;
    try {
      if (folder) {
        final dir = await getDirectoryPath(confirmButtonText: 'Send');
        paths = [?dir];
      } else {
        final files = await openFiles(confirmButtonText: 'Send');
        paths = [for (final f in files) f.path];
      }
    } on UnimplementedError {
      s.reportError(
        "This platform can't pick ${folder ? 'folders' : 'files'} here.",
      );
      return;
    }
    if (paths.isEmpty || !context.mounted) return;
    if (!await _confirmCopy(context, paths: paths)) return;
    await _send(s, paths);
  }

  /// Android: the system picker, the size prompt from what it reports, then one
  /// streamed copy into the outbox (a folder is copied with its subfolders).
  Future<void> _pickOnAndroid(
    BuildContext context, {
    required bool folder,
  }) async {
    final s = AppScope.of(context);
    final List<PickedFile> picked;
    try {
      picked = folder ? [?await pickAndroidFolder()] : await pickAndroidFiles();
    } on PlatformException catch (e) {
      s.reportError("Couldn't open the picker: ${e.message}");
      return;
    }
    if (picked.isEmpty || !context.mounted) return;
    final files = picked.fold(0, (a, f) => a + f.count);
    final bytes = picked.fold(0, (a, f) => a + (f.size ?? 0));
    if (!await _confirmCopy(context, measured: (files, bytes))) return;
    final List<String> paths;
    try {
      paths = await importAndroidFiles(picked);
    } on PlatformException catch (e) {
      s.reportError("Couldn't read the files: ${e.message}");
      return;
    }
    await _send(s, paths);
  }

  Future<void> _send(AppState s, List<String> paths) async {
    final share = target.share;
    if (share == null) {
      await s.send(device, paths);
    } else {
      await s.sendToShare(device, share, target.path, paths);
    }
  }

  @override
  Widget build(BuildContext context) {
    final verb = online ? 'Send' : 'Queue';
    return MenuAnchor(
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.description_outlined),
          onPressed: () => _pick(context, folder: false),
          child: Text('$verb files…'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.folder_outlined),
          onPressed: () => _pick(context, folder: true),
          child: Text('$verb a folder…'),
        ),
      ],
      builder: (context, controller, _) => FilledButton.icon(
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
        icon: const Icon(Icons.upload_file),
        label: Text('$verb…'),
      ),
    );
  }
}

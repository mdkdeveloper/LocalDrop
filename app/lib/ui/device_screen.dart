import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'format.dart';
import 'widgets.dart';

/// One device: what's queued for it and (from M4) its shared folders
/// (wireframes `d-remote`, `d-offline`, `files-offline`).
class DeviceScreen extends StatelessWidget {
  const DeviceScreen(this.id, {super.key});
  final String id;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final d = s.devices[id];
    if (d == null) return const SizedBox.shrink();
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final queued = s
        .activeJobs(Direction.outgoing)
        .where((j) => j.peer == id)
        .toList();
    final online = d.presence == Presence.online;

    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
      children: [
        Row(
          children: [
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
            SendButton(device: id, online: online),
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
                  child: Text(
                    'Files you send now wait here and go out automatically when ${d.name} is back '
                    'on a trusted network with LocalDrop running.',
                    style: t.bodyMedium,
                  ),
                ),
              ],
            ),
          ),
        ],
        const SectionLabel('Queued for this device'),
        if (queued.isEmpty)
          Text('Nothing queued.', style: t.bodySmall)
        else
          GroupCard(children: [for (final j in queued) JobTile(j)]),
        const SectionLabel('Shared folders'),
        Card(
          child: ListTile(
            leading: Icon(Icons.inbox_outlined, color: c.accent),
            title: const Text('Inbox'),
            subtitle: Text(
              'Browsing shared folders comes with M4.',
              style: t.bodySmall,
            ),
          ),
        ),
      ],
    );
  }
}

/// *Send files…* / *Send folder…* (`send` / `d-send`): picks with the system dialog and
/// sends to the device's inbox, or queues for it while it is offline.
class SendButton extends StatelessWidget {
  const SendButton({super.key, required this.device, required this.online});
  final String device;
  final bool online;

  Future<void> _pick(BuildContext context, {required bool folder}) async {
    final s = AppScope.of(context);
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
    if (paths.isEmpty) return;
    await s.send(device, paths);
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

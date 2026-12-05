import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../platform/android.dart';
import '../platform/permissions.dart';
import '../theme/theme.dart';

/// What a folder picked on Android is for.
enum FolderUse {
  /// A shared folder: anywhere; read-only outside `Download/` and `Documents/`.
  share,

  /// Files are written there (receive folders, downloads): `Download/`, `Documents/`
  /// or a LocalDrop folder.
  write,
}

/// A folder chosen on Android; [created] for a new LocalDrop folder.
typedef AndroidFolder = ({String path, bool created});

/// Android's folder choice (docs/platforms.md#android): a new LocalDrop folder, where
/// LocalDrop may do anything, or an existing folder from the system picker, used by
/// path. `null` if cancelled or refused (the reason goes to [AppState.reportError]).
Future<AndroidFolder?> chooseAndroidFolder(
  BuildContext context, {
  required FolderUse use,
}) async {
  final choice = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            key: const Key('folder-new'),
            leading: const Icon(Icons.create_new_folder_outlined),
            title: const Text('New LocalDrop folder…'),
            subtitle: const Text(
              'In Documents on this phone or the SD card. Other devices can add, '
              'change and delete files there.',
            ),
            onTap: () => Navigator.of(ctx).pop(true),
          ),
          ListTile(
            key: const Key('folder-existing'),
            leading: const Icon(Icons.folder_open_outlined),
            title: const Text('A folder on this phone…'),
            subtitle: Text(
              use == FolderUse.share
                  ? 'Camera, Pictures, Music… are shared read-only, photos, videos '
                        'and music only. Folders in Download or Documents can be '
                        'written to.'
                  : 'A folder in Download or Documents.',
            ),
            onTap: () => Navigator.of(ctx).pop(false),
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return null;
  if (choice) {
    final path = await _newFolder(context);
    return path == null ? null : (path: path, created: true);
  }
  final path = await _existing(context, use);
  return path == null ? null : (path: path, created: false);
}

Future<String?> _existing(BuildContext context, FolderUse use) async {
  final s = AppScope.of(context);
  final String? path;
  try {
    path = await pickAndroidPath();
  } on PlatformException catch (e) {
    s.reportError(e.message ?? "That folder can't be used.");
    return null;
  }
  if (path == null) return null;
  if (androidWritable(path)) return path;
  if (use == FolderUse.write) {
    s.reportError(
      'LocalDrop can save files only in Download, Documents or a LocalDrop folder.',
    );
    return null;
  }
  // A system folder: other apps' photos, videos and music need the permission.
  if (!await permissions.granted(PermKind.media)) {
    await permissions.request(PermKind.media);
  }
  return path;
}

Future<String?> _newFolder(BuildContext context) async {
  final s = AppScope.of(context);
  final volumes = await androidVolumes();
  if (!context.mounted) return null;
  if (volumes.isEmpty) {
    s.reportError('No storage is available.');
    return null;
  }
  final path = await showDialog<String>(
    context: context,
    builder: (_) => _NewFolderDialog(volumes),
  );
  if (path == null) return null;
  try {
    await Directory(path).create(recursive: true);
    return path;
  } on FileSystemException catch (e) {
    s.reportError("Couldn't create $path: ${e.osError?.message ?? e.message}");
    return null;
  }
}

class _NewFolderDialog extends StatefulWidget {
  const _NewFolderDialog(this.volumes);
  final List<AndroidVolume> volumes;

  @override
  State<_NewFolderDialog> createState() => _NewFolderDialogState();
}

class _NewFolderDialogState extends State<_NewFolderDialog> {
  final _name = TextEditingController();
  late var _volume = widget.volumes.first;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// One folder name: no separators, not `.` or `..`.
  String? get _valid {
    final n = _name.text.trim();
    if (n.isEmpty || n == '.' || n == '..' || n.contains('/')) return null;
    return n;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final name = _valid;
    return AlertDialog(
      title: const Text('New LocalDrop folder'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('folder-name'),
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Name',
              hintText: 'apk',
            ),
            onChanged: (_) => setState(() {}),
          ),
          if (widget.volumes.length > 1) ...[
            const SizedBox(height: 12),
            RadioGroup<AndroidVolume>(
              groupValue: _volume,
              onChanged: (v) => setState(() => _volume = v ?? _volume),
              child: Column(
                children: [
                  for (final v in widget.volumes)
                    RadioListTile<AndroidVolume>(
                      contentPadding: EdgeInsets.zero,
                      value: v,
                      title: Text(v.label),
                      secondary: Icon(
                        v.removable ? Icons.sd_card_outlined : Icons.smartphone,
                      ),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            'Documents/${name ?? '…'} on ${_volume.label}. Android doesn\'t let apps '
            'create folders at the top of the storage.',
            style: t.bodySmall?.copyWith(color: context.ld.mute),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('folder-create'),
          onPressed: name == null
              ? null
              : () =>
                    Navigator.of(context)
                        .pop('${_volume.path}/Documents/$name'),
          child: const Text('Create'),
        ),
      ],
    );
  }
}

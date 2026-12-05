import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'format.dart';
import 'widgets.dart';

/// Opens the backup browser (`backups` / `d-backups`).
Future<void> openBackups(BuildContext context) =>
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const BackupsScreen()));

String _when(int unix) {
  final d = DateTime.fromMillisecondsSinceEpoch(unix * 1000);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

/// Old versions kept by *Replace, keep a backup*, and the app trash: per shared folder,
/// newest first. Restore a set or single files (the current versions go to the Trash),
/// delete a set, or clear all. Local only: other devices can't see them.
class BackupsScreen extends StatefulWidget {
  const BackupsScreen({super.key, this.embedded = false});

  /// Desktop: a tab of Settings (`d-backups`) instead of its own page.
  final bool embedded;

  @override
  State<BackupsScreen> createState() => _BackupsScreenState();
}

class _BackupsScreenState extends State<BackupsScreen> {
  List<BackupSet>? _sets;
  String? _share;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_sets == null) _load();
  }

  Future<void> _load() async {
    final sets = await AppScope.of(context).node.backups();
    if (mounted) setState(() => _sets = sets);
  }

  Future<void> _clear() async {
    final s = AppScope.of(context);
    final sets = (_sets ?? []).where(
      (b) => !b.trash && (_share == null || b.shareId == _share),
    );
    final bytes = sets.fold<int>(0, (a, b) => a + b.bytes);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete all backups?'),
        content: Text(
          '${sets.length} set${sets.length == 1 ? '' : 's'} · ${formatBytes(bytes)}. They are '
          'deleted permanently, not moved to the Trash. Current files in your shared folders '
          'aren’t touched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: ctx.ld.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Delete ${formatBytes(bytes)}'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await s.node.clearBackups(share: _share);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final all = _sets;
    final shares = {
      for (final b in all ?? <BackupSet>[]) b.shareId: b.shareName,
    };
    final shown = [
      for (final b in all ?? <BackupSet>[])
        if (_share == null || b.shareId == _share) b,
    ];
    final total = shown.fold<int>(0, (a, b) => a + b.bytes);
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.embedded ? 'Backups of replaced files' : 'Backups',
          style: widget.embedded ? t.titleLarge : null,
        ),
        Text(
          '${shown.length} set${shown.length == 1 ? '' : 's'} · ${formatBytes(total)} · on this device only',
          style: t.bodySmall,
        ),
      ],
    );
    final actions = [
      if (shown.any((b) => !b.trash))
        TextButton(onPressed: _clear, child: const Text('Clear all backups')),
      const SizedBox(width: 8),
    ];
    final Widget body = all == null
        ? const Center(child: CircularProgressIndicator())
        : all.isEmpty
        ? const EmptyState(
            icon: Icons.history,
            title: 'No backups',
            body:
                'When an upload replaces files with “Replace, keep a backup”, the old '
                'versions are kept here until you clear them.',
          )
        : ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              if (shares.length > 1)
                Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      label: const Text('All'),
                      selected: _share == null,
                      onSelected: (_) => setState(() => _share = null),
                    ),
                    for (final MapEntry(key: id, value: name) in shares.entries)
                      ChoiceChip(
                        label: Text(name),
                        selected: _share == id,
                        onSelected: (_) => setState(() => _share = id),
                      ),
                  ],
                ),
              const SizedBox(height: 8),
              GroupCard(
                children: [
                  for (final b in shown) _SetTile(b, onChanged: _load),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Restoring puts the old version back; the current file goes to the Trash. '
                'Stored in <folder>/.localdrop/backups.',
                style: t.bodySmall,
              ),
            ],
          );
    if (widget.embedded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Row(
              children: [
                Expanded(child: title),
                ...actions,
              ],
            ),
          ),
          Expanded(child: body),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: title, actions: actions),
      body: body,
    );
  }
}

class _SetTile extends StatefulWidget {
  const _SetTile(this.set, {required this.onChanged});
  final BackupSet set;
  final Future<void> Function() onChanged;

  @override
  State<_SetTile> createState() => _SetTileState();
}

class _SetTileState extends State<_SetTile> {
  List<(String, int)>? _files;

  Future<void> _open() async {
    final f = await AppScope.of(context).node.backupFiles(widget.set);
    if (mounted) setState(() => _files = f);
  }

  Future<void> _restore({List<String> only = const []}) async {
    final s = AppScope.of(context);
    final b = widget.set;
    final n = only.isEmpty ? b.files : only.length;
    var keep = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text('Restore $n file${n == 1 ? '' : 's'} to ${b.shareName}?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${b.trash ? 'Deleted' : 'Backup set from'} ${_when(b.createdUnix)}'
                '${b.from == null ? '' : ' (replaced by ${b.from})'}',
              ),
              const SizedBox(height: 12),
              const Text(
                'The current versions go to the Trash, so restoring can be undone too. Files '
                'that were deleted since come back as they were.',
              ),
              if (!b.trash)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: keep,
                  onChanged: (v) => set(() => keep = v ?? keep),
                  title: const Text('Keep this backup set'),
                  subtitle: const Text(
                    'Otherwise it’s removed after restoring',
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('Restore $n file${n == 1 ? '' : 's'}'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    try {
      final (files, errors) = await s.node.restoreBackup(
        b,
        only: only,
        keepSet: b.trash ? false : keep,
      );
      if (errors.isNotEmpty) s.reportError('$files restored; ${errors.first}');
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
    await widget.onChanged();
  }

  Future<void> _delete() async {
    final s = AppScope.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this set?'),
        content: Text(
          '${widget.set.files} file(s) · ${formatBytes(widget.set.bytes)}, permanently.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: ctx.ld.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await s.node.deleteBackup(widget.set);
    await widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.set;
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return ExpansionTile(
      key: Key('set-${b.name}'),
      onExpansionChanged: (open) {
        if (open && _files == null) _open();
      },
      leading: Icon(
        b.trash ? Icons.delete_outline : Icons.history,
        color: c.mute,
      ),
      title: Text(
        '${_when(b.createdUnix)} · ${b.shareName}',
        style: t.titleMedium,
      ),
      subtitle: Text(
        [
          if (b.trash)
            'Deleted (app trash)'
          else if (b.from != null)
            'Replaced by ${b.from}',
          '${b.files} file${b.files == 1 ? '' : 's'}',
          formatBytes(b.bytes),
        ].join(' · '),
        style: t.bodySmall,
      ),
      children: [
        if (_files == null)
          const Padding(
            padding: EdgeInsets.all(12),
            child: LinearProgressIndicator(),
          )
        else
          for (final (path, size) in _files!.take(50))
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.only(left: 56, right: 16),
              title: Text(path, overflow: TextOverflow.ellipsis),
              subtitle: Text(formatBytes(size), style: t.bodySmall),
              trailing: TextButton(
                onPressed: () => _restore(only: [path]),
                child: const Text('Restore'),
              ),
            ),
        if ((_files?.length ?? 0) > 50)
          Padding(
            padding: const EdgeInsets.only(left: 56, bottom: 8),
            child: Text(
              '+ ${_files!.length - 50} more files',
              style: t.bodySmall,
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              OutlinedButton(
                onPressed: _delete,
                child: const Text('Delete set'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _restore,
                child: const Text('Restore set'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

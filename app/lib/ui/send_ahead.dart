import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'dialogs.dart';
import 'format.dart';
import 'widgets.dart';

/// Where queued files go on a device: its inbox, or one of its shares this device
/// could upload to at the last connection (`share` null = the inbox).
typedef QueueTarget = ({String? share, String shareName, String path});

const QueueTarget inboxTarget = (share: null, shareName: 'Inbox', path: '');

/// Shares of [device] that took uploads at its last connection.
Future<List<RemoteShare>> uploadableShares(
  BuildContext context,
  String device,
) async {
  final all = await AppScope.of(context).cachedShares(device);
  return all.where((s) => s.perms.upload).toList();
}

/// *Change destination* of a waiting job (`files-offline` / `d-offline`).
Future<void> showChangeDestination(BuildContext context, JobView job) async {
  final s = AppScope.of(context);
  final shares = await uploadableShares(context, job.peer);
  if (!context.mounted) return;
  final current = switch (job.destination) {
    InboxDestination() => inboxTarget,
    ShareDestination(:final shareId, :final shareName, :final path) => (
      share: shareId,
      shareName: shareName,
      path: path,
    ),
  };
  final picked = await showDialog<QueueTarget>(
    context: context,
    builder: (_) => _DestinationDialog(
      device: s.nameOf(job.peer),
      shares: shares,
      initial: current,
    ),
  );
  if (picked == null) return;
  await s.changeDestination(job.id, share: picked.share, path: picked.path);
}

class _DestinationDialog extends StatefulWidget {
  const _DestinationDialog({
    required this.device,
    required this.shares,
    required this.initial,
  });
  final String device;
  final List<RemoteShare> shares;
  final QueueTarget initial;

  @override
  State<_DestinationDialog> createState() => _DestinationDialogState();
}

class _DestinationDialogState extends State<_DestinationDialog> {
  late String share = widget.initial.share ?? '';
  late final path = TextEditingController(text: widget.initial.path);

  @override
  void dispose() {
    path.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final names = {for (final s in widget.shares) s.id: s.name};
    return AlertDialog(
      title: const Text('Change destination'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RadioGroup<String>(
              groupValue: share,
              onChanged: (v) => setState(() => share = v ?? share),
              child: Column(
                children: [
                  RadioListTile<String>(
                    key: const Key('dest-inbox'),
                    value: '',
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Inbox'),
                    subtitle: Text("${widget.device}'s receive folder"),
                  ),
                  for (final s in widget.shares)
                    RadioListTile<String>(
                      key: Key('dest-${s.id}'),
                      value: s.id,
                      contentPadding: EdgeInsets.zero,
                      title: Text(s.name),
                      subtitle: const Text('Shared folder'),
                    ),
                ],
              ),
            ),
            if (share.isNotEmpty) ...[
              const SizedBox(height: 8),
              TextField(
                controller: path,
                decoration: const InputDecoration(
                  labelText: 'Folder inside it (optional)',
                  hintText: 'e.g. 2024/Trip',
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              widget.shares.isEmpty
                  ? 'No shared folder took uploads from you at the last connection.'
                  : 'Shared folders as of the last connection; '
                        '${widget.device} checks the permission again on delivery.',
              style: t.bodySmall,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('dest-save'),
          onPressed: () => Navigator.of(context).pop<QueueTarget>(
            share.isEmpty
                ? inboxTarget
                : (
                    share: share,
                    shareName: names[share] ?? 'Shared folder',
                    path: path.text.trim().replaceAll(RegExp(r'^/+|/+$'), ''),
                  ),
          ),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

/// How long a queued job may wait before it is dropped.
const _expiryChoices = <(String, Duration?)>[
  ('Never', null),
  ('1 day', Duration(days: 1)),
  ('3 days', Duration(days: 3)),
  ('1 week', Duration(days: 7)),
  ('30 days', Duration(days: 30)),
];

/// *Expire…*: drop a queued job if it hasn't started in time.
Future<void> showExpiry(BuildContext context, JobView job) async {
  final s = AppScope.of(context);
  final picked = await showDialog<(String, Duration?)>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: const Text('Drop if not sent within'),
      children: [
        for (final c in _expiryChoices)
          SimpleDialogOption(
            key: Key('expiry-${c.$1}'),
            onPressed: () => Navigator.of(ctx).pop(c),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(c.$1),
            ),
          ),
      ],
    ),
  );
  if (picked == null) return;
  final at = picked.$2 == null
      ? null
      : DateTime.now().add(picked.$2!).millisecondsSinceEpoch ~/ 1000;
  await s.setJobExpiry(job.id, at);
}

/// The destination chooser next to *Queue…* (`d-offline`): Inbox or an uploadable
/// share from the last connection.
class QueueTargetPicker extends StatefulWidget {
  const QueueTargetPicker({
    super.key,
    required this.device,
    required this.value,
    required this.onChanged,
  });
  final String device;
  final QueueTarget value;
  final ValueChanged<QueueTarget> onChanged;

  @override
  State<QueueTargetPicker> createState() => _QueueTargetPickerState();
}

class _QueueTargetPickerState extends State<QueueTargetPicker> {
  List<RemoteShare> shares = const [];
  String? _loadedFor;

  // Not in initState: the app state is an inherited widget, not reachable there.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadedFor != widget.device) _load();
  }

  @override
  void didUpdateWidget(QueueTargetPicker old) {
    super.didUpdateWidget(old);
    if (old.device != widget.device) _load();
  }

  Future<void> _load() async {
    final device = _loadedFor = widget.device;
    final List<RemoteShare> v;
    try {
      v = await uploadableShares(context, device);
    } on StateError {
      return; // no cached list: the inbox is the only choice
    }
    if (mounted && _loadedFor == device) setState(() => shares = v);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('Destination:', style: t.bodySmall?.copyWith(fontSize: 13)),
        const SizedBox(width: 8),
        DropdownButton<String>(
          key: const Key('queue-target'),
          value: widget.value.share ?? '',
          underline: const SizedBox.shrink(),
          isDense: true,
          items: [
            const DropdownMenuItem(value: '', child: Text('Inbox')),
            for (final s in shares)
              DropdownMenuItem(value: s.id, child: Text(s.name)),
          ],
          onChanged: (v) {
            if (v == null) return;
            final share = shares.where((s) => s.id == v).firstOrNull;
            widget.onChanged(
              share == null
                  ? inboxTarget
                  : (share: share.id, shareName: share.name, path: ''),
            );
          },
        ),
      ],
    );
  }
}

/// The queue to an offline device (`files-offline` / `d-offline`): what waits, with
/// size, destination and age; *Clear queue* cancels all of it.
class OfflineQueue extends StatelessWidget {
  const OfflineQueue({super.key, required this.device, required this.jobs});
  final String device;
  final List<JobView> jobs;

  Future<void> _clear(BuildContext context) async {
    final s = AppScope.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Remove ${jobs.length} queued ${jobs.length == 1 ? 'job' : 'jobs'}?',
        ),
        content: Text(
          "They won't be sent to ${s.nameOf(device)}. Your files stay where they are.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep'),
          ),
          FilledButton(
            key: const Key('clear-queue-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    for (final j in jobs) {
      await s.jobAction(j.id, JobAction.cancel);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    if (jobs.isEmpty) {
      return Text('Nothing queued yet.', style: t.bodySmall);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GroupCard(children: [for (final j in jobs) _QueuedRow(j)]),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            key: const Key('clear-queue'),
            onPressed: () => _clear(context),
            child: const Text('Clear queue'),
          ),
        ),
      ],
    );
  }
}

class _QueuedRow extends StatelessWidget {
  const _QueuedRow(this.job);
  final JobView job;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final c = context.ld;
    final t = Theme.of(context).textTheme;
    final sub = [
      if (job.filesTotal > 1) '${job.filesTotal} files',
      formatBytes(job.bytesTotal),
    ].join(' · ');
    final meta = [
      if (job.state == JobState.sourceChanged)
        'Files changed'
      else if (job.state == JobState.paused)
        'Paused'
      else
        'Queued ${formatAgo(job.createdUnix).toLowerCase()}',
      if (job.expiresUnix != null) formatExpiry(job.expiresUnix!),
    ].join(' · ');
    return ListTile(
      key: Key('queued-${job.id}'),
      leading: Icon(
        job.filesTotal > 1 ? Icons.folder_outlined : Icons.description_outlined,
        color: c.accent,
      ),
      title: Text(job.name, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '$sub → ${destinationLabel(job.destination)}\n$meta',
        style: t.bodySmall,
      ),
      isThreeLine: true,
      trailing: job.state == JobState.sourceChanged
          ? FilledButton(
              onPressed: () => s.reviewSourceChanges(job.id),
              child: const Text('Review'),
            )
          : IconButton(
              tooltip: 'More',
              icon: Icon(Icons.more_vert, color: c.mute),
              onPressed: () => showJobMenu(context, job),
            ),
    );
  }
}

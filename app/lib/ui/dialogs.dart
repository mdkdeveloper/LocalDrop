import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../state/app_state.dart';
import '../theme/theme.dart';
import 'format.dart';
import 'job_details.dart';
import 'send_ahead.dart';

bool isWide(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= LdSize.desktopBreakpoint;

/// Opens the dialog (desktop) or sheet (phone) for a pending decision.
Future<void> showDecision(BuildContext context, PendingDecision d) =>
    switch (d) {
      RequestDecision(:final request) => _present(
        context,
        _RequestBody(request),
      ),
      ConflictDecision(:final conflict) => _present(
        context,
        _ConflictBody(conflict),
      ),
      SourceChangedDecision() => _present(
        context,
        _SourceChangedBody(d),
        maxWidth: 520,
      ),
    };

Future<void> _present(
  BuildContext context,
  Widget body, {
  double maxWidth = 460,
}) {
  if (isWide(context)) {
    return showDialog(
      context: context,
      builder: (_) => Dialog(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: body,
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (_) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: body,
      ),
    ),
  );
}

/// Incoming request (accept policy `Ask`): Decline / Accept, "Always accept".
class _RequestBody extends StatefulWidget {
  const _RequestBody(this.request);
  final IncomingRequest request;

  @override
  State<_RequestBody> createState() => _RequestBodyState();
}

class _RequestBodyState extends State<_RequestBody> {
  bool always = false;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final r = widget.request;
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    void answer(bool accept) {
      s.answerRequest(r.id, accept: accept, always: always);
      Navigator.of(context).pop();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${s.nameOf(r.from)} wants to send you files',
          style: t.titleLarge,
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Icon(Icons.folder_outlined, color: c.accent),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(r.name, style: t.titleMedium),
                    Text(
                      '${r.files} files · ${formatBytes(r.bytes)} → Inbox',
                      style: t.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        CheckboxListTile(
          value: always,
          onChanged: (v) => setState(() => always = v ?? false),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(
            'Always accept from ${s.nameOf(r.from)}',
            style: t.bodyMedium,
          ),
        ),
        Text(
          'Without an answer the request is declined after 10 minutes.',
          style: t.bodySmall,
        ),
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => answer(false),
                child: const Text('Decline'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton(
                onPressed: () => answer(true),
                child: const Text('Accept'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Conflict dialog: the allowed modes; the first answer on either side wins.
class _ConflictBody extends StatefulWidget {
  const _ConflictBody(this.conflict);
  final ConflictAsked conflict;

  @override
  State<_ConflictBody> createState() => _ConflictBodyState();
}

class _ConflictBodyState extends State<_ConflictBody> {
  late ConflictMode mode = widget.conflict.allowedModes.first;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final k = widget.conflict;
    final job = s.jobs[k.id];
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    void answer(ConflictMode? m) {
      s.answerConflict(k.id, m);
      Navigator.of(context).pop();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${k.conflicts} files already exist', style: t.titleLarge),
        const SizedBox(height: 6),
        Text(
          '${job?.name ?? 'This job'} from ${s.nameOf(job?.peer ?? '')}. '
          'Other files are added either way.',
          style: t.bodyMedium?.copyWith(color: c.mute),
        ),
        const SizedBox(height: 16),
        RadioGroup<ConflictMode>(
          groupValue: mode,
          onChanged: (m) => setState(() => mode = m ?? mode),
          child: Column(
            children: [
              for (final m in k.allowedModes)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Material(
                    color: m == mode ? c.accentSoft : c.bg,
                    borderRadius: BorderRadius.circular(12),
                    child: RadioListTile<ConflictMode>(
                      value: m,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      title: Text(modeLabel(m), style: t.titleMedium),
                      subtitle: Text(modeHint(m), style: t.bodySmall),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => answer(null),
                child: const Text('Cancel job'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton(
                onPressed: () async {
                  if (mode == ConflictMode.mirror && k.removesTotal > 0) {
                    final ok = await _confirmMirror(context, k);
                    if (ok != true || !context.mounted) return;
                  }
                  answer(mode);
                },
                child: const Text('Continue'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Queued files changed before the job started (`changed` / `d-changed`): send the
/// current versions or skip the changed ones; *Later* keeps the job waiting.
class _SourceChangedBody extends StatefulWidget {
  const _SourceChangedBody(this.decision);
  final SourceChangedDecision decision;

  @override
  State<_SourceChangedBody> createState() => _SourceChangedBodyState();
}

class _SourceChangedBodyState extends State<_SourceChangedBody> {
  var choice = SourceChangedChoice.sendCurrent;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final d = widget.decision;
    final ch = d.changes;
    final job = s.jobs[d.id];
    final peer = s.nameOf(job?.peer ?? '');
    final online = s.devices[job?.peer]?.presence == Presence.online;
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final wide = isWide(context);
    void answer(SourceChangedChoice a) {
      s.answerSourceChanged(d.id, a);
      Navigator.of(context).pop();
    }

    final rows = [
      for (final f in ch.changed)
        (
          f.path,
          'Edited · ${formatBytes(f.sizeBefore)} → ${formatBytes(f.sizeNow)}',
          Icons.edit_outlined,
        ),
      for (final p in ch.missing)
        (p, 'Missing: deleted or moved', Icons.help_outline),
    ];
    final shown = rows.take(6).toList();
    String name(String path) => path.split('/').last;
    Widget option(SourceChangedChoice v, String title, String hint) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: v == choice ? c.accentSoft : c.bg,
        borderRadius: BorderRadius.circular(12),
        child: RadioListTile<SourceChangedChoice>(
          key: Key('changed-${v.name}'),
          value: v,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          title: Text(title, style: t.titleMedium),
          subtitle: Text(hint, style: t.bodySmall),
        ),
      ),
    );

    final cancel = TextButton(
      onPressed: () => answer(SourceChangedChoice.cancel),
      style: TextButton.styleFrom(foregroundColor: c.mute),
      child: const Text('Cancel job'),
    );
    final later = OutlinedButton(
      onPressed: () => answer(SourceChangedChoice.later),
      child: const Text('Later'),
    );
    final cont = FilledButton(
      key: const Key('changed-continue'),
      onPressed: () => answer(choice),
      child: const Text('Continue'),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${ch.total} ${ch.total == 1 ? 'file' : 'files'} changed since you queued them',
          style: t.titleLarge,
        ),
        const SizedBox(height: 6),
        Text(
          '“${job?.name ?? 'This job'}” → $peer'
          '${job == null ? '' : ', queued ${formatAgo(job.createdUnix).toLowerCase()}'}.'
          '${online ? ' $peer is online now.' : ''}',
          style: t.bodyMedium?.copyWith(color: c.mute),
        ),
        const SizedBox(height: 14),
        Container(
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            children: [
              for (final (i, (path, why, icon)) in shown.indexed) ...[
                if (i > 0) const Divider(height: 1, indent: 52),
                ListTile(
                  dense: true,
                  leading: Icon(icon, color: c.mute, size: 20),
                  title: Text(name(path), style: t.titleSmall),
                  subtitle: Text(why, style: t.bodySmall),
                ),
              ],
              if (rows.length > shown.length)
                Padding(
                  padding: const EdgeInsets.all(10),
                  child: Text(
                    'and ${rows.length - shown.length} more',
                    style: t.bodySmall,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        RadioGroup<SourceChangedChoice>(
          groupValue: choice,
          onChanged: (v) => setState(() => choice = v ?? choice),
          child: Column(
            children: [
              option(
                SourceChangedChoice.sendCurrent,
                'Send the current versions',
                _sendCurrentHint(ch),
              ),
              option(
                SourceChangedChoice.skipChanged,
                'Skip changed files',
                'Send only the ${ch.unchanged} '
                    '${ch.unchanged == 1 ? 'file' : 'files'} that didn’t change.',
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (wide)
          Row(
            children: [
              cancel,
              const Spacer(),
              later,
              const SizedBox(width: 10),
              cont,
            ],
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              cont,
              const SizedBox(height: 8),
              later,
              const SizedBox(height: 4),
              cancel,
            ],
          ),
      ],
    );
  }
}

String _sendCurrentHint(SourceChanges ch) {
  final skipped = switch (ch.missing.length) {
    0 => '',
    1 => 'the missing one is skipped',
    final n => 'the $n missing ones are skipped',
  };
  if (ch.changed.isEmpty) {
    return '${skipped[0].toUpperCase()}${skipped.substring(1)}.';
  }
  return 'Changed files are sent as they are now'
      '${skipped.isEmpty ? '' : '; $skipped'}.';
}

/// The job's ⋮ menu: a bottom sheet with name and progress on phone, a dialog list on
/// desktop. Only actions that fit the state; destructive last, in red.
Future<void> showJobMenu(
  BuildContext context,
  JobView job, {
  bool fromDetails = false,
}) {
  final s = AppScope.of(context);
  final c = context.ld;
  final actions = actionsFor(job);
  Widget body(BuildContext ctx) {
    final t = Theme.of(ctx).textTheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(job.name, style: t.titleMedium),
              Text(
                '${job.direction == Direction.outgoing ? 'To' : 'From'} ${s.nameOf(job.peer)} · '
                '${stateLabel(job, peerName: s.nameOf(job.peer))}',
                style: t.bodySmall,
              ),
            ],
          ),
        ),
        const Divider(),
        if (!fromDetails)
          ListTile(
            title: Text(
              'Show details',
              style: TextStyle(color: c.ink, fontWeight: FontWeight.w500),
            ),
            onTap: () {
              Navigator.of(ctx).pop();
              openJobDetails(context, job.id);
            },
          ),
        if (job.state == JobState.sourceChanged)
          ListTile(
            title: Text(
              'Review changed files',
              style: TextStyle(color: c.ink, fontWeight: FontWeight.w500),
            ),
            onTap: () {
              Navigator.of(ctx).pop();
              s.reviewSourceChanges(job.id);
            },
          ),
        if (job.editable) ...[
          ListTile(
            key: const Key('job-change-destination'),
            title: Text(
              'Change destination…',
              style: TextStyle(color: c.ink, fontWeight: FontWeight.w500),
            ),
            onTap: () {
              Navigator.of(ctx).pop();
              showChangeDestination(context, job);
            },
          ),
          ListTile(
            key: const Key('job-expiry'),
            title: Text(
              job.expiresUnix == null ? 'Expire…' : 'Change expiry…',
              style: TextStyle(color: c.ink, fontWeight: FontWeight.w500),
            ),
            onTap: () {
              Navigator.of(ctx).pop();
              showExpiry(context, job);
            },
          ),
        ],
        for (final a in actions)
          ListTile(
            title: Text(
              actionLabel(a, job),
              style: TextStyle(
                color: isDestructive(a) ? c.danger : c.ink,
                fontWeight: FontWeight.w500,
              ),
            ),
            onTap: () {
              Navigator.of(ctx).pop();
              s.jobAction(job.id, a);
            },
          ),
        const SizedBox(height: 8),
      ],
    );
  }

  if (isWide(context)) {
    return showDialog(
      context: context,
      builder: (ctx) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Padding(
            padding: const EdgeInsets.only(top: 20),
            child: body(ctx),
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet(
    context: context,
    builder: (ctx) => SafeArea(child: body(ctx)),
  );
}

/// The second confirm for *Replace the whole folder* (`mirror` / `d-mirror`): it removes
/// files the upload never mentions, so it names them and the count.
Future<bool?> _confirmMirror(BuildContext context, ConflictAsked k) {
  final t = Theme.of(context).textTheme;
  final c = context.ld;
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Remove ${k.removesTotal} files?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'The folder becomes an exact copy of the upload. These files are not in it and '
            'are removed the way the folder deletes files (to the trash, or for good):',
            style: t.bodyMedium,
          ),
          const SizedBox(height: 12),
          for (final p in k.removes)
            Text(p, style: t.bodySmall?.copyWith(fontFamily: 'monospace')),
          if (k.removesTotal > k.removes.length)
            Text(
              '… and ${k.removesTotal - k.removes.length} more',
              style: t.bodySmall,
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Back'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: c.danger),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text('Remove ${k.removesTotal} files and replace'),
        ),
      ],
    ),
  );
}

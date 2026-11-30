import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'dialogs.dart';
import 'format.dart';
import 'widgets.dart';

/// Opens the transfer details of a job (wireframes `details` / `d-details`).
Future<void> openJobDetails(BuildContext context, String jobId) =>
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => JobDetailsScreen(jobId)));

enum _FileFilter { all, failed, waiting, done }

/// Totals, speed and ETA of one job, the low-space banner, and its files with a filter
/// (*All / Failed / Waiting / Done*); *Retry failed* for outgoing jobs.
class JobDetailsScreen extends StatefulWidget {
  const JobDetailsScreen(this.jobId, {super.key});
  final String jobId;

  @override
  State<JobDetailsScreen> createState() => _JobDetailsScreenState();
}

class _JobDetailsScreenState extends State<JobDetailsScreen> {
  _FileFilter _filter = _FileFilter.all;
  List<JobFile>? _files;
  String? _error;
  JobState? _seenState;
  Timer? _refresh;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final job = AppScope.of(context).jobs[widget.jobId];
    // Reload on state changes; while running, a timer keeps the list fresh.
    if (job != null && job.state != _seenState) {
      _seenState = job.state;
      _load();
      _refresh?.cancel();
      if (job.state == JobState.inProgress) {
        _refresh = Timer.periodic(const Duration(seconds: 2), (_) => _load());
      }
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final files = await AppScope.of(context).node.jobFiles(widget.jobId);
      if (mounted) setState(() => _files = files);
    } catch (e) {
      if (mounted) setState(() => _error = e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final job = s.jobs[widget.jobId];
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    if (job == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const EmptyState(
          icon: Icons.delete_outline,
          title: 'This job was cleared',
          body: 'It is no longer in the list.',
        ),
      );
    }
    final peer = s.nameOf(job.peer);
    final files = _files ?? const <JobFile>[];
    final failed = files.where(
      (f) => f.state == FileState.failed || f.state == FileState.skipped,
    );
    final shown = switch (_filter) {
      _FileFilter.all => files,
      _FileFilter.failed => failed.toList(),
      _FileFilter.waiting =>
        files.where((f) => f.state == FileState.waiting).toList(),
      _FileFilter.done =>
        files.where((f) => f.state == FileState.done).toList(),
    };
    final running = job.state == JobState.inProgress;
    final canRetry =
        job.direction == Direction.outgoing &&
        job.state == JobState.completedWithErrors;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(job.name, overflow: TextOverflow.ellipsis),
            Text(
              '${job.direction == Direction.outgoing ? 'To' : 'From'} $peer',
              style: t.bodySmall,
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'More',
            icon: const Icon(Icons.more_vert),
            onPressed: () => showJobMenu(context, job, fromDetails: true),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          stateLabel(job, peerName: peer),
                          style: t.titleMedium,
                        ),
                      ),
                      StateChip(
                        shortState(job.state),
                        tone: toneFor(job.state),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: job.fraction,
                      minHeight: 6,
                      color: job.state == JobState.lowSpace ? c.warning : null,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 24,
                    runSpacing: 8,
                    children: [
                      _Fact(
                        'Size',
                        '${formatBytes(job.bytesDone)} of ${formatBytes(job.bytesTotal)}',
                      ),
                      _Fact('Files', '${job.filesTotal}'),
                      if (running) ...[
                        _Fact('Speed', formatSpeed(job.speedBps)),
                        _Fact(
                          'Time left',
                          formatEta(
                            job.bytesTotal - job.bytesDone,
                            job.speedBps,
                          ),
                        ),
                      ],
                      _Fact(
                        'Destination',
                        job.destination is InboxDestination
                            ? 'Inbox'
                            : (job.destination as ShareDestination).shareName,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (s.lowSpace[job.id] case final ls?)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(LdSize.cardRadius),
                  border: Border.all(color: c.warning),
                ),
                child: Row(
                  children: [
                    Icon(Icons.storage_outlined, color: c.warning),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        job.direction == Direction.outgoing
                            ? '$peer is running out of space: ${formatBytes(ls.free)} free, '
                                  '${formatBytes(ls.needed)} needed. The job continues on its own '
                                  'when space is free.'
                            : 'Paused: the drive is almost full · ${formatBytes(ls.needed)} '
                                  'still needed, ${formatBytes(ls.free)} free. It continues on its '
                                  'own when space is free.',
                        style: t.bodySmall?.copyWith(
                          color: c.ink,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          SectionLabel(
            'Files',
            trailing: canRetry
                ? TextButton(
                    onPressed: () => s.jobAction(job.id, JobAction.retryFailed),
                    child: const Text('Retry failed'),
                  )
                : null,
          ),
          SegmentedButton<_FileFilter>(
            segments: [
              const ButtonSegment(value: _FileFilter.all, label: Text('All')),
              ButtonSegment(
                value: _FileFilter.failed,
                label: Text('Failed (${failed.length})'),
              ),
              const ButtonSegment(
                value: _FileFilter.waiting,
                label: Text('Waiting'),
              ),
              const ButtonSegment(value: _FileFilter.done, label: Text('Done')),
            ],
            selected: {_filter},
            showSelectedIcon: false,
            onSelectionChanged: (v) => setState(() => _filter = v.first),
          ),
          const SizedBox(height: 12),
          if (_error != null)
            Text(_error!, style: t.bodySmall?.copyWith(color: c.danger))
          else if (_files == null)
            const Center(child: CircularProgressIndicator())
          else if (shown.isEmpty)
            Text('No files here.', style: t.bodySmall)
          else
            GroupCard(
              children: [
                for (final f in shown.take(500)) _FileRow(f, job),
                if (shown.length > 500)
                  ListTile(
                    title: Text(
                      '… and ${shown.length - 500} more',
                      style: t.bodySmall,
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: t.bodySmall),
        Text(value, style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
      ],
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow(this.file, this.job);
  final JobFile file;
  final JobView job;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final name = file.path.split('/').last;
    final folder = file.path.contains('/')
        ? file.path.substring(0, file.path.lastIndexOf('/'))
        : '';
    final (label, tone, icon) = switch (file.state) {
      FileState.done => ('Done', ChipTone.success, Icons.check_circle_outline),
      FileState.waiting => (
        job.state == JobState.inProgress ? 'Waiting' : 'Not sent',
        ChipTone.neutral,
        Icons.schedule,
      ),
      FileState.failed || FileState.skipped => (
        'Failed · ${fileReason(file.reason)}',
        ChipTone.danger,
        Icons.error_outline,
      ),
    };
    return ListTile(
      dense: true,
      leading: Icon(
        icon,
        size: 20,
        color: switch (tone) {
          ChipTone.success => c.success,
          ChipTone.danger => c.danger,
          _ => c.faint,
        },
      ),
      title: Text(name, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [if (folder.isNotEmpty) folder, formatBytes(file.size)].join(' · '),
        style: t.bodySmall,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: StateChip(label, tone: tone),
    );
  }
}

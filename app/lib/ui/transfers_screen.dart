import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../state/app_state.dart' show ShellRequest;
import '../theme/theme.dart';
import 'dialogs.dart';
import 'drop.dart';
import 'format.dart';
import 'job_details.dart';
import 'settings_screen.dart';
import 'widgets.dart';

enum _Filter { all, outgoing, incoming }

/// Transfers: one queue per device and direction (wireframes `transfers` / `d-transfers`).
class TransfersScreen extends StatefulWidget {
  const TransfersScreen({super.key});

  @override
  State<TransfersScreen> createState() => _TransfersScreenState();
}

class _TransfersScreenState extends State<TransfersScreen> {
  _Filter _filter = _Filter.all;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final wide = isWide(context);

    final out = s.activeJobs(Direction.outgoing);
    final inc = s.activeJobs(Direction.incoming);
    final empty = out.isEmpty && inc.isEmpty;

    final header = Padding(
      padding: EdgeInsets.fromLTRB(
        wide ? 28 : 20,
        wide ? 24 : 12,
        wide ? 28 : 20,
        8,
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 12,
        children: [
          if (wide) const SidebarToggle(),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Transfers', style: t.headlineSmall),
              Text(
                '${s.runningCount} active · ${s.waitingCount} waiting',
                style: t.bodySmall?.copyWith(fontSize: 13),
              ),
            ],
          ),
          // Desktop has the pill in the toolbar.
          if (!wide) DiscoveryPill(onOpen: () => openNetworksPage(context)),
          SegmentedButton<_Filter>(
            segments: const [
              ButtonSegment(value: _Filter.all, label: Text('All')),
              ButtonSegment(value: _Filter.outgoing, label: Text('Outgoing')),
              ButtonSegment(value: _Filter.incoming, label: Text('Incoming')),
            ],
            selected: {_filter},
            showSelectedIcon: false,
            onSelectionChanged: (v) => setState(() => _filter = v.first),
          ),
          // Finished jobs live on their own page (`history`).
          TextButton(
            key: const Key('history'),
            onPressed: () => openHistory(context),
            child: const Text('History  ›'),
          ),
          if (wide && s.runningCount + s.waitingCount > 0)
            OutlinedButton(
              key: const Key('pause-all'),
              onPressed: s.pauseAll,
              child: const Text('Pause all'),
            ),
        ],
      ),
    );

    if (empty) {
      return Column(
        children: [
          header,
          Expanded(
            child: EmptyState(
              icon: Icons.swap_vert,
              title: 'Nothing is being sent',
              body: wide
                  ? 'Drag files onto a device in the sidebar. Files for a device that is '
                        'offline wait here until it is back.'
                  : 'Drag files onto a device, or use Share on your phone. Files for '
                        'devices that are offline wait here and go out when the device is '
                        'back.',
              action: wide
                  ? FilledButton.icon(
                      onPressed: () => sendFilesAnywhere(context),
                      icon: const Icon(Icons.upload_file),
                      label: const Text('Send files…'),
                    )
                  : null,
            ),
          ),
        ],
      );
    }

    List<Widget> queues(Direction dir, List<JobView> jobs) {
      final byPeer = <String, List<JobView>>{};
      for (final j in jobs) {
        byPeer.putIfAbsent(j.peer, () => []).add(j);
      }
      return [
        for (final MapEntry(key: peer, value: list) in byPeer.entries) ...[
          _LowSpaceBanners(list),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: GroupCard(
              header: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${dir == Direction.outgoing ? 'To' : 'From'} ${s.nameOf(peer)}',
                        style: t.titleMedium?.copyWith(fontSize: 14),
                      ),
                    ),
                    _PeerChip(peer),
                  ],
                ),
              ),
              children: [for (final j in list) JobTile(j)],
            ),
          ),
        ],
      ];
    }

    final showOut = _filter != _Filter.incoming;
    final showIn = _filter != _Filter.outgoing;
    final outCol = [
      const SectionLabel('Outgoing'),
      if (out.isEmpty) _none('Nothing to send'),
      ...queues(Direction.outgoing, out),
    ];
    final inCol = [
      const SectionLabel('Incoming'),
      if (inc.isEmpty) _none('Nothing coming in'),
      ...queues(Direction.incoming, inc),
    ];
    return ListView(
      padding: EdgeInsets.only(bottom: 24),
      children: [
        header,
        Padding(
          padding: EdgeInsets.symmetric(horizontal: wide ? 28 : 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (wide && showOut && showIn)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: outCol,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: inCol,
                      ),
                    ),
                  ],
                )
              else ...[
                if (showOut) ...outCol,
                if (showIn) ...inCol,
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _none(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
    child: Text(text, style: Theme.of(context).textTheme.bodySmall),
  );
}

class _PeerChip extends StatelessWidget {
  const _PeerChip(this.peer);
  final String peer;

  @override
  Widget build(BuildContext context) {
    final d = AppScope.of(context).devices[peer];
    final online = d != null && d.presence == Presence.online;
    return StateChip(
      online ? 'Online' : 'Offline · waiting',
      tone: online ? ChipTone.success : ChipTone.neutral,
    );
  }
}

/// "Work laptop is running out of space: 1.2 GB free, 3.4 GB needed".
class _LowSpaceBanners extends StatelessWidget {
  const _LowSpaceBanners(this.jobs);
  final List<JobView> jobs;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final c = context.ld;
    final banners = [
      for (final j in jobs)
        if (s.lowSpace[j.id] case final ls?)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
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
                    '${s.nameOf(j.peer)} is running out of space: ${formatBytes(ls.free)} free, '
                    '${formatBytes(ls.needed)} needed. The job continues on its own when space is free.',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: c.ink, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: banners,
    );
  }
}

/// The strip under the device views (`transfer_bar` in `d-remote`, `d-split`,
/// `d-offline`): the job in flight, what waits, decisions, and the way to Transfers.
/// Hidden while nothing is going on.
class TransferBar extends StatelessWidget {
  const TransferBar({super.key});

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final j = s.runningJobs.firstOrNull;
    final waiting = s.waitingCount;
    final decisions = s.decisions;
    if (j == null && waiting == 0 && decisions.isEmpty) {
      return const SizedBox.shrink();
    }
    final Widget what;
    if (j == null) {
      what = Text(
        waiting == 0 ? 'Nothing in progress' : '$waiting waiting',
        style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
      );
    } else {
      final out = j.direction == Direction.outgoing;
      final frac = j.bytesTotal == 0 ? 0.0 : j.bytesDone / j.bytesTotal;
      final eta = formatEta(j.bytesTotal - j.bytesDone, j.speedBps);
      what = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${out ? 'Sending' : 'Receiving'} ${j.name} '
                  '${out ? '→' : '←'} ${s.nameOf(j.peer)}',
                  style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 12),
              Text(
                [
                  '${(frac * 100).floor()}%',
                  if (j.speedBps > 0) formatSpeed(j.speedBps),
                  if (eta.isNotEmpty) eta,
                ].join(' · '),
                style: t.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(value: frac),
        ],
      );
    }
    return Container(
      key: const Key('transfer-bar'),
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(LdSize.cardRadius),
        border: Border.all(color: c.line),
      ),
      child: Row(
        children: [
          Icon(Icons.swap_vert, color: c.accent),
          const SizedBox(width: 14),
          Expanded(child: what),
          const SizedBox(width: 12),
          if (j != null && waiting > 0) StateChip('$waiting queued'),
          if (decisions.isNotEmpty) ...[
            const SizedBox(width: 8),
            ActionChip(
              label: Text(
                '${decisions.length} '
                '${decisions.length == 1 ? 'needs' : 'need'} decision',
              ),
              onPressed: () => showDecision(context, decisions.first),
            ),
          ],
          TextButton(
            onPressed: () => s.requestShell(ShellRequest.transfers),
            child: const Text('Transfers  ›'),
          ),
        ],
      ),
    );
  }
}

enum _HistoryFilter { all, sent, received, problems }

/// Finished transfers (`history`): what was sent and received, newest first.
Future<void> openHistory(BuildContext context) =>
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const TransferHistoryPage()));

class TransferHistoryPage extends StatefulWidget {
  const TransferHistoryPage({super.key});

  @override
  State<TransferHistoryPage> createState() => _TransferHistoryPageState();
}

class _TransferHistoryPageState extends State<TransferHistoryPage> {
  _HistoryFilter _filter = _HistoryFilter.all;

  bool _shows(JobView j) => switch (_filter) {
    _HistoryFilter.all => true,
    _HistoryFilter.sent => j.direction == Direction.outgoing,
    _HistoryFilter.received => j.direction == Direction.incoming,
    _HistoryFilter.problems => j.state != JobState.completed,
  };

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final all = s.finishedJobs;
    final jobs = all.where(_shows).toList()
      ..sort((a, b) => b.createdUnix.compareTo(a.createdUnix));
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    String day(JobView j) {
      final d = DateTime.fromMillisecondsSinceEpoch(j.createdUnix * 1000);
      final at = DateTime(d.year, d.month, d.day);
      final ago = today.difference(at).inDays;
      return ago <= 0
          ? 'Today'
          : ago == 1
          ? 'Yesterday'
          : 'Earlier';
    }

    final groups = <String, List<JobView>>{};
    for (final j in jobs) {
      groups.putIfAbsent(day(j), () => []).add(j);
    }
    Widget chip(_HistoryFilter f, String label) => ChoiceChip(
      key: Key('history-${f.name}'),
      label: Text(label),
      selected: _filter == f,
      showCheckmark: false,
      onSelected: (_) => setState(() => _filter = f),
    );
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('History'),
            Text('Finished transfers on this device', style: t.bodySmall),
          ],
        ),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  chip(_HistoryFilter.all, 'All'),
                  chip(_HistoryFilter.sent, 'Sent'),
                  chip(_HistoryFilter.received, 'Received'),
                  chip(_HistoryFilter.problems, 'Problems'),
                ],
              ),
              if (jobs.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 32),
                  child: Text(
                    all.isEmpty
                        ? 'No finished transfers yet.'
                        : 'Nothing here.',
                    style: t.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                ),
              for (final MapEntry(key: label, value: list)
                  in groups.entries) ...[
                SectionLabel(label),
                GroupCard(
                  children: [
                    for (final j in list)
                      ListTile(
                        key: Key('hist-${j.id}'),
                        leading: Icon(
                          j.direction == Direction.outgoing
                              ? Icons.north_east
                              : Icons.south_west,
                          color: c.mute,
                        ),
                        title: Text(
                          j.name,
                          style: t.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        subtitle: Text(
                          '${j.direction == Direction.outgoing ? 'To' : 'From'} ${s.nameOf(j.peer)} · '
                          '${j.filesTotal == 1 ? '' : '${j.filesTotal} files · '}'
                          '${formatBytes(j.bytesTotal)}',
                          style: t.bodySmall,
                        ),
                        trailing: StateChip(
                          shortState(j.state),
                          tone: toneFor(j.state),
                        ),
                        onTap: () => openJobDetails(context, j.id),
                      ),
                  ],
                ),
              ],
              if (all.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  'Only the list is removed when you clear it; received files stay.',
                  style: t.bodySmall,
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  key: const Key('clear-history'),
                  onPressed: () {
                    for (final j in all) {
                      s.jobAction(j.id, JobAction.clear);
                    }
                  },
                  child: const Text('Clear history'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

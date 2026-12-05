import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/fake_node.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/platform/desktop.dart';
import 'package:localdrop/platform/notifier.dart';
import 'package:localdrop/state/app_state.dart';

import 'state_test.dart' show joined, pumpEvents;

void main() {
  test('tray menu follows the d-tray wireframe', () async {
    final s = await joined();
    final lines = DesktopShell.menuEntries(s).map((e) => e.label).toList();
    expect(lines.first, startsWith('LocalDrop · home · '));
    expect(lines, contains('Discovery: searching on ${s.searchingLabel}'));
    expect(lines, contains('Online'));
    expect(lines.any((l) => l != null && l.startsWith('Work laptop')), isTrue);
    expect(lines.skip(lines.indexOf('Open LocalDrop')).whereType<String>(), [
      'Open LocalDrop',
      'Send files…',
      'Pause all transfers',
      'Settings',
      'Quit',
    ]);
    final discovery = DesktopShell.menuEntries(s)
        .firstWhere((e) => e.key == 'discovery');
    expect(discovery.checked, isTrue);
  });

  test('a running job shows on its device line', () async {
    final s = await joined();
    s.apply(const JobStateChanged(FakeIds.photos, JobState.inProgress));
    s.apply(const JobProgress(FakeIds.photos, 50, 100, 1000));
    final job = s.jobs[FakeIds.photos]!;
    final line = DesktopShell.menuEntries(s)
        .firstWhere((e) => e.key == 'device:${job.peer}')
        .label!;
    expect(line, contains(job.name));
    expect(line, endsWith('%'));
  });

  test('before joining the menu only opens and quits', () {
    final s = AppState(FakeNode(speed: 0));
    final keys = DesktopShell.menuEntries(s)
        .map((e) => e.key)
        .whereType<String>();
    expect(keys, ['open', 'quit']);
  });

  test('pause all pauses running and waiting jobs', () async {
    final s = await joined();
    await s.pauseAll();
    await pumpEvents();
    expect(
      s.jobs.values.where(
        (j) => j.state == JobState.inProgress || j.state == JobState.waiting,
      ),
      isEmpty,
    );
  });

  test('notification responses map back to the notification and button', () {
    const n = AppNotification(
      id: 'job-1',
      kind: NotifyKind.incoming,
      title: 't',
      body: 'b',
      jobId: '1',
    );
    final shown = {42: n};
    expect(SystemNotifier.parseResponse('42', shown), (n, NotifyAction.open));
    expect(SystemNotifier.parseResponse('42|decline', shown), (
      n,
      NotifyAction.decline,
    ));
    expect(SystemNotifier.parseResponse('7|trust', shown).$1, isNull);
    expect(SystemNotifier.parseResponse(null, shown).$1, isNull);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/fake_node.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/state/app_state.dart';
import 'package:material_ui/material_ui.dart';

import 'network_test.dart' show decline, desktop, phone;
import 'state_test.dart' show joined, pumpEvents;
import 'widget_test.dart' show join, pumpApp;

const projects = 'd1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1';

void main() {
  group('state', () {
    test('changed files: later keeps the job waiting for an answer', () async {
      final s = await joined();
      final node = s.node as FakeNode;
      await node.simulateSourceChanged(FakeIds.project);
      await pumpEvents();
      final d = s.decisions.whereType<SourceChangedDecision>().single;
      expect(d.changes.changed, hasLength(2));
      expect(d.changes.missing, hasLength(1));
      expect(s.jobs[FakeIds.project]!.state, JobState.sourceChanged);

      await s.answerSourceChanged(FakeIds.project, SourceChangedChoice.later);
      await pumpEvents();
      expect(s.decisions.whereType<SourceChangedDecision>(), isEmpty);
      expect(s.jobs[FakeIds.project]!.state, JobState.sourceChanged);

      await s.reviewSourceChanges(FakeIds.project);
      expect(s.decisions.whereType<SourceChangedDecision>(), hasLength(1));
      await s.answerSourceChanged(
        FakeIds.project,
        SourceChangedChoice.sendCurrent,
      );
      await pumpEvents();
      expect(s.jobs[FakeIds.project]!.state, JobState.waiting);
      expect(s.lastError, isNull);
    });

    test('destination and expiry of a queued job', () async {
      final s = await joined();
      final shares = await s.cachedShares(FakeIds.desktop);
      expect(shares.map((x) => x.name), ['Projects', 'Music']);

      await s.changeDestination(FakeIds.project, share: projects, path: '2024');
      await pumpEvents();
      final dest = s.jobs[FakeIds.project]!.destination as ShareDestination;
      expect((dest.shareName, dest.path), ('Projects', '2024'));

      // Music didn't allow uploads at the last connection.
      await s.changeDestination(
        FakeIds.project,
        share: 'd2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2',
      );
      expect(s.lastError, contains("doesn't allow"));
      s.clearError();

      await s.setJobExpiry(FakeIds.project, 2000000000);
      await pumpEvents();
      expect(s.jobs[FakeIds.project]!.expiresUnix, 2000000000);
      await s.setJobExpiry(FakeIds.project, null);
      await pumpEvents();
      expect(s.jobs[FakeIds.project]!.expiresUnix, isNull);
      expect(s.lastError, isNull);
    });
  });

  group('desktop', () {
    testWidgets('offline device shows its queue; changed files dialog', (
      tester,
    ) async {
      final s = await pumpApp(tester, size: desktop);
      await join(tester);
      await decline(tester);

      await tester.tap(find.text('Living room PC').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('is offline, so its folders'), findsOneWidget);
      expect(find.text('WAITING TO SEND · 1'), findsOneWidget);
      expect(
        find.byKey(const Key('queued-${FakeIds.project}')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('queue-target')), findsOneWidget);

      await (s.node as FakeNode).simulateSourceChanged(FakeIds.project);
      await tester.pumpAndSettle();
      expect(
        find.text('3 files changed since you queued them'),
        findsOneWidget,
      );
      expect(find.text('Missing: deleted or moved'), findsOneWidget);
      await tester.tap(find.byKey(const Key('changed-skipChanged')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('changed-continue')));
      await tester.pumpAndSettle();
      expect(s.jobs[FakeIds.project]!.state, JobState.waiting);
    });

    testWidgets('change destination from the job menu', (tester) async {
      final s = await pumpApp(tester, size: desktop);
      await join(tester);
      await decline(tester);
      await tester.tap(find.text('Living room PC').first);
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('queued-${FakeIds.project}')),
          matching: find.byIcon(Icons.more_vert),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('job-change-destination')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('dest-$projects')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('dest-save')));
      await tester.pumpAndSettle();
      expect(
        (s.jobs[FakeIds.project]!.destination as ShareDestination).shareName,
        'Projects',
      );
      expect(find.textContaining('→ Projects'), findsOneWidget);
    });
  });

  testWidgets('phone: changed files sheet, later shows Review', (tester) async {
    final s = await pumpApp(tester, size: phone);
    await join(tester);
    await decline(tester);
    await (s.node as FakeNode).simulateSourceChanged(FakeIds.project);
    await tester.pumpAndSettle();
    expect(find.text('3 files changed since you queued them'), findsOneWidget);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(s.jobs[FakeIds.project]!.state, JobState.sourceChanged);
    expect(s.decisions.whereType<SourceChangedDecision>(), isEmpty);
  });
}

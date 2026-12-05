import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/fake_node.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/state/app_state.dart';
import 'package:material_ui/material_ui.dart';

import 'state_test.dart' show joined, pumpEvents;
import 'widget_test.dart' show join, pumpApp;

JobView _job(
  String id,
  Direction dir, {
  JobState state = JobState.inProgress,
}) => JobView(
  id: id,
  peer: FakeIds.laptop,
  direction: dir,
  name: 'Holiday',
  filesTotal: 3,
  bytesTotal: 3000000,
  state: state,
  createdUnix: 0,
);

void main() {
  group('notificationFor', () {
    final devices = {
      FakeIds.laptop: const DeviceView(id: FakeIds.laptop, name: 'Laptop'),
    };

    test('incoming request, unless turned off', () {
      const e = IncomingRequest('j', FakeIds.laptop, 'Scans', 11, 1200000000);
      final n = notificationFor(
        e,
        prefs: const NotifyPrefs(),
        jobs: {},
        devices: devices,
      )!;
      expect(n.title, 'Laptop wants to send 11 items');
      expect(n.actions.map((a) => a.$1), [
        NotifyAction.decline,
        NotifyAction.review,
      ]);
      expect(
        notificationFor(
          e,
          prefs: const NotifyPrefs(incoming: false),
          jobs: {},
          devices: devices,
        ),
        isNull,
      );
    });

    test('finished and failed jobs, once per change', () {
      final jobs = {'j': _job('j', Direction.outgoing)};
      NotifyKind? kind(JobState s, {NotifyPrefs p = const NotifyPrefs()}) =>
          notificationFor(
            JobStateChanged('j', s),
            prefs: p,
            jobs: jobs,
            devices: devices,
          )?.kind;
      expect(
        notificationFor(
          const JobStateChanged('j', JobState.completed),
          prefs: const NotifyPrefs(),
          jobs: jobs,
          devices: devices,
        )!.title,
        'Holiday sent to Laptop',
      );
      expect(kind(JobState.rejected), NotifyKind.failed);
      expect(kind(JobState.paused), isNull);
      expect(kind(JobState.inProgress), isNull, reason: 'no change');
      expect(
        kind(JobState.completed, p: const NotifyPrefs(finished: false)),
        isNull,
      );

      final incoming = {'j': _job('j', Direction.incoming)};
      expect(
        notificationFor(
          const JobStateChanged('j', JobState.completed),
          prefs: const NotifyPrefs(),
          jobs: incoming,
          devices: devices,
        )!.title,
        'Received Holiday from Laptop',
      );
      // Declining is the receiver's own doing: no notification there.
      expect(
        notificationFor(
          const JobStateChanged('j', JobState.rejected),
          prefs: const NotifyPrefs(),
          jobs: incoming,
          devices: devices,
        ),
        isNull,
      );
    });

    test('a device coming back with queued files', () {
      final jobs = {
        'j': _job('j', Direction.outgoing, state: JobState.waiting),
      };
      const e = PeerOnline(FakeIds.laptop, 'Laptop');
      final n = notificationFor(
        e,
        prefs: const NotifyPrefs(),
        jobs: jobs,
        devices: devices,
      )!;
      expect(n.title, 'Laptop is back');
      expect(n.body, 'Sending 1 item queued for it');
      // Already online, or nothing queued: quiet.
      expect(
        notificationFor(
          e,
          prefs: const NotifyPrefs(),
          jobs: jobs,
          devices: {
            FakeIds.laptop: const DeviceView(
              id: FakeIds.laptop,
              name: 'Laptop',
              presence: Presence.online,
            ),
          },
        ),
        isNull,
      );
      expect(
        notificationFor(
          e,
          prefs: const NotifyPrefs(),
          jobs: {},
          devices: devices,
        ),
        isNull,
      );
    });
  });

  test('app state emits notifications and acts on their buttons', () async {
    final s = AppState(FakeNode(speed: 0));
    final notes = <AppNotification>[];
    s.notifications.listen(notes.add);
    await s.join(
      groupName: 'home',
      password: 'correct-horse',
      deviceName: 'test',
      trustThisNetwork: true,
    );
    await pumpEvents();
    final incoming = notes.firstWhere((n) => n.kind == NotifyKind.incoming);
    expect(notes.any((n) => n.kind == NotifyKind.untrustedNetwork), isTrue);

    await s.notificationAction(incoming, NotifyAction.decline);
    await pumpEvents();
    expect(s.decisions, isEmpty);
    expect(s.jobs[incoming.jobId]!.state, JobState.rejected);

    await s.notificationAction(incoming, NotifyAction.open);
    expect(s.focus, incoming);
    s.clearFocus();

    await s.notificationAction(
      notes.firstWhere((n) => n.kind == NotifyKind.untrustedNetwork),
      NotifyAction.trust,
    );
    expect(s.untrustedNetwork, isNull);
  });

  test('settings are loaded from and saved to the node', () async {
    final s = await joined();
    expect(s.prefs.theme, ThemePref.system);
    await s.setPrefs(s.prefs.copyWith(theme: ThemePref.dark));
    await s.setDefaultAccept(AcceptPolicy.ask);
    expect((await s.node.appPrefs()).theme, ThemePref.dark);
    expect(await s.node.defaultAccept(), AcceptPolicy.ask);
  });

  testWidgets('desktop settings: theme, accepting, notifications, folders', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1400, 1000));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();

    expect(find.text('Files from offline queues'), findsOneWidget);
    expect(find.text('Launch at login'), findsNothing, reason: 'no hook yet');

    await tester.ensureVisible(find.byKey(const Key('notify-finished')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('notify-finished')));
    await tester.pumpAndSettle();
    expect(state.prefs.notify.finished, isFalse);
    expect((await state.node.appPrefs()).notify.finished, isFalse);

    await tester.ensureVisible(find.byKey(const Key('theme')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButton<ThemePref>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dark').last);
    await tester.pumpAndSettle();
    expect(state.prefs.theme, ThemePref.dark);

    // Accepting files sits with the other defaults (`d-defaults`).
    await tester.tap(find.byKey(const Key('tab-defaults')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('accept-ask')));
    await tester.pumpAndSettle();
    expect(state.defaultAccept, AcceptPolicy.ask);
    expect(find.text('Delete by others'), findsOneWidget);
  });

  testWidgets('device details: where its files go', (tester) async {
    final state = await pumpApp(tester, size: const Size(390, 844));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await state.node.setDeviceFolders(
      FakeIds.laptop,
      const DeviceFolders(inboxDir: 'D:/From laptop'),
    );
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-devices')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-devices')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work laptop'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Inbox for this device'));
    await tester.pumpAndSettle();
    expect(find.text('D:/From laptop'), findsOneWidget);
    expect(find.text('Like the app default'), findsWidgets);
    await tester.tap(find.byKey(const Key('reset-Inbox for this device')));
    await tester.pumpAndSettle();
    expect(find.text('D:/From laptop'), findsNothing);
    expect((await state.node.deviceFolders(FakeIds.laptop)).inboxDir, isNull);
  });
}

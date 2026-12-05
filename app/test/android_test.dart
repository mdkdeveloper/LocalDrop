import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/app.dart';
import 'package:localdrop/node/fake_node.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/platform/android.dart';
import 'package:localdrop/platform/permissions.dart';
import 'package:localdrop/state/app_state.dart';
import 'package:localdrop/theme/theme.dart';
import 'package:localdrop/ui/android_folders.dart';
import 'package:localdrop/ui/perms_screen.dart';
import 'package:localdrop/ui/share_screen.dart';
import 'package:material_ui/material_ui.dart';

import 'state_test.dart' show joined, pumpEvents;

class FakePermissions implements Permissions {
  final allowed = <PermKind>{PermKind.nearby};
  final asked = <PermKind>[];

  /// Whether [request] grants.
  var grant = true;

  @override
  Future<bool> granted(PermKind kind) async => allowed.contains(kind);

  @override
  Future<bool> request(PermKind kind) async {
    asked.add(kind);
    if (!grant) return false;
    allowed.add(kind);
    return true;
  }
}

/// Only [id] is active; every other job is finished.
void onlyActive(AppState s, String id, JobState state) {
  for (final j in s.jobs.values.toList()) {
    s.apply(JobStateChanged(j.id, JobState.completed));
  }
  s.apply(JobStateChanged(id, state));
}

void main() {
  group('service notification', () {
    test('a running job: direction, peer, progress and Pause', () async {
      final s = await joined();
      onlyActive(s, FakeIds.photos, JobState.inProgress);
      final total = s.jobs[FakeIds.photos]!.bytesTotal;
      s.apply(JobProgress(FakeIds.photos, total ~/ 4, total, 0));
      final j = s.jobs[FakeIds.photos]!;
      final c = AndroidShell.serviceContent(s)!;
      final verb = j.direction == Direction.outgoing ? 'Sending' : 'Receiving';
      expect(c.title, startsWith('$verb ${j.name} '));
      expect(c.title, endsWith(s.nameOf(j.peer)));
      expect(c.progress, 25);
      expect(c.canPause, isTrue);
    });

    test('only waiting jobs: a count and who they wait for', () async {
      final s = await joined();
      onlyActive(s, FakeIds.photos, JobState.waiting);
      final c = AndroidShell.serviceContent(s)!;
      expect(c.title, '1 transfer waiting');
      expect(c.text, contains(s.nameOf(s.jobs[FakeIds.photos]!.peer)));
      expect(c.progress, isNull);
    });

    test('nothing left, or Run in background off: no service', () async {
      final s = await joined();
      onlyActive(s, FakeIds.photos, JobState.completed);
      expect(AndroidShell.serviceContent(s), isNull);

      s.apply(const JobStateChanged(FakeIds.photos, JobState.inProgress));
      expect(AndroidShell.serviceContent(s), isNotNull);
      await s.setPrefs(s.prefs.copyWith(runInBackground: false));
      await pumpEvents();
      expect(AndroidShell.serviceContent(s), isNull);
    });
  });

  test('joining on a phone asks for permissions before the shell', () async {
    final s = AppState(
      FakeNode(speed: 0),
      platform: const PlatformCaps(isDesktop: false, permissions: true),
    );
    await s.join(
      groupName: 'home',
      password: 'correct-horse',
      deviceName: 'Pixel 8',
      trustThisNetwork: true,
    );
    expect(s.askPermissions, isTrue);
    s.permissionsDone();
    expect(s.askPermissions, isFalse);

    final desktop = await joined();
    expect(desktop.askPermissions, isFalse);
  });

  testWidgets('perms: each row asks on its own, Continue goes on', (
    tester,
  ) async {
    final fake = FakePermissions();
    permissions = fake;
    var done = false;
    final s = AppState(FakeNode(speed: 0));
    await tester.pumpWidget(
      AppScope(
        state: s,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: PermsScreen(onDone: () => done = true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const Key('perm-nearby')),
        matching: find.text('Allowed'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('allow-notifications')), findsOneWidget);
    expect(find.byKey(const Key('allow-background')), findsOneWidget);

    await tester.tap(find.byKey(const Key('allow-notifications')));
    await tester.pumpAndSettle();
    expect(fake.asked, [PermKind.notifications]);
    expect(find.byKey(const Key('allow-notifications')), findsNothing);
    expect(find.byKey(const Key('allow-background')), findsOneWidget);

    await tester.tap(find.byKey(const Key('perms-continue')));
    expect(done, isTrue);
  });

  testWidgets('share: pick a device, Send imports and sends, then closes', (
    tester,
  ) async {
    final s = (await tester.runAsync(joined))!;
    final imported = <String>[];
    s.share(const [
      PickedFile('content://a', 'IMG_1.jpg', 2000000),
      PickedFile('content://t', 'Trip', 9000000, count: 12, folder: true),
    ]);
    final before = s.jobs.length;
    await tester.pumpWidget(
      AppScope(
        state: s,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Builder(
            builder: (context) => ShareScreen(
              AppScope.of(context).shared,
              importer: (items) async {
                imported.addAll(items.map((i) => i.uri));
                return ['/out/IMG_1.jpg', '/out/Trip'];
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Send 2 items'), findsOneWidget);
    expect(find.textContaining('13 files · '), findsOneWidget);
    final send = find.byKey(const Key('share-send'));
    // The only device that is here is picked for the user.
    expect(s.onlineDevices, hasLength(1));
    expect(tester.widget<ButtonStyleButton>(send).onPressed, isNotNull);

    await tester.tap(find.byKey(const Key('share-to-${FakeIds.laptop}')));
    await tester.pump();
    await tester.tap(send);
    // The button spins while it works: no pumpAndSettle.
    for (var i = 0; i < 20 && s.shared.isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(imported, ['content://a', 'content://t']);
    expect(s.shared, isEmpty);
    expect(s.jobs.length, before + 1);
  });

  testWidgets('share: an unreadable file shows why and stays', (tester) async {
    final s = (await tester.runAsync(joined))!;
    s.share(const [PickedFile('content://gone', 'a.txt', 1)]);
    await tester.pumpWidget(
      AppScope(
        state: s,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: ShareScreen(
            s.shared,
            importer: (_) async =>
                throw PlatformException(code: 'import', message: 'denied'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('share-to-${FakeIds.laptop}')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('share-send')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('share-error')), findsOneWidget);
    expect(find.textContaining('denied'), findsOneWidget);
    expect(s.shared, hasLength(1));
  });

  test('share: Cancel drops what was shared', () async {
    final s = await joined();
    s.share(const [PickedFile('content://a', 'a.txt', 1)]);
    expect(s.shared, hasLength(1));
    s.clearShared();
    expect(s.shared, isEmpty);
  });

  test('Android writes only in Download and Documents of a volume', () {
    for (final p in [
      '/storage/emulated/0/Download',
      '/storage/emulated/0/Documents/apk',
      '/storage/1A2B-3C4D/Documents/apk/sub',
      '/storage/emulated/10/Download/LocalDrop',
    ]) {
      expect(androidWritable(p), isTrue, reason: p);
    }
    for (final p in [
      '/storage/emulated/0/DCIM/Camera',
      '/storage/emulated/0/apk',
      '/storage/1A2B-3C4D/Music',
      '/storage/emulated/0/DocumentsX',
      '/data/user/0/dev.localdrop.localdrop/files',
    ]) {
      expect(androidWritable(p), isFalse, reason: p);
    }
  });

  group('choosing a folder on Android', () {
    late FakePermissions fake;
    String? picked;

    setUp(() {
      fake = FakePermissions();
      permissions = fake;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('localdrop/android'), (
            call,
          ) async {
            expect(call.method, 'pickPath');
            return picked;
          });
    });
    tearDown(() {
      permissions = SystemPermissions();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('localdrop/android'),
            null,
          );
    });

    Future<(AppState, String?)> choose(WidgetTester tester) async {
      final s = AppState(FakeNode(speed: 0));
      String? got;
      await tester.pumpWidget(
        AppScope(
          state: s,
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async => got = await chooseAndroidFolder(context),
                child: const Text('pick'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('pick'));
      await tester.pumpAndSettle();
      return (s, got);
    }

    testWidgets('any folder, after asking for All files access', (
      tester,
    ) async {
      picked = '/storage/emulated/0/apk';
      final (_, got) = await choose(tester);
      expect(got, '/storage/emulated/0/apk');
      expect(fake.asked, [PermKind.files]);
    });

    testWidgets('without All files access only Download and Documents', (
      tester,
    ) async {
      fake.grant = false;
      picked = '/storage/emulated/0/apk';
      var (s, got) = await choose(tester);
      expect(got, isNull);
      expect(s.lastError, contains('All files access'));

      picked = '/storage/1A2B-3C4D/Documents/apk';
      (s, got) = await choose(tester);
      expect(got, picked);
    });

    testWidgets('cancelled: nothing asked', (tester) async {
      picked = null;
      final (_, got) = await choose(tester);
      expect(got, isNull);
      expect(fake.asked, isEmpty);
    });
  });
}

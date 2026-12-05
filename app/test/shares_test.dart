import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/fake_node.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/ui/device_browser.dart';
import 'package:material_ui/material_ui.dart';

import 'widget_test.dart' show join, pumpApp;

void main() {
  testWidgets('desktop: own shared folder appears and its settings save', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1280, 800));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await state.node.addShare(
      'Photos',
      'C:/Users/me/Pictures',
      const [],
      const ShareOverrides(upload: true),
    );

    await tester.tap(find.text('Shared folders').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('share-Photos')), findsOneWidget);
    expect(find.text('Upload'), findsOneWidget);

    await tester.tap(find.byKey(const Key('share-Photos')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('share-name')), 'Pictures');
    await tester.tap(find.byKey(const Key('save-share')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('share-Pictures')), findsOneWidget);
    expect((await state.node.shares()).single.name, 'Pictures');
  });

  testWidgets('phone: browse the laptop\'s Photos and delete a file', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(390, 844));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work laptop').first);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('remote-share-Photos')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('remote-share-Photos')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('entry-2024')), findsOneWidget);
    await tester.tap(find.byKey(const Key('entry-2024')));
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsOneWidget);

    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('entry-IMG_0001.jpg')),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Trash on Work laptop'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsNothing);
    final page = await state.node.listDir(
      FakeIds.laptop,
      'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1',
      '2024',
    );
    expect(page.entries.map((e) => e.name), isNot(contains('IMG_0001.jpg')));
  });

  testWidgets(
    'desktop: my folders on the left, the laptop\'s on the right, in place',
    (tester) async {
      final state = await pumpApp(tester, size: const Size(1400, 900));
      await join(tester);
      await tester.tap(find.text('Decline'));
      await tester.pumpAndSettle();
      final mine = Directory.systemTemp.createTempSync('ld-split-');
      addTearDown(() => mine.deleteSync(recursive: true));
      File('${mine.path}${Platform.pathSeparator}report.pdf')
          .writeAsStringSync('x');
      await state.node.addShare(
        'Work',
        mine.path,
        const [],
        const ShareOverrides(),
      );

      await tester.tap(find.text('Work laptop').first);
      await tester.pumpAndSettle();
      // Split view: this computer on the left, the laptop on the right.
      expect(find.byType(DeviceBrowser), findsOneWidget);
      expect(find.byKey(const Key('local-shared')), findsOneWidget);
      expect(find.byKey(const Key('remote-share-Photos')), findsOneWidget);
      expect(find.byKey(const Key('remote-inbox')), findsOneWidget);

      // Folders of the laptop open inside the pane, not as a new page.
      await tester.tap(find.byKey(const Key('remote-share-Photos')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('entry-2024')));
      await tester.pumpAndSettle();
      expect(find.text('IMG_0001.jpg'), findsOneWidget);
      expect(find.byType(DeviceBrowser), findsOneWidget);
      expect(find.byType(BackButton), findsNothing);

      // My shared folder on the left.
      await tester.tap(find.byKey(const Key('local-shared')));
      await tester.pumpAndSettle();
      // Real file system reads: let them run outside the fake clock.
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('local-share-Work')));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('local-entry-report.pdf')), findsOneWidget);

      // Download a laptop file into it.
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('entry-IMG_0001.jpg')),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('download-here')));
      await tester.pumpAndSettle();
      final jobs = await state.node.jobs();
      expect(
        jobs.where(
          (j) => j.direction == Direction.incoming && j.name == 'IMG_0001.jpg',
        ),
        isNotEmpty,
      );

      // Send my file into the laptop's 2024 folder.
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('local-entry-report.pdf')),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('send-there')));
      await tester.pumpAndSettle();
      expect(
        (await state.node.jobs()).where(
          (j) => j.direction == Direction.outgoing && j.name == 'report.pdf',
        ),
        isNotEmpty,
      );

      // Remote only.
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('local-shared')), findsNothing);
      expect(find.text('IMG_0001.jpg'), findsOneWidget);
      browseMode.value = BrowseMode.split;
    },
  );

  testWidgets('backups: restore keeps the set, delete removes it', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1280, 800));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-backups')),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.byKey(const Key('settings-backups')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Replaced by Work laptop'), findsOneWidget);

    final first = (await state.node.backups()).first;
    await tester.tap(find.byKey(Key('set-${first.name}')));
    await tester.pumpAndSettle();
    expect(find.text('2024/IMG_0144.jpg'), findsOneWidget);
    await tester.tap(find.text('Restore set'));
    await tester.pumpAndSettle();
    expect(find.text('Keep this backup set'), findsOneWidget);
    await tester.tap(find.text('Restore 3 files'));
    await tester.pumpAndSettle();
    expect((await state.node.backups()).length, 2);

    await tester.tap(find.text('Delete set'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect((await state.node.backups()).length, 1);
  });
}

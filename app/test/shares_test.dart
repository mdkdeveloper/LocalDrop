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

    // Desktop: a tab of Settings (`d-settings`), not a sidebar item.
    expect(find.text('Shared folders'), findsNothing);
    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tab-folders')));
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
    // Two tabs, this phone and the laptop (`files-root`); the laptop's is open.
    expect(find.byKey(const Key('tab-left')), findsOneWidget);
    expect(find.text('Right · online'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('remote-share-Photos')));
    await tester.pumpAndSettle();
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
    // `cmd_bar` of `files-remote`.
    expect(find.textContaining('1 selected'), findsOneWidget);
    expect(find.byKey(const Key('copy-left')), findsOneWidget);
    await tester.tap(find.byKey(const Key('delete-remote')));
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
      // Columns of `d-split`.
      expect(find.text('Modified'), findsOneWidget);
      expect(find.text('JPEG image'), findsWidgets);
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
    },
  );

  testWidgets('desktop: search in place, rename, open, hide the sidebar', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1400, 900));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work laptop').first);
    await tester.pumpAndSettle();
    state.layout.browseMode = BrowseMode.remote;
    await tester.pumpAndSettle();
    expect(find.text('Your access'), findsOneWidget);

    // Search shows its results in place (`d-search`).
    await tester.enterText(find.byKey(const Key('browse-search')), 'img');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.textContaining('results for “img”'), findsOneWidget);
    expect(find.byType(Dialog), findsNothing);
    final hit = find.byKey(const Key('hit-2024/IMG_0001.jpg'));
    expect(hit, findsOneWidget);
    await tester.tap(find.descendant(of: hit, matching: find.byType(Checkbox)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('show-in-folder')));
    await tester.pumpAndSettle();
    expect(find.text('IMG_0002.jpg'), findsOneWidget);

    // Rename the selected file.
    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('entry-IMG_0001.jpg')),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rename-remote')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'first.jpg');
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await tester.pumpAndSettle();
    expect(find.text('first.jpg'), findsOneWidget);
    final page = await state.node.listDir(
      FakeIds.laptop,
      'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1',
      '2024',
    );
    expect(page.entries.map((e) => e.name), contains('first.jpg'));

    // Open the one selected folder.
    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('entry-Italy')),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-remote')));
    await tester.pumpAndSettle();
    expect(find.text('pisa.jpg'), findsOneWidget);

    // The sidebar collapses to icons and comes back.
    expect(find.text('Transfers'), findsWidgets);
    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('Living room PC'), findsNothing);
    expect(find.byTooltip('Transfers'), findsOneWidget);
    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('Living room PC'), findsOneWidget);
    // Let the layout save run.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('backups: restore keeps the set, delete removes it', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1280, 800));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tab-backups')));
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

  testWidgets('phone: history page, settings sections, inbox under folders', (
    tester,
  ) async {
    await pumpApp(tester, size: const Size(390, 844));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transfers').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history')));
    await tester.pumpAndSettle();
    expect(find.text('Finished transfers on this device'), findsOneWidget);
    expect(find.byKey(const Key('history-problems')), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    expect(find.text('GENERAL'), findsOneWidget);
    expect(find.text('APP DEFAULTS'), findsOneWidget);

    await tester.tap(find.text('Folders').last);
    await tester.pumpAndSettle();
    expect(find.text('RECEIVING'), findsOneWidget);
  });
}

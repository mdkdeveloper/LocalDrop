import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/state/view_layout.dart';
import 'package:localdrop/theme/theme.dart';
import 'package:localdrop/ui/close_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'widget_test.dart' show join, pumpApp;

const _remoteFull = ColumnsKey(
  mode: BrowseMode.split,
  remote: true,
  sidebarCollapsed: false,
);

Future<void> _openPhotos2024(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('remote-share-Photos')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('entry-2024')));
  await tester.pumpAndSettle();
}

void main() {
  test('view layout survives a round trip and ignores junk', () {
    final a = ViewLayout()
      ..sidebarCollapsed = true
      ..browseMode = BrowseMode.remote
      ..setColumns(
        _remoteFull,
        const ColumnPrefs()
            .withVisible(const [FileColumn.modified, FileColumn.size])
            .withWidth(FileColumn.size, 2000),
      );
    final b = ViewLayout()..load(a.toJson());
    expect(b.sidebarCollapsed, isTrue);
    expect(b.browseMode, BrowseMode.remote);
    final p = b.columns(_remoteFull);
    // Kept in the table's order; widths are clamped.
    expect(p.visible, [FileColumn.size, FileColumn.modified]);
    expect(p.widthOf(FileColumn.size), FileColumn.maxWidth);
    // Another list keeps the defaults.
    final other = b.columns(
      const ColumnsKey(
        mode: BrowseMode.split,
        remote: false,
        sidebarCollapsed: false,
      ),
    );
    expect(other.visible, isNull);
    expect(other.shown(600), FileColumn.values);

    final c = ViewLayout()..load('{not json');
    expect(c.sidebarCollapsed, isFalse);
  });

  testWidgets('desktop: home, F5, the Delete key and columns per view', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1500, 900));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work laptop').first);
    await tester.pumpAndSettle();
    await _openPhotos2024(tester);
    expect(find.text('IMG_0001.jpg'), findsOneWidget);

    // Home: back to the laptop's shared folders.
    await tester.tap(find.byKey(const Key('pane-home')).last);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('remote-share-Photos')), findsOneWidget);
    await _openPhotos2024(tester);

    // Delete key: the same confirmation as the button.
    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('entry-IMG_0001.jpg')),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.text('Delete 1 item?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsNothing);

    // F5 and the Refresh button read the folder again.
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pumpAndSettle();
    expect(find.text('IMG_0002.jpg'), findsOneWidget);
    await tester.tap(find.byKey(const Key('pane-refresh')).last);
    await tester.pumpAndSettle();
    expect(find.text('IMG_0002.jpg'), findsOneWidget);

    // Right-click the titles: hide Type.
    expect(find.text('JPEG image'), findsWidgets);
    await tester.tap(
      find.byKey(const Key('columns-header')).last,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Split · Work laptop'), findsOneWidget);
    await tester.tap(find.byKey(const Key('column-type')));
    await tester.pumpAndSettle();
    expect(find.text('JPEG image'), findsNothing);
    expect(state.layout.columns(_remoteFull).visible, [
      FileColumn.size,
      FileColumn.modified,
    ]);

    // Drag the left edge of Size to make it wider.
    await tester.drag(
      find.byKey(const Key('column-grip-size')).last,
      const Offset(-80, 0),
    );
    await tester.pumpAndSettle();
    expect(
      state.layout.columns(_remoteFull).widthOf(FileColumn.size),
      greaterThan(FileColumn.size.width + 40),
    );

    // The collapsed sidebar has its own layout: Type is back there.
    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('JPEG image'), findsWidgets);
    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('JPEG image'), findsNothing);

    // Saved with the node's settings.
    await tester.pump(const Duration(seconds: 1));
    expect(await state.node.uiLayout(), contains('split.remote.full'));

    // Reset brings Type back.
    await tester.tap(
      find.byKey(const Key('columns-header')).last,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('columns-reset')));
    await tester.pumpAndSettle();
    expect(find.text('JPEG image'), findsWidgets);
  });

  testWidgets('desktop: the collapsed sidebar keeps its icons', (tester) async {
    final state = await pumpApp(tester, size: const Size(1400, 900));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    expect(find.text('Living room PC'), findsOneWidget);
    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pumpAndSettle();
    expect(state.layout.sidebarCollapsed, isTrue);
    expect(find.text('Living room PC'), findsNothing);
    expect(find.byTooltip('Settings'), findsOneWidget);
    expect(find.byTooltip('Expand sidebar'), findsOneWidget);
    // Settings opens from the rail and the rail stays.
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Expand sidebar'), findsOneWidget);
  });

  testWidgets('desktop: sidebar icons keep their place while it animates', (
    tester,
  ) async {
    await pumpApp(tester, size: const Size(1400, 900));
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    Offset settings() =>
        tester.getCenter(find.byIcon(Icons.settings_outlined).first);
    Offset transfers() => tester.getCenter(find.byIcon(Icons.swap_vert).first);
    final s0 = settings(), t0 = transfers();

    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    // Mid-animation: narrower, but no icon moved.
    expect(settings(), s0);
    expect(transfers(), t0);
    await tester.pumpAndSettle();
    expect(settings(), s0);
    expect(transfers(), t0);

    await tester.tap(find.byKey(const Key('sidebar-toggle')));
    await tester.pump(const Duration(milliseconds: 80));
    expect(settings(), s0);
    await tester.pumpAndSettle();
    expect(settings(), s0);
    expect(transfers(), t0);
    // Let the layout save run.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('closing asks: tray or quit, remembered on request', (
    tester,
  ) async {
    CloseChoice? got;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async =>
                got = await showCloseDialog(context),
            child: const Text('close'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('close'));
    await tester.pumpAndSettle();
    expect(find.text('Close LocalDrop?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('close-quit')));
    await tester.tap(find.byKey(const Key('close-remember')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('close-confirm')));
    await tester.pumpAndSettle();
    expect(got, (action: CloseAction.quit, remember: true));

    // Cancel: nothing chosen.
    got = null;
    await tester.tap(find.text('close'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(got, isNull);
  });

  testWidgets('busy close dialog: cancel, tray or quit', (tester) async {
    CloseAction? got;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => got = await showBusyCloseDialog(
              context,
              running: 1,
              waiting: 3,
            ),
            child: const Text('close'),
          ),
        ),
      ),
    );
    for (final (key, want) in [
      ('busy-cancel', null),
      ('busy-tray', CloseAction.tray),
      ('busy-quit', CloseAction.quit),
    ]) {
      got = CloseAction.ask;
      await tester.tap(find.text('close'));
      await tester.pumpAndSettle();
      expect(find.text('Transfers in progress'), findsOneWidget);
      expect(
        find.textContaining(
          '1 transfer is in progress and 3 transfers are scheduled',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
      expect(got, want);
    }
  });
}

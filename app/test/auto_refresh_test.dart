import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/fake_node.dart';
import 'package:material_ui/material_ui.dart';

import 'widget_test.dart' show join, pumpApp;

const _photos = 'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1';

/// A row of the list, built though maybe scrolled out of the short pane.
Finder _row(String name) => find.text(name, skipOffstage: false);

void main() {
  testWidgets('desktop: an upload into the folder shown appears by itself', (
    tester,
  ) async {
    final state = await pumpApp(tester, size: const Size(1500, 900));
    final node = state.node as FakeNode;
    await join(tester);
    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work laptop').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('remote-share-Photos')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('entry-2024')));
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsOneWidget);

    // Into the folder shown: listed as soon as the transfer is over.
    final id = await node.sendToShare(FakeIds.laptop, _photos, '2024', [
      '/home/me/beach.jpg',
    ]);
    await tester.pumpAndSettle();
    expect(_row('beach.jpg'), findsNothing);
    node.finishJob(id);
    await tester.pumpAndSettle();
    expect(_row('beach.jpg'), findsOneWidget);

    // Elsewhere: this folder is left as it is.
    final other = await node.sendToShare(FakeIds.laptop, _photos, '2023', [
      '/home/me/old.jpg',
    ]);
    await tester.pumpAndSettle();
    node.finishJob(other);
    await tester.pumpAndSettle();
    expect(_row('old.jpg'), findsNothing);

    // While a dialog covers the browser, it waits; closing it shows the file at once,
    // although the folder was read less than a minute ago.
    final late = await node.sendToShare(FakeIds.laptop, _photos, '2024', [
      '/home/me/sunset.jpg',
    ]);
    await tester.pumpAndSettle();
    showDialog<void>(
      context: tester.element(_row('beach.jpg')),
      builder: (ctx) => AlertDialog(
        content: TextButton(
          key: const Key('close-test-dialog'),
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Close'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    node.finishJob(late);
    await tester.pumpAndSettle();
    expect(_row('sunset.jpg'), findsNothing);
    await tester.tap(find.byKey(const Key('close-test-dialog')));
    await tester.pumpAndSettle();
    expect(_row('sunset.jpg'), findsOneWidget);
  });
}

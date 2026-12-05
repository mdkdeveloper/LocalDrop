import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'node/fake_node.dart';
import 'node/node_client.dart';
import 'node/rust_node.dart';
import 'platform/desktop.dart';
import 'state/app_state.dart';

/// The app runs on the real node (`localdrop-node` through flutter_rust_bridge).
///
/// - `--dart-define=NODE=fake` plays the scripted demo instead (no network, also on web);
///   `--dart-define=FAKE_SPEED=4` plays it faster.
/// - `--dart-define=LOCALDROP_HOME=<folder>` uses another state folder, e.g. to run a
///   second instance next to the CLI on one computer.
/// - `--hidden` (the login item passes it) starts in the tray without a window.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  const kind = String.fromEnvironment('NODE', defaultValue: 'real');
  const home = String.fromEnvironment('LOCALDROP_HOME');
  final NodeClient node;
  if (kind == 'fake') {
    const speed = int.fromEnvironment('FAKE_SPEED', defaultValue: 1);
    node = FakeNode(speed: speed);
  } else {
    await RustNode.init();
    node = RustNode(home: home.isEmpty ? null : home);
  }
  final desktop = desktopIntegrations;
  final state = AppState(node, platform: desktop ? desktopCaps() : null);
  await state.restore();
  runApp(LocalDropApp(state: state));
  if (desktop) {
    final shell = await DesktopShell.start(state);
    if (args.contains(hiddenArg)) {
      // Windows starts hidden already; elsewhere hide now. Not joined yet: the
      // join screen is needed, so show it after all.
      state.joined ? shell?.hideWindow() : shell?.showWindow();
    }
  }
}

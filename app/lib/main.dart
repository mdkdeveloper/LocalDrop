import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import 'app.dart';
import 'node/fake_node.dart';
import 'node/node_client.dart';
import 'node/rust_node.dart';
import 'platform/android.dart';
import 'platform/desktop.dart';
import 'platform/permissions.dart';
import 'state/app_state.dart';

/// The app runs on the real node (`localdrop-node` through flutter_rust_bridge).
///
/// - `--dart-define=NODE=fake` plays the scripted demo instead (no network, also on web);
///   `--dart-define=FAKE_SPEED=4` plays it faster.
/// - `--dart-define=LOCALDROP_HOME=<folder>` uses another state folder, e.g. to run a
///   second instance next to the CLI on one computer.
/// - `--hidden` (the login item passes it) starts in the tray without a window.
///
/// On Android the engine belongs to the application, not the window
/// (`LocalDropApp.kt`): this runs once per process, also when the service brings it up.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  const kind = String.fromEnvironment('NODE', defaultValue: 'real');
  const home = String.fromEnvironment('LOCALDROP_HOME');
  final android = androidIntegrations ? await AndroidInfo.load() : null;
  if (android != null) {
    (permissions as SystemPermissions).sdk = android.sdk;
  }
  final NodeClient node;
  if (kind == 'fake') {
    const speed = int.fromEnvironment('FAKE_SPEED', defaultValue: 1);
    node = FakeNode(speed: speed);
  } else {
    await RustNode.init();
    if (android != null) RustNode.setFileKey(android.fileKey);
    final form = _mobileFormFactor();
    if (form != null) RustNode.setFormFactor(form);
    node = RustNode(
      home: home.isNotEmpty ? home : android?.home,
      defaultInbox: android?.inbox,
    );
  }
  final desktop = desktopIntegrations;
  final state = AppState(
    node,
    platform: desktop
        ? desktopCaps()
        : android != null
        ? androidCaps(android)
        : null,
  );
  await state.restore();
  runApp(LocalDropApp(state: state));
  if (android != null) {
    await AndroidShell.start(
      state,
      wifiName: kind == 'fake' ? (_) {} : RustNode.setWifiName,
    );
  }
  if (desktop) {
    final shell = await DesktopShell.start(state);
    if (args.contains(hiddenArg)) {
      // Windows starts hidden already; elsewhere hide now. Not joined yet: the
      // join screen is needed, so show it after all.
      state.joined ? shell?.hideWindow() : shell?.showWindow();
    }
  }
}

/// Phones and tablets: which one this is, by the screen's shorter side (600 dp and up
/// is a tablet, as in Material's window classes). Uses the display, not a window: on
/// Android the service can start the app without one. Null on desktops, where the core
/// knows laptop from desktop.
String? _mobileFormFactor() {
  if (defaultTargetPlatform != TargetPlatform.android &&
      defaultTargetPlatform != TargetPlatform.iOS) {
    return null;
  }
  final displays = WidgetsBinding.instance.platformDispatcher.displays;
  if (displays.isEmpty) return null;
  final d = displays.first;
  return (d.size / d.devicePixelRatio).shortestSide >= 600 ? 'tablet' : 'phone';
}

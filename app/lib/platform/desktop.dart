import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as win;

import '../app.dart' show appNavigatorKey;
import '../node/models.dart';
import '../state/app_state.dart';
import '../ui/close_dialog.dart';
import '../ui/format.dart' show formatBytes;
import 'notifier.dart';

/// Started at login: the window stays hidden, LocalDrop sits in the tray.
const hiddenArg = '--hidden';

/// Whether this is a desktop build with the M6b integrations.
bool get desktopIntegrations =>
    !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

/// What the desktop integrations can do here, for [AppState.platform].
PlatformCaps desktopCaps() => PlatformCaps(
  isDesktop: true,
  loginItem: LaunchAtLogin.isSupported(),
  background: true,
);

/// Tray / menu bar icon and menu (`d-tray`), keeping LocalDrop running when the window
/// is closed, the login item, and system notifications (docs/platforms.md#desktop-tray-and-notifications).
class DesktopShell {
  DesktopShell._(this.state, this._window);

  final AppState state;
  final win.Window _window;
  tray.TrayIcon? _tray;
  tray.Menu? _menu;
  String _menuSignature = '';
  Timer? _menuTimer;
  late final _notes = SystemNotifier(
    state,
    inFront: () => _window.isVisible && _window.isFocused,
    bringToFront: showWindow,
  );
  bool _toldAboutTray = false;
  bool? _loginApplied;
  bool _quitting = false;
  bool _asking = false;
  int? _closeMode;

  /// Windows: a close request can't be cancelled from Dart there, so the runner acts
  /// on it itself: 0 closes, 1 hides to the tray, 2 asks Dart (`closeRequested`); see
  /// `windows/runner/flutter_window.cpp`.
  static const _runner = MethodChannel('localdrop/window');

  /// Sets everything up once the state is ready. Returns `null` off desktop.
  static Future<DesktopShell?> start(AppState state) async {
    if (!desktopIntegrations) return null;
    final window = win.WindowManager.instance.getCurrent();
    if (window == null) return null;
    final shell = DesktopShell._(state, window);
    if (Platform.isWindows) {
      _runner.setMethodCallHandler((call) async {
        if (call.method == 'hiddenToTray') shell._hiddenToTray();
        if (call.method == 'closeRequested') unawaited(shell._onClose());
      });
    } else {
      window.addListener(shell._onWindowEvent);
    }
    shell._setUpTray();
    await shell._notes.start();
    state.addListener(shell._onState);
    shell._onState();
    return shell;
  }

  // -- window --------------------------------------------------------------------------

  void showWindow() {
    if (_window.isMinimized) _window.restore();
    _window.show();
    _window.focus();
  }

  void hideWindow() => _window.hide();

  FutureOr<void> _onWindowEvent(win.WindowEvent e) {
    if (e is! win.WindowCloseRequestedEvent || _quitting) return null;
    e.request.cancel();
    unawaited(_onClose());
    return null;
  }

  /// The window's close button (`d-close`): ask, hide to the tray or quit, as
  /// Settings › General says. Not joined yet: nothing runs in the background, quit.
  /// Set to ask or quit while transfers run or wait their turn: asks Cancel / tray /
  /// quit instead.
  Future<void> _onClose() async {
    if (_quitting || _asking) return;
    if (!state.joined) return quit();
    var action = state.prefs.closeAction;
    final busy = state.runningCount + state.waitingCount > 0;
    if (action == CloseAction.ask && !busy) {
      final context = appNavigatorKey.currentContext;
      if (context == null) return _toTray();
      _asking = true;
      final CloseChoice? choice;
      try {
        choice = await showCloseDialog(context);
      } finally {
        _asking = false;
      }
      if (choice == null) return;
      action = choice.action;
      if (choice.remember) {
        await state.setPrefs(state.prefs.copyWith(closeAction: action));
      }
    } else if (action != CloseAction.tray && busy) {
      final context = appNavigatorKey.currentContext;
      if (context == null) return _toTray();
      _asking = true;
      final CloseAction? choice;
      try {
        choice = await showBusyCloseDialog(
          context,
          running: state.runningCount,
          waiting: state.waitingCount,
        );
      } finally {
        _asking = false;
      }
      if (choice == null) return;
      action = choice;
    }
    action == CloseAction.quit ? await quit() : _toTray();
  }

  void _toTray() {
    _window.hide();
    _hiddenToTray();
  }

  void _hiddenToTray() {
    if (!_toldAboutTray) {
      _toldAboutTray = true;
      _notes.showPlain(
        0,
        'LocalDrop is still running',
        'Queued files keep going out. Quit from the tray icon.',
      );
    }
  }

  /// *Quit*: stops the node (queues wait for the next start) and closes the app.
  Future<void> quit() async {
    _quitting = true;
    // Gone from the screen at once; the cleanup below finishes out of sight.
    _window.hide();
    _menuTimer?.cancel();
    await state.flushLayout();
    await _notes.dispose();
    _tray?.dispose();
    try {
      await state.node.dispose().timeout(const Duration(seconds: 5));
    } catch (_) {}
    exit(0);
  }

  // -- state ---------------------------------------------------------------------------

  void _onState() {
    _applyLoginItem();
    final mode = !state.joined
        ? 0
        : state.prefs.closeAction == CloseAction.tray
        ? 1
        : 2;
    if (Platform.isWindows && mode != _closeMode && !_quitting) {
      _closeMode = mode;
      unawaited(_runner.invokeMethod<void>('setCloseMode', mode));
    }
    // Progress arrives ~4/s; the menu is rebuilt at most once a second.
    _menuTimer ??= Timer(const Duration(seconds: 1), () {
      _menuTimer = null;
      _refreshMenu();
    });
  }

  void _applyLoginItem() {
    if (!state.platform.loginItem || !state.joined) return;
    final want = state.prefs.launchAtLogin;
    if (_loginApplied == want) return;
    _loginApplied = want;
    final item = LaunchAtLogin.createWithIdAndDisplayName(
      'LocalDrop',
      'LocalDrop',
    );
    if (item == null) return;
    try {
      item.setProgram(Platform.resolvedExecutable, [hiddenArg]);
      want ? item.enable() : item.disable();
    } catch (e) {
      state.reportError("Couldn't change Launch at login: $e");
    } finally {
      item.dispose();
    }
  }

  // -- tray ----------------------------------------------------------------------------

  void _setUpTray() {
    final icon = tray.TrayIcon.create();
    if (icon == null) return;
    _tray = icon
      ..icon = tray.ImageAsset.fromAsset('assets/tray.png')
      ..setTooltip('LocalDrop');
    icon.addListener((e) {
      if (e is tray.TrayIconClickedEvent ||
          e is tray.TrayIconDoubleClickedEvent) {
        showWindow();
      }
    });
    icon.setContextMenuTrigger(tray.ContextMenuTrigger.rightClicked);
    icon.setVisible(true);
    _refreshMenu();
  }

  /// The tray menu as label lines; the native menu is rebuilt only when they change.
  @visibleForTesting
  static List<TrayEntry> menuEntries(AppState s) {
    final g = s.group;
    final running = s.runningJobs;
    return [
      TrayEntry.label(
        g == null ? 'LocalDrop' : 'LocalDrop · ${g.name} · ${g.fingerprint}',
      ),
      const TrayEntry.separator(),
      if (g != null) ...[
        TrayEntry(
          'discovery',
          s.discoveryOn
              ? s.searchingLabel == null
                    ? 'Discovery: on, no trusted network'
                    : 'Discovery: searching on ${s.searchingLabel}'
              : 'Discovery: off',
          checked: s.discoveryOn,
        ),
        const TrayEntry.separator(),
        if (s.onlineDevices.isNotEmpty) ...[
          const TrayEntry.label('Online'),
          for (final d in s.onlineDevices)
            TrayEntry('device:${d.id}', _deviceLine(s, d, running)),
          const TrayEntry.separator(),
        ],
      ],
      const TrayEntry('open', 'Open LocalDrop'),
      if (g != null) ...[
        const TrayEntry('send', 'Send files…'),
        TrayEntry(
          'pause',
          'Pause all transfers',
          enabled: s.jobs.values.any(
            (j) =>
                j.state == JobState.inProgress || j.state == JobState.waiting,
          ),
        ),
        const TrayEntry('settings', 'Settings'),
      ],
      const TrayEntry.separator(),
      const TrayEntry('quit', 'Quit'),
    ];
  }

  static String _deviceLine(AppState s, DeviceView d, List<JobView> running) {
    final j = running.where((j) => j.peer == d.id).firstOrNull;
    if (j == null) return d.name;
    final verb = j.direction == Direction.outgoing ? 'Sending' : 'Receiving';
    return '${d.name} · $verb ${j.name} · ${(j.fraction * 100).round()}%';
  }

  void _refreshMenu() {
    final icon = _tray;
    if (icon == null || _quitting) return;
    final entries = menuEntries(state);
    final running = state.runningJobs;
    icon.setTooltip(
      running.isEmpty
          ? 'LocalDrop'
          : 'LocalDrop · ${running.length} running · '
                '${formatBytes(running.fold(0, (a, j) => a + j.bytesTotal - j.bytesDone))} left',
    );
    final signature = entries.map((e) => e.toString()).join('\n');
    if (signature == _menuSignature) return;
    _menuSignature = signature;
    final menu = tray.Menu.create();
    if (menu == null) return;
    for (final e in entries) {
      if (e.key == null && e.label == null) {
        menu.addSeparator();
        continue;
      }
      final item = tray.MenuItem.createWithLabelAndType(
        e.label!,
        e.checked == null
            ? tray.MenuItemType.normal
            : tray.MenuItemType.checkbox,
      );
      if (item == null) continue;
      if (e.checked != null) {
        item.state = e.checked!
            ? tray.MenuItemState.checked
            : tray.MenuItemState.unchecked;
      }
      item.isEnabled = e.key != null && e.enabled;
      final key = e.key;
      if (key != null) {
        item.addListener((ev) {
          if (ev is tray.MenuItemClickedEvent) _onMenu(key);
        });
      }
      menu.addItem(item);
    }
    icon.setContextMenu(menu);
    _menu?.dispose();
    _menu = menu;
  }

  void _onMenu(String key) {
    switch (key) {
      case 'discovery':
        unawaited(state.setDiscovery(!state.discoveryOn));
      case 'open':
        showWindow();
      case 'send':
        showWindow();
        state.requestShell(ShellRequest.sendFiles);
      case 'pause':
        unawaited(state.pauseAll());
      case 'settings':
        showWindow();
        state.requestShell(ShellRequest.settings);
      case 'quit':
        unawaited(quit());
      default:
        if (key.startsWith('device:')) {
          showWindow();
          unawaited(
            state.notificationAction(
              AppNotification(
                id: key,
                kind: NotifyKind.deviceBack,
                title: '',
                body: '',
                device: key.substring('device:'.length),
              ),
              NotifyAction.open,
            ),
          );
        }
    }
  }
}

/// One line of the tray menu.
@immutable
class TrayEntry {
  const TrayEntry(this.key, this.label, {this.checked, this.enabled = true});
  const TrayEntry.label(this.label)
    : key = null,
      checked = null,
      enabled = false;
  const TrayEntry.separator()
    : key = null,
      label = null,
      checked = null,
      enabled = false;

  /// `null` for headings and separators.
  final String? key;

  /// `null` for a separator.
  final String? label;

  /// Checkbox item.
  final bool? checked;
  final bool enabled;

  @override
  String toString() => '${key ?? '-'}|${label ?? '---'}|$checked|$enabled';
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../state/app_state.dart';

/// Shows [AppState.notifications] as system notifications (desktop and Android) and
/// sends clicks and buttons back to the state (`notifs`,
/// docs/platforms.md#desktop-tray-and-notifications).
class SystemNotifier {
  SystemNotifier(
    this.state, {
    required this.inFront,
    required this.bringToFront,
  });

  final AppState state;

  /// The app's window is in front: its own dialogs and banners already show it.
  final bool Function() inFront;

  /// Shows the window for a click or a button that needs it.
  final void Function() bringToFront;

  final _plugin = FlutterLocalNotificationsPlugin();
  final _shown = <int, AppNotification>{};
  StreamSubscription<AppNotification>? _sub;
  bool _ready = false;

  /// Android channel for requests and finished jobs (the ongoing service one is native).
  static const _channel = 'events';

  Future<void> start() async {
    try {
      _ready =
          await _plugin.initialize(
            settings: InitializationSettings(
              android: const AndroidInitializationSettings(
                '@drawable/ic_notification',
              ),
              windows: const WindowsInitializationSettings(
                appName: 'LocalDrop',
                appUserModelId: 'LocalDrop.LocalDrop',
                guid: 'c49415fe-185c-4c1c-900e-0cffc6331154',
              ),
              linux: LinuxInitializationSettings(
                defaultActionName: 'Open',
                defaultIcon: AssetsLinuxIcon('assets/tray@2x.png'),
              ),
              macOS: const DarwinInitializationSettings(),
            ),
            onDidReceiveNotificationResponse: _onResponse,
          ) ??
          false;
    } catch (e) {
      debugPrint('notifications unavailable: $e');
      _ready = false;
    }
    _sub = state.notifications.listen(_show);
  }

  Future<void> dispose() async => _sub?.cancel();

  static int _idOf(AppNotification n) => n.id.hashCode & 0x7fffffff;

  void _show(AppNotification n) {
    if (!_ready || inFront()) return;
    final id = _idOf(n);
    _shown[id] = n;
    if (_shown.length > 64) _shown.remove(_shown.keys.first);
    unawaited(
      _plugin.show(
        id: id,
        title: n.title,
        body: n.body,
        payload: '$id',
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            _channel,
            'Requests and finished transfers',
            channelDescription: 'Incoming files, finished jobs, untrusted networks, devices back',
            importance: n.kind == NotifyKind.incoming
                ? Importance.high
                : Importance.defaultImportance,
            priority: n.kind == NotifyKind.incoming
                ? Priority.high
                : Priority.defaultPriority,
            actions: [
              // Buttons that don't open the app would run in a separate isolate
              // without the node; every button opens it.
              for (final (a, label) in n.actions)
                AndroidNotificationAction(
                  '$id|${a.name}',
                  label,
                  showsUserInterface: true,
                ),
            ],
          ),
          windows: WindowsNotificationDetails(
            actions: [
              for (final (a, label) in n.actions)
                WindowsAction(content: label, arguments: '$id|${a.name}'),
            ],
          ),
          linux: LinuxNotificationDetails(
            actions: [
              for (final (a, label) in n.actions)
                LinuxNotificationAction(key: '$id|${a.name}', label: label),
            ],
          ),
        ),
      ),
    );
  }

  /// A notification without buttons ("LocalDrop is still running").
  void showPlain(int id, String title, String body) {
    if (!_ready) return;
    unawaited(_plugin.show(id: id, title: title, body: body, payload: '$id'));
  }

  void _onResponse(NotificationResponse r) {
    final raw = (r.actionId?.isNotEmpty ?? false) ? r.actionId! : r.payload;
    final (n, action) = parseResponse(raw, _shown);
    if (n == null) {
      bringToFront();
      return;
    }
    if (action == NotifyAction.open || action == NotifyAction.review) {
      bringToFront();
    }
    unawaited(state.notificationAction(n, action));
  }

  /// `"<id>"` (the notification was clicked) or `"<id>|<action>"` (a button).
  @visibleForTesting
  static (AppNotification?, NotifyAction) parseResponse(
    String? raw,
    Map<int, AppNotification> shown,
  ) {
    if (raw == null) return (null, NotifyAction.open);
    final parts = raw.split('|');
    final n = shown[int.tryParse(parts.first)];
    final action = parts.length > 1
        ? NotifyAction.values.asNameMap()[parts[1]] ?? NotifyAction.open
        : NotifyAction.open;
    return (n, action);
  }
}

import 'package:permission_handler/permission_handler.dart';

/// The runtime permissions the `perms` screen asks for (docs/platforms.md#mobile-first-run).
enum PermKind { nearby, notifications, background, wifiName, media }

/// Asks the system; replaced by a fake in tests.
abstract class Permissions {
  Future<bool> granted(PermKind kind);

  /// Asks, or opens the app's system settings when Android won't ask again. Returns
  /// whether it is granted now.
  Future<bool> request(PermKind kind);
}

/// The one the app uses (overridden in tests).
Permissions permissions = SystemPermissions();

/// Android through `permission_handler`.
class SystemPermissions implements Permissions {
  /// Android API level; `NEARBY_WIFI_DEVICES` exists from 33 (Android 13).
  int sdk = 0;

  /// Photos, videos and music (13+), or all of storage before that.
  List<Permission> _media() => sdk >= 33
      ? [Permission.photos, Permission.videos, Permission.audio]
      : [Permission.storage];

  Permission? _of(PermKind k) => switch (k) {
    // Several at once: see [granted] and [request].
    PermKind.media => null,
    PermKind.nearby => sdk >= 33 ? Permission.nearbyWifiDevices : null,
    PermKind.notifications => Permission.notification,
    PermKind.background => Permission.ignoreBatteryOptimizations,
    // Android shows the Wi-Fi name only to apps with the precise location permission.
    PermKind.wifiName => Permission.locationWhenInUse,
  };

  @override
  Future<bool> granted(PermKind kind) async {
    if (kind == PermKind.media) {
      for (final p in _media()) {
        if (!(await p.status).isGranted) return false;
      }
      return true;
    }
    final p = _of(kind);
    return p == null || (await p.status).isGranted;
  }

  @override
  Future<bool> request(PermKind kind) async {
    if (kind == PermKind.media) {
      final all = await _media().request();
      if (all.values.any((s) => s.isPermanentlyDenied)) await openAppSettings();
      return all.values.every((s) => s.isGranted);
    }
    final p = _of(kind);
    if (p == null) return true;
    final s = await p.request();
    if (s.isPermanentlyDenied) await openAppSettings();
    return s.isGranted;
  }
}

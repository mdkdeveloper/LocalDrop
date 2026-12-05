import 'package:permission_handler/permission_handler.dart';

/// The runtime permissions the `perms` screen asks for (docs/platforms.md#mobile-first-run).
/// *Wi-Fi name* (location) joins them with the Wi-Fi network callback (M6c2).
enum PermKind { nearby, notifications, background }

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

  Permission? _of(PermKind k) => switch (k) {
    PermKind.nearby => sdk >= 33 ? Permission.nearbyWifiDevices : null,
    PermKind.notifications => Permission.notification,
    PermKind.background => Permission.ignoreBatteryOptimizations,
  };

  @override
  Future<bool> granted(PermKind kind) async {
    final p = _of(kind);
    return p == null || (await p.status).isGranted;
  }

  @override
  Future<bool> request(PermKind kind) async {
    final p = _of(kind);
    if (p == null) return true;
    final s = await p.request();
    if (s.isPermanentlyDenied) await openAppSettings();
    return s.isGranted;
  }
}

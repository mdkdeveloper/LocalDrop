import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../platform/android.dart';
import '../platform/permissions.dart';

/// A folder on Android (docs/platforms.md#android): Android's own folder picker, where
/// a new folder can be made too, then "All files access" so LocalDrop sees and changes
/// every file in it. Without that, only folders in `Download/` and `Documents/` work
/// (and only with LocalDrop's own files). `null` if cancelled or refused; the reason goes
/// to [AppState.reportError].
Future<String?> chooseAndroidFolder(BuildContext context) async {
  final s = AppScope.of(context);
  final String? path;
  try {
    path = await pickAndroidPath();
  } on PlatformException catch (e) {
    s.reportError(e.message ?? "That folder can't be used.");
    return null;
  }
  if (path == null) return null;
  if (await permissions.granted(PermKind.files) ||
      await permissions.request(PermKind.files) ||
      androidWritable(path)) {
    return path;
  }
  s.reportError(
    'LocalDrop needs All files access to use this folder. Allow it, or pick a '
    'folder in Download or Documents.',
  );
  return null;
}

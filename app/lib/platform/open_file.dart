import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'android.dart' show androidIntegrations;

/// Channel to `android/app/src/main/kotlin/.../AndroidBridge.kt`.
const _channel = MethodChannel('localdrop/android');

/// An Android app package: opening one asks the system installer to install it.
bool isApk(String name) => name.toLowerCase().endsWith('.apk');

/// Whether *Show in folder* is offered: desktops have a file manager to show it in.
bool get canShowInFolder =>
    !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

/// What [openFile] did.
enum OpenResult {
  /// Handed to an app (a viewer, the player, the package installer…).
  opened,

  /// An APK, but the user didn't allow LocalDrop to install apps.
  installDenied,
}

/// Opens a file on this device with the app the system picks for it: photos in the
/// gallery, videos in the player, an `.apk` in the package installer (on Android,
/// after asking for *Install unknown apps* the first time).
///
/// Throws a [PlatformException] with a message for the user (no app for this kind of
/// file, the file is gone…).
Future<OpenResult> openFile(String path) async {
  if (androidIntegrations) {
    final r = await _channel.invokeMethod<String>('openFile', path);
    return r == 'denied' ? OpenResult.installDenied : OpenResult.opened;
  }
  if (!await File(path).exists()) {
    throw PlatformException(code: 'missing', message: 'The file is gone.');
  }
  final (exe, args) = Platform.isWindows
      ? ('explorer.exe', [path])
      : Platform.isMacOS
      ? ('open', [path])
      : ('xdg-open', [path]);
  await _run(exe, args);
  return OpenResult.opened;
}

/// Shows the file selected in the system file manager (desktop only).
Future<void> showInFolder(String path) async {
  if (Platform.isWindows) {
    // `explorer /select,<path>` must be one argument; explorer returns 1 even when
    // it worked, so the exit code says nothing.
    await Process.start('explorer.exe', ['/select,$path'], runInShell: false);
  } else if (Platform.isMacOS) {
    await _run('open', ['-R', path]);
  } else {
    // No standard way to select a file: open its folder.
    await _run('xdg-open', [File(path).parent.path]);
  }
}

Future<void> _run(String exe, List<String> args) async {
  try {
    await Process.start(exe, args, mode: ProcessStartMode.detached);
  } on ProcessException catch (e) {
    throw PlatformException(
      code: 'no-app',
      message: 'Can’t open it here ($exe: ${e.message}).',
    );
  }
}

/// [openFile] with what went wrong (or a refused install) as a snack bar.
Future<void> openFileFor(BuildContext context, String path) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text) =>
      messenger?.showSnackBar(SnackBar(content: Text(text)));
  try {
    final r = await openFile(path);
    if (r == OpenResult.installDenied) {
      say(
        'To install apps from LocalDrop, allow it under '
        '“Install unknown apps” and try again.',
      );
    }
  } on PlatformException catch (e) {
    say(e.message ?? 'Can’t open this file.');
  }
}

/// [showInFolder] with an error as a snack bar.
Future<void> showInFolderFor(BuildContext context, String path) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await showInFolder(path);
  } on Object catch (e) {
    messenger?.showSnackBar(
      SnackBar(
        content: Text(e is PlatformException ? e.message ?? '$e' : '$e'),
      ),
    );
  }
}

/// What a file row offers in its menu (long press / right click): *Open* (or
/// *Install* for an APK) and, on desktops, *Show in folder*.
Future<void> showFileMenu(BuildContext context, Offset at, String path) async {
  final apk = isApk(path);
  final picked = await showMenu<String>(
    context: context,
    position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
    items: [
      PopupMenuItem(
        key: const Key('menu-open'),
        value: 'open',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(apk ? Icons.install_mobile : Icons.open_in_new),
          title: Text(apk && androidIntegrations ? 'Install' : 'Open'),
        ),
      ),
      if (canShowInFolder)
        const PopupMenuItem(
          key: Key('menu-reveal'),
          value: 'reveal',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.folder_open_outlined),
            title: Text('Show in folder'),
          ),
        ),
    ],
  );
  if (!context.mounted) return;
  switch (picked) {
    case 'open':
      await openFileFor(context, path);
    case 'reveal':
      await showInFolderFor(context, path);
  }
}

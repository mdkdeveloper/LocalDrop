import 'package:material_ui/material_ui.dart';

import 'node/models.dart' show ThemePref;
import 'state/app_state.dart';
import 'theme/theme.dart';
import 'ui/join_screen.dart';
import 'ui/perms_screen.dart';
import 'ui/share_screen.dart';
import 'ui/shell.dart';

/// Makes [AppState] available to every widget and rebuilds dependents on change.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
    : super(notifier: state);

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
}

/// The app's navigator, for dialogs that start outside the widget tree (closing the
/// window, `d-close`).
final appNavigatorKey = GlobalKey<NavigatorState>();

class LocalDropApp extends StatelessWidget {
  const LocalDropApp({
    super.key,
    required this.state,
    this.themeMode = ThemeMode.system,
  });

  final AppState state;
  final ThemeMode themeMode;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: state.theme,
    builder: (context, theme, _) => AppScope(
      state: state,
      child: MaterialApp(
        navigatorKey: appNavigatorKey,
        title: 'LocalDrop',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.light),
        darkTheme: buildTheme(Brightness.dark),
        themeMode: themeMode != ThemeMode.system
            ? themeMode
            : switch (theme) {
                ThemePref.system => ThemeMode.system,
                ThemePref.light => ThemeMode.light,
                ThemePref.dark => ThemeMode.dark,
              },
        home: Builder(
          builder: (context) {
            final s = AppScope.of(context);
            if (!s.joined) return const JoinScreen();
            if (s.askPermissions) {
              return PermsScreen(onDone: s.permissionsDone);
            }
            if (s.shared.isNotEmpty) return ShareScreen(s.shared);
            return const Shell();
          },
        ),
      ),
    ),
  );
}

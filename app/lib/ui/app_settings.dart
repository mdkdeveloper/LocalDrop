import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'perms_screen.dart';
import 'widgets.dart';
import '../platform/android.dart' show androidIntegrations;
import 'android_folders.dart';

/// Picks a folder; `null` if cancelled or the platform can't (reported as an error).
Future<String?> pickFolder(BuildContext context, {String? initial}) async {
  final s = AppScope.of(context);
  if (androidIntegrations) {
    return await chooseAndroidFolder(context);
  }
  try {
    return await getDirectoryPath(
      initialDirectory: initial,
      confirmButtonText: 'Use this folder',
    );
  } on UnimplementedError {
    s.reportError("This platform can't pick folders here.");
    return null;
  }
}

/// A folder setting that can follow something else (`null`): shows the folder or
/// [likeLabel], with *Change…* and, while set, *Reset*.
class FolderSettingTile extends StatelessWidget {
  const FolderSettingTile({
    super.key,
    required this.title,
    required this.value,
    required this.likeLabel,
    required this.onChanged,
    this.icon,
  });

  final String title;
  final String? value;
  final String likeLabel;
  final IconData? icon;

  /// `null` = back to [likeLabel].
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return ListTile(
      leading: icon == null ? null : Icon(icon, color: c.mute),
      title: Text(title),
      subtitle: Text(value ?? likeLabel, style: t.bodySmall),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (value != null)
            TextButton(
              key: Key('reset-$title'),
              onPressed: () => onChanged(null),
              child: const Text('Reset'),
            ),
          TextButton(
            key: Key('change-$title'),
            onPressed: () async {
              final dir = await pickFolder(context, initial: value);
              if (dir != null) onChanged(dir);
            },
            child: const Text('Change…'),
          ),
        ],
      ),
    );
  }
}

/// *Files from offline queues* (`d-general` › Receiving): where jobs sent ahead land.
class OfflineQueueFolderTile extends StatefulWidget {
  const OfflineQueueFolderTile({super.key});

  @override
  State<OfflineQueueFolderTile> createState() => _OfflineQueueFolderTileState();
}

class _OfflineQueueFolderTileState extends State<OfflineQueueFolderTile> {
  String? _dir;
  var _loaded = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loaded) {
      _loaded = true;
      AppScope.of(context).node.deferredInboxDir().then((d) {
        if (mounted) setState(() => _dir = d);
      });
    }
  }

  Future<void> _set(String? dir) async {
    final s = AppScope.of(context);
    try {
      await s.node.setDeferredInboxDir(dir);
      if (mounted) setState(() => _dir = dir);
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) => FolderSettingTile(
    key: const Key('offline-queue-folder'),
    icon: Icons.schedule_send_outlined,
    title: 'Files from offline queues',
    value: _dir,
    likeLabel: 'Same as the receive folder · sent while you were away',
    onChanged: _set,
  );
}

/// *Accepting files* (`d-defaults`): the policy for devices without their own.
class AcceptDefaultCard extends StatelessWidget {
  const AcceptDefaultCard({super.key});

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final exceptions = s.devices.values
        .where(
          (d) =>
              d.acceptOverride != null && d.acceptOverride != s.defaultAccept,
        )
        .map((d) => d.name)
        .toList();
    final t = Theme.of(context).textTheme;
    return Card(
      child: RadioGroup<AcceptPolicy>(
        groupValue: s.defaultAccept,
        onChanged: (v) => s.setDefaultAccept(v!),
        child: Column(
          children: [
            const RadioListTile<AcceptPolicy>(
              key: Key('accept-auto'),
              value: AcceptPolicy.autoAccept,
              title: Text('Automatically from group members'),
              subtitle: Text("Needed for sending ahead while you're away"),
            ),
            const RadioListTile<AcceptPolicy>(
              key: Key('accept-ask'),
              value: AcceptPolicy.ask,
              title: Text('Ask me every time'),
              subtitle: Text(
                "Jobs wait for you; the sender's queue keeps going",
              ),
            ),
            if (exceptions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Devices with their own setting: ${exceptions.join(', ')}',
                    style: t.bodySmall,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// *Where its files go* in a device's details (`d-device`, `device`).
class DeviceFoldersSection extends StatefulWidget {
  const DeviceFoldersSection(this.device, {super.key});
  final String device;

  @override
  State<DeviceFoldersSection> createState() => _DeviceFoldersSectionState();
}

class _DeviceFoldersSectionState extends State<DeviceFoldersSection> {
  DeviceFolders? _f;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_f == null) _load();
  }

  Future<void> _load() async {
    final f = await AppScope.of(context).node.deviceFolders(widget.device);
    if (mounted) setState(() => _f = f);
  }

  Future<void> _save(DeviceFolders f) async {
    final s = AppScope.of(context);
    try {
      await s.node.setDeviceFolders(widget.device, f);
      if (mounted) setState(() => _f = f);
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final f = _f;
    if (f == null) return const SizedBox(height: 56);
    return GroupCard(
      children: [
        FolderSettingTile(
          key: const Key('device-inbox'),
          title: 'Inbox for this device',
          value: f.inboxDir,
          likeLabel: 'Like the app default',
          onChanged: (v) => _save(
            DeviceFolders(inboxDir: v, deferredInboxDir: f.deferredInboxDir),
          ),
        ),
        FolderSettingTile(
          key: const Key('device-offline-inbox'),
          title: 'From its offline queue',
          value: f.deferredInboxDir,
          likeLabel: 'Like the app default',
          onChanged: (v) =>
              _save(DeviceFolders(inboxDir: f.inboxDir, deferredInboxDir: v)),
        ),
      ],
    );
  }
}

/// *Startup* and theme (`d-general` › Startup & network, `settings` › General). Rows
/// for integrations the platform doesn't have yet are left out.
class StartupSection extends StatelessWidget {
  const StartupSection({super.key});

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final p = s.prefs;
    final caps = s.platform;
    final phone = !caps.isDesktop;
    return GroupCard(
      children: [
        if (caps.loginItem)
          SwitchListTile(
            key: const Key('launch-at-login'),
            title: const Text('Launch at login'),
            value: p.launchAtLogin,
            onChanged: (v) => s.setPrefs(p.copyWith(launchAtLogin: v)),
          ),
        if (caps.background && phone)
          SwitchListTile(
            key: const Key('run-in-background'),
            title: const Text('Run in background'),
            subtitle: const Text('Needed to send queued files'),
            value: p.runInBackground,
            onChanged: (v) => s.setPrefs(p.copyWith(runInBackground: v)),
          ),
        // `d-general`: what the window's close button does (`d-close` asks).
        if (caps.background && !phone)
          ListTile(
            key: const Key('close-action'),
            title: const Text('When closing the window'),
            subtitle: const Text(
              'In the tray, queued files keep going out and files keep arriving',
            ),
            trailing: DropdownButton<CloseAction>(
              value: p.closeAction,
              underline: const SizedBox.shrink(),
              onChanged: (v) => s.setPrefs(p.copyWith(closeAction: v)),
              items: const [
                DropdownMenuItem(value: CloseAction.ask, child: Text('Ask')),
                DropdownMenuItem(
                  value: CloseAction.tray,
                  child: Text('Keep in tray'),
                ),
                DropdownMenuItem(value: CloseAction.quit, child: Text('Quit')),
              ],
            ),
          ),
        if (caps.permissions)
          ListTile(
            key: const Key('permissions'),
            title: const Text('Permissions'),
            subtitle: const Text('Nearby devices, notifications, background'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (ctx) => PermsScreen(
                  fromSettings: true,
                  onDone: () => Navigator.of(ctx).pop(),
                ),
              ),
            ),
          ),
        ListTile(
          key: const Key('theme'),
          title: const Text('Theme'),
          trailing: DropdownButton<ThemePref>(
            value: p.theme,
            underline: const SizedBox.shrink(),
            onChanged: (v) => s.setPrefs(p.copyWith(theme: v)),
            items: const [
              DropdownMenuItem(value: ThemePref.system, child: Text('System')),
              DropdownMenuItem(value: ThemePref.light, child: Text('Light')),
              DropdownMenuItem(value: ThemePref.dark, child: Text('Dark')),
            ],
          ),
        ),
      ],
    );
  }
}

/// Which system notifications to show (`notifs`, `d-tray`).
class NotificationsSection extends StatelessWidget {
  const NotificationsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final n = s.prefs.notify;
    void set(NotifyPrefs v) => s.setPrefs(s.prefs.copyWith(notify: v));
    SwitchListTile tile(
      String key,
      String title,
      String sub,
      bool value,
      NotifyPrefs Function(bool) change,
    ) => SwitchListTile(
      key: Key('notify-$key'),
      title: Text(title),
      subtitle: Text(sub),
      value: value,
      onChanged: (v) => set(change(v)),
    );
    return GroupCard(
      children: [
        tile(
          'incoming',
          'Incoming files',
          'A device asks to send you files',
          n.incoming,
          (v) => n.copyWith(incoming: v),
        ),
        tile(
          'finished',
          'Finished transfers',
          'Files sent or received',
          n.finished,
          (v) => n.copyWith(finished: v),
        ),
        tile(
          'failed',
          'Problems',
          'Failed, declined or expired transfers',
          n.failed,
          (v) => n.copyWith(failed: v),
        ),
        tile(
          'network',
          'Untrusted networks',
          'Not searching on a network you joined',
          n.untrustedNetwork,
          (v) => n.copyWith(untrustedNetwork: v),
        ),
        tile(
          'back',
          'Devices coming back',
          'A device with queued files is online again',
          n.deviceBack,
          (v) => n.copyWith(deviceBack: v),
        ),
      ],
    );
  }
}

/// Phones: Settings › Notifications and app as its own page.
void openAppSettingsPage(BuildContext context) => Navigator.of(context).push(
  MaterialPageRoute(
    builder: (context) => Scaffold(
      appBar: AppBar(title: const Text('Notifications and app')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: const [
          SectionLabel('Notifications'),
          NotificationsSection(),
          SectionLabel('App'),
          StartupSection(),
        ],
      ),
    ),
  ),
);

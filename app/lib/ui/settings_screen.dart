import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'app_settings.dart';
import 'backups_screen.dart';
import 'dialogs.dart';
import 'folders_screen.dart';
import 'group_screens.dart';
import 'known_devices.dart';
import 'networks.dart';
import 'widgets.dart';
import '../platform/android.dart' show androidIntegrations;
import 'android_folders.dart';

/// Settings tabs. *General* holds receiving, accepting, startup and notifications
/// (`d-general`, `d-defaults`); folder defaults and backups open from there.
enum SettingsTab { general, devices, networks }

/// Settings (wireframes `settings`, `d-settings`): a list on phones, tabs on desktop.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, this.tab = SettingsTab.general, this.onTab});

  final SettingsTab tab;

  /// Desktop: switch tabs in place. Phones push the tab as its own page instead.
  final ValueChanged<SettingsTab>? onTab;

  @override
  Widget build(BuildContext context) {
    final wide = isWide(context);
    final c = context.ld;
    if (!wide) return _PhoneList();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: 220,
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: c.line)),
          ),
          padding: const EdgeInsets.fromLTRB(12, 16, 12, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final t in SettingsTab.values)
                ListTile(
                  key: Key('tab-${t.name}'),
                  selected: t == tab,
                  selectedTileColor: c.surface2,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  leading: Icon(_icon(t)),
                  title: Text(_title(t)),
                  onTap: () => onTab?.call(t),
                ),
            ],
          ),
        ),
        Expanded(
          child: switch (tab) {
            SettingsTab.general => const _GeneralTab(),
            SettingsTab.devices => const KnownDevicesList(),
            SettingsTab.networks => const NetworksScreen(),
          },
        ),
      ],
    );
  }
}

IconData _icon(SettingsTab t) => switch (t) {
  SettingsTab.general => Icons.tune,
  SettingsTab.devices => Icons.devices_outlined,
  SettingsTab.networks => Icons.wifi,
};

String _title(SettingsTab t) => switch (t) {
  SettingsTab.general => 'General',
  SettingsTab.devices => 'Devices',
  SettingsTab.networks => 'Networks',
};

class _PhoneList extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    ListTile tile(
      String key,
      IconData icon,
      String title,
      String sub,
      VoidCallback onTap,
    ) => ListTile(
      key: Key(key),
      leading: Icon(icon, color: c.mute),
      title: Text(title),
      subtitle: Text(sub, style: t.bodySmall),
      trailing: Icon(Icons.chevron_right, color: c.faint),
      onTap: onTap,
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text('Settings', style: t.headlineSmall),
        const SizedBox(height: 8),
        GroupCard(
          children: [
            tile(
              'settings-group',
              Icons.group_outlined,
              'Group',
              '${s.group?.name} · ${s.group?.fingerprint}',
              () => Navigator.of(context)
                  .push(MaterialPageRoute(builder: (_) => const GroupPage())),
            ),
            tile(
              'settings-devices',
              Icons.devices_outlined,
              'Known devices',
              '${s.devices.length} in group ${s.group?.name}',
              () => openKnownDevicesPage(context),
            ),
            tile(
              'settings-networks',
              Icons.wifi,
              'Networks',
              s.searchingLabel == null
                  ? 'Not searching'
                  : 'Searching on ${s.searchingLabel}',
              () => openNetworksPage(context),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const ReceiveFolderSection(),
        const SizedBox(height: 12),
        GroupCard(
          children: [
            tile(
              'settings-backups',
              Icons.history,
              'Backups',
              'Old versions of replaced files',
              () => openBackups(context),
            ),
          ],
        ),
        const SizedBox(height: 12),
        GroupCard(
          children: [
            tile(
              'settings-app',
              Icons.notifications_none,
              'Notifications and app',
              _notifySummary(s.prefs.notify),
              () => openAppSettingsPage(context),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const SectionLabel('Accepting files'),
        const AcceptDefaultCard(),
      ],
    );
  }
}

String _notifySummary(NotifyPrefs n) {
  final on = [
    n.incoming,
    n.finished,
    n.failed,
    n.untrustedNetwork,
    n.deviceBack,
  ].where((b) => b).length;
  return on == 5
      ? 'All notifications · theme'
      : on == 0
      ? 'No notifications · theme'
      : '$on of 5 notifications · theme';
}

/// Phones: Settings › Networks as its own page (`networks`).
void openNetworksPage(BuildContext context) => Navigator.of(context).push(
  MaterialPageRoute(
    builder: (context) => Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Networks'),
            Text(
              'Discovery runs only on trusted networks',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      body: const NetworksScreen(),
    ),
  ),
);

class _GeneralTab extends StatelessWidget {
  const _GeneralTab();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final group = [const SectionLabel('Group'), const GroupSection()];
      final device = [
        const SectionLabel('This device'),
        const ThisDeviceSection(),
      ];
      List<Widget> pair(List<Widget> left, List<Widget> right) =>
          box.maxWidth < 860
          ? [...left, ...right]
          : [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: left,
                    ),
                  ),
                  const SizedBox(width: 24),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: right,
                    ),
                  ),
                ],
              ),
            ];
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          ...pair(group, device),
          ...pair(
            [
              const SectionLabel('Receiving'),
              const ReceiveFolderSection(),
              const SectionLabel('Accepting files'),
              const AcceptDefaultCard(),
            ],
            [
              const SectionLabel('Startup'),
              const StartupSection(),
              const SectionLabel('Notifications'),
              const NotificationsSection(),
            ],
          ),
          const SectionLabel('Shared folders'),
          GroupCard(
            children: [
              ListTile(
                key: const Key('settings-backups'),
                leading: const Icon(Icons.history),
                title: const Text('Backups'),
                subtitle: const Text('Old versions of replaced files'),
                onTap: () => openBackups(context),
              ),
              ListTile(
                leading: const Icon(Icons.tune),
                title: const Text('Folder defaults'),
                subtitle: const Text(
                  'Permissions, conflicts and backups new folders use',
                ),
                onTap: () => openShareDefaults(context),
              ),
            ],
          ),
        ],
      );
    },
  );
}

/// Where received files land (*Settings › General › Receiving*, `d-general`).
class ReceiveFolderSection extends StatefulWidget {
  const ReceiveFolderSection({super.key});

  @override
  State<ReceiveFolderSection> createState() => _ReceiveFolderSectionState();
}

class _ReceiveFolderSectionState extends State<ReceiveFolderSection> {
  String? _dir;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_dir == null) _load();
  }

  Future<void> _load() async {
    final dir = await AppScope.of(context).node.inboxDir();
    if (mounted) setState(() => _dir = dir);
  }

  Future<void> _change() async {
    final s = AppScope.of(context);
    final String? dir;
    try {
      dir = androidIntegrations
          ? (await chooseAndroidFolder(context, use: FolderUse.write))?.path
          : await getDirectoryPath(
              initialDirectory: _dir,
              confirmButtonText: 'Use this folder',
            );
    } on UnimplementedError {
      s.reportError("This platform can't pick folders here.");
      return;
    }
    if (dir == null) return;
    try {
      await s.node.setInboxDir(dir);
      if (mounted) setState(() => _dir = dir);
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return GroupCard(
      children: [
        ListTile(
          key: const Key('receive-folder'),
          leading: Icon(Icons.inbox_outlined, color: c.mute),
          title: const Text('Receive folder'),
          subtitle: Text(_dir ?? '…', style: t.bodySmall),
          trailing: TextButton(
            onPressed: _change,
            child: const Text('Change…'),
          ),
        ),
        const OfflineQueueFolderTile(),
      ],
    );
  }
}

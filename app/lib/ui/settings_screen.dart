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

/// Desktop tabs, in the wireframes' order (`SETTINGS_TABS`).
enum SettingsTab { general, folders, defaults, devices, networks, backups }

/// Settings (wireframes `settings`, `d-general`, `d-settings`, `d-defaults`, `d-devices`,
/// `d-networks`, `d-backups`): a list on phones, tabs on desktop.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, this.tab = SettingsTab.general, this.onTab});

  final SettingsTab tab;

  /// Desktop: switch tabs in place. Phones push the tab as its own page instead.
  final ValueChanged<SettingsTab>? onTab;

  @override
  Widget build(BuildContext context) {
    final wide = isWide(context);
    final c = context.ld;
    final t = Theme.of(context).textTheme;
    if (!wide) return _PhoneList();
    Widget tabItem(SettingsTab x) {
      final on = x == tab;
      return InkWell(
        key: Key('tab-${x.name}'),
        onTap: on ? null : () => onTab?.call(x),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.fromLTRB(2, 8, 2, 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: on ? c.accent : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: Text(
            _title(x),
            style: t.bodyMedium?.copyWith(
              fontWeight: on ? FontWeight.w600 : FontWeight.w500,
              color: on ? null : c.mute,
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 24, 28, 12),
          child: Text('Settings', style: t.headlineSmall),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.line)),
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final x in SettingsTab.values) ...[
                  tabItem(x),
                  const SizedBox(width: 24),
                ],
              ],
            ),
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: switch (tab) {
              SettingsTab.general => const _GeneralTab(),
              SettingsTab.folders => const FoldersScreen(embedded: true),
              SettingsTab.defaults => const ShareDefaultsView(
                leading: [SectionLabel('Accepting files'), AcceptDefaultCard()],
              ),
              SettingsTab.devices => const KnownDevicesList(),
              SettingsTab.networks => const NetworksScreen(),
              SettingsTab.backups => const BackupsScreen(embedded: true),
            },
          ),
        ),
      ],
    );
  }
}

String _title(SettingsTab t) => switch (t) {
  SettingsTab.general => 'General',
  SettingsTab.folders => 'Shared folders',
  SettingsTab.defaults => 'App defaults',
  SettingsTab.devices => 'Devices',
  SettingsTab.networks => 'Networks',
  SettingsTab.backups => 'Backups',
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
    // `p-settings`: General, App defaults, More.
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text('Settings', style: t.headlineSmall),
        const SectionLabel('General'),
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
              'settings-networks',
              Icons.wifi,
              'Networks',
              s.searchingLabel == null
                  ? 'Not searching'
                  : 'Searching on ${s.searchingLabel}',
              () => openNetworksPage(context),
            ),
            tile(
              'settings-app',
              Icons.notifications_none,
              'Notifications and app',
              _notifySummary(s.prefs.notify),
              () => openAppSettingsPage(context),
            ),
          ],
        ),
        const SectionLabel('App defaults'),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text('Used by every shared folder', style: t.bodySmall),
        ),
        const AcceptDefaultCard(),
        const SizedBox(height: 12),
        GroupCard(
          children: [
            tile(
              'settings-defaults',
              Icons.tune,
              'Shared folder defaults',
              'Permissions, delete by others, conflicts, backups',
              () => openShareDefaults(context),
            ),
          ],
        ),
        const SectionLabel('More'),
        GroupCard(
          children: [
            tile(
              'settings-folders',
              Icons.folder_shared_outlined,
              'Shared folders',
              'What your group can see on this phone',
              () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) =>
                      Scaffold(appBar: AppBar(), body: const FoldersScreen()),
                ),
              ),
            ),
            tile(
              'settings-devices',
              Icons.devices_outlined,
              'Known devices',
              '${s.devices.length} devices · remove or rename',
              () => openKnownDevicesPage(context),
            ),
            tile(
              'settings-backups',
              Icons.history,
              'Backups',
              'Old versions of replaced files',
              () => openBackups(context),
            ),
          ],
        ),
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
            [const SectionLabel('Receiving'), const ReceiveFolderSection()],
            [
              const SectionLabel('Startup'),
              const StartupSection(),
              const SectionLabel('Notifications'),
              const NotificationsSection(),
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
          ? await chooseAndroidFolder(context)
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

import 'package:material_ui/material_ui.dart';

import '../platform/permissions.dart';
import '../theme/theme.dart';
import 'widgets.dart';

/// *A few permissions* after joining on a phone (`perms`), and the same list from
/// Settings. Each row asks on its own; nothing here is required to go on.
class PermsScreen extends StatefulWidget {
  const PermsScreen({
    super.key,
    required this.onDone,
    this.fromSettings = false,
  });

  /// *Continue* / *Skip for now* (after joining), or back (from Settings).
  final VoidCallback onDone;
  final bool fromSettings;

  @override
  State<PermsScreen> createState() => _PermsScreenState();
}

class _PermsScreenState extends State<PermsScreen> with WidgetsBindingObserver {
  final _granted = <PermKind, bool>{};

  static const _rows = [
    (
      PermKind.nearby,
      'Nearby devices',
      'Find your devices on this Wi-Fi.',
      'Needed',
      Icons.wifi_tethering,
    ),
    (
      PermKind.notifications,
      'Notifications',
      'Incoming files, finished jobs, untrusted networks.',
      'Needed',
      Icons.notifications_outlined,
    ),
    (
      PermKind.background,
      'Run in background',
      'Lets queued files go out when a device appears. Turns off battery '
          'optimisation for LocalDrop.',
      'Advised',
      Icons.battery_saver_outlined,
    ),
    (
      PermKind.files,
      'All files',
      'Share any folder you pick and receive into it. Without it, only folders '
          'in Download and Documents, and only the files LocalDrop put there.',
      'Advised',
      Icons.folder_outlined,
    ),
    (
      PermKind.wifiName,
      'Wi-Fi name',
      'Tells your networks apart by name. Android calls this location; '
          'LocalDrop reads only the Wi-Fi name.',
      'Optional',
      Icons.wifi,
    ),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Back from the system settings: read again.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    for (final (k, _, _, _, _) in _rows) {
      final ok = await permissions.granted(k);
      if (!mounted) return;
      setState(() => _granted[k] = ok);
    }
  }

  Future<void> _ask(PermKind k) async {
    final ok = await permissions.request(k);
    if (!mounted) return;
    setState(() => _granted[k] = ok);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final list = ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      children: [
        if (!widget.fromSettings) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 16, 8, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('A few permissions', style: t.headlineSmall),
                const SizedBox(height: 6),
                Text(
                  'LocalDrop asks only for what it uses. You can change these later '
                  'in Settings.',
                  style: t.bodyMedium?.copyWith(color: c.mute),
                ),
              ],
            ),
          ),
        ],
        GroupCard(
          children: [
            for (final (k, title, sub, need, icon) in _rows)
              Padding(
                key: Key('perm-${k.name}'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Icon(icon, color: c.accent),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(title, style: t.titleSmall),
                              StateChip(need),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(sub, style: t.bodySmall),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    switch (_granted[k]) {
                      null => const SizedBox(width: 72),
                      true => const StateChip(
                        'Allowed',
                        tone: ChipTone.success,
                      ),
                      false =>
                        need == 'Needed'
                            ? FilledButton(
                                key: Key('allow-${k.name}'),
                                onPressed: () => _ask(k),
                                child: const Text('Allow'),
                              )
                            : OutlinedButton(
                                key: Key('allow-${k.name}'),
                                onPressed: () => _ask(k),
                                child: const Text('Allow'),
                              ),
                    },
                  ],
                ),
              ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.line),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.folder_outlined, size: 20, color: c.mute),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Other devices reach only the folders you share. Files you receive go '
                  'to Download/LocalDrop or a folder you pick.',
                  style: t.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    if (widget.fromSettings) {
      return Scaffold(
        appBar: AppBar(title: const Text('Permissions')),
        body: list,
      );
    }
    return Scaffold(
      body: SafeArea(child: list),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const Key('perms-continue'),
                  onPressed: widget.onDone,
                  child: const Text('Continue'),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                key: const Key('perms-skip'),
                onPressed: widget.onDone,
                child: const Text('Skip for now'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

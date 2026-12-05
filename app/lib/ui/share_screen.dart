import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../platform/android.dart' show importAndroidFiles;
import '../theme/theme.dart';
import 'format.dart';
import 'widgets.dart';

/// Copies picked or shared items to paths the node can read.
typedef Importer = Future<List<String>> Function(List<PickedFile> items);

/// *Share › LocalDrop* from another app (`share`): what came in, a device to send it to,
/// *Send* (or *Queue* for a device that is offline).
class ShareScreen extends StatefulWidget {
  const ShareScreen(
    this.items, {
    super.key,
    this.importer = importAndroidFiles,
  });

  final List<PickedFile> items;

  /// Streams the items into the outbox (replaced in tests).
  final Importer importer;

  @override
  State<ShareScreen> createState() => _ShareScreenState();
}

class _ShareScreenState extends State<ShareScreen> {
  String? _to;
  bool _busy = false;

  /// Shown here: the shell's error banner is under this screen.
  String? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The only device that is here is the likely one.
    final online = AppScope.of(context).onlineDevices;
    if (_to == null && online.length == 1) _to = online.single.id;
  }

  Future<void> _send() async {
    final s = AppScope.of(context);
    final to = _to;
    if (to == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final paths = await widget.importer(widget.items);
      await s.send(to, paths);
      s.clearShared();
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = "Couldn't read what was shared: ${e.message}";
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final items = widget.items;
    final files = items.fold(0, (a, i) => a + i.count);
    final bytes = items.fold(0, (a, i) => a + (i.size ?? 0));
    final devices = [...s.onlineDevices, ...s.offlineDevices];
    final to = _to == null ? null : s.devices[_to];
    final offline = to != null && to.presence == Presence.offline;
    final title = items.length == 1
        ? 'Send ${items.single.name}'
        : 'Send ${items.length} items';

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) s.clearShared();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            key: const Key('share-cancel'),
            tooltip: 'Cancel',
            icon: const Icon(Icons.close),
            onPressed: _busy ? null : s.clearShared,
          ),
          title: Text(title, overflow: TextOverflow.ellipsis),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          children: [
            GroupCard(
              header: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                child: Text(
                  '$files ${files == 1 ? 'file' : 'files'}'
                  '${bytes > 0 ? ' · ${formatBytes(bytes)}' : ''}',
                  style: t.titleSmall,
                ),
              ),
              children: [
                for (final i in items.take(5))
                  ListTile(
                    dense: true,
                    leading: Icon(
                      i.folder
                          ? Icons.folder_outlined
                          : Icons.description_outlined,
                      color: c.mute,
                    ),
                    title: Text(i.name, overflow: TextOverflow.ellipsis),
                    trailing: i.size == null
                        ? null
                        : Text(formatBytes(i.size!), style: t.bodySmall),
                  ),
                if (items.length > 5)
                  ListTile(
                    dense: true,
                    title: Text(
                      'and ${items.length - 5} more',
                      style: t.bodySmall,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 18),
            const SectionLabel('To'),
            if (devices.isEmpty)
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text(
                  'No other devices in your group yet. Join the group on another '
                  'device first.',
                  style: t.bodyMedium?.copyWith(color: c.mute),
                ),
              )
            else
              RadioGroup<String>(
                groupValue: _to,
                onChanged: (v) {
                  if (!_busy) setState(() => _to = v);
                },
                child: GroupCard(
                  children: [
                    for (final d in devices)
                      RadioListTile<String>(
                        key: Key('share-to-${d.id}'),
                        value: d.id,
                        secondary: DeviceAvatar(d),
                        title: Text(d.name),
                        subtitle: Text(
                          d.presence == Presence.offline
                              ? 'Offline · goes when it is back'
                              : 'Here now',
                        ),
                      ),
                  ],
                ),
              ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                key: const Key('share-error'),
                style: t.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
            if (offline) ...[
              const SizedBox(height: 12),
              Text(
                'The copy stays in LocalDrop until ${to.name} is back, then it is '
                'deleted. Make sure there is room for it.',
                style: t.bodySmall?.copyWith(color: c.mute),
              ),
            ],
          ],
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
            child: FilledButton.icon(
              key: const Key('share-send'),
              onPressed: to == null || _busy ? null : _send,
              icon: _busy
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send),
              label: Text(offline ? 'Queue' : 'Send'),
            ),
          ),
        ),
      ),
    );
  }
}

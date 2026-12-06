import 'package:material_ui/material_ui.dart';

import '../node/models.dart';
import '../theme/theme.dart';

/// What the user chose in [showCloseDialog].
typedef CloseChoice = ({CloseAction action, bool remember});

/// `d-close`: closing the window asks whether to keep running in the tray or quit,
/// with *Remember my choice* (changed later in Settings › General). `null`: Cancel.
Future<CloseChoice?> showCloseDialog(
  BuildContext context, {
  required int running,
}) => showDialog<CloseChoice>(
  context: context,
  builder: (_) => _CloseDialog(running: running),
);

class _CloseDialog extends StatefulWidget {
  const _CloseDialog({required this.running});

  /// Transfers going on now.
  final int running;

  @override
  State<_CloseDialog> createState() => _CloseDialogState();
}

class _CloseDialogState extends State<_CloseDialog> {
  var _action = CloseAction.tray;
  var _remember = false;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final n = widget.running;
    final transfers = '$n transfer${n == 1 ? '' : 's'}';
    Widget option(CloseAction a, String title, String sub) => RadioListTile(
      key: Key('close-${a.name}'),
      value: a,
      title: Text(title),
      subtitle: Text(sub),
    );
    return AlertDialog(
      title: const Text('Close LocalDrop?'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'In the tray LocalDrop keeps receiving files and delivers your '
              'queues. If you quit, nothing is sent or received until you open '
              'it again.',
              style: t.bodyMedium?.copyWith(color: c.mute),
            ),
            const SizedBox(height: 12),
            RadioGroup<CloseAction>(
              groupValue: _action,
              onChanged: (v) => setState(() => _action = v ?? _action),
              child: Column(
                children: [
                  option(
                    CloseAction.tray,
                    'Keep running in the tray',
                    n > 0
                        ? 'Files keep arriving · $transfers continue'
                        : 'Files keep arriving',
                  ),
                  option(
                    CloseAction.quit,
                    'Quit LocalDrop',
                    n > 0
                        ? 'Stops $transfers; they resume next time'
                        : 'Queued files wait for the next start',
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            CheckboxListTile(
              key: const Key('close-remember'),
              value: _remember,
              onChanged: (v) => setState(() => _remember = v ?? false),
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Remember my choice'),
              subtitle: const Text('Change it in Settings › General'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('close-confirm'),
          onPressed: () =>
              Navigator.of(context).pop((action: _action, remember: _remember)),
          child: Text(_action == CloseAction.quit ? 'Quit' : 'Close window'),
        ),
      ],
    );
  }
}

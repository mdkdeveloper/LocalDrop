import 'package:material_ui/material_ui.dart';

import '../node/models.dart';
import '../theme/theme.dart';

/// What the user chose in [showCloseDialog].
typedef CloseChoice = ({CloseAction action, bool remember});

/// `d-close`: closing the window asks whether to keep running in the tray or quit,
/// with *Remember my choice* (changed later in Settings › General). `null`: Cancel.
/// With transfers going on [showBusyCloseDialog] asks instead.
Future<CloseChoice?> showCloseDialog(BuildContext context) =>
    showDialog<CloseChoice>(
      context: context,
      builder: (_) => const _CloseDialog(),
    );

/// Closing the window while it is set to ask or quit, with transfers running ([running]) or
/// waiting their turn ([waiting]): Cancel (`null`), keep running in the tray, or quit.
Future<CloseAction?> showBusyCloseDialog(
  BuildContext context, {
  required int running,
  required int waiting,
}) => showDialog<CloseAction>(
  context: context,
  builder: (_) => _BusyCloseDialog(running: running, waiting: waiting),
);

class _BusyCloseDialog extends StatelessWidget {
  const _BusyCloseDialog({required this.running, required this.waiting});

  final int running;
  final int waiting;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    String count(int n, String one, String many) => '$n ${n == 1 ? one : many}';
    final what = [
      if (running > 0)
        '${count(running, 'transfer is', 'transfers are')} in progress',
      if (waiting > 0)
        '${count(waiting, 'transfer is', 'transfers are')} scheduled',
    ].join(' and ');
    return AlertDialog(
      title: Text(
        running > 0 ? 'Transfers in progress' : 'Transfers scheduled',
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Text(
          '$what. In the tray LocalDrop carries on with them. If you quit, '
          'they stop and resume the next time LocalDrop starts.',
          style: t.bodyMedium?.copyWith(color: c.mute),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('busy-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          key: const Key('busy-tray'),
          onPressed: () => Navigator.of(context).pop(CloseAction.tray),
          child: const Text('Keep in tray'),
        ),
        FilledButton(
          key: const Key('busy-quit'),
          onPressed: () => Navigator.of(context).pop(CloseAction.quit),
          child: const Text('Quit'),
        ),
      ],
    );
  }
}

class _CloseDialog extends StatefulWidget {
  const _CloseDialog();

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
                    'Files keep arriving',
                  ),
                  option(
                    CloseAction.quit,
                    'Quit LocalDrop',
                    'Queued files wait for the next start',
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

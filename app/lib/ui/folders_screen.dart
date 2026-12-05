import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../theme/theme.dart';
import 'backups_screen.dart';
import 'dialogs.dart';
import 'format.dart';
import 'widgets.dart';
import '../platform/android.dart' show androidIntegrations, androidWritable;
import 'android_folders.dart';

String deleteLabel(DeleteMode d) => switch (d) {
  DeleteMode.deny => 'Not allowed',
  DeleteMode.trash => 'Move to Trash',
  DeleteMode.permanent => 'Delete permanently',
};

/// Short chips for what others may do (`perm_chips` in the wireframes).
List<String> permLabels(Perms p) => [
  if (p.browse) 'Browse',
  if (p.download && p.browse) 'Download',
  if (p.upload) 'Upload',
  if (p.delete == DeleteMode.trash) 'Delete → Trash',
  if (p.delete == DeleteMode.permanent) 'Delete',
];

class PermChips extends StatelessWidget {
  const PermChips(this.perms, {super.key});
  final Perms perms;

  @override
  Widget build(BuildContext context) {
    final labels = permLabels(perms);
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        if (labels.isEmpty) const StateChip('No access'),
        for (final l in labels)
          StateChip(
            l,
            tone: l.startsWith('Delete') ? ChipTone.warning : ChipTone.neutral,
          ),
      ],
    );
  }
}

/// This device's shared folders (`folders`, `empty-folders`, `d-no-shares`): what other
/// devices of the group may browse, download from, upload to or delete in.
class FoldersScreen extends StatefulWidget {
  const FoldersScreen({super.key});

  @override
  State<FoldersScreen> createState() => _FoldersScreenState();
}

class _FoldersScreenState extends State<FoldersScreen> {
  List<OwnShare>? _shares;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_shares == null) _load();
  }

  Future<void> _load() async {
    final s = await AppScope.of(context).node.shares();
    if (mounted) setState(() => _shares = s);
  }

  Future<void> _add() async {
    final s = AppScope.of(context);
    final String? dir;
    var created = false;
    try {
      if (androidIntegrations) {
        final f = await chooseAndroidFolder(context, use: FolderUse.share);
        dir = f?.path;
        created = f?.created ?? false;
      } else {
        dir = await getDirectoryPath(confirmButtonText: 'Share this folder');
      }
    } on UnimplementedError {
      s.reportError("This platform can't pick folders here.");
      return;
    }
    if (dir == null || !mounted) return;
    final name = dir.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).last;
    await openShareForm(context, root: dir, name: name, openForAll: created);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final wide = isWide(context);
    final shares = _shares;
    final head = Padding(
      padding: EdgeInsets.fromLTRB(
        wide ? 28 : 20,
        wide ? 24 : 12,
        wide ? 28 : 20,
        8,
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Shared folders', style: t.headlineSmall),
              Text(
                'What other devices of your group can reach on this one',
                style: t.bodySmall?.copyWith(fontSize: 13),
              ),
            ],
          ),
          FilledButton.icon(
            key: const Key('add-share'),
            onPressed: _add,
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('Add folder…'),
          ),
          OutlinedButton(
            onPressed: () async {
              await openShareDefaults(context);
              await _load();
            },
            child: const Text('Defaults…'),
          ),
          OutlinedButton(
            onPressed: () => openBackups(context),
            child: const Text('Backups'),
          ),
        ],
      ),
    );
    if (shares == null) {
      return Column(
        children: [
          head,
          const Expanded(child: Center(child: CircularProgressIndicator())),
        ],
      );
    }
    if (shares.isEmpty) {
      return Column(
        children: [
          head,
          const Expanded(
            child: EmptyState(
              icon: Icons.folder_shared_outlined,
              title: 'You don’t share any folders',
              body:
                  'Devices can’t see your files, but they can still send to your Inbox. '
                  'Add a folder to let them browse it, download from it or upload into it.',
            ),
          ),
        ],
      );
    }
    final s = AppScope.of(context);
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        head,
        Padding(
          padding: EdgeInsets.symmetric(horizontal: wide ? 28 : 16),
          child: GroupCard(
            children: [
              for (final sh in shares)
                ListTile(
                  key: Key('share-${sh.name}'),
                  leading: Icon(Icons.folder_shared_outlined, color: c.accent),
                  title: Text(sh.name, style: t.titleMedium),
                  subtitle: Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${sh.root} · ${sh.devices.isEmpty ? 'all group members' : sh.devices.map(s.nameOf).join(', ')}',
                          style: t.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 6),
                        PermChips(sh.effective),
                      ],
                    ),
                  ),
                  trailing: Icon(Icons.chevron_right, color: c.faint),
                  onTap: () async {
                    await openShareForm(context, share: sh);
                    await _load();
                  },
                ),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(wide ? 28 : 20, 12, wide ? 28 : 20, 0),
          child: Text(
            'Only these folders and what is inside them are visible. The real path is never '
            'shown to other devices.',
            style: t.bodySmall,
          ),
        ),
      ],
    );
  }
}

/// "Like the app default (Allow)" / Allow / Deny.
class _TriBool extends StatelessWidget {
  const _TriBool(this.label, this.value, this.inherited, this.onChanged);
  final String label;
  final bool? value;
  final bool inherited;
  final ValueChanged<bool?> onChanged;

  @override
  Widget build(BuildContext context) => _Row(
    label,
    DropdownButton<int>(
      value: value == null ? 0 : (value! ? 1 : 2),
      underline: const SizedBox.shrink(),
      items: [
        DropdownMenuItem(
          value: 0,
          child: Text('Default (${inherited ? 'Allow' : 'Deny'})'),
        ),
        const DropdownMenuItem(value: 1, child: Text('Allow')),
        const DropdownMenuItem(value: 2, child: Text('Deny')),
      ],
      onChanged: (v) => onChanged(v == 0 ? null : v == 1),
    ),
  );
}

class _Row extends StatelessWidget {
  const _Row(this.label, this.control, {this.hint});
  final String label;
  final String? hint;
  final Widget control;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                ),
                if (hint != null) Text(hint!, style: t.bodySmall),
              ],
            ),
          ),
          control,
        ],
      ),
    );
  }
}

String _keepLabel(int days, int mb) {
  if (days == 0 && mb == 0) return 'Until cleared';
  return [
    if (days > 0) '$days days',
    if (mb > 0) 'max ${formatBytes(mb * 1000000)}',
  ].join(', ');
}

const _keepChoices = [(0, 0), (7, 0), (30, 0), (90, 0), (0, 1000), (0, 10000)];

/// Add or change a shared folder (`add-share` / `d-add-share`, `share`).
Future<void> openShareForm(
  BuildContext context, {
  OwnShare? share,
  String? root,
  String? name,
  bool openForAll = false,
}) => Navigator.of(context).push(
  MaterialPageRoute(
    builder: (_) => _ShareForm(
      share: share,
      root: root ?? share!.root,
      name: name ?? share!.name,
      openForAll: openForAll,
    ),
  ),
);

class _ShareForm extends StatefulWidget {
  const _ShareForm({
    this.share,
    required this.root,
    required this.name,
    this.openForAll = false,
  });
  final OwnShare? share;
  final String root;
  final String name;

  /// A LocalDrop folder made for this share (Android): uploads and deletes (to the
  /// share's trash) are on from the start.
  final bool openForAll;

  @override
  State<_ShareForm> createState() => _ShareFormState();
}

class _ShareFormState extends State<_ShareForm> {
  late final _name = TextEditingController(text: widget.name);
  late Set<String> _devices = {...?widget.share?.devices};
  late bool _all = widget.share?.devices.isEmpty ?? true;
  late ShareOverrides _o = _initial();

  ShareOverrides _initial() {
    final o = widget.share?.overrides ?? const ShareOverrides();
    if (widget.openForAll) {
      return const ShareOverrides(upload: true, delete: DeleteMode.trash);
    }
    if (!_readOnly) return o;
    return ShareOverrides(
      browse: o.browse,
      download: o.download,
      upload: false,
      delete: DeleteMode.deny,
      conflictsSet: o.conflictsSet,
      conflictsAuto: o.conflictsAuto,
      retentionSet: o.retentionSet,
      keepDays: o.keepDays,
      keepMb: o.keepMb,
    );
  }

  /// Android outside `Download/` and `Documents/`: LocalDrop can only read other
  /// apps' media there, so nobody may upload or delete.
  late final _readOnly = androidIntegrations && !androidWritable(widget.root);
  ShareDefaults _d = const ShareDefaults();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppScope.of(context).node.shareDefaults().then((d) {
      if (mounted) setState(() => _d = d);
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  ShareOverrides _with({
    Object? browse = _keep,
    Object? download = _keep,
    Object? upload = _keep,
    Object? delete = _keep,
    bool? conflictsSet,
    Object? conflictsAuto = _keep,
    bool? retentionSet,
    int? keepDays,
    int? keepMb,
  }) => ShareOverrides(
    browse: identical(browse, _keep) ? _o.browse : browse as bool?,
    download: identical(download, _keep) ? _o.download : download as bool?,
    upload: identical(upload, _keep) ? _o.upload : upload as bool?,
    delete: identical(delete, _keep) ? _o.delete : delete as DeleteMode?,
    conflictsSet: conflictsSet ?? _o.conflictsSet,
    conflictsAuto: identical(conflictsAuto, _keep)
        ? _o.conflictsAuto
        : conflictsAuto as ConflictMode?,
    retentionSet: retentionSet ?? _o.retentionSet,
    keepDays: keepDays ?? _o.keepDays,
    keepMb: keepMb ?? _o.keepMb,
  );

  Future<void> _save() async {
    final s = AppScope.of(context);
    final devices = _all ? <String>[] : _devices.toList();
    if (!_all && devices.isEmpty) {
      s.reportError('Pick at least one device, or share with all members.');
      return;
    }
    try {
      if (widget.share == null) {
        await s.node.addShare(_name.text, widget.root, devices, _o);
      } else {
        await s.node.updateShare(widget.share!.id, _name.text, devices, _o);
      }
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  Future<void> _remove() async {
    final s = AppScope.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Stop sharing “${widget.share!.name}”?'),
        content: const Text(
          'Other devices can no longer reach it. Nothing in the folder is deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Stop sharing'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await s.node.removeShare(widget.share!.id);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final t = Theme.of(context).textTheme;
    final d = _d.perms;
    final known = s.devices.values.toList();
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.share == null ? 'Add shared folder' : widget.share!.name,
        ),
        actions: [
          if (widget.share != null)
            TextButton(onPressed: _remove, child: const Text('Stop sharing')),
          const SizedBox(width: 8),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        children: [
          Text('Folder', style: t.bodySmall),
          Text(widget.root, style: t.bodyMedium),
          const SizedBox(height: 16),
          TextField(
            key: const Key('share-name'),
            controller: _name,
            decoration: const InputDecoration(
              labelText: 'Name shown to others',
              helperText: 'The real path is never shown.',
            ),
          ),
          const SectionLabel('Who can see it'),
          GroupCard(
            children: [
              RadioGroup<bool>(
                groupValue: _all,
                onChanged: (v) => setState(() => _all = v ?? _all),
                child: Column(
                  children: [
                    const RadioListTile(
                      value: true,
                      title: Text('All group members'),
                      subtitle: Text('Including devices that join later'),
                    ),
                    const RadioListTile(
                      value: false,
                      title: Text('Selected devices'),
                    ),
                  ],
                ),
              ),
              if (!_all)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Wrap(
                    spacing: 8,
                    children: [
                      for (final dev in known)
                        FilterChip(
                          label: Text(dev.name),
                          selected: _devices.contains(dev.id),
                          onSelected: (on) => setState(
                            () => _devices = on
                                ? {..._devices, dev.id}
                                : ({..._devices}..remove(dev.id)),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
          const SectionLabel('Permissions'),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Column(
                children: [
                  _TriBool(
                    'Browse',
                    _o.browse,
                    d.browse,
                    (v) => setState(() => _o = _with(browse: v)),
                  ),
                  _TriBool(
                    'Download',
                    _o.download,
                    d.download,
                    (v) => setState(() => _o = _with(download: v)),
                  ),
                  if (_readOnly)
                    Padding(
                      key: const Key('share-read-only'),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(
                        'Read-only: Android lets LocalDrop read only photos, videos '
                        'and music in this folder. Use a LocalDrop folder for files '
                        'others may add or delete.',
                        style: t.bodySmall,
                      ),
                    )
                  else ...[
                    _TriBool(
                      'Upload',
                      _o.upload,
                      d.upload,
                      (v) => setState(() => _o = _with(upload: v)),
                    ),
                    _Row(
                      'Delete by others',
                      hint: 'Also what replacing files does with old versions',
                      DropdownButton<DeleteMode?>(
                        value: _o.delete,
                        underline: const SizedBox.shrink(),
                        items: [
                          DropdownMenuItem(
                            value: null,
                            child: Text('Default (${deleteLabel(d.delete)})'),
                          ),
                          for (final m in DeleteMode.values)
                            DropdownMenuItem(
                              value: m,
                              child: Text(deleteLabel(m)),
                            ),
                        ],
                        onChanged: (v) => setState(() => _o = _with(delete: v)),
                      ),
                    ),
                    _Row(
                      'Conflicts',
                      hint: 'When an upload meets existing files',
                      DropdownButton<int>(
                        value: !_o.conflictsSet
                            ? -1
                            : (_o.conflictsAuto == null
                                  ? -2
                                  : _o.conflictsAuto!.index),
                        underline: const SizedBox.shrink(),
                        items: [
                          DropdownMenuItem(
                            value: -1,
                            child: Text(
                              'Default (${_d.conflictsAuto == null ? 'Ask' : modeLabel(_d.conflictsAuto!)})',
                            ),
                          ),
                          const DropdownMenuItem(value: -2, child: Text('Ask')),
                          for (final m in ConflictMode.values.where(
                            (m) => m != ConflictMode.keepBoth,
                          ))
                            DropdownMenuItem(
                              value: m.index,
                              child: Text(modeLabel(m)),
                            ),
                        ],
                        onChanged: (v) => setState(
                          () => _o = switch (v) {
                            -1 => _with(
                              conflictsSet: false,
                              conflictsAuto: null,
                            ),
                            -2 => _with(
                              conflictsSet: true,
                              conflictsAuto: null,
                            ),
                            _ => _with(
                              conflictsSet: true,
                              conflictsAuto: ConflictMode.values[v!],
                            ),
                          },
                        ),
                      ),
                    ),
                    _Row(
                      'Keep backups',
                      DropdownButton<int>(
                        value: !_o.retentionSet
                            ? -1
                            : _keepChoices.indexWhere(
                                (k) => k == (_o.keepDays, _o.keepMb),
                              ),
                        underline: const SizedBox.shrink(),
                        items: [
                          DropdownMenuItem(
                            value: -1,
                            child: Text(
                              'Default (${_keepLabel(_d.keepDays, _d.keepMb)})',
                            ),
                          ),
                          for (final (i, (days, mb)) in _keepChoices.indexed)
                            DropdownMenuItem(
                              value: i,
                              child: Text(_keepLabel(days, mb)),
                            ),
                        ],
                        onChanged: (v) => setState(
                          () => _o = v == null || v < 0
                              ? _with(retentionSet: false)
                              : _with(
                                  retentionSet: true,
                                  keepDays: _keepChoices[v].$1,
                                  keepMb: _keepChoices[v].$2,
                                ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),
          FilledButton(
            key: const Key('save-share'),
            onPressed: _save,
            child: Text(widget.share == null ? 'Add folder' : 'Save'),
          ),
        ],
      ),
    );
  }
}

const _keep = Object();

/// App-wide defaults the folders inherit (`d-defaults`).
Future<void> openShareDefaults(BuildContext context) =>
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const _DefaultsPage()));

class _DefaultsPage extends StatefulWidget {
  const _DefaultsPage();

  @override
  State<_DefaultsPage> createState() => _DefaultsPageState();
}

class _DefaultsPageState extends State<_DefaultsPage> {
  ShareDefaults? _d;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppScope.of(context).node.shareDefaults().then((d) {
      if (mounted) setState(() => _d = d);
    });
  }

  Future<void> _set(ShareDefaults d) async {
    setState(() => _d = d);
    final s = AppScope.of(context);
    try {
      await s.node.setShareDefaults(d);
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = _d;
    final t = Theme.of(context).textTheme;
    ShareDefaults copy({
      Perms? perms,
      Object? auto = _keep,
      int? days,
      int? mb,
    }) => ShareDefaults(
      perms: perms ?? d!.perms,
      conflictsAuto: identical(auto, _keep)
          ? d!.conflictsAuto
          : auto as ConflictMode?,
      keepDays: days ?? d!.keepDays,
      keepMb: mb ?? d!.keepMb,
    );
    Perms perms({
      bool? browse,
      bool? download,
      bool? upload,
      DeleteMode? delete,
    }) => Perms(
      browse: browse ?? d!.perms.browse,
      download: download ?? d!.perms.download,
      upload: upload ?? d!.perms.upload,
      delete: delete ?? d!.perms.delete,
    );
    Widget yesNo(String label, bool v, ValueChanged<bool> on) =>
        SwitchListTile(title: Text(label), value: v, onChanged: on);
    return Scaffold(
      appBar: AppBar(title: const Text('Folder defaults')),
      body: d == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              children: [
                Text(
                  'Every shared folder uses these unless it changes them.',
                  style: t.bodySmall,
                ),
                const SectionLabel('Shared folder permissions'),
                GroupCard(
                  children: [
                    yesNo(
                      'Browse',
                      d.perms.browse,
                      (v) => _set(copy(perms: perms(browse: v))),
                    ),
                    yesNo(
                      'Download',
                      d.perms.download,
                      (v) => _set(copy(perms: perms(download: v))),
                    ),
                    yesNo(
                      'Upload',
                      d.perms.upload,
                      (v) => _set(copy(perms: perms(upload: v))),
                    ),
                    ListTile(
                      title: const Text('Delete by others'),
                      trailing: DropdownButton<DeleteMode>(
                        value: d.perms.delete,
                        underline: const SizedBox.shrink(),
                        items: [
                          for (final m in DeleteMode.values)
                            DropdownMenuItem(
                              value: m,
                              child: Text(deleteLabel(m)),
                            ),
                        ],
                        onChanged: (v) => _set(copy(perms: perms(delete: v))),
                      ),
                    ),
                    ListTile(
                      title: const Text('Conflicts'),
                      trailing: DropdownButton<int>(
                        value: d.conflictsAuto?.index ?? -1,
                        underline: const SizedBox.shrink(),
                        items: [
                          const DropdownMenuItem(value: -1, child: Text('Ask')),
                          for (final m in ConflictMode.values.where(
                            (m) => m != ConflictMode.keepBoth,
                          ))
                            DropdownMenuItem(
                              value: m.index,
                              child: Text(modeLabel(m)),
                            ),
                        ],
                        onChanged: (v) => _set(
                          copy(
                            auto: v == null || v < 0
                                ? null
                                : ConflictMode.values[v],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SectionLabel('Backups'),
                GroupCard(
                  children: [
                    ListTile(
                      title: const Text('Keep backups'),
                      trailing: DropdownButton<int>(
                        value: _keepChoices
                            .indexWhere((k) => k == (d.keepDays, d.keepMb))
                            .clamp(0, 99),
                        underline: const SizedBox.shrink(),
                        items: [
                          for (final (i, (days, mb)) in _keepChoices.indexed)
                            DropdownMenuItem(
                              value: i,
                              child: Text(_keepLabel(days, mb)),
                            ),
                        ],
                        onChanged: (v) => _set(
                          copy(
                            days: _keepChoices[v ?? 0].$1,
                            mb: _keepChoices[v ?? 0].$2,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
    );
  }
}

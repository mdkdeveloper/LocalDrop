import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../platform/android.dart'
    show androidIntegrations, importAndroidFiles, pickAndroidFiles;
import '../theme/theme.dart';
import 'drop.dart';
import 'folders_screen.dart';
import 'format.dart';
import 'widgets.dart';
import 'android_folders.dart';

/// The shares of an online device, on its page (`d-remote`, `files-root`).
class RemoteSharesSection extends StatefulWidget {
  const RemoteSharesSection(this.device, {super.key});
  final String device;

  @override
  State<RemoteSharesSection> createState() => _RemoteSharesSectionState();
}

class _RemoteSharesSectionState extends State<RemoteSharesSection> {
  Future<List<RemoteShare>>? _shares;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _shares ??= AppScope.of(context).node.remoteShares(widget.device);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    return FutureBuilder<List<RemoteShare>>(
      future: _shares,
      builder: (context, snap) {
        if (snap.hasError) {
          return Text(
            'Can’t list its folders: ${snap.error is StateError ? (snap.error as StateError).message : snap.error}',
            style: t.bodySmall,
          );
        }
        final list = snap.data;
        if (list == null) {
          return const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (list.isEmpty) {
          return Text(
            'It doesn’t share any folders with you. You can still send to its Inbox.',
            style: t.bodySmall,
          );
        }
        return GroupCard(
          children: [
            for (final sh in list)
              ListTile(
                key: Key('remote-share-${sh.name}'),
                leading: Icon(Icons.folder_outlined, color: c.accent),
                title: Text(sh.name, style: t.titleMedium),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: PermChips(sh.perms),
                ),
                trailing: Icon(Icons.chevron_right, color: c.faint),
                onTap: sh.perms.browse
                    ? () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => RemoteFolderScreen(
                            device: widget.device,
                            share: sh,
                            path: '',
                          ),
                        ),
                      )
                    : null,
              ),
          ],
        );
      },
    );
  }
}

/// One folder of another device's share (`files-remote`, `d-remote-folder`).
class RemoteFolderScreen extends StatefulWidget {
  const RemoteFolderScreen({
    super.key,
    required this.device,
    required this.share,
    required this.path,
  });
  final String device;
  final RemoteShare share;
  final String path;

  @override
  State<RemoteFolderScreen> createState() => _RemoteFolderScreenState();
}

class _RemoteFolderScreenState extends State<RemoteFolderScreen> {
  List<RemoteEntry>? _entries;
  List<int>? _next;
  String? _error;
  final _selected = <String>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_entries == null && _error == null) _load();
  }

  Future<void> _load({bool more = false}) async {
    try {
      final page = await AppScope.of(context).node.listDir(
        widget.device,
        widget.share.id,
        widget.path,
        cursor: more ? _next : null,
      );
      if (!mounted) return;
      setState(() {
        _entries = [if (more) ...?_entries, ...page.entries];
        _next = page.next;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e is StateError ? e.message : '$e');
    }
  }

  Future<void> _download() async {
    final s = AppScope.of(context);
    final inbox = await s.node.inboxDir();
    final String? to;
    if (!mounted) return;
    try {
      to = androidIntegrations
          ? await chooseAndroidFolder(context)
          : await getDirectoryPath(
              initialDirectory: inbox,
              confirmButtonText: 'Download here',
            );
    } on UnimplementedError {
      return _downloadTo(inbox);
    }
    if (to != null) await _downloadTo(to);
  }

  Future<void> _downloadTo(String to) async {
    final s = AppScope.of(context);
    try {
      await s.node.download(
        widget.device,
        widget.share.id,
        _selected.toList(),
        to,
      );
      if (mounted) setState(_selected.clear);
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  Future<void> _delete() async {
    final s = AppScope.of(context);
    final n = _selected.length;
    final where = widget.share.perms.delete == DeleteMode.trash
        ? 'They go to the Trash on ${s.nameOf(widget.device)}.'
        : 'They are deleted permanently on ${s.nameOf(widget.device)}.';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete $n item${n == 1 ? '' : 's'}?'),
        content: Text(where),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.ld.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final r = await s.node.deleteRemote(
        widget.device,
        widget.share.id,
        _selected.toList(),
      );
      final failed = r.entries.where((e) => e.value != null).toList();
      if (failed.isNotEmpty) {
        s.reportError(
          '${failed.length} not deleted: ${failed.first.key} (${failed.first.value})',
        );
      }
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
    if (!mounted) return;
    setState(_selected.clear);
    await _load();
  }

  Future<void> _newFolder() async {
    final s = AppScope.of(context);
    final name = await askText(
      context,
      title: 'New folder',
      label: 'Name',
      initial: '',
      action: 'Create',
    );
    if (name == null || name.trim().isEmpty) return;
    final path = widget.path.isEmpty
        ? name.trim()
        : '${widget.path}/${name.trim()}';
    try {
      await s.node.makeDir(widget.device, widget.share.id, path);
      await _load();
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  Future<void> _upload() async {
    final s = AppScope.of(context);
    if (androidIntegrations) {
      final picked = await pickAndroidFiles();
      if (picked.isEmpty) return;
      try {
        await _uploadPaths(await importAndroidFiles(picked));
      } on PlatformException catch (e) {
        s.reportError("Couldn't read the files: ${e.message}");
      }
      return;
    }
    final List<String> paths;
    try {
      paths = [
        for (final f in await openFiles(confirmButtonText: 'Upload')) f.path,
      ];
    } on UnimplementedError {
      s.reportError("This platform can't pick files here.");
      return;
    }
    await _uploadPaths(paths);
  }

  Future<void> _uploadPaths(List<String> paths) async {
    final s = AppScope.of(context);
    if (paths.isEmpty) return;
    try {
      await s.node.sendToShare(
        widget.device,
        widget.share.id,
        widget.path,
        paths,
      );
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final p = widget.share.perms;
    final crumbs = [
      widget.share.name,
      ...widget.path.split('/').where((x) => x.isNotEmpty),
    ];
    final entries = _entries;
    return FileDropZone(
      enabled: p.upload,
      onDrop: (paths, _) => _uploadPaths(paths),
      overlay: (context, _) => DropLayer(
        title: 'Drop to upload into ${crumbs.join(' / ')}',
        hint: 'On ${AppScope.of(context).nameOf(widget.device)}',
      ),
      child: _scaffold(context, t, c, p, crumbs, entries),
    );
  }

  Widget _scaffold(
    BuildContext context,
    TextTheme t,
    LdColors c,
    Perms p,
    List<String> crumbs,
    List<RemoteEntry>? entries,
  ) {
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(crumbs.join(' › '), overflow: TextOverflow.ellipsis),
            Text(
              AppScope.of(context).nameOf(widget.device),
              style: t.bodySmall,
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Search',
            icon: const Icon(Icons.search),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => RemoteSearchScreen(device: widget.device),
              ),
            ),
          ),
          if (p.upload)
            IconButton(
              tooltip: 'New folder',
              icon: const Icon(Icons.create_new_folder_outlined),
              onPressed: _newFolder,
            ),
          if (p.upload)
            IconButton(
              tooltip: 'Upload here',
              icon: const Icon(Icons.upload_outlined),
              onPressed: _upload,
            ),
        ],
      ),
      bottomNavigationBar: _selected.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${_selected.length} selected',
                        style: t.bodyMedium,
                      ),
                    ),
                    if (p.delete != DeleteMode.deny)
                      TextButton(
                        onPressed: _delete,
                        child: Text(
                          'Delete',
                          style: TextStyle(color: c.danger),
                        ),
                      ),
                    const SizedBox(width: 8),
                    if (p.download)
                      FilledButton(
                        key: const Key('download'),
                        onPressed: _download,
                        child: const Text('Download'),
                      ),
                  ],
                ),
              ),
            ),
      body: _error != null
          ? EmptyState(
              icon: Icons.error_outline,
              title: 'Can’t open this folder',
              body: _error!,
            )
          : entries == null
          ? const Center(child: CircularProgressIndicator())
          : entries.isEmpty
          ? const EmptyState(
              icon: Icons.folder_open,
              title: 'This folder is empty',
              body: 'Nothing here yet.',
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Text('Your access: ', style: t.bodySmall),
                      Expanded(child: PermChips(p)),
                    ],
                  ),
                ),
                GroupCard(
                  children: [
                    for (final e in entries)
                      ListTile(
                        key: Key('entry-${e.name}'),
                        leading: (p.download || p.delete != DeleteMode.deny)
                            ? Checkbox(
                                value: _selected.contains(e.path),
                                onChanged: (on) => setState(
                                  () => on == true
                                      ? _selected.add(e.path)
                                      : _selected.remove(e.path),
                                ),
                              )
                            : null,
                        title: Row(
                          children: [
                            Icon(
                              switch (e.kind) {
                                EntryKind.dir => Icons.folder_outlined,
                                EntryKind.symlink => Icons.link,
                                EntryKind.file => Icons.description_outlined,
                              },
                              size: 20,
                              color: e.kind == EntryKind.dir
                                  ? c.accent
                                  : c.mute,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                e.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                        trailing: e.kind == EntryKind.file
                            ? Text(formatBytes(e.size), style: t.bodySmall)
                            : Icon(Icons.chevron_right, color: c.faint),
                        onTap: e.kind == EntryKind.dir
                            ? () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => RemoteFolderScreen(
                                    device: widget.device,
                                    share: widget.share,
                                    path: e.path,
                                  ),
                                ),
                              )
                            : null,
                      ),
                    if (_next != null)
                      ListTile(
                        title: const Text('Show more'),
                        onTap: () => _load(more: true),
                      ),
                  ],
                ),
              ],
            ),
    );
  }
}

/// Name search in another device's shares (`search`, `d-search`).
class RemoteSearchScreen extends StatefulWidget {
  const RemoteSearchScreen({super.key, required this.device, this.onOpen});
  final String device;

  /// Opens a hit's folder; without it the folder opens as a new page (phone).
  final void Function(RemoteShare share, String folder)? onOpen;

  @override
  State<RemoteSearchScreen> createState() => _RemoteSearchScreenState();
}

class _RemoteSearchScreenState extends State<RemoteSearchScreen> {
  final _q = TextEditingController();
  List<RemoteEntry>? _hits;
  Map<String, RemoteShare> _shares = {};

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final s = AppScope.of(context);
    try {
      if (_shares.isEmpty) {
        _shares = {
          for (final x in await s.node.remoteShares(widget.device)) x.id: x,
        };
      }
      final page = await s.node.search(widget.device, _q.text);
      if (mounted) setState(() => _hits = page.entries);
    } catch (e) {
      s.reportError(e is StateError ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = context.ld;
    final hits = _hits;
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          key: const Key('search-field'),
          controller: _q,
          autofocus: true,
          decoration: InputDecoration(
            hintText: 'Search ${AppScope.of(context).nameOf(widget.device)}',
            border: InputBorder.none,
          ),
          onSubmitted: (_) => _search(),
        ),
        actions: [
          IconButton(icon: const Icon(Icons.search), onPressed: _search),
        ],
      ),
      body: hits == null
          ? Center(
              child: Text(
                'File and folder names in its shared folders',
                style: t.bodySmall,
              ),
            )
          : hits.isEmpty
          ? Center(child: Text('Nothing found', style: t.bodySmall))
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                GroupCard(
                  children: [
                    for (final h in hits)
                      ListTile(
                        leading: Icon(
                          h.kind == EntryKind.dir
                              ? Icons.folder_outlined
                              : Icons.description_outlined,
                          color: h.kind == EntryKind.dir ? c.accent : c.mute,
                        ),
                        title: Text(h.name),
                        subtitle: Text(
                          '${_shares[h.shareId]?.name ?? ''}/${h.path}',
                          style: t.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: h.kind == EntryKind.file
                            ? Text(formatBytes(h.size), style: t.bodySmall)
                            : null,
                        onTap: () {
                          final share = _shares[h.shareId];
                          if (share == null) return;
                          final cut = h.path.lastIndexOf('/');
                          final folder = h.kind == EntryKind.dir
                              ? h.path
                              : (cut < 0 ? '' : h.path.substring(0, cut));
                          final open = widget.onOpen;
                          if (open != null) {
                            Navigator.of(context).pop();
                            open(share, folder);
                            return;
                          }
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => RemoteFolderScreen(
                                device: widget.device,
                                share: share,
                                path: folder,
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ],
            ),
    );
  }
}

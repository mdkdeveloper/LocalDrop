import 'dart:convert';

import 'package:flutter/foundation.dart';

/// How an online device's folders are shown on desktop: only its folders
/// (`d-remote`), or this computer on the left and the device on the right (`d-split`).
enum BrowseMode { remote, split }

/// Detail columns of the desktop file lists (`d-split`, `d-columns`). *Name* is always
/// shown and takes the room the others leave.
enum FileColumn {
  size('Size', 84),
  type('Type', 124),
  modified('Modified', 116);

  const FileColumn(this.title, this.width);
  final String title;

  /// Default width.
  final double width;

  static const minWidth = 56.0;
  static const maxWidth = 480.0;
}

/// Which file list a column layout is for: the browse mode, this device's pane or the
/// other device's, and whether the sidebar is expanded. Each has its own layout.
class ColumnsKey {
  const ColumnsKey({
    required this.mode,
    required this.remote,
    required this.sidebarCollapsed,
  });
  final BrowseMode mode;

  /// The other device's pane (else this device's).
  final bool remote;
  final bool sidebarCollapsed;

  String get id =>
      '${mode.name}.${remote ? 'remote' : 'local'}.'
      '${sidebarCollapsed ? 'rail' : 'full'}';

  /// What the columns menu says it is saved for.
  String describe(String deviceName) =>
      '${mode == BrowseMode.split ? 'Split' : 'Remote'} · '
      '${remote ? deviceName : 'This PC'} · '
      'sidebar ${sidebarCollapsed ? 'collapsed' : 'shown'}';
}

/// Shown columns and widths of one file list. `visible == null`: not chosen yet, the
/// columns that fit are shown.
@immutable
class ColumnPrefs {
  const ColumnPrefs({this.visible, this.widths = const {}});
  final List<FileColumn>? visible;
  final Map<FileColumn, double> widths;

  double widthOf(FileColumn c) => widths[c] ?? c.width;

  /// The shown columns, in their order. Without a choice: what fits [paneWidth].
  List<FileColumn> shown(double paneWidth) =>
      visible ??
      (paneWidth >= 520
          ? FileColumn.values
          : paneWidth >= 400
          ? const [FileColumn.size, FileColumn.modified]
          : const []);

  ColumnPrefs withVisible(List<FileColumn> v) => ColumnPrefs(
    visible: [
      for (final c in FileColumn.values)
        if (v.contains(c)) c,
    ],
    widths: widths,
  );

  ColumnPrefs withWidth(FileColumn c, double w) => ColumnPrefs(
    visible: visible,
    widths: {
      ...widths,
      c: w.clamp(FileColumn.minWidth, FileColumn.maxWidth).toDouble(),
    },
  );

  Map<String, Object?> toJson() => {
    if (visible != null) 'visible': [for (final c in visible!) c.name],
    if (widths.isNotEmpty)
      'widths': {for (final e in widths.entries) e.key.name: e.value},
  };

  static ColumnPrefs fromJson(Object? j) {
    if (j is! Map) return const ColumnPrefs();
    FileColumn? col(Object? n) =>
        FileColumn.values.where((c) => c.name == n).firstOrNull;
    final vis = j['visible'];
    final w = j['widths'];
    return ColumnPrefs(
      visible: vis is List ? [...vis.map(col).nonNulls] : null,
      widths: {
        if (w is Map)
          for (final e in w.entries)
            if (col(e.key) != null && e.value is num)
              col(e.key)!: (e.value as num).toDouble(),
      },
    );
  }
}

/// How the desktop views were left: sidebar expanded or collapsed to icons, browse
/// mode, and each file list's columns. Saved with the node's settings
/// ([NodeClient.setUiLayout]), so it survives restarts.
class ViewLayout extends ChangeNotifier {
  bool _sidebarCollapsed = false;
  BrowseMode _browseMode = BrowseMode.split;
  final _columns = <String, ColumnPrefs>{};

  bool get sidebarCollapsed => _sidebarCollapsed;
  set sidebarCollapsed(bool v) {
    if (v == _sidebarCollapsed) return;
    _sidebarCollapsed = v;
    notifyListeners();
  }

  BrowseMode get browseMode => _browseMode;
  set browseMode(BrowseMode v) {
    if (v == _browseMode) return;
    _browseMode = v;
    notifyListeners();
  }

  ColumnPrefs columns(ColumnsKey key) =>
      _columns[key.id] ?? const ColumnPrefs();

  void setColumns(ColumnsKey key, ColumnPrefs p) {
    _columns[key.id] = p;
    notifyListeners();
  }

  /// Back to the defaults for this list (*Reset widths and columns*).
  void resetColumns(ColumnsKey key) {
    if (_columns.remove(key.id) != null) notifyListeners();
  }

  String toJson() => jsonEncode({
    'sidebarCollapsed': _sidebarCollapsed,
    'browseMode': _browseMode.name,
    'columns': {for (final e in _columns.entries) e.key: e.value.toJson()},
  });

  /// Takes what was saved; anything unreadable keeps its default.
  void load(String json) {
    if (json.isEmpty) return;
    try {
      final j = jsonDecode(json);
      if (j is! Map) return;
      _sidebarCollapsed = j['sidebarCollapsed'] == true;
      _browseMode =
          BrowseMode.values
              .where((m) => m.name == j['browseMode'])
              .firstOrNull ??
          BrowseMode.split;
      _columns.clear();
      final cols = j['columns'];
      if (cols is Map) {
        for (final e in cols.entries) {
          _columns['${e.key}'] = ColumnPrefs.fromJson(e.value);
        }
      }
      notifyListeners();
    } on FormatException {
      // A damaged layout only costs the defaults.
    }
  }
}

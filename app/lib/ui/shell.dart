import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../node/models.dart';
import '../state/app_state.dart';
import '../theme/theme.dart';
import 'device_browser.dart' show PhoneBrowser;
import 'device_screen.dart';
import 'drop.dart';
import 'dialogs.dart';
import 'known_devices.dart';
import 'format.dart';
import 'networks.dart';
import 'folders_screen.dart';
import 'settings_screen.dart';
import 'transfers_screen.dart';
import 'widgets.dart';

/// Where the user is: a top-level section, or one device on desktop.
sealed class Place {
  const Place();
}

class SectionPlace extends Place {
  const SectionPlace(this.section);
  final Section section;
  @override
  bool operator ==(Object other) =>
      other is SectionPlace && other.section == section;
  @override
  int get hashCode => section.hashCode;
}

class DevicePlace extends Place {
  const DevicePlace(this.id);
  final String id;
  @override
  bool operator ==(Object other) => other is DevicePlace && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

/// Desktop: nobody found yet (`d-looking`).
class LookingPlace extends Place {
  const LookingPlace();
  @override
  bool operator ==(Object other) => other is LookingPlace;
  @override
  int get hashCode => 0;
}

/// Phone tabs (wireframe bottom nav); desktop shows devices in the sidebar instead.
enum Section { files, transfers, folders, settings }

/// Main frame after joining: sidebar on desktop, bottom navigation on phones.
class Shell extends StatefulWidget {
  const Shell({super.key});

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  Place _place = const SectionPlace(Section.transfers);
  SettingsTab _settingsTab = SettingsTab.general;

  /// Phones: the device on the right tab of *Files*.
  String? _phoneDevice;
  final _shown = <String>{};
  AppState? _state;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final s = AppScope.of(context);
    if (!identical(s, _state)) {
      if (_state == null && s.devices.isEmpty && s.jobs.isEmpty) {
        // First run: nothing to show yet but the search.
        _place = isWide(context)
            ? const LookingPlace()
            : const SectionPlace(Section.files);
      }
      _state?.removeListener(_onState);
      _state = s..addListener(_onState);
      _onState(); // decisions that arrived before the shell was built
    }
  }

  @override
  void dispose() {
    _state?.removeListener(_onState);
    super.dispose();
  }

  /// Opens each new decision once, and shows errors as a snackbar.
  void _onState() {
    final s = _state!;
    for (final d in s.decisions) {
      final key = '${d.runtimeType}:${d.jobId}';
      if (_shown.add(key)) {
        WidgetsBinding.instance
          ..addPostFrameCallback((_) {
            if (mounted && s.decisions.contains(d)) showDecision(context, d);
          })
          ..ensureVisualUpdate();
      }
    }
    final ask = s.untrustedNetwork;
    if (ask != null &&
        s.askProminently &&
        !isWide(context) &&
        _shown.add('net:${ask.key}')) {
      WidgetsBinding.instance
        ..addPostFrameCallback((_) {
          if (mounted && s.untrustedNetwork == ask) {
            showNewNetworkSheet(context, ask);
          }
        })
        ..ensureVisualUpdate();
    }
    for (final m in s.keyMismatches) {
      if (_shown.add('key:${m.device}')) {
        WidgetsBinding.instance
          ..addPostFrameCallback((_) {
            if (mounted && s.keyMismatches.contains(m)) {
              showKeyMismatch(context, m);
            }
          })
          ..ensureVisualUpdate();
      }
    }
    for (final v in s.versionMismatches) {
      if (_shown.add('version:${v.device}:${v.theirs}')) {
        WidgetsBinding.instance
          ..addPostFrameCallback((_) {
            if (mounted && s.versionMismatches.contains(v)) {
              showVersionMismatch(context, v);
            }
          })
          ..ensureVisualUpdate();
      }
    }
    final request = s.shellRequest;
    if (request != null) {
      s.clearShellRequest();
      WidgetsBinding.instance
        ..addPostFrameCallback((_) {
          if (!mounted) return;
          switch (request) {
            case ShellRequest.transfers:
              _go(const SectionPlace(Section.transfers));
            case ShellRequest.settings:
              setState(() {
                _settingsTab = SettingsTab.general;
                _place = const SectionPlace(Section.settings);
              });
            case ShellRequest.sendFiles:
              sendFilesAnywhere(context);
          }
        })
        ..ensureVisualUpdate();
    }
    final focus = s.focus;
    if (focus != null) {
      s.clearFocus();
      WidgetsBinding.instance
        ..addPostFrameCallback((_) {
          if (mounted) _showFocus(focus);
        })
        ..ensureVisualUpdate();
    }
    final err = s.lastError;
    if (err != null) {
      s.clearError();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(err)));
        }
      });
    }
  }

  void _go(Place p) => setState(() {
    // Desktop: shared folders are a tab of Settings (`d-settings`).
    if (p == const SectionPlace(Section.folders) && isWide(context)) {
      _settingsTab = SettingsTab.folders;
      _place = const SectionPlace(Section.settings);
    } else {
      _place = p;
    }
  });

  /// Shows what a clicked notification is about.
  void _showFocus(AppNotification n) {
    final s = AppScope.of(context);
    switch (n.kind) {
      case NotifyKind.incoming:
        final d = s.decisions.where((d) => d.jobId == n.jobId).firstOrNull;
        if (d != null) {
          showDecision(context, d);
        } else {
          _go(const SectionPlace(Section.transfers));
        }
      case NotifyKind.deviceBack when n.device != null:
        _openDevice(n.device!);
      case NotifyKind.untrustedNetwork:
        _openNetworkSettings();
      default:
        _go(const SectionPlace(Section.transfers));
    }
  }

  void _openNetworkSettings() {
    if (isWide(context)) {
      setState(() {
        _settingsTab = SettingsTab.networks;
        _place = const SectionPlace(Section.settings);
      });
    } else {
      openNetworksPage(context);
    }
  }

  @override
  Widget build(BuildContext context) =>
      isWide(context) ? _desktop(context) : _phone(context);

  Widget _content(Place p) => switch (p) {
    SectionPlace(section: Section.transfers) => const TransfersScreen(),
    SectionPlace(section: Section.files) => PhoneBrowser(
      device: _phoneDevice,
      onDevice: (id) => setState(() => _phoneDevice = id),
      onTransfers: () => _go(const SectionPlace(Section.transfers)),
    ),
    SectionPlace(section: Section.folders) => const FoldersScreen(),
    SectionPlace(section: Section.settings) => SettingsScreen(
      tab: _settingsTab,
      onTab: (t) => setState(() => _settingsTab = t),
    ),
    DevicePlace(:final id) => DeviceScreen(id),
    LookingPlace() => _centered(
      560,
      LookingPanel(onOpen: (id) => _go(DevicePlace(id))),
    ),
  };

  Widget _centered(double width, Widget child) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: width),
        child: child,
      ),
    ),
  );

  /// Desktop main area: the place, unless discovery state takes over
  /// (`d-new-net`, `d-disc-off`).
  Widget _desktopMain(Place place) {
    final s = AppScope.of(context);
    final settings = place == const SectionPlace(Section.settings);
    final ask = s.untrustedNetwork;
    if (ask != null && s.askProminently && !settings) {
      return _centered(
        540,
        Card(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: NewNetworkAsk(ask),
          ),
        ),
      );
    }
    if (!s.discoveryOn && (place is DevicePlace || place is LookingPlace)) {
      return Column(
        children: [
          Expanded(child: _centered(460, const DiscoveryOffCard())),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: PausedBar(
              onView: () => _go(const SectionPlace(Section.transfers)),
            ),
          ),
        ],
      );
    }
    return _content(place);
  }

  void _openDevice(String id) {
    if (isWide(context)) {
      _go(DevicePlace(id));
    } else {
      // Phones: the device's tab in Files, not a page of its own (`files-root`).
      setState(() {
        _phoneDevice = id;
        _place = const SectionPlace(Section.files);
      });
    }
  }

  Widget _desktop(BuildContext context) {
    // Phone tabs without a desktop place: Files maps to Transfers, Folders to the
    // Shared folders tab of Settings.
    final place = switch (_place) {
      SectionPlace(section: Section.files) => const SectionPlace(
        Section.transfers,
      ),
      SectionPlace(section: Section.folders) => const SectionPlace(
        Section.settings,
      ),
      final p => p,
    };
    if (_place == const SectionPlace(Section.folders)) {
      _settingsTab = SettingsTab.folders;
    }
    return Scaffold(
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Collapsed, it stays as a rail of icons (`d-split`), so every place keeps
          // its way out.
          ListenableBuilder(
            listenable: AppScope.of(context).layout,
            builder: (context, _) => _Sidebar(
              place: place,
              onGo: _go,
              collapsed: AppScope.of(context).layout.sidebarCollapsed,
            ),
          ),
          Expanded(
            child: Column(
              children: [
                _Toolbar(
                  onNetworks: () => showNetworkMenu(
                    context,
                    onSettings: _openNetworkSettings,
                  ),
                ),
                const _NetworkBanner(),
                Expanded(child: _desktopMain(place)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _phone(BuildContext context) {
    final section = switch (_place) {
      SectionPlace(:final section) => section,
      DevicePlace() || LookingPlace() => Section.files,
    };
    final s = AppScope.of(context);
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            const _NetworkBanner(),
            Expanded(child: _content(SectionPlace(section))),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: section.index,
        onDestinationSelected: (i) => _go(SectionPlace(Section.values[i])),
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.devices_outlined),
            selectedIcon: Icon(Icons.devices),
            label: 'Files',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: s.runningCount > 0,
              label: Text('${s.runningCount}'),
              child: const Icon(Icons.swap_vert),
            ),
            label: 'Transfers',
          ),
          const NavigationDestination(
            icon: Icon(Icons.folder_shared_outlined),
            selectedIcon: Icon(Icons.folder_shared),
            label: 'Folders',
          ),
          const NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}

/// How long the sidebar takes to collapse or expand.
const _sidebarAnimation = Duration(milliseconds: 200);

// Every part of the sidebar keeps its height collapsed and expanded, and every icon
// its left edge, so switching only changes the width: nothing moves up or down.
const double _sideRowHeight = 48;
const double _sideRowGap = 2;
const double _sideHeaderHeight = 44;
const double _sideSectionHeight = 28;
const double _sideInset = 8;

/// From a row's edge to its 28 px icon: centred in the rail (64 − 2·8 − 28) / 2.
const double _sideLeadPad = 10;

/// Devices get a bigger icon than the other rows, so the platform logo in it reads;
/// it keeps the same centre.
const double _sideAvatarSize = 40;

/// A row's inner width when expanded: rows are laid out at this width and clipped,
/// so text never rewraps while the width changes.
const double _sideFullInner = LdSize.sidebarWidth - 2 * _sideInset;

/// How far the sidebar is collapsed (0 expanded, 1 rail), for the parts that fade.
class _SideProgress {
  const _SideProgress(this.t, {required this.rail});
  final double t;

  /// Where it is heading: the rail gets tooltips at once.
  final bool rail;

  /// Labels fade out early when collapsing and in late when expanding.
  double get labels => (1 - t * 1.6).clamp(0.0, 1.0);

  /// Dividers and badges take over in the rail.
  double get railOnly => ((t - 0.4) / 0.6).clamp(0.0, 1.0);

  /// Fully collapsed: the labels leave the tree.
  bool get showLabels => t < 0.999;
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.place,
    required this.onGo,
    this.collapsed = false,
  });
  final Place place;
  final ValueChanged<Place> onGo;

  /// Icons only, in a narrow bar; the same items and badges.
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return TweenAnimationBuilder<double>(
      tween: Tween(end: collapsed ? 1 : 0),
      duration: still ? Duration.zero : _sidebarAnimation,
      curve: Curves.easeOutCubic,
      builder: (context, t, _) =>
          _build(context, _SideProgress(t, rail: collapsed)),
    );
  }

  Widget _deviceItem(DeviceView d, _SideProgress p) => _SideItem(
    progress: p,
    badge: d.presence == Presence.offline && d.queuedJobs > 0
        ? '${d.queuedJobs}'
        : null,
    selected: place == DevicePlace(d.id),
    leadMarksSelection: true,
    leadSize: _sideAvatarSize,
    lead: DeviceAvatar(
      d,
      size: _sideAvatarSize,
      selected: place == DevicePlace(d.id),
    ),
    title: d.name,
    sub: d.presence == Presence.offline
        ? [
            if (d.lastSeenUnix > 0)
              'Last seen ${formatAgo(d.lastSeenUnix).toLowerCase()}',
            if (d.queuedJobs > 0) '${d.queuedJobs} queued',
          ].join(' · ')
        : d.presence == Presence.found
        ? 'Connecting…'
        : 'Online',
    trailing: d.presence == Presence.offline && d.queuedJobs > 0
        ? StateChip('${d.queuedJobs}')
        : null,
    onTap: () => onGo(DevicePlace(d.id)),
  );

  Widget _build(BuildContext context, _SideProgress p) {
    final s = AppScope.of(context);
    final c = context.ld;
    final t = Theme.of(context).textTheme;
    final width =
        LdSize.sidebarWidth +
        (LdSize.sidebarRailWidth - LdSize.sidebarWidth) * p.t;
    final inner = width - 2 * _sideInset;

    // Drop files on a device in the sidebar: its inbox, or its queue while offline.
    Widget device(DeviceView d) => FileDropZone(
      onDrop: (paths, _) => s.send(d.id, paths),
      overlay: (context, _) => IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(color: c.accent, width: 2),
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
      child: _deviceItem(d, p),
    );

    // A label when expanded, a divider in the rail, in the same height.
    Widget section(String label) => SizedBox(
      height: _sideSectionHeight,
      child: Stack(
        children: [
          if (p.showLabels)
            Positioned(
              left: 4,
              bottom: 6,
              width: _sideFullInner - 8,
              child: Opacity(
                opacity: p.labels,
                child: Text(
                  label.toUpperCase(),
                  style: t.labelSmall,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.fade,
                ),
              ),
            ),
          Center(
            child: Opacity(
              opacity: p.railOnly,
              child: Divider(height: 1, color: c.line),
            ),
          ),
        ],
      ),
    );

    final logo = Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: c.accent,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(Icons.swap_vert_rounded, size: 18, color: c.onAccent),
    );
    final toggle = IconButton(
      key: const Key('sidebar-toggle'),
      tooltip: collapsed ? 'Expand sidebar' : 'Collapse sidebar',
      visualDensity: VisualDensity.compact,
      icon: Icon(
        collapsed ? Icons.view_sidebar_outlined : Icons.view_sidebar,
        size: 20,
        color: c.mute,
      ),
      onPressed: () => s.layout.sidebarCollapsed = !collapsed,
    );
    // The name fades; the toggle slides from the right end to the rail's centre.
    final header = SizedBox(
      height: _sideHeaderHeight,
      child: Stack(
        children: [
          if (p.showLabels)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: _sideFullInner - 40,
              child: IgnorePointer(
                ignoring: p.rail,
                child: Opacity(
                  opacity: p.labels,
                  child: Row(
                    children: [
                      const SizedBox(width: _sideLeadPad),
                      logo,
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'LocalDrop',
                              style: t.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                              maxLines: 1,
                              softWrap: false,
                            ),
                            Text(
                              '${s.group?.name} · ${s.group?.fingerprint}',
                              style: t.bodySmall,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Positioned(
            left: (inner - 40) * (1 - p.t) + 4 * p.t,
            top: (_sideHeaderHeight - 40) / 2,
            width: 40,
            height: 40,
            child: Center(child: toggle),
          ),
        ],
      ),
    );

    final online = s.onlineDevices;
    final offline = s.offlineDevices;
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(right: BorderSide(color: c.line)),
      ),
      padding: const EdgeInsets.fromLTRB(_sideInset, 16, _sideInset, 16),
      clipBehavior: Clip.hardEdge,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          const SizedBox(height: 8),
          Expanded(
            child: ListView(
              children: [
                section('Devices'),
                if (online.isEmpty)
                  _SideItem(
                    progress: p,
                    selected: place == const LookingPlace(),
                    onTap: () => onGo(const LookingPlace()),
                    lead: SizedBox(
                      width: 28,
                      height: 28,
                      child: s.searchingLabel != null
                          ? Padding(
                              padding: const EdgeInsets.all(6),
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: c.mute,
                              ),
                            )
                          : Icon(
                              Icons.portable_wifi_off,
                              size: 20,
                              color: c.faint,
                            ),
                    ),
                    title: s.searchingLabel != null
                        ? 'Searching on ${s.searchingLabel}…'
                        : 'Not searching',
                    sub: 'No devices yet',
                  ),
                ...online.map(device),
                if (offline.isNotEmpty) ...[
                  section('Known · offline'),
                  ...offline.map(device),
                ],
              ],
            ),
          ),
          _SideItem(
            progress: p,
            badge: s.runningCount > 0 ? '${s.runningCount}' : null,
            selected: place == const SectionPlace(Section.transfers),
            lead: Icon(Icons.swap_vert, color: c.mute),
            title: 'Transfers',
            trailing: s.runningCount > 0
                ? StateChip('${s.runningCount}', tone: ChipTone.accent)
                : null,
            onTap: () => onGo(const SectionPlace(Section.transfers)),
          ),
          _SideItem(
            progress: p,
            selected: place == const SectionPlace(Section.settings),
            lead: Icon(Icons.settings_outlined, color: c.mute),
            title: 'Settings',
            onTap: () => onGo(const SectionPlace(Section.settings)),
          ),
        ],
      ),
    );
  }
}

class _SideItem extends StatelessWidget {
  const _SideItem({
    required this.progress,
    required this.selected,
    required this.lead,
    required this.title,
    this.sub,
    this.trailing,
    this.onTap,
    this.badge,
    this.leadSize = 28,
    this.leadMarksSelection = false,
  });

  /// In the rail: the icon only, the name in a tooltip, [badge] on the icon.
  final _SideProgress progress;
  final String? badge;

  /// The icon's box, centred where a 28 px icon is.
  final double leadSize;

  /// The icon shows the selection itself (by colour): the row's background fades
  /// out in the rail, where it would only frame the icon as a bigger box.
  final bool leadMarksSelection;

  final bool selected;
  final Widget lead;
  final String title;
  final String? sub;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.ld;
    final t = Theme.of(context).textTheme;
    final p = progress;
    final content = Row(
      children: [
        SizedBox(width: _sideLeadPad - (leadSize - 28) / 2),
        SizedBox.square(
          dimension: leadSize,
          child: Center(
            child: Badge(
              isLabelVisible: badge != null && p.t > 0.5,
              label: Text(badge ?? ''),
              backgroundColor: c.accent,
              textColor: c.onAccent,
              child: lead,
            ),
          ),
        ),
        if (p.showLabels) ...[
          SizedBox(width: 10 - (leadSize - 28) / 2),
          Expanded(
            child: Opacity(
              opacity: p.labels,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: t.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (sub != null && sub!.isNotEmpty)
                          Text(
                            sub!,
                            style: t.bodySmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                  if (trailing != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 6, right: 8),
                      child: trailing,
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
    Widget item = Padding(
      padding: const EdgeInsets.only(bottom: _sideRowGap),
      child: Material(
        color: !selected
            ? Colors.transparent
            : leadMarksSelection
            ? c.surface2.withValues(alpha: c.surface2.a * (1 - p.t))
            : c.surface2,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.hardEdge,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: SizedBox(
            height: _sideRowHeight,
            // Laid out at the expanded width and clipped to the current one.
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: _sideFullInner,
              maxWidth: _sideFullInner,
              child: content,
            ),
          ),
        ),
      ),
    );
    if (p.rail) {
      item = Tooltip(
        message: [title, if (sub != null && sub!.isNotEmpty) sub].join(' · '),
        waitDuration: const Duration(milliseconds: 400),
        child: item,
      );
    }
    return item;
  }
}

/// Desktop top bar: the discovery pill with the network menu. Every place has its own
/// header below it (`d-split`, `d-transfers`, `d-settings`, …).
class _Toolbar extends StatelessWidget {
  const _Toolbar({required this.onNetworks});
  final VoidCallback onNetworks;

  @override
  Widget build(BuildContext context) {
    final c = context.ld;
    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.line)),
      ),
      child: Row(
        children: [
          const Spacer(),
          DiscoveryPill(onOpen: onNetworks),
        ],
      ),
    );
  }
}

/// "LocalDrop only searches on networks you trust. Trust “Office-5G”?" while another
/// trusted network keeps discovery running; otherwise the ask takes the main area.
class _NetworkBanner extends StatelessWidget {
  const _NetworkBanner();

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final net = s.untrustedNetwork;
    if (net == null || s.askProminently) return const SizedBox.shrink();
    final c = context.ld;
    final t = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: c.accentSoft,
        borderRadius: BorderRadius.circular(LdSize.cardRadius),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Icon(Icons.wifi, color: c.accent, size: 20),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: 'Trust “${net.label}”? ',
                    style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  TextSpan(
                    text: 'LocalDrop only searches on networks you trust.',
                    style: t.bodyMedium,
                  ),
                ],
              ),
            ),
          ),
          TextButton(
            onPressed: () => s.answerNetwork(trust: false, neverAsk: true),
            child: const Text('Never ask'),
          ),
          TextButton(
            onPressed: () => s.answerNetwork(trust: false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => s.answerNetwork(trust: true),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            ),
            child: const Text('Trust this network'),
          ),
        ],
      ),
    );
  }
}

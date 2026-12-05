import '../node/models.dart';
import '../ui/format.dart' show formatBytes;

/// What a notification is about; each kind has its own switch in Settings ›
/// Notifications ([NotifyPrefs]).
enum NotifyKind { incoming, finished, failed, untrustedNetwork, deviceBack }

/// A button on a notification (`d-tray`, `notifs`). Clicking the notification itself
/// is [open].
enum NotifyAction {
  /// Incoming request: decline without opening the app.
  decline,

  /// Incoming request: open the accept dialog.
  review,

  /// Untrusted network: keep discovery off.
  notNow,

  /// Untrusted network: trust it.
  trust,

  /// Open the matching screen (Transfers, the device's page, the dialog).
  open,
}

/// A system notification the app wants to show. Presenters (desktop toast, Android
/// notification, the in-app fallback) only draw it and report the chosen action back
/// to [AppState.notificationAction].
class AppNotification {
  const AppNotification({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    this.actions = const [],
    this.jobId,
    this.device,
  });

  /// Stable per subject, so a newer notification about the same job or device
  /// replaces the older one instead of stacking.
  final String id;
  final NotifyKind kind;
  final String title;
  final String body;

  /// Buttons, the primary one last (as the wireframes draw them).
  final List<(NotifyAction, String)> actions;
  final String? jobId;
  final String? device;
}

String _items(int n) => n == 1 ? '1 item' : '$n items';

String _files(int n) => n == 1 ? '1 file' : '$n files';

/// The notification [e] calls for, or `null`. Must be called before [e] is applied,
/// so [jobs] and [devices] still hold the state it changes.
AppNotification? notificationFor(
  NodeEvent e, {
  required NotifyPrefs prefs,
  required Map<String, JobView> jobs,
  required Map<String, DeviceView> devices,
}) {
  String name(String id) => devices[id]?.name ?? 'A device';
  switch (e) {
    case IncomingRequest(:final id, :final from, :final name, :final files):
      if (!prefs.incoming) return null;
      return AppNotification(
        id: 'job-$id',
        kind: NotifyKind.incoming,
        title:
            '${devices[from]?.name ?? 'A device'} wants to send ${_items(files)}',
        body: '${formatBytes(e.bytes)} · $name',
        actions: const [
          (NotifyAction.decline, 'Decline'),
          (NotifyAction.review, 'Review'),
        ],
        jobId: id,
        device: from,
      );
    case JobStateChanged(:final id, :final state):
      final j = jobs[id];
      if (j == null || j.state == state) return null;
      final out = j.direction == Direction.outgoing;
      final peer = name(j.peer);
      AppNotification job(NotifyKind kind, String title, String body) =>
          AppNotification(
            id: 'job-$id',
            kind: kind,
            title: title,
            body: body,
            actions: const [(NotifyAction.open, 'Show in Transfers')],
            jobId: id,
            device: j.peer,
          );
      final size = '${_files(j.filesTotal)} · ${formatBytes(j.bytesTotal)}';
      switch (state) {
        case JobState.completed:
          if (!prefs.finished) return null;
          return job(
            NotifyKind.finished,
            out ? '${j.name} sent to $peer' : 'Received ${j.name} from $peer',
            size,
          );
        case JobState.completedWithErrors:
          if (!prefs.failed) return null;
          return job(
            NotifyKind.failed,
            out
                ? '${j.name} sent to $peer, some files failed'
                : 'Received ${j.name} from $peer, some files failed',
            'Open the details to retry them.',
          );
        case JobState.failed:
          if (!prefs.failed) return null;
          return job(
            NotifyKind.failed,
            out
                ? "Couldn't send ${j.name} to $peer"
                : "Couldn't receive ${j.name} from $peer",
            size,
          );
        case JobState.rejected when out:
          if (!prefs.failed) return null;
          return job(NotifyKind.failed, '$peer declined ${j.name}', size);
        case JobState.noAnswer when out:
          if (!prefs.failed) return null;
          return job(
            NotifyKind.failed,
            "$peer didn't answer about ${j.name}",
            'Offer it again from Transfers.',
          );
        case JobState.expired when out:
          if (!prefs.failed) return null;
          return job(
            NotifyKind.failed,
            '${j.name} expired',
            '$peer didn\'t come back in time.',
          );
        default:
          return null;
      }
    case UntrustedNetwork(:final key, :final label):
      if (!prefs.untrustedNetwork) return null;
      return AppNotification(
        id: 'net-$key',
        kind: NotifyKind.untrustedNetwork,
        title: 'Not searching on “$label”',
        body: 'LocalDrop only searches on networks you trust.',
        actions: const [
          (NotifyAction.notNow, 'Not now'),
          (NotifyAction.trust, 'Trust'),
        ],
      );
    case PeerOnline(:final device, :final name):
      if (!prefs.deviceBack) return null;
      final before = devices[device];
      if (before != null && before.presence == Presence.online) return null;
      final queued = jobs.values
          .where(
            (j) =>
                j.peer == device &&
                j.direction == Direction.outgoing &&
                j.state.isActive,
          )
          .length;
      if (queued == 0) return null;
      return AppNotification(
        id: 'dev-$device',
        kind: NotifyKind.deviceBack,
        title: '$name is back',
        body: 'Sending ${_items(queued)} queued for it',
        actions: const [(NotifyAction.open, 'Open')],
        device: device,
      );
    default:
      return null;
  }
}

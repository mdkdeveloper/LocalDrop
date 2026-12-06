# Node API

The API that front-ends (the CLI and the Flutter app) use. It lives in `localdrop-node`;
the Flutter app reaches it through a thin `flutter_rust_bridge` crate
([architecture.md](architecture.md#ffi-boundary)). This document is the contract between
the core and the app tracks of the [development plan](development-plan.md): the app is
built against it from phase 0, first with the [fake node](#fake-node).

Status markers: **✔** works now, **M1…M5** returns `Error::NotImplemented` until that
milestone.

## Rules

- Owned types only (`String`, `Vec`, plain structs and enums). Ids are typed in Rust
  (`DeviceId`, `JobId`, `ShareId`) and become 32-character hex strings in the bridge.
- One event channel per node (`mpsc::UnboundedReceiver<NodeEvent>`, a `Stream` in Dart).
  No callbacks into Dart.
- Commands return `Result<_, Error>`; the bridge maps `Error` to a Dart exception with
  its message. `InvalidState` means the action doesn't fit the item's current state (the
  UI should not have offered it).
- Commands change state and also emit the matching event, so the UI can update from
  events alone and use the getters only for the first load.
- No platform code in Rust for what the OS owns: pickers, notifications, foreground
  services, secure storage. The app does those and passes results in.

## Creating a node

```rust
let (node, events) = Node::new(config, identity, group, group_key, store);
```

| Argument | What |
|---|---|
| `config: NodeConfig` | device name, `inbox_dir`, `deferred_inbox_dir`, `job_subfolder`, listen port, accept settings, outbox storage |
| `identity: DeviceIdentity` | the device key from secure storage (generated on first launch) |
| `group: GroupConfig`, `group_key: GroupKey` | from the join form; the password itself is not kept |
| `store: Arc<dyn Store>` | `RedbStore` (one `redb` file; `Node::open_persistent(dir)` puts it at `<state dir>/state.redb`), or `MemoryStore` for tests |

Joining is building the key (`GroupKey::derive`, 0.3–1 s, run off the UI thread) and
creating the node; screens `join` / `d-join`.

`StateDir::new(dir)` keeps settings and keys in one folder; keys are `0600` files.
`.with_system_keys()` (feature `system-keys`, desktop) keeps them in the system key store
instead, and `.with_default_inbox(dir)` gives the platform's receive folder for a device whose
user hasn't picked one (Android passes `Download/LocalDrop`; the bridge's
`LdNode::open(home, default_inbox)`), `.with_sealed_keys(key)` keeps them in `*.sealed`
files encrypted with a 32-byte key the app holds (Android: wrapped by the Keystore; the
bridge's `set_file_key`), and `.with_secret_store(store)` takes any `SecretStore` (`get` /
`set` / `delete` by name), e.g. a test double. See
[security.md](security.md#key-storage).

`set_wifi_name(Some(name))` (process-wide, bridge `set_wifi_name`) gives the Wi-Fi name
on systems where the interface list has none, for network fingerprints
([networks.md](networks.md#getting-the-wi-fi-name)). `Node::received_paths(job)` lists
where an incoming job's finished files landed (Android indexes them in MediaStore).

## Commands

### Lifecycle and group

| Command | Status | Screens |
|---|---|---|
| `start()` / `stop()` | M1 / ✔ | — |
| `set_discovery(on)` | M1 | `disc-off`, `d-disc-off`, discovery switch |
| `group_info() -> GroupInfo{name, fingerprint}` | ✔ | `group`, settings |
| `set_device_name(name)`, `set_visible(on)` | ✔ | `group`, `d-general` |
| `fixed_port()` / `set_fixed_port(port)` — 0 = random; a running node restarts its endpoint and discovery | ✔ | `d-general` (*Listening port*) |
| `change_password(current, new) -> GroupInfo` | ✔ | `change-pass`, `d-change-pass` |
| `leave_group(keep_queue, forget_devices)` | ✔ | `leave`, `d-leave` |

### Devices and networks

| Command | Status | Screens |
|---|---|---|
| `devices() -> Vec<DeviceView>` | ✔ (presence always `Offline` until M1) | `devices`, `d-devices`, `known` |
| `set_device_accept(device, Option<AcceptPolicy>)` | ✔ | `device`, `d-device` |
| `forget_device(device)` — cancels its queued jobs | ✔ | `device`, `d-device` |
| `connect_address(address, remember) -> DeviceId` | ✔ | `connect`, `d-connect` |
| `ping(device) -> Duration` | ✔ | (CLI) |
| `listen_port() -> Option<u16>` | ✔ | `d-general` |
| `networks() -> Vec<NetworkView>` | ✔ | `networks`, `d-networks`, `d-net-menu` |
| `set_network_trust(key, NetworkTrust)` | ✔ | `new-net`, `d-new-net`, `networks` |
| `rename_network(key, label)` / `forget_network(key)` | ✔ | `networks`, `d-networks` |
| `network_settings() -> NetworkSettings` / `set_network_settings(..)` | ✔ | `networks`, `d-networks`, `d-net-menu` |

`DeviceView{id, name, presence: Online|Found|Offline, last_seen_unix, accept_override,
queued_jobs}`.

`NetworkView{key, label, kind: WiFi|Ethernet, address, last_seen_unix, connected, active,
trust: Trusted|NotTrusted|NeverAsk, weak_identity}`: connected networks first, then
remembered ones. `key` is the full hex fingerprint; events and the CLI may use its first
8 characters, which every command accepts. `address` is this device's address while
connected (`192.168.1.23/24`). `active` means trusted and selected in the network menu;
whether discovery actually runs also depends on the switch (`DiscoveryChanged`).

`NetworkSettings{trust_every_network, selection: TrustedNetworks|Only(key),
discover_at_launch, on_new_network: AskToTrust|StaySilent, include_interfaces}`. The bridge
exposes `set_network_settings` with a whole `NetworkSettings` value instead of the Rust
closure.

`connect_address` takes `ip[:port]` or a host name; without a port it tries 47474, the
port to set as fixed on devices that should be reachable that way (discovery uses a random
port by default). The address must be on a trusted network of the other device. With
`remember` it is saved and tried again at every start.

Presence: `Found` = announcement seen, `Online` = authenticated connection. A lost
announcement doesn't take an online device offline (QUIC keep-alives decide); a closed
connection goes back to `Found` while it is still announced, otherwise `Offline`.

The app shows the *Trust this network?* ask prominently (sheet on phones, main area on
desktop) when no trusted network is connected, and as a banner when another trusted network
keeps discovery running.

### Jobs

| Command | Status | Screens |
|---|---|---|
| `send(SendRequest{target, sources, destination}) -> JobId` | ✔ live when online (M3a), else queued; destination `Inbox` (shares M4) | `send`, `d-send`, `d-drop` |
| `queue_send(SendRequest) -> JobId` | ✔ | `files-offline`, `d-offline` |
| `jobs() -> Vec<JobView>` — active in queue order, then history | ✔ | `transfers`, `d-transfers`, `history` |
| `job_action(id, JobAction)` | ✔ Pause, Resume, MoveToTop, Cancel, Clear, OfferAgain (`NoAnswer` → offered again), RetryFailed (outgoing `CompletedWithErrors`) | `job-menu`, `d-job-menu`, `details` |
| `job_files(id) -> Vec<FileView{index, path, size, state}>` — `state`: `Waiting`, `Done`, `Failed(FileFailReason)`, `Skipped(SkipReason)`; files only, manifest order | ✔ (M3c), both sides | `details`, `d-details` |
| `answer_request(id, AcceptAnswer{accept, always})` | ✔; `always` sets the device's override to auto-accept; unanswered requests are declined after 10 minutes (`JobReject{NoAnswer}`, `DecisionMade` closes the dialog) | `incoming`, `d-incoming` |
| `inbox_dir()` / `set_inbox_dir(path)` — saved in the settings | ✔ | `settings`, `d-general` |
| `answer_conflict(id, Option<ConflictMode>)` — `None` cancels; on the sender or the owner, the first answer wins | ✔ (M4b) | `conflict`, `d-conflict`, `mirror`, `d-mirror` |
| `answer_source_changed(id, SourceChangedChoice)` — `SendCurrent`, `SkipChanged`, `Cancel`, `Later` | ✔ (M5) | `changed`, `d-changed` |
| `source_changes(id) -> SourceChanges{changed: [ChangedFile{path, size_before, size_now}], missing, unchanged}` — checked now | ✔ (M5) | `changed`, `d-changed` |
| `change_destination(id, Destination)` — outgoing, not accepted yet, `Waiting` / `Paused` / `SourceChanged` | ✔ (M5) | `files-offline`, `d-offline` |
| `set_job_expiry(id, Option<unix>)` — dropped as `Expired` if it hasn't started by then | ✔ (M5) | `files-offline`, `d-offline` |
| `cached_shares(peer) -> Vec<ShareInfo>` — the peer's shares at its last connection | ✔ (M5) | `files-offline`, `d-offline` |
| `measure_sources(paths) -> (files, bytes)`, `copies_to_outbox()` — the size prompt before copying | ✔ (M5) | `send` (mobile) |

Queued jobs to a device are offered as soon as it is connected, in queue order; while one
job waits for the receiver's answer, the next ones go ahead. Progress arrives as
`JobProgress` (~4/s, the receiver's written bytes) on both sides; `JobStateChanged` reports
`InProgress`, `AwaitingAccept`, `Completed`, `CompletedWithErrors`, `Rejected` and
`Cancelled`, `LowSpace` (with a `LowSpace{free, needed}` event). A job whose device
disconnects goes back to `Waiting` and continues where it stopped when the device is
back, also after a restart of either side: finished files are skipped, a partly received
file continues at its first unverified segment. At start the node puts jobs that were
running back to `Waiting` and deletes the partial files of jobs that ended.

*Retry failed* re-reads the size and time of the failed and skipped files (a changed
file is sent as it is now), forgets their failures and puts the job back in the queue;
offered again, the receiver gives those files another chance and skips the ones it has.
Each side keeps the outcome of every file in the store, so `job_files` also works for
history.

`send` scans files and folders for metadata only (no reading, no hashing); a folder keeps
its structure, symbolic links are skipped. With `OutboxStorage::CopyToCache` the files
are copied into `<cache>/<job id>/` and the copies are deleted when the job is cancelled.
The job name is the item's name, or *"first and N more"* for several items.

`JobView{id, peer, direction: Outgoing|Incoming, name, destination, share_name, deferred,
files_total, bytes_total, bytes_done, state, created_unix, expires_unix}`. `share_name` names
the destination share: this device's own for an incoming job, the peer's cached share list
for an outgoing one; empty for the inbox or when unknown.

Send ahead (M5, [deferred-send.md](deferred-send.md)): a deferred job is checked against
the disk before its first offer; changes put it in `SourceChanged` with a
`SourceChanged` event. Uploads into a share of an offline device need that share to
have allowed `upload` at the last connection (`PermissionDenied` otherwise); the owner
checks again on delivery. `JobState` values and which actions fit
each state: [transfers.md](transfers.md#job-actions).

### Remote shares (M4)

| Command | Screens |
|---|---|
| `remote_shares(peer) -> Vec<ShareInfo>` | `files-root`, `d-remote` |
| `list_dir(peer, share, path, cursor) -> (Vec<DirEntry>, Option<Cursor>)` | `files-remote`, `d-remote-folder` |
| `search(peer, shares, query, cursor) -> (Vec<SearchHit>, Option<Cursor>)` | `search`, `d-search` |
| `download(peer, share, paths, to) -> JobId` | `files-remote`, `d-split` |
| `delete_remote(peer, share, paths) -> Vec<(path, Option<error>)>` | `delete`, `d-delete` |
| `make_dir(peer, share, path)` | `files-remote` |
| `rename_remote(peer, share, path, new_name)` | `d-remote-folder` |
| `stat_remote(peer, share, paths) -> Vec<(path, Option<DirEntry>)>` | `d-remote` (Modified of each share) |

All of them ✔ since M4a; they need the peer online and fail with `PermissionDenied`
or `NotFound` from the owner. A download lands in `to` without an accept dialog.

### Own shares (M4a)

| Command | Screens |
|---|---|
| `shares() -> Vec<(Share, Permissions)>` — with the defaults filled in | `folders`, `empty-folders`, `d-no-shares` |
| `add_share(name, root, Audience, PermissionOverrides) -> ShareId` — root must be a folder; stored canonical | `add-share`, `d-add-share` |
| `update_share(Share)` (not its folder), `remove_share(id)` (files untouched) | `share` |
| `share_defaults() -> (Permissions, ConflictPolicy)`, `set_share_defaults(..)` | `d-defaults` |

`Audience = AllMembers | Devices([DeviceId])`; `PermissionOverrides` has an `Option` per
field (`None` = inherit); `Permissions{browse, download, upload, delete: Deny|Trash|Permanent}`
defaults to read-only. Saved in the settings file.

Uploads into a share are `send` with `Destination::Share{share_id, path}` (M4b): the
owner checks `upload` there and for every target (nested shares, links), skips identical
files (`FileState::Kept`), and applies the share's conflict policy (`Auto(mode)`, or
`Ask` both sides with `ConflictAsked`). 

### Backups and app trash (M4c)

| Command | Screens |
|---|---|
| `backups(share: Option<ShareId>) -> Vec<BackupSetView{share_id, share_name, name, kind: Backup\|Trash, created_unix, from, files, bytes}>` — newest first | `backups`, `d-backups` |
| `backup_files(share, kind, set) -> Vec<(path, size)>` | `backups` (open set) |
| `restore_backup(share, kind, set, only: Option<Vec<path>>, keep_set) -> Restored{files, errors}` — current versions to the trash | `restore`, `d-restore` |
| `delete_backup(share, kind, set)`, `clear_backups(share: Option, kind) -> u32` — permanent | `clear-backups`, `d-clear-backups` |
| `set_backup_retention(share: Option, Option<Retention{max_days, max_bytes}>)` | `d-defaults`, `share` |

### App settings (M6a)

| Command | Screens |
|---|---|
| `default_accept()`, `set_default_accept(AcceptPolicy)` — devices without their own policy | `d-defaults`, `settings` |
| `deferred_inbox_dir() -> Option<path>`, `set_deferred_inbox_dir(Option<path>)` — files from offline queues; `None` = like the inbox | `d-general` |
| `device_folders(device) -> DeviceFolders{inbox_dir, deferred_inbox_dir}`, `set_device_folders(..)` — both `None` = like the app settings; dropped with `forget_device` | `d-device`, `device` |
| `app_prefs() -> AppPrefs`, `set_app_prefs(AppPrefs)` — theme, startup, notifications, `close_action` (`Ask`/`Tray`/`Quit`) | `d-general`, `settings`, `notifs`, `d-close` |
| `ui_layout() -> String`, `set_ui_layout(String)` — the app's view layout (sidebar collapsed, browse mode, columns per view) as its own JSON; the node only keeps it | `d-split`, `d-columns` |

All of them are saved in `settings.json`. Where a job lands: for a job from a sender's
offline queue, the device's own folder for that, else the app's, else the inbox; the
inbox is the device's own, else the app's. A job that already started keeps its folder.

`AppPrefs{theme: System|Light|Dark, launch_at_login, run_in_background, notify}` are the
app's own settings, kept by the node so they live in one file; the node does not act on
them. `notify` has one switch per notification kind: `incoming`, `finished`, `failed`
(failed, declined, no answer, expired), `untrusted_network`, `device_back`.

#### Notifications

The app turns events into notifications (`app/lib/state/notifications.dart`), filtered
by `notify`, and hands them to the platform presenter (desktop toasts in M6b, Android
in M6c). Each has a stable id per job, network or device, so a newer one replaces the
older; buttons and a click come back as `notificationAction`:

| Event | Notification | Buttons |
|---|---|---|
| `IncomingRequest` | *Laptop wants to send 11 items* | Decline / Review |
| `JobStateChanged` → `Completed` | *Holiday sent to Laptop* / *Received Holiday from Laptop* | Show in Transfers |
| → `CompletedWithErrors`, `Failed`; outgoing `Rejected`, `NoAnswer`, `Expired` | *Couldn't send …*, *Laptop declined …*, … | Show in Transfers |
| `UntrustedNetwork` | *Not searching on “Office-5G”* | Not now / Trust |
| `PeerOnline` of a device that was away, with queued jobs | *iPad is back* | Open |

## Events

All variants of `NodeEvent` (`#[non_exhaustive]`: the app must handle unknown ones):

| Event | Meaning | UI |
|---|---|---|
| `DiscoveryChanged{on, active_networks}` | switch or active networks changed | header, `disc-off` |
| `UntrustedNetwork{key, label}` | connected to a network that isn't trusted | `new-net` sheet, `d-new-net` banner |
| `PeerFound{device}` | announcement seen | device list |
| `PeerOnline{device, name}` / `PeerOffline{device}` | authenticated / gone | device list |
| `KeyMismatch{device, name}` | known device with a different key, refused | `key`, `d-key` |
| `JobAdded{job}` | new row in a queue | transfers |
| `JobStateChanged{id, state}` | state change | row, details |
| `JobProgress{id, bytes_done, bytes_total, speed_bps}` | ~4/s for the job in flight | row, details, tray |
| `JobUpdated{job}` | destination or expiry changed | row |
| `JobRemoved{id}` | row cleared | transfers |
| `IncomingRequest{id, from, name, files, bytes, destination}` | accept policy `Ask` | `incoming`, `d-incoming`, notification |
| `ConflictAsked{id, conflicts, allowed_modes, removes_total, removes}` | dialog on both sides; `removes*` for the `Mirror` confirmation | `conflict`, `d-conflict`, `mirror`, `d-mirror` |
| `DecisionMade{id}` | answered on the other side; close the dialog | — |
| `SourceChanged{id, changed, missing, unchanged}` | queued files changed; `changed` with sizes then and now | `changed`, `d-changed` |
| `LowSpace{id, free, needed}` | receiver almost full | `low-space`, `d-low-space` |
| `Error{message}` | failure outside a job | banner / toast |

## Fake node

Feature `fake` of `localdrop-node` (module `localdrop_node::fake`):

- `Script` — a list of `Step{after, event}`; build with `Script::default().then(ms, event)`.
- `script.play(speed)` spawns a task and returns an event receiver of the same type as
  the real node's. `speed` > 1 plays faster, `0` without delays (tests).
- `fake::demo()` — a story that touches most screens: discovery on, two devices online, an
  outgoing job with progress, an incoming request followed by a conflict, the receiver
  running low on space, a device going offline, a job queued for an offline device, and an
  untrusted network.
- `fake::ids` — fixed device and job ids used by the demo, for UI tests.

Until the bridge exists (M2), the app has a Dart port of the same story
(`app/lib/node/fake_node.dart`, same ids) behind the `NodeClient` interface it will
share with the bridge. It also reacts to commands (accept, conflict answers, job
actions, the discovery switch) so the screens can be clicked through. From M2 the bridge
also exposes a `fake_events(speed)` stream from the Rust fake, so the app can switch
between fake and real nodes in a debug menu.

# Development plan

How to get from the current foundation to shipping apps, based on the design documents in
`docs/` and the wireframes / styled screens in `design/`. [roadmap.md](roadmap.md) lists
*what* each milestone contains; this document says *in which order* to build it, what can
run in parallel, which screens belong to which step, and when a step is done.

## Where we are (November 2026)

| Area | State |
|---|---|
| Documentation | Complete for v1: architecture, security, discovery, networks, transfers, receiving, shares, protocol, deferred send, platforms. |
| Design | Wireframes for every screen, phone and desktop, as a clickable prototype (`design/tools/wf.py`, ~90 screens). Styled screens in Light and Dark, colour tokens in `design/tokens.json`, icon set in `styled.py`. |
| Rust code | Phase 0, M1 and M2 done: v1 protocol messages, job store, node API with a fake node, discovery (mDNS + broadcast, interfaces, network fingerprints, trusted networks), QUIC with device certificates, SPAKE2 handshake, key pinning, password change, leaving the group, FRB bridge. M3a done: `localdrop-engine` (unit planning, streaming send/receive with BLAKE3 segments, `.ldpart` files, batched flush and no-replace moves), pair queues per device in the node (offer, accept policy, one unit in flight, hash-mismatch re-sends, pause/resume/cancel, progress), CLI `send` and `run --inbox`. M3b mostly done: `RedbStore`, receiver state per job, durable segment checkpoints, resume after a disconnect or crash at the first unverified segment, `SegmentFailed` re-sends from the bad segment, free-space check (reject up front, `LowSpace` pause and 30 s re-check), crash recovery at start, CLI `jobs` / `queue`. Still open from M3b: FAT32 4 GiB check, *Put the rest elsewhere*, keep-awake hooks. M3c: 10-minute accept timeout (deferred jobs wait for the next connection), *Offer again*, *Retry failed*, per-file outcomes on both sides (`job_files`). M4a: `localdrop-fs` (whitelist with audiences and inherited permissions, deepest-root rule, safe path resolution against `..`, absolute paths, symlinks, junctions, reserved names, `.localdrop/` and `.ldpart`), request streams with `ListShares` / `ListDir` / `Stat` / `Search` / `Download` / `Delete` / `MakeDir`, downloads into a chosen folder, CLI `share` / `ls` / `get` / `rm` / `mkdir` / `find`. M4b: uploads into shares (permission per target, nested shares, links), identical files skipped, conflict policy `Auto` or `Ask` on both sides (first answer wins), `KeepExisting` / `ReplaceWithBackup` / `ReplaceConflicting` / `Mirror` with crash-safe replacing (hard link of the old version, then an atomic rename), the app's conflict dialog and `Mirror` confirmation on the real node, CLI `put`. M4c: backup sets with a record, restore (current versions to the trash, keep or drop the set), delete, clear, retention per share or app-wide; app trash where the system has none; CLI `backups`. M5 done: deferred jobs are checked against the disk before their first offer (`SourceChanged` with *send current* / *skip changed* / *cancel* / *later*), optional expiry, *Change destination* until accepted, peers' share lists cached at every connection for uploads queued while they are away (checked again by the owner on delivery), size of sources before copying on mobile; CLI `queue --into --expires`, `changed`, `dest`, `expire`; in the app the offline device page with its queue, destination picker and *Clear queue* (`files-offline` / `d-offline`), the *files changed* dialog with *Later* and *Review* (`changed` / `d-changed`), *Change destination…* and *Expire…* in the job menu, and the size prompt before copying on mobile. M6a: accept policy for devices without their own, the folder for files from offline queues and per-device receive folders, all saved; the app's own settings (theme, startup, notification switches) kept in the same file. M6b: keys in the system store (Credential Manager / Keychain / Secret Service) with migration from files and a file fallback. M6c1: the node runs on Android (`StateDir::with_default_inbox`, no system trash there), outbox copies keep the mtime and files already in the outbox are moved. M6c2: keys sealed with an app-held key (`StateDir::with_sealed_keys`), the Wi-Fi name from the app (`set_wifi_name`), `received_paths` for MediaStore. M6c3: no node changes (folders by path; the app trash covers Android), the node's log to logcat. Release a: `IncompatibleVersion` carries the device, `NodeEvent::VersionMismatch` once per device and version, 10-minute redial backoff. Release b: packaging only, no node changes. Next: Release c (security review); M6d (iOS) is postponed until a Mac is available. |
| App | Real node via `flutter_rust_bridge` (fake node for demos and tests): join, devices, group, networks, transfers with decisions, and since M3c sending files and folders from a device page, transfer details with the file list and filter, the job menu, *Retry failed*, and the receive folder in Settings. Since M4: shared folders (list, add, edit, stop sharing, folder defaults), other devices' shares on their page (browse, search, download, delete, new folder, upload here), the conflict dialog with the `Mirror` confirmation, and the backup browser with restore and clear. Since M5: the offline device's queue with destinations and expiry, and the *files changed* dialog. Since M6a: Settings › General with receiving, accepting files, startup and notification switches, the theme, and per-device receive folders in the device details. Since M6b on desktop: tray menu, system notifications with buttons, start at login (hidden), close to tray, one instance, drag & drop onto devices and folders. Since M6c1 on Android: permissions screen, foreground service with the job's progress, system notifications, picking files without loading them into memory, the phone's name in the join form. Since M6c2: *Share › LocalDrop* with its `share` screen, sending folders, received files in MediaStore, the Wi-Fi name, keys sealed by the Keystore. Since M6c3: any folder from Android's picker to share or receive into, with All files access. Since Release a: the update prompt for another protocol version, 5-word passphrases from EFF's wordlist. Since Release c: the device browser in place (this device next to the other, search, rename), *History* as its own screen. Not yet: iOS (M6d, postponed). |
| CI / packaging | CI (`.github/workflows/ci.yml`): fmt, clippy, tests, `cargo deny`. No packaging yet. |

When this plan was written the known mismatches between code and docs were the old
single-offer `ControlMessage`, hashing in `queue_send` and "transfer" in store types; phase 0
removed them.

## Principles

1. **Vertical slices, CLI first.** Every core milestone ends with something runnable from
   `localdrop` on two real machines. The CLI is the test harness for the core long before
   the app exists.
2. **Freeze the node API early.** The app only talks to `localdrop-node`
   ([architecture.md](architecture.md#ffi-boundary)). Its commands and `NodeEvent`s are
   drafted in phase 0, so the Flutter work can start against a fake node in parallel.
3. **Wire changes go with docs.** As in [CONTRIBUTING.md](../CONTRIBUTING.md): any change
   to bytes on the wire updates the matching document in the same change.
4. **Persistence before resume.** Crash-safe resume and the job journal
   ([receiving.md](receiving.md#resume-cancel-crash-recovery)) need a persistent store, so
   `redb` is part of M3 (see [changes to the roadmap](#changes-to-the-roadmap)).
5. **Every screen in the app maps to a screen in the design.** New states found while
   building are drawn in `wf.py` first (and linked into the prototype), then built.

## Tracks

Work runs in three tracks that meet at fixed points:

```text
          P0        M1          M2           M3              M4             M5        M6/Release
Core   ─[API,proto]─[discovery]─[QUIC+SPAKE]─[engine+redb]───[shares/fs]────[send ahead]─────────
App           └─[shell, theme, fake node]──[join/devices UI]─[queue UI]─────[browser UI]─[FRB live]─[polish]
Platform                         └─[Android/iOS spikes]────────[SAF/bookmarks]─[share targets, services]─[packaging]
```

- **Core** (Rust): the critical path. One person can own it end to end.
- **App** (Flutter): starts after phase 0 against a fake node that replays scripted
  `NodeEvent`s; switches to the real node through `flutter_rust_bridge` once M2 is in.
- **Platform**: early spikes for the risky parts (iOS Bonjour shim, Android SAF file
  descriptors, multicast lock), then the integrations in M6.

## Phase 0 — Groundwork (≈ 1–2 weeks)

Goal: remove the known mismatches and fix the contracts both other tracks depend on.

- **CI**: GitHub Actions on Windows, Linux, macOS running `cargo fmt --check`, `clippy -D
  warnings`, `cargo test`. Add `cargo deny` for licenses/advisories.
- **Protocol v1 shape**: replace `Offer` with the job messages from
  [protocol.md](protocol.md#control-messages) (`JobOffer`, `ManifestChunk`, `JobPending`,
  `ConflictReport`, `ConflictDecision`, `JobAccept`, `UnitDone`, …), `UnitHeader` /
  `EntryHeader` / `EntryTrailer` / `SegmentTrailer`, and the request messages. Round-trip
  tests and size-limit tests for each.
- **Store rename**: "transfer" → "job"; `Outbox` becomes the job store with manifests and
  states from [deferred-send.md](deferred-send.md#state-machine).
- **`queue_send`**: no hashing at enqueue, folders, `destination = Inbox | Share{..}`.
- **Node API draft** (`localdrop-node`): commands (join, leave, change password, discovery
  on/off, networks, send, queue ops, browse, settings, backups) and the full `NodeEvent`
  enum, all FFI-friendly (owned types, hex ids). Document it in `docs/node-api.md`.
- **Fake node**: a `localdrop-node` feature (or small crate) that emits scripted events
  for the app track and for UI tests.

Done when: CI is green on three OSes, `docs/protocol.md` no longer carries the "will be
reworked" note, `node-api.md` exists and the app track has a fake node to build against.

## M1 — Discovery and networks (≈ 3–4 weeks)

Core:

- Persistent config and identity (`localdrop init` saves state; key in a `0600` file on
  desktop for now, secure storage comes with the app).
- mDNS backend (`mdns-sd`) and UDP broadcast backend; merge by `DeviceId`, `Lost` timeouts,
  rotation every 15 min and on network change ([discovery.md](discovery.md)).
- Interface enumeration and classification (Wi-Fi / Ethernet / virtual / VPN / cellular),
  per-interface binding, directed broadcast, change watching with 2 s debounce.
- Network fingerprints, `KnownNetwork`, trust rules, discovery switch and
  discovery-at-launch ([networks.md](networks.md)).
- Manual address with *Remember this address*.
- CLI: `localdrop init`, `run`, `peers`, `networks`, `trust`.

App (fake node): Flutter project in `app/`, theme generated from `design/tokens.json`
(Light/Dark), icon set exported from `styled.py`, navigation shell for phone and desktop
layouts, first screens.

Screens: `join` / `d-join`, `join-error` / `d-join-error`, `perms`, `looking` /
`d-looking`, `connect` / `d-connect`, `disc-off` / `d-disc-off`, `d-net-menu`, `new-net` /
`d-new-net`, `networks` / `d-networks`, `devices`.

Done when: two laptops and an Android phone (via CLI in Termux or a debug build) in the same
group see each other within 5 s; a third device in another group sees nothing it can
decode; discovery stays silent on an untrusted network; WSL/Docker adapters are ignored.

## M2 — Authenticated connections (≈ 2–3 weeks)

Core:

- QUIC (`quinn` + `rustls`), self-signed Ed25519 device certificates, ALPN `localdrop/1`,
  one endpoint per active interface, flow-control windows from
  [transfers.md](transfers.md#performance).
- SPAKE2 membership handshake bound to the TLS exporter, key confirmation, rate limiting
  per source IP ([security.md](security.md#connection-authentication)).
- Key pinning on real connections, `KeyMismatch` surfaced as an event; `Hello`, `Ping`.
- Change password (with current-password check) and leave group.
- CLI: `localdrop peers` shows online/authenticated; `localdrop ping <device>`.
- **FFI bring-up**: `flutter_rust_bridge` crate in `app/rust`, builds for desktop and
  Android; the app can switch between fake and real node.

Screens: `device` / `d-device`, `known` / `d-devices`, `key` / `d-key`, `group`,
`change-pass` / `d-change-pass`, `leave` / `d-leave`.

Done when: handshake tests cover wrong password, relayed handshake and swapped key; the
desktop app (Windows) shows real peers from a Linux CLI node.

## M3 — Transfer engine (≈ 6–8 weeks, the largest step)

Split into three slices, each shippable on its own:

**M3a — Files over the wire.** `localdrop-engine` crate: job planning (manifest → units,
100 MiB threshold, bundles of ~100 MiB / 10 000 files), pair queues with one unit in
flight, sender and receiver pipelines with read-ahead and on-the-fly BLAKE3, segment
trailers, `.ldpart` temp files with batched finalize ([receiving.md](receiving.md)).
`localdrop send`, `localdrop bench`.

**M3b — Persistence and resume.** `redb` store for jobs, receiver job state and the job
journal; resume from the first unverified segment after disconnect or crash; segment
re-send; free-space and FAT32 checks, low-space pause and *Put the rest elsewhere*;
source-changed / locked / missing handling; keep-awake hooks on desktop.

**M3c — Queue features.** Folders and `job_subfolder`, inbox and deferred inbox, accept
policy with 10-minute timeout and *Always accept*, pause / resume / cancel / move to top /
retry failed, progress events (~4/s), history.

Screens: `d-drop`, `send` / `d-send`, `transfers` / `d-transfers`, `details` /
`d-details`, `job-menu` / `d-job-menu`, `incoming` / `d-incoming`, `recv` / `d-recv`,
`low-space` / `d-low-space`, `empty-transfers` / `d-empty-transfers`, `history`.

Done when the M3 acceptance criteria in [roadmap.md](roadmap.md#m3--transfer-engine) pass
(≥ 90 % of link rate on 100 Mbit/s and 1 Gbit/s; 10 000 × 10 KiB ≤ 2× one file of the same
size), plus: killing the receiver mid-way through a 10 GB file loses at most one segment;
no `.ldpart` remains after any finished or cancelled job.

## M4 — Shares, conflicts, backups (≈ 5–6 weeks)

Core (`localdrop-fs`):

- `FileAccess` trait with the desktop implementation; safe path resolution, symlink rules,
  hidden `.localdrop/`.
- Whitelist entries, audiences, permission inheritance with effective values.
- Remote requests on their own streams: `ListShares`, `ListDir`, `Stat`, `Search`,
  `Download`, `Delete`, `MakeDir`; uploads as jobs with `Share{..}` destination.
- Conflict detection from manifests with the hash cache; modes `KeepExisting`,
  `ReplaceWithBackup`, `ReplaceConflicting`, `Mirror`; `Ask` on both sides, first answer
  wins; journal for the two-step replace.
- Backups and app trash: browse, restore (current versions to Trash), clear, retention.

Screens: `folders` / `d-split`, `files-root`, `files-root-empty`, `files-remote` /
`d-remote`, `d-remote-folder`, `d-remote-empty`, `d-split-side`, `files-local` /
`local-folder`, `empty-folders` / `d-no-shares`, `add-share` / `d-add-share`, `share`,
`delete` / `d-delete`, `search` / `d-search`, `conflict` / `d-conflict`, `mirror` /
`d-mirror`, `backups` / `d-backups`, `restore` / `d-restore`, `clear-backups` /
`d-clear-backups`, `d-defaults`.

Done when: a path-traversal test suite (`..`, absolute, symlinks, junctions, reserved names,
case and NFC collisions) passes on all three desktop OSes; `Mirror` never removes a file
outside the target folder; a crash during `ReplaceWithBackup` never loses both versions.

## M5 — Send ahead (≈ 2–3 weeks)

Mostly wiring, since jobs and `redb` already exist after M3:

- Deferred delivery loop on authentication, `SourceChanged` dialog choices, optional
  expiry, *Change destination* while waiting.
- `OutboxStorage::CopyToCache` for mobile (size prompt before copying).
- Deferred uploads into cached peer shares, permission re-checked on delivery.

Screens: `files-offline` / `d-offline`, `changed` / `d-changed`.

Done when: a job queued for an offline laptop is delivered unattended after it comes back,
and survives a restart of either side in between.

## M6 — Apps and platforms (≈ 6–8 weeks, overlapping M4–M5)

- **Desktop**: drag & drop onto window and device, tray / menu bar (`d-tray`), system
  notifications, login item, firewall rules in the installer, secure key storage (DPAPI,
  Keychain, Secret Service).
- **Android**: share target, SAF `FileAccess` with detached file descriptors, MediaStore
  inbox with `IS_PENDING`, foreground service `dataSync`, multicast/Wi-Fi/wake locks,
  socket binding to the Wi-Fi network, permissions screen.
- **iOS**: Bonjour shim in Swift forwarding records to the node, share extension handing
  files to the app group, security-scoped bookmarks, `Documents/Inbox` in Files, idle-timer
  handling and the "open LocalDrop to receive" hints.
- **Settings**: `settings` / `d-settings`, `d-general`, `notifs`, per-device overrides.

Split like M3 and M4:

- **M6a — Settings and notifications** (done): settings screens and per-device
  overrides; notifications worked out from node events and filtered by the user's
  switches, ready for platform presenters.
- **M6b — Desktop** (done, Windows checked by hand): tray / menu bar, system
  notifications, login item with `--hidden`, close to tray, one instance, drag & drop
  onto the sidebar, device pages and folders, keys in the system store. Firewall rules
  move to Release packaging (installer).
- **M6c — Android**, in two parts:
  - **M6c1 — runs on Android** (done, checked on the emulator): build, state and inbox
    folders, manifest permissions, `perms` screen, foreground service with Wi-Fi, wake
    and multicast locks, system notifications, the engine kept by the application,
    picking files without loading them into memory.
  - **M6c2 — files and Wi-Fi** (done, checked on the emulator): share target, folders
    to send (`ACTION_OPEN_DOCUMENT_TREE`), received files indexed in MediaStore, the
    process bound to the Wi-Fi network, the Wi-Fi name for network fingerprints, keys
    sealed with a Keystore-wrapped key.
  - **M6c3 — folders** (done, checked on the emulator with an SD card): any folder
    from Android's folder picker, by path, with *All files access*; without it only
    `Download/` and `Documents/` ([platforms.md](platforms.md#file-access-abstraction)).
- **M6d — iOS**: the iOS items above. Postponed until a Mac is available to build and
  test on; Release goes ahead without it.

## Release (≈ 2–3 weeks)

- Packaging: MSIX or signed installer (Windows), DMG + notarization (macOS), AppImage and
  Flatpak (Linux), Play Store and TestFlight builds.
- Update prompt on protocol major-version mismatch.
- Password strength rule in the join form (≥ 10 characters or a generated 4-word
  passphrase, [security.md](security.md#threat-model)).
- A short security review of handshake, path resolution and file finalizing before 1.0.

Split into:

- **Release a — versions and passwords** (done): a version mismatch names the device
  on both sides, the node reports it once and backs off dialing, the app asks to update
  the older side; *Generate* makes 5 words from EFF's short wordlist (≈ 52 bits; the
  old 58-word list gave ≈ 23).
- **Release b — packages** (done, the installer and signed builds made on Windows):
  Inno Setup installer with the firewall rule and the VC++ runtime, Android release
  signing from `key.properties` or CI secrets, split APKs and the Play bundle, a
  workflow that builds them on a `v*` tag into a draft GitHub release
  ([release.md](release.md)). macOS, Linux and TestFlight packages need those systems
  and wait for them; code signing for Windows needs a certificate.
- **Release c — security review** (done) of handshake, path resolution and file
  finalizing ([security-review.md](security-review.md)): four issues fixed (8.3 short
  names reached `.localdrop`, simultaneous handshakes got around the rate limit, extreme
  modification times failed receiving on Windows, folders were sent with their
  `.localdrop`), plus hardening.

## Platform spikes (run early, in parallel with M1–M2)

These decide whether parts of the design hold; each is a few days and ends with a short
note in `docs/`:

| Spike | Question | Affects |
|---|---|---|
| iOS discovery | Does Bonjour via `NWBrowser` forward announcements reliably without the multicast entitlement? | M1, M6 |
| Android SAF I/O | Throughput of writing through a detached fd into a SAF tree vs. MediaStore. | M3, M6 |
| QUIC on Wi-Fi | BBR vs. Cubic, GSO on Windows, real throughput on 5 GHz Wi-Fi with `quinn`. | M3 acceptance |
| Windows network identity | Network List Manager profile id and SSID on 24H2 without Location. | M1 fingerprints |
| FRB streams | `Stream<NodeEvent>` at ~4 events/s per job across many jobs without UI jank. | M2 FFI |

## Changes to the roadmap

Made while writing this plan and applied to [roadmap.md](roadmap.md):

- **Phase 0** is added before M1 (protocol rework, store rename, node API, CI).
- **`redb` moves from M5 to M3b**, because resume after a crash and the job journal need it.
- **The app starts in phase 0** against a fake node instead of waiting for M6; M6 keeps
  only the platform integrations and live wiring.
- **History** (`history` screen) is part of M3c; it needs persisted finished jobs.

## Rough timeline

With one Rust developer on the core and one Flutter developer on the app, about
**7–9 months** to a 1.0 on all five platforms:

| Months | Core | App / platform |
|---|---|---|
| 1 | P0, M1 | shell, theme, join and devices screens (fake node); iOS and Windows spikes |
| 2 | M2, start M3a | FRB bring-up, device and group screens; SAF and QUIC spikes |
| 3–4 | M3a–c | send, queue, details, incoming dialogs |
| 5 | M4 | share browser, conflicts, backups |
| 6 | M5 | Android and desktop integrations |
| 7 | fixes, performance | iOS integrations, settings |
| 8–9 | release work | packaging, store submissions, beta |

A desktop-only beta (Windows, Linux, macOS) is possible after M3 + desktop parts of M6,
around month 4–5, and is a good point to get real-world feedback before shares.

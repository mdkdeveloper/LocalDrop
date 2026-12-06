# Platforms

The Rust core (`localdrop-node`) is identical everywhere. Platform-specific concerns are
handled by the app layer (Flutter + platform channels) and passed into the node.

## Summary

| | Windows | Linux | macOS | Android | iOS |
|---|---|---|---|---|---|
| mDNS | ✔ (firewall prompt) | ✔ (Avahi may coexist) | ✔ | ✔ needs multicast lock | ✔ needs Local Network permission |
| UDP broadcast fallback | ✔ | ✔ | ✔ | ✔ | limited (multicast entitlement) |
| Background receive | tray app | tray / systemd user service | menu bar / login item | foreground service | foreground only (+ short BG tasks) |
| Outbox storage | reference | reference | reference | copy to cache | copy to cache |
| Secure key storage | DPAPI | Secret Service / `0600` file | Keychain | Keystore-wrapped file | Keychain |
| Start a send | drag & drop, picker | drag & drop, picker | drag & drop, picker | Share sheet, picker | Share extension, picker |
| Send folders | drag & drop, picker | drag & drop, picker | drag & drop, picker | in-app folder picker (SAF tree) | in-app document picker |
| Shares (whitelist) | paths | paths | paths (bookmarks if sandboxed) | SAF tree URIs | security-scoped bookmarks |
| `delete = Trash` | Recycle Bin | freedesktop Trash | Trash | app trash | app trash |
| Wi-Fi name (SSID) | Location on (24H2+) | NetworkManager | Location Services | fine location + location on | entitlement + precise location |
| Network fingerprint without location | gateway MAC, NLM profile | gateway MAC | gateway MAC | subnet + gateway IP only | subnet + gateway IP only |

## File access abstraction

The node uses plain paths on every platform. Pickers on mobile give URIs; the app turns
them into paths the node may use:

- **Android:** folders are used by path. On Android 11+ an app without **All files
  access** (`MANAGE_EXTERNAL_STORAGE`) gets little by path (checked on the emulator,
  phone storage and SD card alike):
  - in `Download/` and `Documents/` of each volume it can create folders and files and
    change, rename and delete its own; files other apps put there are hidden from it;
  - elsewhere it sees other apps' photos, videos and music at most (with the media
    permissions), and it can't create a folder at the top of a volume;
  - a folder from the system folder picker (`ACTION_OPEN_DOCUMENT_TREE`) grants access
    through `content://` URIs only, not through its path.

  With All files access every folder on the phone and its SD cards works by path, so
  LocalDrop asks for it when a folder is picked (Android 10 and older: the storage
  permission and `requestLegacyExternalStorage`). Google Play allows the permission
  only for apps whose core purpose needs it (file managers, backup and sync); a
  storage-access-framework layer instead would have to reach every file operation of
  shares, uploads and backups.
- **iOS / sandboxed macOS:** security-scoped bookmarks are stored per share; the app
  starts access before an operation and passes a path to Rust.

## Trash

`delete = Trash` uses the OS trash where an unattended API exists (the `trash` crate on
Windows, macOS, Linux). Android's MediaStore trash requires a user confirmation per
request and iOS apps have no trash API, so on mobile "Trash" means the **app trash**:
`.localdrop/trash/` inside the share, shown and cleaned in the same browser as
[backups](shares.md#backups), with the same retention settings.

## Windows

- First listen triggers the Windows Defender Firewall prompt; the installer adds an
  inbound rule for the program (UDP: QUIC, mDNS 5353, broadcast 47473) on private and
  domain networks ([release.md](release.md#windows)).
- Networks marked *Public* block inbound by default — show a hint in the UI.
- Hyper-V / WSL / Docker create `vEthernet` adapters; they are ignored by default
  ([networks.md](networks.md#interfaces)).
- Drag & drop of files and folders onto the window through `desktop_drop`; "Send to →
  LocalDrop" shortcut later.
- One instance per user: a named mutex (`Local\LocalDrop.SingleInstance`) in the
  runner; a second start shows the running window and exits. `LOCALDROP_MULTI=1` allows a
  second instance for testing (with another `LOCALDROP_HOME`).
- Keys live in Credential Manager (DPAPI) as `identity.key <state dir>` and
  `group.key <state dir>` under the service `LocalDrop`
  ([security.md](security.md#key-storage)).

## Linux

- `mdns-sd` binds UDP 5353 alongside Avahi (SO_REUSEPORT). If that fails, fall back to
  broadcast.
- Distribution: AppImage / Flatpak (Flatpak needs `--share=network`).
- App icon and desktop entry: `app/linux/packaging` holds the icon in hicolor sizes and
  `dev.localdrop.localdrop.desktop`; the build copies them into the bundle's `data/`.
  The runner sets the window icon from there; a package installs them under
  `/usr/share/icons/hicolor` and `/usr/share/applications`, which Wayland needs (the
  compositor finds the icon through the `.desktop` file named after the application ID).

## macOS

- Since macOS 15, Local Network privacy applies to apps: add
  `NSLocalNetworkUsageDescription` and `NSBonjourServices = [_localdrop._udp]`.
- Sandboxed builds need `com.apple.security.network.client` and `.server`.

## Desktop tray and notifications

Closing the window keeps LocalDrop running in the tray (menu bar on macOS), so queues
can still deliver. Tray menu:

- group name and fingerprint;
- **Discovery** switch with the network it runs on;
- online devices with their current transfer and progress;
- *Open LocalDrop*, *Send files…*, *Pause all transfers*, *Settings*;
- *Quit* (queued jobs wait until the app runs again).

Before joining, the menu has only *Open LocalDrop* and *Quit*. A left click on the icon
opens the window, a right click the menu (on Linux the panel keeps clicks and always
opens the menu; GNOME shows the icon only with the AppIndicator extension). The menu is rebuilt at most once a second, and
only when its lines change.

Closing the window does what **When closing the window** (Settings › General) says:
*Ask* (the default) shows `d-close` — keep running in the tray or quit, with *Remember my
choice*, which saves the answer to that setting — *Keep in tray* hides the window, *Quit*
quits. Before joining it always quits. On Windows the runner handles `WM_CLOSE` itself
(channel `localdrop/window`, `setCloseMode`: 0 close, 1 hide, 2 hand it to Dart as
`closeRequested`) because the window plugin's close event does not reach Dart there; the
first time the window goes to the tray, a notification says LocalDrop is still running.
*Quit* in the tray closes the node (5 s at most) and exits. **Run in background** is the
phone's setting (the Android foreground service).

**Start at login** registers the app with `--hidden` (`launch_at_startup`: the `Run` key
on Windows, an autostart `.desktop` file on Linux, `SMAppService` on macOS 13+). With
`--hidden` the window stays hidden when the device has joined, and shows when it hasn't.
`SMAppService` passes no arguments, so on macOS the window still opens at login; hiding
it there needs a check of how the app was launched (open).

System notifications (`flutter_local_notifications`): incoming request (Decline /
Review), job finished, untrusted network (Not now / Trust), a device with queued files is
back. Clicking one opens the matching screen; buttons run their action. They are not
shown while the window is in front, where the app shows its own banners. Which events
notify and the user's switches are in `state/notifications.dart` (M6a).

### Drag & drop

- Onto a device in the sidebar: send to its inbox (queued if it is offline).
- Onto a device page (`d-drop`): a layer with its Inbox and the shared folders it may
  upload into (the live list when online, the cached one when offline); dropping
  elsewhere on the page uses the inbox, or the page's queue target when offline.
- Onto another device's folder: upload into that folder, if it allows uploads.

## Empty states

Every list explains what it is for and offers the next step instead of showing nothing:

| Where | Text | Action |
|---|---|---|
| Devices (nobody found yet) | *Looking for your devices…* with the three join steps | Connect by address… |
| Transfers | *Nothing is being sent*: how to send (drag onto a device, Explorer / Share menu) and that files for offline devices wait here | Send files… / Choose files; History |
| Shared folders | *You don't share any folders*: devices can't see your files but can still send to your Inbox | Share a folder; Receive folder… |
| A device that shares nothing with you | Only its Inbox is listed, with *Nothing shared with you* and where to add a share on that device | Send files… |
| Empty folder / no search results | *This folder is empty* / *Nothing matches “…”* | — |

On desktop, an empty Transfers screen also shows a hint when this PC shares nothing,
since that is the usual reason a new user sees no activity.

## Mobile first run

After joining, one screen lists the permissions with the reason for each, in this
order: **Nearby devices** (Android `NEARBY_WIFI_DEVICES`, iOS Local Network) — needed;
**Notifications** — needed; **Run in background** (Android: exempt from battery
optimisation) — advised; **Wi-Fi name** (location) — optional. Each has its own *Allow*
button; *Continue* and *Skip for now* both lead on, and everything can be changed later
in Settings. No broad file access is requested: shares are picked folder by folder.

On Android the screen has all four rows (`ui/perms_screen.dart`, through
`permission_handler`); a refused one opens the app's system settings, and the list is
read again when the app comes back. *Wi-Fi name* asks for the precise location
permission, which is what Android requires to show an app the Wi-Fi name. Settings ›
General › *Permissions* opens the same list.

## Android

- Permissions: `INTERNET`, `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE`,
  `ACCESS_NETWORK_STATE`, `FOREGROUND_SERVICE` (+ type `dataSync`), `POST_NOTIFICATIONS`,
  `NEARBY_WIFI_DEVICES` (API 33+, with `neverForLocation`), `REQUEST_INSTALL_PACKAGES`
  (received `.apk` files, see *Opening files* below).
- Acquire a `WifiManager.MulticastLock` while discovering.
- Bind sockets to the Wi-Fi `Network` so LAN traffic never goes over mobile data. Wi-Fi
  names need `ACCESS_FINE_LOCATION`, asked only if the user wants them
  ([networks.md](networks.md#getting-the-wi-fi-name)).
- Share target for `ACTION_SEND` / `ACTION_SEND_MULTIPLE` (any MIME type). Files arrive
  as `content://` URIs: sent directly if the peer is online, copied into cache when queued
  for an offline device.
- Folders cannot be shared via the share sheet; the app offers a folder picker
  (`ACTION_OPEN_DOCUMENT_TREE`), and shares and receive folders are used by path
  ([File access](#file-access-abstraction)).
- The inbox is `Download/LocalDrop`, indexed in MediaStore.

### What runs today (M6c1–M6c3)

- **The engine belongs to the application** (`LocalDropApp.kt`), not the window: the
  Dart isolate and the node keep running when the window is closed, and `MainActivity`
  only attaches to the cached engine. `main()` runs once per process.
- **Foreground service** `TransferService` (type `dataSync`) while jobs are running,
  waiting for a device, an answer or space, and *Run in background* is on. It holds a
  Wi-Fi lock and a partial wake lock, shows the job's progress with *Pause* and *Open*
  (`notifs`), and stops when nothing is left. Android 15 limits `dataSync` to 6 hours a
  day (`onTimeout` stops it). Starting it from the background needs the battery
  optimisation exemption, so the app also starts it when it leaves the screen.
- **Multicast lock** while discovery is on.
- **Notifications** for requests, finished jobs, networks and devices back come from the
  same code as on desktop (`platform/notifier.dart`); every button opens the app,
  because buttons that don't would run in a separate isolate without the node.
- **Folders**: the state (settings, keys, `state.redb`) in the app's private files;
  received files in `Download/LocalDrop` (Android 11+ lets an app create files there by
  path; earlier versions use the app's own Download folder). Rust's `temp_dir()` is
  pointed at the app cache (`TMPDIR`), so the outbox copies live there.
- **Received files in MediaStore**: when an incoming job is over, the files it wrote go
  to `MediaScannerConnection.scanFile`, so Files, Photos and other apps' pickers list
  them. The node writes by path (`.ldpart`, then a rename), which the media provider
  doesn't always pick up on its own. Writing through MediaStore with `IS_PENDING` would
  need the engine to write through file descriptors from the app; scanning finished files
  gives the same result for `Download/LocalDrop`.
- **Picking what to send**: `ACTION_OPEN_DOCUMENT` for files and
  `ACTION_OPEN_DOCUMENT_TREE` for a folder (*Send a folder…*), read as streams into
  `cache/localdrop-outbox/picked/` (a folder with its subfolders and modification times);
  the node moves them into the job instead of copying again. Flutter's `file_selector`
  loads a picked file into memory on Android, which a 400 MB video doesn't survive.
- **Share target**: *Share › LocalDrop* from any app (`ACTION_SEND` /
  `ACTION_SEND_MULTIPLE`, any type). `MainActivity` is `singleTask`, so a share comes
  back to the one window. The `share` screen (`ui/share_screen.dart`) lists what came in
  and the group's devices; *Send* (or *Queue* for an offline device) streams the items
  into the outbox like picked files. The URIs are read only while LocalDrop holds the
  grant, which is why they are copied before the job starts.
- **Wi-Fi**: `WifiWatcher.kt` follows the Wi-Fi network with a `ConnectivityManager`
  callback and binds the process to it (`bindProcessToNetwork`), so a Wi-Fi without
  internet still carries LocalDrop while mobile data is the default network. With the
  *Wi-Fi name* permission it passes the SSID to the node (`set_wifi_name`), which puts it
  on the Wi-Fi interface: networks are then told apart by name rather than by subnet
  (Android hides the gateway's MAC address). A network trusted before the name was known
  is asked about again once, under its name.
- **Keys sealed with a Keystore key**: the device and group keys are `*.sealed` files in
  the state folder, encrypted (XChaCha20-Poly1305) with a 32-byte file key. The file key
  is stored wrapped by an AES-256-GCM key in the Android Keystore (`FileKey.kt`) and
  passed to the node at start (`set_file_key`). Key files from before move into sealed
  files on first use. If the Keystore key is lost, the sealed keys are dropped and the
  app asks to join again.
- **Backups**: `allowBackup="false"` and `dataExtractionRules` keep the keys out of cloud
  backups and device-to-device transfers; a new phone joins as a new device.
- **Device name** for the join form: the phone's name (`Settings.Global.DEVICE_NAME`),
  else the model.

- **Folders** (M6c3, `ui/android_folders.dart`): wherever the app picks a folder (shared
  folders, receive folders, downloads) it opens Android's folder picker, where a new
  folder can be made too; `AndroidBridge.pickPath` turns the pick into a path (folders
  on the phone, an SD card or under *Downloads*; online storage and other apps' folders
  are refused). Then it asks for *All files access* (also a row on the permissions
  screen) unless granted. Without it only folders in `Download/` or `Documents/` are
  taken. Deleting in a share uses its trash (`.localdrop/trash`), since Android has no
  system trash.
- **Opening files** (`platform/open_file.dart`, `AndroidBridge.openFile`): a file on
  *This phone* (long press, or *Open* on the selection) or a received file in a job's
  details opens with `ACTION_VIEW` on a `content://` URI from a `FileProvider`
  (`res/xml/file_paths.xml`): photos in the gallery, videos in the player, the rest in
  whichever app Android picks. Only that file is granted, read-only. An `.apk` goes to
  the package installer; that needs `REQUEST_INSTALL_PACKAGES` and *Install unknown
  apps* for LocalDrop, whose settings page opens the first time (the install goes on
  when the user comes back with it allowed). The installer itself asks the user to
  confirm every install. Desktops open files with `explorer` / `open` / `xdg-open`
  (double click, or right click › *Open* / *Show in folder*).
- **Logs**: the node's log goes to logcat (`adb logcat | grep localdrop_`).

## iOS

- `Info.plist`: `NSLocalNetworkUsageDescription`, `NSBonjourServices = [_localdrop._udp]`.
- Wi-Fi names need the "Access Wi-Fi Information" entitlement and precise location
  (`NSLocationWhenInUseUsageDescription`); optional, see [networks.md](networks.md).
- Raw multicast/broadcast sockets require the `com.apple.developer.networking.multicast`
  entitlement (granted by Apple on request). Until then, discovery on iOS goes through
  Bonjour (`NWBrowser`/`NWListener`) in Swift, forwarding records to the Rust node.
  The announcement format is the same.
- No background networking beyond short tasks; deferred delivery to/from iOS happens
  while the app is open.
- Share extension for "Send with LocalDrop"; files are copied into the app group container
  (the extension has tight memory/time limits, so it only hands files over and the main
  app sends them).
- Folders: in-app document picker (`UIDocumentPickerViewController` with folders);
  shares are stored as security-scoped bookmarks.
- The inbox is the app's `Documents/Inbox`, visible in the Files app
  (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`).

## Flutter integration plan

- `app/` — Flutter project; `rust/` bridge crate generated by `flutter_rust_bridge` that
  depends on `localdrop-node`.
- Native builds: `cargo-ndk` (Android), XCFramework (iOS/macOS), regular cdylib on
  desktop — handled by the FRB / `cargokit` tooling.
- The app owns: file pickers, drag & drop, share targets, notifications, foreground
  service, secure storage, iOS Bonjour shim, the mobile `FileAccess` implementation.
  The node owns: discovery logic, crypto, transfers, queues, shares and permission
  checks, conflicts, backups.

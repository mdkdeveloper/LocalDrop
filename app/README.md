# LocalDrop app

Cross-platform UI in **Flutter** (Windows, Linux, macOS, Android, iOS). It calls the
Rust `localdrop-node` crate through
[`flutter_rust_bridge`](https://github.com/fzyzcjy/flutter_rust_bridge) 2.13 (crate
`rust/`, built by cargokit in `rust_builder/`). A **fake node** that plays a scripted
story is still there, so every screen can be tried without a network
([../docs/node-api.md](../docs/node-api.md#fake-node)); the widget tests use it.

## Running

```bash
flutter run -d windows                                   # real node (needs Rust)
flutter run -d windows --dart-define=LOCALDROP_HOME=C:/tmp/ld-app   # separate state folder
flutter run -d chrome --dart-define=NODE=fake            # scripted demo, also on web
flutter run -d windows --dart-define=NODE=fake --dart-define=FAKE_SPEED=4
flutter run -d windows -a --hidden                       # as started at login
flutter analyze
flutter test
```

Only one LocalDrop runs per user on Windows; set `LOCALDROP_MULTI=1` to start a second
one (with its own `LOCALDROP_HOME`) for testing.

Android: `flutter build apk --debug --target-platform android-x64` for the emulator.
The project compiles against API 37 (needed by `flutter_local_notifications` and
androidx.core 1.19) with core library desugaring, and turns off incremental Kotlin
builds (`android/gradle.properties`) because the pub cache and the project may be on
different drives on Windows. The vendored cargokit (`rust_builder/cargokit/gradle/plugin.gradle`)
is patched to read a compileSdk like `android-37.0`.

To try transfers on one emulator, run the CLI inside it as a second device (both are
on the emulator's 10.0.2.x network; the host can't reach it, since the emulator's NAT
makes it look like 127.0.0.1, which isn't a trusted network):

```bash
NDK=$ANDROID_HOME/ndk/<version>/toolchains/llvm/prebuilt/windows-x86_64/bin
CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER=$NDK/x86_64-linux-android29-clang.cmd \
CC_x86_64_linux_android=$NDK/x86_64-linux-android29-clang.cmd \
AR_x86_64_linux_android=$NDK/llvm-ar.exe \
cargo build -p localdrop-cli --target x86_64-linux-android
adb push target/x86_64-linux-android/debug/localdrop /data/local/tmp/
adb shell chmod 755 /data/local/tmp/localdrop
adb shell "LOCALDROP_PASSWORD=... /data/local/tmp/localdrop init --group home --name 'Emu CLI' --home /data/local/tmp/ld-cli"
adb shell /data/local/tmp/localdrop run --home /data/local/tmp/ld-cli --inbox /data/local/tmp/ld-in
```

Linux builds need `libdbus-1-dev` (keys in Secret Service) besides Flutter's GTK 3
packages.

On Windows, Flutter plugins need symlinks: turn on **Developer Mode**
(`start ms-settings:developers`) once, or `flutter build windows` stops with
"Building with plugins requires symlink support".

After changing `rust/src/api/`, regenerate the bindings and format them:

```bash
flutter_rust_bridge_codegen generate   # in app/; writes lib/src/rust and rust/src/frb_generated.rs
cargo fmt                              # the generated Rust must pass `cargo fmt --check` in CI
```

`flutter_rust_bridge_codegen` needs `flutter` on `PATH`.

Requires Flutter 3.50+ (Material comes from the `material_ui` package).

## Layout

```text
lib/
  main.dart            entry point; picks the node (fake until M2)
  app.dart             MaterialApp, light/dark theme, AppScope (state for widgets)
  node/
    models.dart        Dart mirror of the node API types and NodeEvent
    node_client.dart   what the UI needs from a node
    rust_node.dart     the real node through flutter_rust_bridge
    fake_node.dart     scripted demo node (same story and ids as localdrop_node::fake)
  src/rust/            GENERATED bindings (flutter_rust_bridge_codegen)
  state/app_state.dart AppState: builds devices, jobs and pending dialogs from events
  state/notifications.dart which events become system notifications
  platform/desktop.dart tray menu, login item, close to tray
  platform/android.dart service, multicast lock, folders and picker (channel localdrop/android)
  platform/notifier.dart system notifications (desktop and Android)
  platform/permissions.dart runtime permissions for the perms screen
android/app/src/main/kotlin/  LocalDropApp (keeps the engine), MainActivity, AndroidBridge, TransferService,
                              WifiWatcher (binding, Wi-Fi name), FileKey (Keystore-wrapped key)
assets/tray.png        tray icon (and @2x)
linux/packaging        Linux app icon (hicolor sizes) and .desktop entry
  theme/
    tokens.g.dart      colour tokens, GENERATED from ../design/tokens.json
    theme.dart         ThemeData from the tokens; `context.ld.accent`
  ui/                  screens and widgets
tool/gen_tokens.dart   regenerates tokens.g.dart
```

- **Design is the source of truth.** Colours come from `design/tokens.json` (exported by
  `design/tools/styled.py`); after changing them run `dart run tool/gen_tokens.dart`.
  Screens follow the wireframes; each screen's doc comment names its wireframe keys
  (`d-transfers`, `transfers`, …).
- **One layout per width.** At 840 px and wider the desktop layout is used (sidebar with
  devices, Transfers, Settings); below it the phone layout (bottom navigation: Files,
  Transfers, Folders, Settings).
- **Events in, commands out.** Widgets read `AppScope.of(context)` and call its commands;
  `AppState` only changes in response to node events, so the real node can replace the
  fake one without touching the screens.

## Screens so far

| Screen | Wireframes | State |
|---|---|---|
| Join group | `join`, `d-join`, `join-error` | form, password rule, passphrase generator; fingerprint is fake until M2 |
| Shell | sidebar / bottom nav | devices online and offline, discovery switch |
| Transfers | `transfers`, `d-transfers`, `d-low-space`, `empty-transfers` | queues per device and direction, progress, low space, finished |
| Job menu | `job-menu`, `d-job-menu` | actions that fit the state, destructive last |
| Incoming request | `incoming`, `d-incoming` | accept / decline, always accept |
| Conflict | `conflict`, `d-conflict`, `mirror`, `d-mirror` | allowed modes; first answer wins; second confirm for *Replace the whole folder* |
| Transfer details | `details`, `d-details` | totals, speed, file list with filter, *Retry failed* |
| New network | `new-net`, `d-new-net` | banner: Trust / Not now / Never ask |
| Device | `d-split`, `d-remote`, `d-offline`, `files-offline`, `files-root`, `send` | desktop: this PC and the device side by side or the device alone, in place; Size / Type / Modified columns, free space of drives, copy bar, transfer bar; offline: queue, drop zone with destination |
| Remote folder, search | `files-remote`, `d-remote-folder`, `search`, `d-search`, `delete` | browse, select, download into a folder, delete, new folder, upload here |
| Shared folders | `folders`, `empty-folders`, `add-share`, `d-add-share`, `share`, `d-defaults` | own shares, add / edit / stop sharing, inherited permissions, defaults |
| Backups | `backups`, `d-backups`, `restore`, `clear-backups` | sets per folder, restore set or file, delete, clear all |
| Settings | `settings`, `d-general`, `d-settings`, `d-defaults`, `d-devices`, `d-networks`, `d-backups` | desktop: tabs General, Shared folders, App defaults, Devices, Networks, Backups; phone: a list. Receive folders, accepting files, theme, notifications, folder defaults |
| Device details | `d-device`, `device` | accept policy and receive folders per device, forget |
| Tray, notifications | `d-tray` | desktop: devices with progress, pause all, send files…, settings, quit |
| Permissions | `perms` | Android: nearby devices, notifications, background, all files, Wi-Fi name; after joining and in Settings |
| Share | `share` | Android: *Share › LocalDrop* from another app; pick a device, *Send* or *Queue* |
| Drop | `d-drop` | desktop: drop files on a device, its page (inbox or a folder) or a remote folder |

Not yet: the Inter font (system font for now), the design's own icon set (Material
icons for now), iOS (M6d). File and
folder pickers use `file_selector` (Android: the system pickers through
`AndroidBridge`); drag & drop `desktop_drop`; tray `tray_manager` / `window_manager`.

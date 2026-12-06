# Releasing

What a release is made of, how to build each package by hand, and how CI builds them
from a tag. CI doesn't build macOS, Linux and iOS packages yet: they need those systems
([development-plan.md](development-plan.md#release--23-weeks)).

## Making a release

1. Set `version:` in `app/pubspec.yaml`, e.g. `0.2.0+2`. The part before `+` is the
   version people see; the number after it is Android's `versionCode`, which must grow
   with every build uploaded to Play.
2. Commit, then tag and push: `git tag v0.2.0` and `git push origin v0.2.0`.
3. The **Release** workflow (`.github/workflows/release.yml`) checks the tag matches
   the version, builds the Windows installer and the signed Android builds, and makes a
   **draft** GitHub release with them and `SHA256SUMS.txt`.
4. Check the draft, then publish it on GitHub.

*Run workflow* on the Release workflow in the Actions tab builds everything without
making a release.

## Build scripts

`scripts/` builds each package by hand and puts it into `dist/` (git ignores it), named
as in a release (`LocalDrop-<version>-...`), and opens `dist/` in the file manager at
the end (`LOCALDROP_NO_OPEN=1` skips that):

| Script | Runs on | Makes |
|---|---|---|
| `scripts\build-windows.bat [-SkipBuild]` | Windows | `-windows-x64-setup.exe` |
| `scripts\build-android.bat [--apk-only]` | Windows | three `-android-<abi>.apk` and `-android.aab` |
| `scripts/build-android.sh [--apk-only]` | Linux, macOS | the same |
| `scripts\build-linux-wsl.bat [--setup]` | Windows with WSL2 | `-linux-x64.tar.gz` and `-linux-x64.AppImage` |
| `scripts/build-linux.sh [--no-appimage]` | Linux | `-linux-x64.tar.gz` and `-linux-x64.AppImage` |
| `scripts/build-macos.sh` | macOS | `-macos.dmg` (self-signed) |
| `scripts/macos-make-cert.sh [--force]` | macOS | the signing certificate (below) |
| `scripts\clean.bat [--all] [--wsl]` | Windows | clears the caches (below) |
| `scripts/clean.sh [--all]` | Linux, macOS | the same |

- **WSL2**: the first time, `scripts\build-linux-wsl.bat --setup` installs the build
  packages, Rust and the Windows machine's Flutter version into the WSL distribution
  (`scripts/linux-setup.sh`; WSL's default distribution, or `LOCALDROP_WSL_DISTRO`). Each
  build copies the working tree into `~/LocalDrop-build` inside WSL, since building on
  `/mnt/d` is slow and would mix Linux build files into `app/build` and `.dart_tool`.
- On Linux itself, `scripts/linux-setup.sh` installs the same (Ubuntu/Debian).
- **Linux packages**: the `.tar.gz` is the bundle, run as `./localdrop` from the unpacked
  folder (`lib/` and `data/` stay next to it); the `.AppImage` is the same bundle in one
  file (`chmod +x`, then run it). `build-linux.sh` fetches `appimagetool` on first use
  into `~/.cache/localdrop`. Either one, run as it is, copies its desktop entry and icons
  into `~/.local/share` at start (unless a package installed them under `/usr/share`),
  so docks and Wayland show the app's icon; the entry starts that copy of the app.
- **macOS**: `scripts/macos-make-cert.sh` makes a free self-signed code signing
  certificate, "LocalDrop Self-Signed" (or `LOCALDROP_SIGN_IDENTITY`), in the login
  keychain, once per Mac (it asks for the password to trust it). `build-macos.sh` then
  signs the app and the DMG with it; without it the app keeps Xcode's ad-hoc signature.
  It isn't a Developer ID and the app isn't notarized, so Gatekeeper still asks on first
  start, but the signature stays the same between builds, so macOS keeps the Local
  Network and folder permissions across updates. To sign on another Mac, export the
  certificate with its key from Keychain Access (.p12) and import it there.
- Don't run two builds at once: they share `app/build` and `.dart_tool`, and a broken
  build there shows up as errors inside Flutter's own sources.
- **Clean**: `clean` runs `flutter clean` and `flutter pub get` in `app/` (the fix for
  the above, and after changing Flutter versions). `--all` also removes Rust's
  `target/` (the next build compiles Rust from scratch) and `dist/`; `--wsl` removes the
  copy in WSL, so the next WSL build starts clean.

## Windows

`app/windows/installer/localdrop.iss` (Inno Setup 6) builds
`LocalDrop-<version>-windows-x64-setup.exe`:

- installs for all users into `Program Files\LocalDrop`, with a Start menu entry and an
  optional desktop icon; asks to close a running LocalDrop first;
- ships the Visual C++ runtime DLLs next to the exe, so no redistributable is needed;
- adds the inbound firewall rule `LocalDrop` (UDP, the program only, **private and
  domain networks**), so Windows doesn't ask on first start. On a network Windows calls
  *Public*, inbound stays blocked ([platforms.md](platforms.md#windows));
- the uninstaller removes the program, the firewall rule and *Launch at login*. It keeps
  the user's state (keys, settings, jobs), so reinstalling gives the same device.

Build it by hand (needs Flutter, Rust and `winget install JRSoftware.InnoSetup`):

```powershell
powershell -ExecutionPolicy Bypass -File app\windows\installer\build.ps1
```

The installer lands in `app\build\installer`. `-SkipBuild` reuses an existing release
build.

The installer isn't code-signed yet, so SmartScreen warns on first download ("Windows
protected your PC" → *More info* → *Run anyway*). Signing needs a code-signing
certificate; `signtool` would sign `localdrop.exe` and the setup in `build.ps1`.

## Android

Release builds are signed with the release key when one is configured, otherwise with
the debug key (fine for testing, refused by Play). The release key is read by
`android/app/build.gradle.kts` from:

- `app/android/key.properties` on a developer's machine (git ignores it and `*.jks`):

  ```properties
  storeFile=C:/Users/you/keys/localdrop-release.jks
  storePassword=...
  keyAlias=localdrop
  keyPassword=...
  ```

  `storeFile` is absolute or relative to `app/android`. `keyAlias` defaults to
  `localdrop`, `keyPassword` to `storePassword`.
- or the variables `LOCALDROP_KEYSTORE`, `LOCALDROP_KEYSTORE_PASSWORD`,
  `LOCALDROP_KEY_ALIAS`, `LOCALDROP_KEY_PASSWORD` (CI).

### All files access on Play

The app asks for *All files access* (`MANAGE_EXTERNAL_STORAGE`) so shares and receive
folders can be any folder ([platforms.md](platforms.md#file-access-abstraction)).
Google Play allows it only after a declaration in the Play Console explaining that
the core purpose (sharing and syncing folders between the user's devices) needs it,
and may refuse. The APKs on GitHub aren't affected.

### Creating the release key (once)

Keep the key and its password safe and **outside the repository**: every update must
be signed with the same key, and a lost key means a new app for every user.

```powershell
keytool -genkeypair -v -keystore $HOME\keys\localdrop-release.jks -storetype PKCS12 -alias localdrop -keyalg RSA -keysize 4096 -validity 10000
```

keytool asks for the password and the name to put in the certificate. For Play, enrol
in *Play App Signing* and upload with this key as the upload key.

### CI secrets

In the repository's *Settings › Secrets and variables › Actions*:

| Secret | Value |
|---|---|
| `LOCALDROP_KEYSTORE_BASE64` | the `.jks` file in base64: `[Convert]::ToBase64String([IO.File]::ReadAllBytes("$HOME\keys\localdrop-release.jks"))` |
| `LOCALDROP_KEYSTORE_PASSWORD` | its password |
| `LOCALDROP_KEY_ALIAS` | optional, default `localdrop` |
| `LOCALDROP_KEY_PASSWORD` | optional, default the keystore password |

Without `LOCALDROP_KEYSTORE_BASE64` the Android job fails rather than publish
debug-signed builds.

### What is built

- `LocalDrop-<version>-android-arm64-v8a.apk`, `-armeabi-v7a.apk`, `-x86_64.apk`: one
  per CPU, for installing directly (most phones: `arm64-v8a`);
- `LocalDrop-<version>-android.aab`: the bundle for Play.

By hand: `flutter build apk --release --split-per-abi` and
`flutter build appbundle --release` in `app/`.

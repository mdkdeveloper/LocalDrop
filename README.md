# LocalDrop

Send files between your own devices on the local network — Android, iOS, Windows,
Linux and macOS — with no cloud, no account, and no strangers.

- **Private discovery.** Devices join a *group* with a shared name and password.
  Only group members can see each other on the LAN; to everyone else the announcements
  are random bytes.
- **Authenticated, encrypted transfers** over QUIC/TLS 1.3, with a password-authenticated
  handshake (SPAKE2) on top.
- **Files and whole folders** — drag & drop on desktop, Share on phones. Small files are
  streamed in ~100 MB bundles, large files on their own; built to saturate the link.
- **Send ahead.** Queue files for one of your devices while it is offline; they are
  delivered automatically the moment it shows up on the network.
- **Shared folders.** Whitelist folders other devices may browse, download from, upload
  to or delete in — per device or for the whole group, with per-folder settings
  (delete to trash or permanently, conflict handling, backups of replaced files).
- **Queue with progress** per device; cancel any job.

> **Status:** devices of a group find each other on trusted networks (mDNS + UDP
> broadcast), connect over authenticated QUIC and send files and folders to each other's
> inbox. Queues and history are kept across restarts, and an interrupted transfer continues
> at the last verified 64 MiB segment, even after a crash. The desktop app sends files
> and folders, shows the queues with transfer details, and retries failed files (M3).
> Folders can be shared with the group, browsed, downloaded from and uploaded into, with
> conflict handling and backups of replaced files (M4). Files queued for a device that is offline are delivered when it comes back, also into
> its shared folders; changed files are asked about first (M5). Receive folders and the
> accept policy can be set per device, with the theme and notification switches in
> Settings (M6a). On desktop it sits in the tray, shows system notifications, starts at
> login, takes files by drag & drop and keeps its keys in the system key store (M6b).
> The Android app sends and receives, keeps going in the background with a foreground
> service and shows system notifications (M6c1). It takes *Share › LocalDrop* from other
> apps, sends folders, lists received files in MediaStore, knows the Wi-Fi name and seals
> its keys with a Keystore key (M6c2). It shares and receives into any folder picked on
> the phone or SD card, with Android's *All files access* (M6c3). Devices with another protocol version are asked to update
> (Release a). A tag builds the Windows installer and signed Android builds into a draft
> GitHub release (Release b, [docs/release.md](docs/release.md)). See
> [docs/roadmap.md](docs/roadmap.md).

## Documentation

| Document | Contents |
|---|---|
| [Architecture](docs/architecture.md) | Layers, crates, data flow, FFI boundary |
| [Security](docs/security.md) | Threat model, key derivation, handshake, limitations |
| [Security review](docs/security-review.md) | Pre-1.0 review of handshake, paths and finalizing |
| [Discovery](docs/discovery.md) | mDNS and broadcast announcements |
| [Networks](docs/networks.md) | Discovery switch, interfaces, trusted networks |
| [Transfers](docs/transfers.md) | Jobs, bundles, pair queues, performance |
| [Shares](docs/shares.md) | Whitelist, permissions, conflicts, backups |
| [Receiving](docs/receiving.md) | Temp files, verify-then-rename, crash recovery |
| [Protocol](docs/protocol.md) | Control messages, unit streams, remote requests |
| [Deferred send](docs/deferred-send.md) | Outbox model and delivery rules |
| [Node API](docs/node-api.md) | Commands and events front-ends use; fake node |
| [Platforms](docs/platforms.md) | Per-OS permissions, background limits, Flutter |
| [Roadmap](docs/roadmap.md) | Milestones |
| [Development plan](docs/development-plan.md) | Build order, tracks, screens per milestone, exit criteria |
| [Releasing](docs/release.md) | Packages, signing keys, the release workflow |

## Repository layout

```text
crates/
  localdrop-core        device identity, group keys, accept policy, errors
  localdrop-discovery   encrypted announcements, mDNS + UDP broadcast backends
  localdrop-protocol    control messages, framing, file-name sanitizing
  localdrop-transport   QUIC transport + membership handshake
  localdrop-store       known devices (pinned keys) and the job queues
  localdrop-engine      unit planning, streaming send/receive pipelines
  localdrop-node        high-level API used by all front-ends; pair queues per device
  localdrop-cli         `localdrop` command-line tool
  localdrop-fs          shares: whitelist, permissions, safe paths, file operations
app/                    Flutter app (runs on a fake node until the Rust bridge, M2)
docs/                   design documentation
```

## Building

Requires a stable Rust toolchain (see `rust-toolchain.toml`).

App packages (Windows installer, Android APKs, Linux via WSL2, macOS) are built by
the scripts in `scripts/` into `dist/`: see [docs/release.md](docs/release.md#build-scripts).

```bash
cargo build --workspace
cargo test --workspace
cargo run -p localdrop-cli -- --help
```

Try discovery and authenticated connections on two computers on the same network:

```bash
localdrop init --group home --password "at-least-ten-chars"   # on both; trusts this network
localdrop run                                                  # prints devices as they connect
localdrop peers                                                # or: list members for 7 s
localdrop ping "Desk PC"                                       # round trip over the QUIC connection
localdrop run --inbox ~/Incoming                               # receive (default Downloads/LocalDrop)
localdrop send "Desk PC" photos/ notes.txt                     # send files and folders, with progress
localdrop queue "Desk PC" big.iso                              # deliver when both run next time
localdrop queue "Desk PC" report.pdf --into Projects --expires 48  # into its share, drop after 2 days
localdrop changed <job>                                        # queued files changed: see what
localdrop changed <job> current                                # …and send them as they are now
localdrop dest <job> inbox                                     # change where a waiting job goes
localdrop jobs                                                 # queues and history
localdrop share add ~/Photos --upload --delete trash           # let the group use a folder
localdrop ls "Desk PC" Photos/2024                             # browse another device's share
localdrop get "Desk PC" Photos/2024 --to ~/Pictures            # download from it
localdrop find "Desk PC" italy                                 # search names in its shares
localdrop put "Desk PC" Photos/2024 trip/ --on-conflict backup # upload into a share
localdrop backups                                              # old versions kept by "backup"
localdrop backups restore Photos/<set>                         # put them back
localdrop connect 192.168.1.42:51234                           # when discovery can't find it
localdrop networks                                             # what is trusted and used
```

State lives in `$LOCALDROP_HOME` or the per-user config folder (`--home` overrides it).

## License

MIT — see [LICENSE](LICENSE). The app's passphrase generator uses the
[EFF short wordlist](https://www.eff.org/dice) by the Electronic Frontier Foundation
(CC BY 3.0 US).

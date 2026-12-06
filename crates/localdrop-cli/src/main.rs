//! `localdrop` — command-line front-end, mainly for development and testing.

use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use clap::{Parser, Subcommand};
use localdrop_core::{DeviceId, KdfParams};
use localdrop_discovery::net::list_interfaces;
use localdrop_node::{
    Audience, ConflictMode, DeleteMode, Destination, Direction, JobState, NetworkTrust, Node,
    NodeEvent, PermissionOverrides, Presence, Retention, SendRequest, SetKind, StateDir,
};
use localdrop_protocol::EntryKind;

#[derive(Parser)]
#[command(
    name = "localdrop",
    version,
    about = "Send files between your devices on the LAN"
)]
struct Cli {
    /// State folder (default: $LOCALDROP_HOME or the per-user config folder).
    #[arg(long, global = true)]
    home: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Join (or create) a group by name and shared password, and save the state.
    Init {
        /// Group name, e.g. "home".
        #[arg(long)]
        group: String,
        /// Shared group password (or set LOCALDROP_PASSWORD).
        #[arg(long, env = "LOCALDROP_PASSWORD", hide_env_values = true)]
        password: String,
        /// Name other devices will see (default: this computer's name).
        #[arg(long)]
        name: Option<String>,
        /// Don't trust the network this computer is on now.
        #[arg(long)]
        no_trust: bool,
        /// Replace an existing group (the device identity is kept).
        #[arg(long)]
        force: bool,
    },
    /// Run in the foreground: discover group members, receive files and print what
    /// happens.
    Run {
        /// Receive into this folder from now on (saved; default `Downloads/LocalDrop`).
        #[arg(long)]
        inbox: Option<PathBuf>,
    },
    /// Look for group members for a few seconds and list them.
    Peers {
        /// Seconds to listen.
        #[arg(long, default_value_t = 7)]
        wait: u64,
    },
    /// List connected and remembered networks and how LocalDrop treats them.
    Networks,
    /// Trust a network (by key from `networks`, or `current`), or stop trusting it.
    Trust {
        /// Network key (at least 4 hex characters) or `current`.
        network: String,
        /// Mark it not trusted (asked again next time).
        #[arg(long, conflicts_with = "never")]
        not: bool,
        /// Not trusted, and never ask about it again.
        #[arg(long)]
        never: bool,
    },
    /// Wait until a group member is online and measure the round trip over its
    /// authenticated connection.
    Ping {
        /// Device id, the start of one, or its name.
        device: String,
        /// Pings to send.
        #[arg(long, default_value_t = 3)]
        count: u32,
        /// Seconds to wait for the device to come online.
        #[arg(long, default_value_t = 15)]
        wait: u64,
    },
    /// Connect to a device by address (`ip[:port]` or a name) when discovery can't find
    /// it. Without a port, the other device must listen on the fixed port 47474.
    Connect {
        /// Address, e.g. `192.168.1.42:51234` or `desk-pc.local`.
        address: String,
        /// Try this address again whenever LocalDrop starts.
        #[arg(long)]
        remember: bool,
    },
    /// Change the group password. Devices that don't get the new one drop out.
    Password {
        /// Current password (or set LOCALDROP_PASSWORD).
        #[arg(long, env = "LOCALDROP_PASSWORD", hide_env_values = true)]
        current: String,
        /// New password, at least 10 characters (or set LOCALDROP_NEW_PASSWORD).
        #[arg(long, env = "LOCALDROP_NEW_PASSWORD", hide_env_values = true)]
        new: String,
    },
    /// Leave the group: deletes the group key; files and trusted networks stay.
    Leave {
        /// Cancel the jobs queued for other devices (kept by default).
        #[arg(long)]
        drop_queue: bool,
        /// Also forget known devices and their pinned keys.
        #[arg(long)]
        forget_devices: bool,
    },
    /// Wait until a device is online, send files and folders to its inbox and show the
    /// progress until they are delivered.
    Send {
        /// Device id, the start of one, or its name.
        device: String,
        /// Files and folders to send.
        #[arg(required = true)]
        files: Vec<PathBuf>,
        /// Seconds to wait for the device to come online.
        #[arg(long, default_value_t = 15)]
        wait: u64,
    },
    /// Queue files for a known device; delivered when it comes online (send ahead).
    Queue {
        /// A known device: id, the start of one, or its name.
        device: String,
        /// Files and folders to queue.
        #[arg(required = true)]
        files: Vec<PathBuf>,
        /// Upload into one of its shared folders (`<share>/<path>`) instead of its
        /// inbox; the share must have allowed uploads at the last connection.
        #[arg(long)]
        into: Option<String>,
        /// Drop the job if it hasn't started within this many hours.
        #[arg(long)]
        expires: Option<f64>,
    },
    /// Queued files changed since they were queued: show what changed, or answer with
    /// `current` (send them as they are now), `skip` (skip the changed ones) or `cancel`.
    Changed {
        /// Job id or its start.
        job: String,
        /// current, skip or cancel.
        answer: Option<String>,
    },
    /// Change where a waiting job goes: `inbox`, or `<share>/<path>` of the device.
    Dest {
        /// Job id or its start.
        job: String,
        /// `inbox` or `<share>/<path>`.
        into: String,
    },
    /// Set when a queued job is dropped if it hasn't started (hours from now), or
    /// `--never`.
    Expire {
        /// Job id or its start.
        job: String,
        /// Hours from now.
        hours: Option<f64>,
        /// Clear the expiry.
        #[arg(long, conflicts_with = "hours")]
        never: bool,
    },
    /// Show the job queues and history.
    Jobs,
    /// Old versions kept by "replace, keep a backup", and the app trash.
    Backups {
        #[command(subcommand)]
        cmd: Option<BackupsCmd>,
    },
    /// Manage the folders this device shares with the group.
    Share {
        #[command(subcommand)]
        cmd: ShareCmd,
    },
    /// List a device's shared folders, or a folder in one: `ls "Desk PC" Photos/2024`.
    Ls {
        /// Device id, the start of one, or its name.
        device: String,
        /// `share[/path]`; empty lists the shares.
        #[arg(default_value = "")]
        path: String,
    },
    /// Download files or folders from a device's share: `get "Desk PC" Photos/2024`.
    Get {
        /// Device id, the start of one, or its name.
        device: String,
        /// `share/path` items.
        #[arg(required = true)]
        paths: Vec<String>,
        /// Where to put them (default: the inbox).
        #[arg(long)]
        to: Option<PathBuf>,
    },
    /// Delete in a device's share (where it goes is that device's setting).
    Rm {
        /// Device id, the start of one, or its name.
        device: String,
        /// `share/path` items.
        #[arg(required = true)]
        paths: Vec<String>,
    },
    /// Create a folder in a device's share.
    Mkdir {
        /// Device id, the start of one, or its name.
        device: String,
        /// `share/path` of the new folder.
        path: String,
    },
    /// Upload files and folders into a device's share: `put "Desk PC" Photos/2024 a.jpg`.
    Put {
        /// Device id, the start of one, or its name.
        device: String,
        /// `share[/folder]` to put them in.
        into: String,
        /// Files and folders to upload.
        #[arg(required = true)]
        files: Vec<PathBuf>,
        /// If files already exist: `keep` (upload only new), `backup` (replace, keep the
        /// old ones), `replace`, `mirror` (also remove what isn't uploaded). Default: ask.
        #[arg(long)]
        on_conflict: Option<String>,
    },
    /// Search file and folder names in a device's shares.
    Find {
        /// Device id, the start of one, or its name.
        device: String,
        /// Part of a name, case-insensitive.
        query: String,
    },
}

#[derive(Subcommand)]
enum BackupsCmd {
    /// List backup sets (default), optionally of one shared folder.
    List {
        /// Shared folder (name or id prefix).
        share: Option<String>,
    },
    /// Show the files of a set.
    Files {
        /// Set, as `list` prints it (`<folder>/<set>`).
        set: String,
    },
    /// Put files of a set back; the current versions go to the trash.
    Restore {
        /// Set, as `list` prints it (`<folder>/<set>`).
        set: String,
        /// Only these paths (default: all).
        paths: Vec<String>,
        /// Remove the set after restoring (kept by default).
        #[arg(long)]
        drop_set: bool,
    },
    /// Delete a set for good.
    Delete {
        /// Set, as `list` prints it (`<folder>/<set>`).
        set: String,
    },
    /// Delete all backup sets (of one folder, or all) for good.
    Clear {
        /// Shared folder (name or id prefix).
        share: Option<String>,
    },
    /// Keep backups for at most N days and/or N MB per folder (0 = no limit).
    Keep {
        /// Days.
        #[arg(long, default_value_t = 0)]
        days: u32,
        /// Megabytes per folder.
        #[arg(long, default_value_t = 0)]
        mb: u64,
        /// Only for this folder (default: the app default).
        #[arg(long)]
        share: Option<String>,
    },
}

#[derive(Subcommand)]
enum ShareCmd {
    /// Share a folder (read-only for all members unless told otherwise).
    Add {
        /// The folder.
        folder: PathBuf,
        /// Name other devices see (default: the folder's name).
        #[arg(long)]
        name: Option<String>,
        /// Others may upload into it and create folders.
        #[arg(long)]
        upload: bool,
        /// Others may delete: `trash` or `permanent`.
        #[arg(long)]
        delete: Option<String>,
        /// Others may browse but not download.
        #[arg(long)]
        no_download: bool,
        /// Only these devices (id prefix or name); default: all members.
        #[arg(long = "only")]
        only: Vec<String>,
    },
    /// List shared folders.
    List,
    /// Stop sharing a folder (by name or id prefix); files are not touched.
    Remove {
        /// Name or id prefix.
        share: String,
    },
}

fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("warn")),
        )
        .init();

    let cli = Cli::parse();
    let dir = StateDir::new(cli.home.clone().unwrap_or_else(StateDir::default_location));
    let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
    match rt.block_on(run(cli.command, dir)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::FAILURE
        }
    }
}

fn open(
    dir: &StateDir,
) -> localdrop_core::Result<(Node, tokio::sync::mpsc::UnboundedReceiver<NodeEvent>)> {
    if !dir.is_joined() {
        eprintln!("Not in a group yet. Run `localdrop init --group <name>` first.");
        return Err(localdrop_core::Error::NotFound);
    }
    Node::open_persistent(dir.clone()).inspect_err(|e| {
        eprintln!("Can't open the state in {}: {e}", dir.path().display());
        eprintln!("(Is another `localdrop` running with the same --home?)");
    })
}

fn computer_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "My computer".into())
}

async fn run(cmd: Command, dir: StateDir) -> localdrop_core::Result<()> {
    match cmd {
        Command::Init {
            group,
            password,
            name,
            no_trust,
            force,
        } => {
            if dir.is_joined() && !force {
                eprintln!(
                    "Already in a group (state in {}). Use --force to replace it.",
                    dir.path().display()
                );
                return Err(localdrop_core::Error::InvalidState);
            }
            if password.chars().count() < 10 {
                eprintln!("The password must have at least 10 characters (docs/security.md).");
                return Err(localdrop_core::Error::InvalidPassword("too short"));
            }
            let name = name.unwrap_or_else(computer_name);
            println!("Deriving the group key…");
            let (info, trusted) = localdrop_node::join_group(
                &dir,
                &group,
                &password,
                &name,
                !no_trust,
                KdfParams::V1,
            )?;
            println!("group:       {}", info.name);
            println!(
                "fingerprint: {}  (must match on all your devices)",
                info.fingerprint
            );
            println!(
                "device:      {} ({})",
                name,
                dir.load()?.identity.device_id()
            );
            if trusted.is_empty() {
                println!("trusted:     none yet; see `localdrop networks` and `localdrop trust`");
            } else {
                println!("trusted:     {}", trusted.join(", "));
            }
            println!("state:       {}", dir.path().display());
            Ok(())
        }

        Command::Run { inbox } => {
            let (node, mut events) = open(&dir)?;
            if let Some(inbox) = inbox {
                std::fs::create_dir_all(&inbox)?;
                node.set_inbox_dir(std::fs::canonicalize(&inbox)?)?;
            }
            let info = node.group_info();
            println!(
                "{} in group {} ({}) as {}. Ctrl+C to stop.",
                node.settings().device_name,
                info.name,
                info.fingerprint,
                node.device_id()
            );
            node.start().await?;
            if let Some(port) = node.listen_port() {
                println!("listening on UDP port {port}");
            }
            println!("receiving into {}", node.inbox_dir().display());
            loop {
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => break,
                    Some(ev) = events.recv() => print_event(&node, &ev),
                }
            }
            node.stop().await?;
            Ok(())
        }

        Command::Peers { wait } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            if !node.networks()?.iter().any(|n| n.active) {
                println!("Discovery is off on every connected network: none is trusted.");
                println!("Trust one with `localdrop trust current`.");
            }
            let deadline = tokio::time::sleep(Duration::from_secs(wait));
            tokio::pin!(deadline);
            loop {
                tokio::select! {
                    _ = &mut deadline => break,
                    Some(_) = events.recv() => {}
                }
            }
            let found: Vec<_> = node
                .devices()?
                .into_iter()
                .filter(|d| d.presence != Presence::Offline)
                .collect();
            if found.is_empty() {
                println!("No group members found in {wait} s.");
            }
            for d in found {
                let addrs: Vec<_> = node
                    .peer_addrs(d.id)
                    .iter()
                    .map(ToString::to_string)
                    .collect();
                let state = if d.presence == Presence::Online {
                    "online"
                } else {
                    "found, not connected"
                };
                println!("{}  {}  {state}  {}", d.id, d.name, addrs.join(", "));
            }
            node.stop().await?;
            Ok(())
        }

        Command::Networks => {
            let (node, _) = open(&dir)?;
            let nets = node.networks()?;
            if nets.is_empty() {
                println!("No Wi-Fi or Ethernet network connected.");
            }
            for n in &nets {
                let state = match (n.connected, n.active, n.trust) {
                    (true, true, _) => "trusted · discovering",
                    (true, false, NetworkTrust::Trusted) => "trusted · not selected",
                    (_, _, NetworkTrust::Trusted) => "trusted",
                    (_, _, NetworkTrust::NotTrusted) => "not trusted",
                    (_, _, NetworkTrust::NeverAsk) => "not trusted · never ask",
                };
                println!(
                    "{}  {:<28} {}{}{}",
                    &n.key[..8],
                    n.label,
                    state,
                    if n.connected { "" } else { " · not connected" },
                    if n.weak_identity {
                        " · known by address only"
                    } else {
                        ""
                    },
                );
            }
            for i in list_interfaces() {
                if !i.class.usable_by_default() {
                    println!("          {:<28} {:?} · ignored", i.label, i.class);
                }
            }
            Ok(())
        }

        Command::Trust {
            network,
            not,
            never,
        } => {
            let (node, _) = open(&dir)?;
            let key = if network == "current" {
                let nets = node.networks()?;
                let connected: Vec<_> = nets.iter().filter(|n| n.connected).collect();
                match connected.as_slice() {
                    [one] => one.key.clone(),
                    [] => {
                        eprintln!("No Wi-Fi or Ethernet network connected.");
                        return Err(localdrop_core::Error::NotFound);
                    }
                    _ => {
                        eprintln!(
                            "Several networks are connected; pick one from `localdrop networks`."
                        );
                        return Err(localdrop_core::Error::InvalidState);
                    }
                }
            } else {
                network
            };
            let trust = if never {
                NetworkTrust::NeverAsk
            } else if not {
                NetworkTrust::NotTrusted
            } else {
                NetworkTrust::Trusted
            };
            node.set_network_trust(key.clone(), trust).await?;
            let n = node
                .networks()?
                .into_iter()
                .find(|n| n.key.starts_with(&key.to_ascii_lowercase()))
                .expect("just updated");
            println!("{}: {:?}", n.label, n.trust);
            if n.weak_identity && trust == NetworkTrust::Trusted {
                println!(
                    "Note: this network is known by its address only; other networks with the same address will be trusted too."
                );
            }
            Ok(())
        }

        Command::Ping {
            device,
            count,
            wait,
        } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let target = wait_online(&node, &mut events, &device, wait).await?;
            println!("{} ({}) is online", target.1, target.0);
            for i in 0..count {
                match node.ping(target.0).await {
                    Ok(rtt) => println!("pong {}: {:.1} ms", i + 1, rtt.as_secs_f64() * 1000.0),
                    Err(e) => println!("ping {}: {e}", i + 1),
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            node.stop().await?;
            Ok(())
        }

        Command::Connect { address, remember } => {
            let (node, _events) = open(&dir)?;
            node.start().await?;
            let r = node.connect_address(address.clone(), remember).await;
            let out = match r {
                Ok(id) => {
                    let name = node
                        .devices()?
                        .into_iter()
                        .find(|d| d.id == id)
                        .map_or_else(String::new, |d| d.name);
                    println!("connected to {name} ({id})");
                    let rtt = node.ping(id).await?;
                    println!("round trip {:.1} ms", rtt.as_secs_f64() * 1000.0);
                    if remember {
                        println!("remembered {address}");
                    }
                    Ok(())
                }
                Err(e) => Err(e),
            };
            node.stop().await?;
            out
        }

        Command::Password { current, new } => {
            let (node, _) = open(&dir)?;
            let before = node.group_info().fingerprint;
            println!("checking the current password…");
            let info = node.change_password(current, new).await?;
            println!("password changed for group {}", info.name);
            println!("fingerprint: {before} → {}", info.fingerprint);
            println!("Enter the new password on every device you keep; the others drop out.");
            Ok(())
        }

        Command::Leave {
            drop_queue,
            forget_devices,
        } => {
            let (node, _) = open(&dir)?;
            let info = node.group_info();
            node.leave_group(!drop_queue, forget_devices).await?;
            println!("left group {} ({})", info.name, info.fingerprint);
            println!("Join again with `localdrop init --group <name>`.");
            Ok(())
        }

        Command::Send {
            device,
            files,
            wait,
        } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (target, name) = wait_online(&node, &mut events, &device, wait).await?;
            let id = node.send(SendRequest {
                target,
                sources: files,
                destination: Destination::Inbox,
            })?;
            let job = node
                .jobs()?
                .into_iter()
                .find(|j| j.id == id)
                .ok_or(localdrop_core::Error::NotFound)?;
            println!(
                "sending “{}” to {name}: {} file(s), {}",
                job.name,
                job.files_total,
                size(job.bytes_total)
            );
            let started = std::time::Instant::now();
            let state = loop {
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {
                        node.job_action(id, localdrop_node::JobAction::Cancel)?;
                        tokio::time::sleep(Duration::from_millis(300)).await;
                        break JobState::Cancelled;
                    }
                    Some(ev) = events.recv() => match ev {
                        NodeEvent::JobProgress { id: j, bytes_done, bytes_total, speed_bps } if j == id => {
                            print!(
                                "\r{} / {} · {}/s      ",
                                size(bytes_done),
                                size(bytes_total),
                                size(speed_bps)
                            );
                            let _ = std::io::Write::flush(&mut std::io::stdout());
                        }
                        NodeEvent::JobStateChanged { id: j, state } if j == id => {
                            if state.is_finished() || state == JobState::NoAnswer {
                                break state;
                            }
                            println!("\r{}", state_text(state));
                        }
                        NodeEvent::PeerOffline { device } | NodeEvent::PeerFound { device } if device == target => {
                            println!("\r{name} went offline; waiting for it to come back…");
                        }
                        _ => {}
                    }
                }
            };
            let secs = started.elapsed().as_secs_f64();
            println!(
                "\r{} in {secs:.1} s ({}/s)                ",
                state_text(state),
                size((job.bytes_total as f64 / secs.max(0.001)) as u64)
            );
            node.stop().await?;
            if matches!(state, JobState::Completed) {
                Ok(())
            } else {
                Err(localdrop_core::Error::InvalidState)
            }
        }

        Command::Queue {
            device,
            files,
            into,
            expires,
        } => {
            let (node, _) = open(&dir)?;
            let q = device.trim().to_lowercase();
            let Some(d) = node.devices()?.into_iter().find(|d| {
                d.last_seen_unix > 0
                    && (d.name.to_lowercase() == q
                        || (q.len() >= 4 && d.id.to_string().starts_with(&q)))
            }) else {
                eprintln!("“{device}” isn't a known device; it must have been online once.");
                return Err(localdrop_core::Error::NotFound);
            };
            let destination = match into {
                None => Destination::Inbox,
                Some(into) => cached_destination(&node, d.id, &into)?,
            };
            if node.copies_to_outbox() {
                let (n, bytes) = node.measure_sources(files.clone())?;
                println!("copying {n} file(s), {} into the outbox…", size(bytes));
            }
            let id = node.queue_send(SendRequest {
                target: d.id,
                sources: files,
                destination,
            })?;
            if let Some(h) = expires {
                node.set_job_expiry(id, Some(unix_now() + (h * 3600.0) as u64))?;
            }
            println!(
                "queued for {} ({}); it is sent the next time both are running (`localdrop run`)",
                d.name,
                &id.to_string()[..8]
            );
            Ok(())
        }

        Command::Changed { job, answer } => {
            let (node, _) = open(&dir)?;
            let id = find_job(&node, &job)?;
            let Some(answer) = answer else {
                let c = node.source_changes(id)?;
                if c.is_empty() {
                    println!("no file changed");
                }
                for f in &c.changed {
                    println!(
                        "changed  {}  {} → {}",
                        f.path,
                        size(f.size_before),
                        size(f.size_now)
                    );
                }
                for p in &c.missing {
                    println!("missing  {p}");
                }
                println!("{} file(s) unchanged", c.unchanged);
                return Ok(());
            };
            let choice = match answer.as_str() {
                "current" => localdrop_node::SourceChangedChoice::SendCurrent,
                "skip" => localdrop_node::SourceChangedChoice::SkipChanged,
                "cancel" => localdrop_node::SourceChangedChoice::Cancel,
                _ => {
                    eprintln!("answer current, skip or cancel");
                    return Err(localdrop_core::Error::InvalidState);
                }
            };
            node.answer_source_changed(id, choice)?;
            println!("done; the job is sent the next time both are running");
            Ok(())
        }

        Command::Dest { job, into } => {
            let (node, _) = open(&dir)?;
            let id = find_job(&node, &job)?;
            let peer = node
                .jobs()?
                .into_iter()
                .find(|j| j.id == id)
                .map(|j| j.peer)
                .ok_or(localdrop_core::Error::NotFound)?;
            let dest = if into.eq_ignore_ascii_case("inbox") {
                Destination::Inbox
            } else {
                cached_destination(&node, peer, &into)?
            };
            node.change_destination(id, dest)?;
            println!("destination changed");
            Ok(())
        }

        Command::Expire { job, hours, never } => {
            let (node, _) = open(&dir)?;
            let id = find_job(&node, &job)?;
            let at = match (hours, never) {
                (_, true) | (None, false) => None,
                (Some(h), false) => Some(unix_now() + (h * 3600.0) as u64),
            };
            node.set_job_expiry(id, at)?;
            match at {
                Some(_) => println!(
                    "expires in {} h unless it has started",
                    hours.unwrap_or(0.0)
                ),
                None => println!("no expiry"),
            }
            Ok(())
        }

        Command::Share { cmd } => share_cmd(&dir, cmd),
        Command::Backups { cmd } => {
            backups_cmd(&dir, cmd.unwrap_or(BackupsCmd::List { share: None }))
        }

        Command::Ls { device, path } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (peer, _) = wait_online(&node, &mut events, &device, 15).await?;
            if path.trim_matches('/').is_empty() {
                for s in node.remote_shares(peer).await? {
                    let p = s.permissions;
                    let mut can = vec![];
                    if p.browse {
                        can.push("browse");
                    }
                    if p.download {
                        can.push("download");
                    }
                    if p.upload {
                        can.push("upload");
                    }
                    let del = match p.delete {
                        DeleteMode::Deny => "",
                        DeleteMode::Trash => "delete to trash",
                        DeleteMode::Permanent => "delete",
                    };
                    if !del.is_empty() {
                        can.push(del);
                    }
                    println!(
                        "{:<24} {}  ({})",
                        s.name,
                        &s.share_id.to_string()[..8],
                        can.join(", ")
                    );
                }
            } else {
                let (share, rel) = remote_path(&node, peer, &path).await?;
                let mut cursor = None;
                loop {
                    let (entries, next) = node.list_dir(peer, share, rel.clone(), cursor).await?;
                    for e in entries {
                        match e.kind {
                            EntryKind::Dir => println!("{:>10}  {}/", "", e.name),
                            EntryKind::Symlink => println!("{:>10}  {} (link)", "", e.name),
                            EntryKind::File => println!("{:>10}  {}", size(e.size), e.name),
                        }
                    }
                    if next.is_none() {
                        break;
                    }
                    cursor = next;
                }
            }
            node.stop().await?;
            Ok(())
        }

        Command::Get { device, paths, to } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (peer, _) = wait_online(&node, &mut events, &device, 15).await?;
            let to = to.unwrap_or_else(|| node.inbox_dir());
            let mut by_share: Vec<(localdrop_core::ShareId, Vec<String>)> = Vec::new();
            for p in &paths {
                let (share, rel) = remote_path(&node, peer, p).await?;
                match by_share.iter_mut().find(|(s, _)| *s == share) {
                    Some((_, v)) => v.push(rel),
                    None => by_share.push((share, vec![rel])),
                }
            }
            let mut jobs = Vec::new();
            for (share, rels) in by_share {
                jobs.push(node.download(peer, share, rels, to.clone()).await?);
            }
            println!("downloading into {}", to.display());
            let mut left = jobs.len();
            let mut ok = true;
            while left > 0 {
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {
                        for j in &jobs {
                            let _ = node.job_action(*j, localdrop_node::JobAction::Cancel);
                        }
                        ok = false;
                        break;
                    }
                    Some(ev) = events.recv() => match ev {
                        NodeEvent::JobProgress { id, bytes_done, bytes_total, speed_bps } if jobs.contains(&id) => {
                            print!("\r{} / {} · {}/s      ", size(bytes_done), size(bytes_total), size(speed_bps));
                            let _ = std::io::Write::flush(&mut std::io::stdout());
                        }
                        NodeEvent::JobStateChanged { id, state } if jobs.contains(&id) && state.is_finished() => {
                            println!("\r{}                    ", state_text(state));
                            ok &= state == JobState::Completed;
                            left -= 1;
                        }
                        _ => {}
                    }
                }
            }
            node.stop().await?;
            if ok {
                Ok(())
            } else {
                Err(localdrop_core::Error::InvalidState)
            }
        }

        Command::Rm { device, paths } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (peer, _) = wait_online(&node, &mut events, &device, 15).await?;
            let mut failed = false;
            for p in &paths {
                let (share, rel) = remote_path(&node, peer, p).await?;
                for (path, error) in node.delete_remote(peer, share, vec![rel]).await? {
                    match error {
                        None => println!("deleted {path}"),
                        Some(e) => {
                            failed = true;
                            println!("{path}: {e}");
                        }
                    }
                }
            }
            node.stop().await?;
            if failed {
                Err(localdrop_core::Error::PermissionDenied)
            } else {
                Ok(())
            }
        }

        Command::Mkdir { device, path } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (peer, _) = wait_online(&node, &mut events, &device, 15).await?;
            let (share, rel) = remote_path(&node, peer, &path).await?;
            let r = node.make_dir(peer, share, rel).await;
            node.stop().await?;
            r
        }

        Command::Put {
            device,
            into,
            files,
            on_conflict,
        } => {
            let preset = match on_conflict.as_deref() {
                None => None,
                Some(s) => Some(parse_mode(s).ok_or_else(|| {
                    eprintln!("--on-conflict is keep, backup, replace or mirror");
                    localdrop_core::Error::InvalidState
                })?),
            };
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (peer, name) = wait_online(&node, &mut events, &device, 15).await?;
            let (share_id, path) = remote_path(&node, peer, &into).await?;
            let id = node.send(SendRequest {
                target: peer,
                sources: files,
                destination: Destination::Share { share_id, path },
            })?;
            println!("uploading to {name}: {into}");
            let state = loop {
                let Some(ev) = events.recv().await else {
                    break JobState::Failed;
                };
                match ev {
                    NodeEvent::JobProgress {
                        id: j,
                        bytes_done,
                        bytes_total,
                        speed_bps,
                    } if j == id => {
                        print!(
                            "\r{} / {} · {}/s      ",
                            size(bytes_done),
                            size(bytes_total),
                            size(speed_bps)
                        );
                        let _ = std::io::Write::flush(&mut std::io::stdout());
                    }
                    NodeEvent::ConflictAsked {
                        id: j,
                        conflicts,
                        allowed_modes,
                        removes_total,
                        removes,
                    } if j == id => {
                        println!("\r{conflicts} file(s) already exist there.");
                        let mode = match preset {
                            Some(m) if allowed_modes.contains(&m) => Some(m),
                            Some(m) => {
                                println!("{m:?} isn't allowed there; cancelling");
                                None
                            }
                            None => ask_mode(&allowed_modes, removes_total, &removes).await,
                        };
                        node.answer_conflict(id, mode)?;
                    }
                    NodeEvent::DecisionMade { id: j } if j == id => println!("decided"),
                    NodeEvent::JobStateChanged { id: j, state }
                        if j == id && (state.is_finished() || state == JobState::NoAnswer) =>
                    {
                        break state;
                    }
                    _ => {}
                }
            };
            println!("\r{}                    ", state_text(state));
            node.stop().await?;
            if state == JobState::Completed {
                Ok(())
            } else {
                Err(localdrop_core::Error::InvalidState)
            }
        }

        Command::Find { device, query } => {
            let (node, mut events) = open(&dir)?;
            node.start().await?;
            let (peer, _) = wait_online(&node, &mut events, &device, 15).await?;
            let names: std::collections::HashMap<_, _> = node
                .remote_shares(peer)
                .await?
                .into_iter()
                .map(|s| (s.share_id, s.name))
                .collect();
            let mut cursor = None;
            let mut n = 0;
            loop {
                let (hits, next) = node.search(peer, vec![], query.clone(), cursor).await?;
                for h in hits {
                    n += 1;
                    let share = names.get(&h.share_id).cloned().unwrap_or_default();
                    let slash = if h.kind == EntryKind::Dir { "/" } else { "" };
                    println!("{share}/{}{slash}", h.path);
                }
                if next.is_none() || n >= 1000 {
                    break;
                }
                cursor = next;
            }
            node.stop().await?;
            Ok(())
        }

        Command::Jobs => {
            let (node, _) = open(&dir)?;
            let names: std::collections::HashMap<DeviceId, String> = node
                .devices()?
                .into_iter()
                .map(|d| (d.id, d.name))
                .collect();
            let jobs = node.jobs()?;
            if jobs.is_empty() {
                println!("no jobs");
            }
            for j in jobs {
                let peer = names
                    .get(&j.peer)
                    .cloned()
                    .unwrap_or_else(|| j.peer.to_string()[..8].to_owned());
                let arrow = match j.direction {
                    Direction::Outgoing => format!("→ {peer}"),
                    Direction::Incoming => format!("← {peer}"),
                };
                let expires = match j.expires_unix {
                    Some(t) if j.state.is_active() => {
                        format!(
                            " · expires in {} h",
                            t.saturating_sub(unix_now()).div_ceil(3600)
                        )
                    }
                    _ => String::new(),
                };
                let into = match &j.destination {
                    Destination::Share { .. } => " (into a shared folder)",
                    _ => "",
                };
                println!(
                    "{}  {:<28} {:<18} {:>9} / {:<9} {}{into}{expires}",
                    &j.id.to_string()[..8],
                    j.name,
                    arrow,
                    size(j.bytes_done),
                    size(j.bytes_total),
                    state_text(j.state)
                );
            }
            Ok(())
        }
    }
}

/// A job by id or the start of one (at least 4 characters).
fn find_job(node: &Node, q: &str) -> localdrop_core::Result<localdrop_core::JobId> {
    let q = q.trim().to_lowercase();
    let hits: Vec<_> = node
        .jobs()?
        .into_iter()
        .filter(|j| q.len() >= 4 && j.id.to_string().starts_with(&q))
        .collect();
    match hits.as_slice() {
        [j] => Ok(j.id),
        [] => {
            eprintln!("no job “{q}” (see `localdrop jobs`)");
            Err(localdrop_core::Error::NotFound)
        }
        _ => {
            eprintln!("“{q}” matches several jobs; give more of the id");
            Err(localdrop_core::Error::InvalidState)
        }
    }
}

/// `<share>/<path>` on a device, from its share list as of the last connection.
fn cached_destination(
    node: &Node,
    peer: DeviceId,
    into: &str,
) -> localdrop_core::Result<Destination> {
    let into = into.trim_matches('/');
    let (first, rest) = into.split_once('/').unwrap_or((into, ""));
    let q = first.to_lowercase();
    let shares = node.cached_shares(peer);
    let share = shares
        .iter()
        .find(|s| {
            s.name.to_lowercase() == q || (q.len() >= 4 && s.share_id.to_string().starts_with(&q))
        })
        .ok_or_else(|| {
            let names: Vec<_> = shares
                .iter()
                .filter(|s| s.permissions.upload)
                .map(|s| s.name.as_str())
                .collect();
            if names.is_empty() {
                eprintln!("no shared folder there allowed uploads at the last connection");
            } else {
                eprintln!(
                    "no shared folder “{first}”; you could upload to: {}",
                    names.join(", ")
                );
            }
            localdrop_core::Error::NotFound
        })?;
    Ok(Destination::Share {
        share_id: share.share_id,
        path: rest.to_owned(),
    })
}

fn unix_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// A shared folder of this device by name or id prefix.
fn own_share(node: &Node, q: &str) -> localdrop_core::Result<localdrop_node::Share> {
    let ql = q.to_lowercase();
    node.shares()
        .into_iter()
        .map(|(s, _)| s)
        .find(|s| {
            s.name.to_lowercase() == ql || (ql.len() >= 4 && s.id.to_string().starts_with(&ql))
        })
        .ok_or_else(|| {
            eprintln!("no shared folder “{q}”");
            localdrop_core::Error::NotFound
        })
}

/// `<folder>/<set>` → the share, the kind and the set name.
fn find_set(
    node: &Node,
    spec: &str,
) -> localdrop_core::Result<(localdrop_core::ShareId, SetKind, String)> {
    let (share, set) = spec.split_once('/').ok_or_else(|| {
        eprintln!("write the set as <folder>/<set>, like `localdrop backups` prints it");
        localdrop_core::Error::NotFound
    })?;
    let share = own_share(node, share)?;
    node.backups(Some(share.id))
        .into_iter()
        .find(|b| b.name == set)
        .map(|b| (b.share_id, b.kind, b.name))
        .ok_or_else(|| {
            eprintln!("no set “{set}” in {}", share.name);
            localdrop_core::Error::NotFound
        })
}

fn backups_cmd(dir: &StateDir, cmd: BackupsCmd) -> localdrop_core::Result<()> {
    let (node, _) = open(dir)?;
    match cmd {
        BackupsCmd::List { share } => {
            let id = share
                .map(|q| own_share(&node, &q))
                .transpose()?
                .map(|s| s.id);
            let sets = node.backups(id);
            if sets.is_empty() {
                println!("no backups");
            }
            for b in sets {
                let kind = match b.kind {
                    SetKind::Backup => "backup",
                    SetKind::Trash => "trash ",
                };
                println!(
                    "{kind}  {}/{}  {} file(s), {}{}",
                    b.share_name,
                    b.name,
                    b.files,
                    size(b.bytes),
                    b.from
                        .map(|f| format!(" · replaced by {f}"))
                        .unwrap_or_default()
                );
            }
            Ok(())
        }
        BackupsCmd::Files { set } => {
            let (share, kind, name) = find_set(&node, &set)?;
            for (path, bytes) in node.backup_files(share, kind, name)? {
                println!("{:>10}  {path}", size(bytes));
            }
            Ok(())
        }
        BackupsCmd::Restore {
            set,
            paths,
            drop_set,
        } => {
            let (share, kind, name) = find_set(&node, &set)?;
            let only = (!paths.is_empty()).then_some(paths);
            let r = node.restore_backup(share, kind, name, only, !drop_set)?;
            println!(
                "restored {} file(s); the current versions went to the trash",
                r.files
            );
            for (path, e) in &r.errors {
                println!("  {path}: {e}");
            }
            if r.errors.is_empty() {
                Ok(())
            } else {
                Err(localdrop_core::Error::InvalidState)
            }
        }
        BackupsCmd::Delete { set } => {
            let (share, kind, name) = find_set(&node, &set)?;
            node.delete_backup(share, kind, name.clone())?;
            println!("deleted {name}");
            Ok(())
        }
        BackupsCmd::Clear { share } => {
            let id = share
                .map(|q| own_share(&node, &q))
                .transpose()?
                .map(|s| s.id);
            let n = node.clear_backups(id, SetKind::Backup)?;
            println!("deleted {n} backup set(s); current files are untouched");
            Ok(())
        }
        BackupsCmd::Keep { days, mb, share } => {
            let r = Retention {
                max_days: (days > 0).then_some(days),
                max_bytes: (mb > 0).then_some(mb * 1_000_000),
            };
            match share {
                Some(q) => {
                    let s = own_share(&node, &q)?;
                    node.set_backup_retention(Some(s.id), Some(r))?;
                }
                None => node.set_backup_retention(None, Some(r))?,
            }
            println!("ok");
            Ok(())
        }
    }
}

fn share_cmd(dir: &StateDir, cmd: ShareCmd) -> localdrop_core::Result<()> {
    let (node, _) = open(dir)?;
    match cmd {
        ShareCmd::Add {
            folder,
            name,
            upload,
            delete,
            no_download,
            only,
        } => {
            let delete = match delete.as_deref() {
                None => None,
                Some("trash") => Some(DeleteMode::Trash),
                Some("permanent") => Some(DeleteMode::Permanent),
                Some(other) => {
                    eprintln!("--delete is `trash` or `permanent`, not `{other}`");
                    return Err(localdrop_core::Error::InvalidState);
                }
            };
            let audience = if only.is_empty() {
                Audience::AllMembers
            } else {
                let known = node.devices()?;
                let mut ids = Vec::new();
                for q in &only {
                    let ql = q.to_lowercase();
                    let Some(d) = known.iter().find(|d| {
                        d.name.to_lowercase() == ql
                            || (ql.len() >= 4 && d.id.to_string().starts_with(&ql))
                    }) else {
                        eprintln!("“{q}” isn't a known device");
                        return Err(localdrop_core::Error::NotFound);
                    };
                    ids.push(d.id);
                }
                Audience::Devices(ids)
            };
            let name = name.unwrap_or_else(|| {
                std::fs::canonicalize(&folder)
                    .ok()
                    .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
                    .unwrap_or_else(|| "Shared".into())
            });
            let perms = PermissionOverrides {
                upload: upload.then_some(true),
                delete,
                download: no_download.then_some(false),
                ..Default::default()
            };
            let id = node.add_share(name.clone(), folder, audience, perms)?;
            println!("sharing “{name}” ({})", &id.to_string()[..8]);
            Ok(())
        }
        ShareCmd::List => {
            let names: std::collections::HashMap<_, _> = node
                .devices()?
                .into_iter()
                .map(|d| (d.id, d.name))
                .collect();
            let shares = node.shares();
            if shares.is_empty() {
                println!("no shared folders (`localdrop share add <folder>`)");
            }
            for (s, p) in shares {
                let who = match &s.audience {
                    Audience::AllMembers => "all members".to_owned(),
                    Audience::Devices(ids) => ids
                        .iter()
                        .map(|i| {
                            names
                                .get(i)
                                .cloned()
                                .unwrap_or_else(|| i.to_string()[..8].to_owned())
                        })
                        .collect::<Vec<_>>()
                        .join(", "),
                };
                println!(
                    "{}  {:<20} {}\n          for {who}; browse {}, download {}, upload {}, delete {:?}",
                    &s.id.to_string()[..8],
                    s.name,
                    s.root.display().to_string().trim_start_matches(r"\\?\"),
                    p.browse,
                    p.download,
                    p.upload,
                    p.delete
                );
            }
            Ok(())
        }
        ShareCmd::Remove { share } => {
            let q = share.to_lowercase();
            let Some((s, _)) = node.shares().into_iter().find(|(s, _)| {
                s.name.to_lowercase() == q || (q.len() >= 4 && s.id.to_string().starts_with(&q))
            }) else {
                eprintln!("no shared folder “{share}”");
                return Err(localdrop_core::Error::NotFound);
            };
            node.remove_share(s.id)?;
            println!("stopped sharing “{}”", s.name);
            Ok(())
        }
    }
}

fn parse_mode(s: &str) -> Option<ConflictMode> {
    Some(match s {
        "keep" => ConflictMode::KeepExisting,
        "backup" => ConflictMode::ReplaceWithBackup,
        "replace" => ConflictMode::ReplaceConflicting,
        "mirror" => ConflictMode::Mirror,
        _ => return None,
    })
}

/// Asks on the terminal which conflict mode to use; `None` cancels.
async fn ask_mode(
    allowed: &[ConflictMode],
    removes_total: u32,
    removes: &[String],
) -> Option<ConflictMode> {
    let label = |m: &ConflictMode| match m {
        ConflictMode::KeepExisting => "keep     upload only new files",
        ConflictMode::KeepBoth => "both     keep both (name (1).ext)",
        ConflictMode::ReplaceWithBackup => "backup   replace, keep the old versions as a backup",
        ConflictMode::ReplaceConflicting => {
            "replace  replace; old versions go the way the folder deletes"
        }
        ConflictMode::Mirror => {
            "mirror   replace the whole folder (also removes what isn't uploaded)"
        }
    };
    for m in allowed {
        println!("  {}", label(m));
    }
    if allowed.contains(&ConflictMode::Mirror) && removes_total > 0 {
        println!(
            "  (mirror would remove {removes_total} file(s), e.g. {})",
            removes.join(", ")
        );
    }
    print!("choose (or `cancel`): ");
    let _ = std::io::Write::flush(&mut std::io::stdout());
    let line = tokio::task::spawn_blocking(|| {
        let mut l = String::new();
        std::io::stdin().read_line(&mut l).map(|_| l)
    })
    .await
    .ok()
    .and_then(Result::ok)
    .unwrap_or_default();
    parse_mode(line.trim()).filter(|m| allowed.contains(m))
}

/// `share/rest/of/path` → the share (by name or id prefix) and the path inside it.
async fn remote_path(
    node: &Node,
    peer: DeviceId,
    path: &str,
) -> localdrop_core::Result<(localdrop_core::ShareId, String)> {
    let path = path.trim_matches('/');
    let (first, rest) = path.split_once('/').unwrap_or((path, ""));
    let q = first.to_lowercase();
    let shares = node.remote_shares(peer).await?;
    let share = shares
        .iter()
        .find(|s| {
            s.name.to_lowercase() == q || (q.len() >= 4 && s.share_id.to_string().starts_with(&q))
        })
        .ok_or_else(|| {
            eprintln!(
                "no shared folder “{first}” there; it has: {}",
                shares
                    .iter()
                    .map(|s| s.name.as_str())
                    .collect::<Vec<_>>()
                    .join(", ")
            );
            localdrop_core::Error::NotFound
        })?;
    Ok((share.share_id, rest.to_owned()))
}

/// Starts looking for `query` and waits up to `wait` seconds until it is online.
async fn wait_online(
    node: &Node,
    events: &mut tokio::sync::mpsc::UnboundedReceiver<NodeEvent>,
    query: &str,
    wait: u64,
) -> localdrop_core::Result<(DeviceId, String)> {
    let deadline = tokio::time::sleep(Duration::from_secs(wait));
    tokio::pin!(deadline);
    loop {
        if let Some(d) = find_online(node, query)? {
            return Ok(d);
        }
        tokio::select! {
            _ = &mut deadline => {
                node.stop().await?;
                return Err(localdrop_core::Error::Transport(format!(
                    "“{query}” didn't come online in {wait} s (see `localdrop peers`)"
                )));
            }
            Some(ev) = events.recv() => {
                if let NodeEvent::KeyMismatch { device, name } = &ev {
                    eprintln!("{name} ({device}) presented another key and was refused");
                }
            }
        }
    }
}

/// `1.4 GB`, `820 KB`, `12 B` (decimal units, like file managers).
fn size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut v = bytes as f64;
    let mut u = 0;
    while v >= 1000.0 && u + 1 < UNITS.len() {
        v /= 1000.0;
        u += 1;
    }
    if u == 0 {
        format!("{bytes} B")
    } else {
        format!("{v:.1} {}", UNITS[u])
    }
}

fn state_text(state: JobState) -> &'static str {
    match state {
        JobState::Waiting => "waiting for the device",
        JobState::AwaitingAccept => "waiting for the other device to accept",
        JobState::AwaitingConflictDecision => "waiting for a decision",
        JobState::LowSpace => "paused: the other device is low on space",
        JobState::InProgress => "sending",
        JobState::Paused => "paused",
        JobState::SourceChanged => "files changed",
        JobState::NoAnswer => "no answer",
        JobState::Completed => "done",
        JobState::CompletedWithErrors => "done, but some files failed",
        JobState::Rejected => "declined",
        JobState::Failed => "failed",
        JobState::Cancelled => "cancelled",
        JobState::Expired => "expired",
    }
}

/// An online device by id, id prefix (4+ characters) or name (case-insensitive).
fn find_online(node: &Node, query: &str) -> localdrop_core::Result<Option<(DeviceId, String)>> {
    let q = query.trim().to_lowercase();
    Ok(node
        .devices()?
        .into_iter()
        .filter(|d| d.presence == Presence::Online)
        .find(|d| d.name.to_lowercase() == q || (q.len() >= 4 && d.id.to_string().starts_with(&q)))
        .map(|d| (d.id, d.name)))
}

fn print_event(node: &Node, ev: &NodeEvent) {
    let t = chrono_like_now();
    match ev {
        NodeEvent::DiscoveryChanged { on: false, .. } => println!("{t} discovery off"),
        NodeEvent::DiscoveryChanged {
            on: true,
            active_networks: 0,
        } => println!(
            "{t} discovery on, but no trusted network is connected (`localdrop trust current`)"
        ),
        NodeEvent::DiscoveryChanged {
            on: true,
            active_networks: n,
        } => println!("{t} discovering on {n} trusted network(s)"),
        NodeEvent::UntrustedNetwork { key, label } => println!(
            "{t} connected to “{label}”, which isn't trusted; `localdrop trust {}` to search there",
            &key[..8]
        ),
        NodeEvent::PeerFound { device } => {
            let addrs: Vec<_> = node
                .peer_addrs(*device)
                .iter()
                .map(ToString::to_string)
                .collect();
            println!("{t} found {device} at {}", addrs.join(", "));
        }
        NodeEvent::PeerOnline { device, name, .. } => {
            println!("{t} {name} ({device}) is online")
        }
        NodeEvent::KeyMismatch { device, name } => {
            println!("{t} {name} ({device}) presented a different key and was refused")
        }
        NodeEvent::VersionMismatch {
            device,
            name,
            theirs,
            ours,
        } => {
            let which = if *theirs < *ours {
                format!("update LocalDrop on {name}")
            } else {
                "update LocalDrop here".to_owned()
            };
            println!("{t} {name} ({device}) speaks protocol {theirs}, this device {ours}: {which}")
        }
        NodeEvent::PeerOffline { device } => println!("{t} lost {device}"),
        NodeEvent::JobAdded { job } if job.direction == Direction::Incoming => println!(
            "{t} receiving “{}” from {}: {} file(s), {}",
            job.name,
            job.peer,
            job.files_total,
            size(job.bytes_total)
        ),
        NodeEvent::JobAdded { job } => println!("{t} queued “{}” for {}", job.name, job.peer),
        NodeEvent::JobStateChanged { id, state } => {
            println!("{t} job {}: {}", &id.to_string()[..8], state_text(*state))
        }
        NodeEvent::JobProgress { .. } => {}
        NodeEvent::SourceChanged {
            id,
            changed,
            missing,
            unchanged,
        } => {
            let id = &id.to_string()[..8];
            println!(
                "{t} job {id}: {} file(s) changed and {} missing since queued ({unchanged} unchanged)",
                changed.len(),
                missing.len()
            );
            println!("{t}   `localdrop changed {id}` to see them; answer current, skip or cancel");
        }
        NodeEvent::JobUpdated { .. } => {}
        other => println!("{t} {other:?}"),
    }
}

/// `HH:MM:SS` in UTC, without pulling in a date crate.
fn chrono_like_now() -> String {
    let s = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
        % 86_400;
    format!("{:02}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
}

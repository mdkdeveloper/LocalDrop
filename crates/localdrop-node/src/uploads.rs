//! Uploads into shares (M4b, `docs/shares.md#conflicts`): where the files of a job go
//! in the owner's share, what is already there, and how each file is placed for the
//! chosen conflict mode.

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use localdrop_core::{DeviceId, JobId};
use localdrop_engine::Existing;
use localdrop_fs::{ConflictPolicy, FsError, Permissions, Share, ShareConfig};
use localdrop_protocol::{Conflict, ConflictMode, DeleteMode, Destination, sanitize_file_name};

/// How many paths `Mirror` would remove are shown in its confirmation.
pub(crate) const REMOVES_SHOWN: usize = 20;

/// Where an upload goes in the owner's share.
#[derive(Debug, Clone)]
pub(crate) struct UploadTarget {
    pub share: Share,
    /// The folder the job lands in (inside the share).
    pub root: PathBuf,
    /// That folder relative to the share root, `/`-separated ("" = the root).
    pub base: String,
    /// The uploader's permissions at `root`.
    pub perms: Permissions,
    pub policy: ConflictPolicy,
    pub cfg: ShareConfig,
    pub peer: DeviceId,
}

/// The upload target of a job, `None` for the inbox. Fails if the sender may not
/// upload there.
pub(crate) fn upload_target(
    cfg: &ShareConfig,
    peer: &DeviceId,
    dest: &Destination,
) -> Result<Option<UploadTarget>, FsError> {
    let Destination::Share { share_id, path } = dest else {
        return Ok(None);
    };
    let share = cfg.visible(peer, share_id).ok_or(FsError::NotFound)?;
    let root = localdrop_fs::resolve(&share.root, path)?;
    let perms = cfg
        .for_path(peer, &root)
        .filter(|p| p.upload)
        .ok_or(FsError::Denied("no upload permission"))?;
    Ok(Some(UploadTarget {
        share: share.clone(),
        base: path
            .split('/')
            .filter(|c| !c.is_empty())
            .collect::<Vec<_>>()
            .join("/"),
        root,
        perms,
        policy: share.conflicts.unwrap_or(cfg.conflicts),
        cfg: cfg.clone(),
        peer: *peer,
    }))
}

/// Conflict modes the owner's permissions allow (`docs/shares.md#resolution-modes`).
pub(crate) fn allowed_modes(perms: &Permissions) -> Vec<ConflictMode> {
    let mut v = vec![ConflictMode::KeepExisting, ConflictMode::ReplaceWithBackup];
    if perms.delete != DeleteMode::Deny {
        v.extend([ConflictMode::ReplaceConflicting, ConflictMode::Mirror]);
    }
    v
}

/// The sanitized path of a manifest entry relative to the job's folder.
pub(crate) fn rel_of(manifest_path: &str) -> Option<String> {
    sanitize_file_name(manifest_path).map(|p| p.join("/"))
}

impl UploadTarget {
    /// The local path of a manifest entry, resolved safely inside the share (no links on
    /// the way) and with upload permission there (a nested share may forbid it).
    pub fn target(&self, manifest_path: &str) -> Result<PathBuf, FsError> {
        let rel = rel_of(manifest_path).ok_or(FsError::Denied("bad name"))?;
        let inner = if self.base.is_empty() {
            rel
        } else {
            format!("{}/{rel}", self.base)
        };
        let abs = localdrop_fs::resolve(&self.share.root, &inner)?;
        match self.cfg.for_path(&self.peer, &abs) {
            Some(p) if p.upload => Ok(abs),
            _ => Err(FsError::Denied("no upload permission")),
        }
    }

    /// How a conflicting file is placed in `mode` (the others never replace anything).
    pub fn existing(&self, mode: ConflictMode, abs: &Path, job: JobId, stamp: u64) -> Existing {
        let rel = abs.strip_prefix(&self.share.root).unwrap_or(abs);
        let internal = self.share.root.join(localdrop_fs::INTERNAL_DIR);
        match mode {
            ConflictMode::KeepExisting | ConflictMode::KeepBoth => Existing::KeepBoth,
            ConflictMode::ReplaceWithBackup => Existing::Replace {
                keep_old_at: Some(
                    internal
                        .join("backups")
                        .join(format!("{}_{job}", backup_stamp(stamp)))
                        .join(rel),
                ),
                trash_old: false,
            },
            ConflictMode::ReplaceConflicting | ConflictMode::Mirror => {
                let delete = self
                    .cfg
                    .for_path(&self.peer, abs)
                    .map_or(DeleteMode::Deny, |p| p.delete);
                match delete {
                    // Kept under the internal folder until it is in the trash.
                    DeleteMode::Trash => Existing::Replace {
                        keep_old_at: Some(
                            internal
                                .join("trash-pending")
                                .join(job.to_string())
                                .join(rel),
                        ),
                        trash_old: true,
                    },
                    _ => Existing::Replace {
                        keep_old_at: None,
                        trash_old: false,
                    },
                }
            }
        }
    }

    /// The delete mode that applies to a path (for `Mirror`).
    pub fn delete_mode(&self, abs: &Path) -> DeleteMode {
        self.cfg
            .for_path(&self.peer, abs)
            .map_or(DeleteMode::Deny, |p| p.delete)
    }
}

/// What is at an upload's target.
pub(crate) enum Found {
    New,
    /// Same size and modification time: not sent again.
    Identical,
    Conflict(Conflict),
}

pub(crate) fn compare(index: u32, abs: &Path, size: u64, mtime_unix_ms: i64) -> Found {
    let Ok(meta) = fs::symlink_metadata(abs) else {
        return Found::New;
    };
    let mtime = match meta.modified().map(|t| t.duration_since(UNIX_EPOCH)) {
        Ok(Ok(d)) => d.as_millis() as i64,
        Ok(Err(e)) => -(e.duration().as_millis() as i64),
        Err(_) => 0,
    };
    if meta.is_file() && meta.len() == size && mtime == mtime_unix_ms {
        return Found::Identical;
    }
    Found::Conflict(Conflict {
        index,
        existing_size: if meta.is_file() { meta.len() } else { 0 },
        existing_mtime_unix_ms: mtime,
    })
}

/// What `Mirror` removes: inside the folders the upload brings (its top-level folders,
/// relative to `root`), everything whose path is not in `keep`; a folder not in the
/// upload goes as a whole. Other things next to them in `root` are not touched, so
/// uploading `proj/` into a share's root replaces `proj/`, not the whole share. Links
/// are removed themselves; the internal folder and temp files are never touched.
pub(crate) fn mirror_extras(root: &Path, keep: &HashSet<String>) -> Vec<String> {
    let mut out = Vec::new();
    let mut stack = vec![(root.to_path_buf(), String::new())];
    while let Some((dir, rel)) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if localdrop_fs::path::is_hidden_name(&name) {
                continue;
            }
            let path = if rel.is_empty() {
                name
            } else {
                format!("{rel}/{name}")
            };
            let is_dir = fs::symlink_metadata(e.path()).is_ok_and(|m| m.is_dir());
            if !keep.contains(&path) {
                // At the top only what the upload brings is looked into.
                if !rel.is_empty() {
                    out.push(path);
                }
            } else if is_dir {
                stack.push((e.path(), path));
            }
        }
    }
    out.sort();
    out
}

/// `yyyy-mm-dd_hh-mm-ss` (UTC) for a Unix time, as backup sets are named.
pub(crate) fn backup_stamp(unix: u64) -> String {
    let days = (unix / 86_400) as i64;
    let secs = unix % 86_400;
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02}_{:02}-{:02}-{:02}",
        secs / 3600,
        secs / 60 % 60,
        secs % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamps() {
        assert_eq!(backup_stamp(0), "1970-01-01_00-00-00");
        assert_eq!(backup_stamp(951_782_400), "2000-02-29_00-00-00");
        assert_eq!(backup_stamp(1_796_065_445), "2026-11-30_19-04-05");
    }

    #[test]
    fn mirror_lists_what_the_upload_lacks() {
        let root = std::env::temp_dir().join(format!("ld-mirror-{}", JobId::random()));
        fs::create_dir_all(root.join("keep/sub")).unwrap();
        fs::create_dir_all(root.join("gone/deep")).unwrap();
        fs::create_dir_all(root.join(".localdrop/backups")).unwrap();
        fs::write(root.join("keep/a.txt"), b"a").unwrap();
        fs::write(root.join("keep/old.txt"), b"o").unwrap();
        fs::write(root.join("gone/deep/x"), b"x").unwrap();
        fs::write(root.join("top.txt"), b"t").unwrap();
        let keep: HashSet<String> = ["keep", "keep/a.txt", "keep/sub", "top.txt"]
            .into_iter()
            .map(String::from)
            .collect();
        // `gone` and `top.txt`'s neighbours at the top aren't part of the upload.
        assert_eq!(mirror_extras(&root, &keep), ["keep/old.txt"]);
        fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(test)]
mod node_tests {
    use std::fs;
    use std::sync::Arc;

    use localdrop_core::ShareId;
    use localdrop_fs::{Audience, PermissionOverrides};
    use localdrop_store::{JobState, SourceStorage};
    use tokio::sync::mpsc;

    use super::*;
    use crate::NodeEvent;
    use crate::connections::tests::next;
    use crate::manifest;
    use crate::network::Shared;
    use crate::transfers::LinkCmd;
    use crate::transfers::tests::{finished, pair};

    fn share(
        b: &Shared,
        root: &Path,
        p: PermissionOverrides,
        policy: Option<ConflictPolicy>,
    ) -> ShareId {
        fs::create_dir_all(root).unwrap();
        let id = ShareId::random();
        b.settings.lock().unwrap().shares.shares.push(Share {
            id,
            name: "Box".into(),
            root: fs::canonicalize(root).unwrap(),
            audience: Audience::AllMembers,
            permissions: p,
            conflicts: policy,
            backups: None,
        });
        id
    }

    fn upload(a: &Arc<Shared>, b: DeviceId, src: &Path, share_id: ShareId, path: &str) -> JobId {
        a.insert_outgoing(
            JobId::random(),
            b,
            manifest::scan(std::slice::from_ref(&src.to_path_buf())).unwrap(),
            Destination::Share {
                share_id,
                path: path.into(),
            },
            false,
            SourceStorage::Reference,
        )
        .unwrap()
    }

    const RW: PermissionOverrides = PermissionOverrides {
        browse: None,
        download: None,
        upload: Some(true),
        delete: Some(DeleteMode::Permanent),
    };

    /// `src/proj` with a.txt (differs from the target), b.txt (identical) and c.txt (new).
    fn project(root: &Path, target: &Path) {
        let src = root.join("src/proj");
        fs::create_dir_all(&src).unwrap();
        fs::write(src.join("a.txt"), b"new a").unwrap();
        fs::write(src.join("b.txt"), b"same b").unwrap();
        fs::write(src.join("c.txt"), b"new c").unwrap();
        fs::create_dir_all(target).unwrap();
        fs::write(target.join("a.txt"), b"old a").unwrap();
        // Same size as the new a.txt: an older mtime is what makes it differ. Without
        // it both writes can get the same mtime (coarse file system clocks on Linux
        // and macOS) and the old file passes as identical.
        let t = fs::metadata(src.join("a.txt")).unwrap().modified().unwrap();
        fs::File::options()
            .write(true)
            .open(target.join("a.txt"))
            .unwrap()
            .set_modified(t - std::time::Duration::from_secs(3600))
            .unwrap();
        fs::write(target.join("b.txt"), b"same b").unwrap();
        let t = fs::metadata(src.join("b.txt")).unwrap().modified().unwrap();
        fs::File::options()
            .write(true)
            .open(target.join("b.txt"))
            .unwrap()
            .set_modified(t)
            .unwrap();
        fs::write(target.join("extra.txt"), b"not in the upload").unwrap();
        // Next to the uploaded folder: never touched by Mirror.
        fs::write(target.parent().unwrap().join("neighbour.txt"), b"n").unwrap();
    }

    async fn asked(rx: &mut mpsc::UnboundedReceiver<NodeEvent>) -> (u32, Vec<ConflictMode>, u32) {
        let e = next(rx, |e| matches!(e, NodeEvent::ConflictAsked { .. })).await;
        let NodeEvent::ConflictAsked {
            conflicts,
            allowed_modes,
            removes_total,
            ..
        } = e
        else {
            unreachable!()
        };
        (conflicts, allowed_modes, removes_total)
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn upload_needs_permission_and_lands_in_the_share() {
        let (a, mut ea, b, _eb, root) = pair().await;
        let ro = share(&b, &root.join("ro"), PermissionOverrides::default(), None);
        fs::create_dir_all(root.join("src/docs")).unwrap();
        fs::write(root.join("src/docs/x.txt"), b"x").unwrap();
        let id = upload(&a, b.device_id, &root.join("src/docs"), ro, "");
        assert_eq!(finished(&mut ea, id).await, JobState::Rejected);

        let rw = share(&b, &root.join("rw"), RW, None);
        let id = upload(&a, b.device_id, &root.join("src/docs"), rw, "inbox/2024");
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        assert_eq!(
            fs::read(root.join("rw/inbox/2024/docs/x.txt")).unwrap(),
            b"x"
        );
        let id = upload(&a, b.device_id, &root.join("src/docs"), rw, "../escape");
        assert_eq!(finished(&mut ea, id).await, JobState::Rejected);
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn both_sides_are_asked_and_the_owners_backup_answer_wins() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        let box_id = share(&b, &root.join("box"), RW, None);
        project(&root, &root.join("box/proj"));
        let id = upload(&a, b.device_id, &root.join("src/proj"), box_id, "");

        let (n, allowed, removes) = asked(&mut eb).await;
        assert_eq!(n, 1, "b.txt is identical, c.txt is new");
        assert_eq!(allowed.len(), 4);
        assert_eq!(removes, 1, "extra.txt");
        assert_eq!(asked(&mut ea).await.0, 1, "the sender is asked too");

        b.link_cmd(
            &a.device_id,
            LinkCmd::Conflict(id, Some(ConflictMode::ReplaceWithBackup)),
        );
        next(
            &mut ea,
            |e| matches!(e, NodeEvent::DecisionMade { id: j } if *j == id),
        )
        .await;
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        let target = root.join("box/proj");
        assert_eq!(fs::read(target.join("a.txt")).unwrap(), b"new a");
        assert_eq!(fs::read(target.join("c.txt")).unwrap(), b"new c");
        assert!(target.join("extra.txt").exists(), "only Mirror removes");
        let backups = root.join("box/.localdrop/backups");
        let set = fs::read_dir(&backups)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        assert!(
            set.file_name()
                .unwrap()
                .to_string_lossy()
                .ends_with(&id.to_string())
        );
        assert_eq!(fs::read(set.join("proj/a.txt")).unwrap(), b"old a");
        let st = b.store.receiver_state(&id).unwrap().unwrap();
        assert!(st.kept.contains(&2), "b.txt (index 2) wasn't sent");
        // The set is recorded: when and from which device.
        let sets =
            localdrop_fs::backups::list_sets(&root.join("box"), localdrop_fs::SetKind::Backup);
        assert_eq!(sets.len(), 1);
        assert_eq!(sets[0].meta.from.as_deref(), Some("Laptop"));
        assert_eq!(sets[0].meta.job_id, Some(id.to_string()));
        assert_eq!((sets[0].files, sets[0].bytes), (1, 5));
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn the_sender_keeps_existing_files_and_a_later_answer_is_ignored() {
        let (a, mut ea, b, mut eb, root) = pair().await;
        let box_id = share(&b, &root.join("box"), RW, None);
        project(&root, &root.join("box/proj"));
        let id = upload(&a, b.device_id, &root.join("src/proj"), box_id, "");
        asked(&mut ea).await;
        asked(&mut eb).await;
        a.link_cmd(
            &b.device_id,
            LinkCmd::Conflict(id, Some(ConflictMode::KeepExisting)),
        );
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        // Too late: the job isn't waiting any more.
        b.link_cmd(
            &a.device_id,
            LinkCmd::Conflict(id, Some(ConflictMode::Mirror)),
        );
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        let target = root.join("box/proj");
        assert_eq!(fs::read(target.join("a.txt")).unwrap(), b"old a");
        assert_eq!(fs::read(target.join("c.txt")).unwrap(), b"new c");
        assert!(target.join("extra.txt").exists());
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn auto_mirror_replaces_and_removes_without_asking() {
        let (a, mut ea, b, _eb, root) = pair().await;
        let box_id = share(
            &b,
            &root.join("box"),
            RW,
            Some(ConflictPolicy::Auto(ConflictMode::Mirror)),
        );
        project(&root, &root.join("box/proj"));
        fs::create_dir_all(root.join("box/proj/olddir")).unwrap();
        fs::write(root.join("box/proj/olddir/f"), b"f").unwrap();
        let id = upload(&a, b.device_id, &root.join("src/proj"), box_id, "");
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        let target = root.join("box/proj");
        assert_eq!(fs::read(target.join("a.txt")).unwrap(), b"new a");
        assert!(!target.join("extra.txt").exists());
        assert!(!target.join("olddir").exists());
        assert!(root.join("box").join("proj").join("b.txt").exists());
        assert!(root.join("box/neighbour.txt").exists());
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }
}

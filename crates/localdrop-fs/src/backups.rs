//! Backups and the app trash (`docs/shares.md#backups`), both inside a share's hidden
//! `.localdrop/` folder:
//!
//! ```text
//! .localdrop/backups/<yyyy-mm-dd_hh-mm-ss>_<job id>/<path in the share>   old versions
//! .localdrop/trash/<yyyy-mm-dd_hh-mm-ss>_<id>/<path in the share>         app trash
//! .localdrop/trash-pending/<job id>/<path>                                 on its way to the trash
//! ```
//!
//! A set is one folder; `.set.json` in it says when and from which device. Peers never
//! see any of it (`.localdrop` is hidden from listings and can't be addressed).

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use localdrop_protocol::DeleteMode;
use serde::{Deserialize, Serialize};

use crate::INTERNAL_DIR;
use crate::path::FsError;

const META: &str = ".set.json";

/// Backups or the app trash.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SetKind {
    /// Old versions replaced by an upload (`ReplaceWithBackup`).
    Backup,
    /// Files deleted to the trash where the system has none (or it failed).
    Trash,
}

impl SetKind {
    fn dir(self) -> &'static str {
        match self {
            Self::Backup => "backups",
            Self::Trash => "trash",
        }
    }
}

/// What a set records about itself.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetMeta {
    /// When the files were put there (Unix seconds).
    pub created_unix: u64,
    /// The job that replaced or deleted them, hex.
    pub job_id: Option<String>,
    /// Name of the device that did it.
    pub from: Option<String>,
}

/// One backup set or trash entry, as the backup browser lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupSet {
    /// The set's folder name (its id within the share).
    pub name: String,
    /// Backup or trash.
    pub kind: SetKind,
    /// Its record (or the folder's time when there is none).
    pub meta: SetMeta,
    /// Files in it.
    pub files: u32,
    /// Their total size.
    pub bytes: u64,
}

/// Retention of backups (`BackupSettings`): `None` = no limit.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Retention {
    /// Sets older than this many days are removed.
    pub max_days: Option<u32>,
    /// The oldest sets are removed while all of them together are larger.
    pub max_bytes: Option<u64>,
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn sets_dir(share_root: &Path, kind: SetKind) -> PathBuf {
    share_root.join(INTERNAL_DIR).join(kind.dir())
}

/// A set's folder, refusing names that would leave the sets folder.
fn set_dir(share_root: &Path, kind: SetKind, name: &str) -> Result<PathBuf, FsError> {
    if name.is_empty() || name.contains(['/', '\\', ':']) || name == "." || name == ".." {
        return Err(FsError::Denied("bad set name"));
    }
    let dir = sets_dir(share_root, kind).join(name);
    if !fs::symlink_metadata(&dir)?.is_dir() {
        return Err(FsError::NotFound);
    }
    Ok(dir)
}

/// Files of a folder tree (no links followed), as `/`-separated paths with sizes.
fn walk(dir: &Path) -> Vec<(String, u64)> {
    let mut out = Vec::new();
    let mut stack = vec![(dir.to_path_buf(), String::new())];
    while let Some((d, rel)) = stack.pop() {
        let Ok(entries) = fs::read_dir(&d) else {
            continue;
        };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if rel.is_empty() && name == META {
                continue;
            }
            let path = if rel.is_empty() {
                name
            } else {
                format!("{rel}/{name}")
            };
            match fs::symlink_metadata(e.path()) {
                Ok(m) if m.is_dir() => stack.push((e.path(), path)),
                Ok(m) => out.push((path, m.len())),
                Err(_) => {}
            }
        }
    }
    out.sort();
    out
}

/// Writes a set's record (once; an existing record is kept).
pub fn write_meta(set: &Path, meta: &SetMeta) -> Result<(), FsError> {
    let file = set.join(META);
    if file.exists() || !set.is_dir() {
        return Ok(());
    }
    let json =
        serde_json::to_vec_pretty(meta).map_err(|e| FsError::Io(std::io::Error::other(e)))?;
    fs::write(file, json)?;
    Ok(())
}

/// The sets of one kind in a share, newest first.
pub fn list_sets(share_root: &Path, kind: SetKind) -> Vec<BackupSet> {
    let Ok(entries) = fs::read_dir(sets_dir(share_root, kind)) else {
        return Vec::new();
    };
    let mut out: Vec<BackupSet> = entries
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .map(|e| {
            let dir = e.path();
            let meta = fs::read(dir.join(META))
                .ok()
                .and_then(|b| serde_json::from_slice::<SetMeta>(&b).ok())
                .unwrap_or_else(|| SetMeta {
                    created_unix: e
                        .metadata()
                        .and_then(|m| m.modified())
                        .ok()
                        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                        .map_or(0, |d| d.as_secs()),
                    ..SetMeta::default()
                });
            let files = walk(&dir);
            BackupSet {
                name: e.file_name().to_string_lossy().into_owned(),
                kind,
                meta,
                files: files.len() as u32,
                bytes: files.iter().map(|(_, s)| s).sum(),
            }
        })
        .collect();
    out.sort_by(|a, b| {
        b.meta
            .created_unix
            .cmp(&a.meta.created_unix)
            .then(b.name.cmp(&a.name))
    });
    out
}

/// The files of a set (paths in the share) with their sizes.
pub fn set_files(
    share_root: &Path,
    kind: SetKind,
    name: &str,
) -> Result<Vec<(String, u64)>, FsError> {
    Ok(walk(&set_dir(share_root, kind, name)?))
}

/// What a restore did.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Restored {
    /// Files put back.
    pub files: u32,
    /// Files that could not be put back, with why.
    pub errors: Vec<(String, String)>,
}

/// Puts the files of a set (all, or `only` these paths) back where they were. The
/// current versions go to the trash first, so a restore can be undone too; files deleted
/// since come back as they were. With `keep_set` the set stays (files are copied back);
/// otherwise they are moved back and an emptied set is removed.
pub fn restore(
    share_root: &Path,
    kind: SetKind,
    name: &str,
    only: Option<&[String]>,
    keep_set: bool,
) -> Result<Restored, FsError> {
    let dir = set_dir(share_root, kind, name)?;
    let mut done = Restored::default();
    for (rel, _) in walk(&dir) {
        if only.is_some_and(|o| !o.contains(&rel)) {
            continue;
        }
        let r = (|| -> Result<(), FsError> {
            let target = crate::resolve(share_root, &rel)?;
            let from = dir.join(&rel);
            if fs::symlink_metadata(&target).is_ok() {
                delete_in_share(share_root, &target, DeleteMode::Trash)?;
            }
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent)?;
            }
            if keep_set {
                fs::copy(&from, &target)?;
            } else {
                fs::rename(&from, &target)?;
            }
            Ok(())
        })();
        match r {
            Ok(()) => done.files += 1,
            Err(e) => done.errors.push((rel, e.to_string())),
        }
    }
    if !keep_set && walk(&dir).is_empty() {
        let _ = fs::remove_dir_all(&dir);
    }
    Ok(done)
}

/// Deletes a set for good (not to the trash).
pub fn delete_set(share_root: &Path, kind: SetKind, name: &str) -> Result<(), FsError> {
    fs::remove_dir_all(set_dir(share_root, kind, name)?)?;
    Ok(())
}

/// Removes the oldest backup sets beyond the retention limits. Returns how many went.
pub fn apply_retention(share_root: &Path, r: Retention) -> u32 {
    if r.max_days.is_none() && r.max_bytes.is_none() {
        return 0;
    }
    let now = now_unix();
    let mut sets = list_sets(share_root, SetKind::Backup); // newest first
    let mut removed = 0;
    if let Some(days) = r.max_days {
        let oldest = now.saturating_sub(u64::from(days) * 86_400);
        sets.retain(|s| {
            let old = s.meta.created_unix < oldest;
            if old && delete_set(share_root, SetKind::Backup, &s.name).is_ok() {
                removed += 1;
            }
            !old
        });
    }
    if let Some(max) = r.max_bytes {
        let mut total: u64 = sets.iter().map(|s| s.bytes).sum();
        while total > max {
            let Some(s) = sets.pop() else { break };
            if delete_set(share_root, SetKind::Backup, &s.name).is_ok() {
                removed += 1;
            }
            total -= s.bytes;
        }
    }
    removed
}

/// Deletes inside a share: to the system trash where there is one, otherwise (or if it
/// fails, e.g. on a drive without a recycle bin) to the share's app trash; or for good.
pub fn delete_in_share(share_root: &Path, path: &Path, mode: DeleteMode) -> Result<(), FsError> {
    if mode != DeleteMode::Trash {
        return crate::ops::delete(path, mode);
    }
    // Tests never touch the user's real trash.
    let system = cfg!(not(any(test, target_os = "android", target_os = "ios")))
        && crate::ops::delete(path, DeleteMode::Trash).is_ok();
    if system {
        return Ok(());
    }
    to_app_trash(share_root, path)
}

/// Moves a file or folder of the share into a new app-trash set, keeping its path.
/// Files on their way to the trash (`trash-pending/<job>/…`) keep the path they had.
pub fn to_app_trash(share_root: &Path, path: &Path) -> Result<(), FsError> {
    let internal = share_root.join(INTERNAL_DIR);
    let rel: PathBuf = match path.strip_prefix(internal.join("trash-pending")) {
        // Drop the job folder.
        Ok(p) => p.components().skip(1).collect(),
        Err(_) => path
            .strip_prefix(share_root)
            .map_err(|_| FsError::Denied("outside the share"))?
            .to_path_buf(),
    };
    let set = sets_dir(share_root, SetKind::Trash).join(format!(
        "{}_{:08x}",
        stamp(now_unix()),
        rand_u32()
    ));
    let to = set.join(&rel);
    if let Some(parent) = to.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::rename(path, &to)?;
    write_meta(
        &set,
        &SetMeta {
            created_unix: now_unix(),
            ..SetMeta::default()
        },
    )
}

fn rand_u32() -> u32 {
    // Distinct enough for two deletes in the same second; no crypto needed.
    let n = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    n ^ std::process::id().rotate_left(16)
}

/// `yyyy-mm-dd_hh-mm-ss` (UTC) for a Unix time, as sets are named.
pub fn stamp(unix: u64) -> String {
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
    use crate::path::tests::tempdir;

    fn backup(root: &Path, name: &str, created: u64, files: &[(&str, &[u8])]) {
        let set = sets_dir(root, SetKind::Backup).join(name);
        for (rel, data) in files {
            let p = set.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, data).unwrap();
        }
        write_meta(
            &set,
            &SetMeta {
                created_unix: created,
                job_id: None,
                from: Some("Laptop".into()),
            },
        )
        .unwrap();
    }

    #[test]
    fn list_restore_keep_and_move() {
        let root = tempdir();
        fs::create_dir_all(root.join("docs")).unwrap();
        fs::write(root.join("docs/a.txt"), b"current a").unwrap();
        backup(
            &root,
            "s1",
            100,
            &[("docs/a.txt", b"old a"), ("docs/gone.txt", b"was deleted")],
        );
        backup(&root, "s2", 200, &[("x.bin", b"xx")]);

        let sets = list_sets(&root, SetKind::Backup);
        assert_eq!(
            sets.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(),
            ["s2", "s1"]
        );
        assert_eq!((sets[1].files, sets[1].bytes), (2, 16));
        assert_eq!(sets[1].meta.from.as_deref(), Some("Laptop"));
        assert_eq!(
            set_files(&root, SetKind::Backup, "s1").unwrap(),
            [
                ("docs/a.txt".to_string(), 5),
                ("docs/gone.txt".to_string(), 11)
            ]
        );
        assert!(set_files(&root, SetKind::Backup, "../..").is_err());

        // Keep the set: copies back; the current version went to a trash.
        let r = restore(
            &root,
            SetKind::Backup,
            "s1",
            Some(&["docs/a.txt".into()]),
            true,
        )
        .unwrap();
        assert_eq!((r.files, r.errors.len()), (1, 0));
        assert_eq!(fs::read(root.join("docs/a.txt")).unwrap(), b"old a");
        assert!(root.join(".localdrop/backups/s1/docs/a.txt").exists());

        // Move back: the set disappears once empty; deleted files come back.
        let r = restore(&root, SetKind::Backup, "s1", None, false).unwrap();
        assert_eq!(r.files, 2);
        assert_eq!(
            fs::read(root.join("docs/gone.txt")).unwrap(),
            b"was deleted"
        );
        assert_eq!(list_sets(&root, SetKind::Backup).len(), 1);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn retention_drops_old_and_oversized_sets() {
        let root = tempdir();
        let now = now_unix();
        backup(&root, "ancient", now - 40 * 86_400, &[("a", b"1")]);
        backup(&root, "older", now - 2 * 86_400, &[("b", &[0; 100])]);
        backup(&root, "newer", now - 86_400, &[("c", &[0; 100])]);
        assert_eq!(apply_retention(&root, Retention::default()), 0);
        assert_eq!(
            apply_retention(
                &root,
                Retention {
                    max_days: Some(30),
                    max_bytes: Some(150)
                }
            ),
            2
        );
        let left: Vec<_> = list_sets(&root, SetKind::Backup)
            .into_iter()
            .map(|s| s.name)
            .collect();
        assert_eq!(left, ["newer"]);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn app_trash_keeps_the_path() {
        let root = tempdir();
        fs::create_dir_all(root.join("a/b")).unwrap();
        fs::write(root.join("a/b/f.txt"), b"f").unwrap();
        to_app_trash(&root, &root.join("a/b/f.txt")).unwrap();
        let pending = root.join(".localdrop/trash-pending/job1/a/old.txt");
        fs::create_dir_all(pending.parent().unwrap()).unwrap();
        fs::write(&pending, b"o").unwrap();
        to_app_trash(&root, &pending).unwrap();
        let sets = list_sets(&root, SetKind::Trash);
        assert_eq!(sets.len(), 2);
        let mut all: Vec<String> = sets
            .iter()
            .flat_map(|s| set_files(&root, SetKind::Trash, &s.name).unwrap())
            .map(|(p, _)| p)
            .collect();
        all.sort();
        assert_eq!(all, ["a/b/f.txt", "a/old.txt"]);
        assert!(!root.join("a/b/f.txt").exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn stamps() {
        assert_eq!(stamp(0), "1970-01-01_00-00-00");
        assert_eq!(stamp(951_782_400), "2000-02-29_00-00-00");
    }
}

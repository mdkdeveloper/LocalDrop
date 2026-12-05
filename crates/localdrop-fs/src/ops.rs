//! File operations behind remote requests (`docs/protocol.md#remote-requests-shares`).
//! Paths given here are already resolved with [`resolve`](crate::resolve) and the
//! permission was checked by the caller.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, UNIX_EPOCH};

use localdrop_core::ShareId;
use localdrop_protocol::{Cursor, DIR_PAGE_LEN, DeleteMode, DirEntry, EntryKind, SearchHit};

use crate::path::{FsError, is_hidden_name};

/// Hits per search page.
pub const SEARCH_PAGE: usize = 200;
/// Time one search request may take on the owner.
pub const SEARCH_BUDGET: Duration = Duration::from_secs(3);

fn entry(name: String, meta: &fs::Metadata) -> DirEntry {
    let kind = if meta.file_type().is_symlink() {
        EntryKind::Symlink
    } else if meta.is_dir() {
        EntryKind::Dir
    } else {
        EntryKind::File
    };
    DirEntry {
        name,
        kind,
        size: if kind == EntryKind::File {
            meta.len()
        } else {
            0
        },
        mtime_unix_ms: match meta.modified().map(|t| t.duration_since(UNIX_EPOCH)) {
            Ok(Ok(d)) => d.as_millis() as i64,
            Ok(Err(e)) => -(e.duration().as_millis() as i64),
            Err(_) => 0,
        },
    }
}

/// Entries of a folder, without following links and without the internal folder and
/// temp files; folders first, then by name (case-insensitive).
fn read_sorted(dir: &Path) -> Result<Vec<DirEntry>, FsError> {
    if !fs::symlink_metadata(dir)?.is_dir() {
        return Err(FsError::NotFound);
    }
    let mut out = Vec::new();
    for e in fs::read_dir(dir)? {
        let e = e?;
        let name = e.file_name().to_string_lossy().into_owned();
        if is_hidden_name(&name) {
            continue;
        }
        if let Ok(meta) = fs::symlink_metadata(e.path()) {
            out.push(entry(name, &meta));
        }
    }
    out.sort_by(|a, b| {
        (a.kind != EntryKind::Dir)
            .cmp(&(b.kind != EntryKind::Dir))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.name.cmp(&b.name))
    });
    Ok(out)
}

fn offset(cursor: Option<&[u8]>) -> u64 {
    cursor
        .and_then(|c| c.try_into().ok())
        .map_or(0, u64::from_be_bytes)
}

/// One page of a folder; the cursor is the position of the next entry.
pub fn list_dir(
    dir: &Path,
    cursor: Option<&[u8]>,
) -> Result<(Vec<DirEntry>, Option<Cursor>), FsError> {
    let all = read_sorted(dir)?;
    let from = (offset(cursor) as usize).min(all.len());
    let to = (from + DIR_PAGE_LEN).min(all.len());
    let next = (to < all.len()).then(|| (to as u64).to_be_bytes().to_vec());
    Ok((all[from..to].to_vec(), next))
}

/// Metadata of one path, `None` if it doesn't exist.
pub fn stat(path: &Path) -> Result<Option<DirEntry>, FsError> {
    match fs::symlink_metadata(path) {
        Ok(m) => {
            let name = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            Ok(Some(entry(name, &m)))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(FsError::Io(e)),
    }
}

/// Case-insensitive name search in the given share roots (files and folders, links
/// are listed but never entered). The cursor counts the hits already returned. Stops
/// after [`SEARCH_PAGE`] hits or [`SEARCH_BUDGET`]; then `next_cursor` continues.
pub fn search(
    roots: &[(ShareId, PathBuf)],
    query: &str,
    cursor: Option<&[u8]>,
) -> (Vec<SearchHit>, Option<Cursor>) {
    let started = Instant::now();
    let q = query.trim().to_lowercase();
    let skip = offset(cursor);
    let mut seen = 0u64;
    let mut hits = Vec::new();
    if q.is_empty() {
        return (hits, None);
    }
    for (share, root) in roots {
        let mut stack = vec![(root.clone(), String::new())];
        while let Some((dir, rel)) = stack.pop() {
            if started.elapsed() > SEARCH_BUDGET || hits.len() >= SEARCH_PAGE {
                let next = (skip + hits.len() as u64).to_be_bytes().to_vec();
                return (hits, Some(next));
            }
            let Ok(entries) = read_sorted(&dir) else {
                continue;
            };
            let mut subdirs = Vec::new();
            for e in entries {
                let path = if rel.is_empty() {
                    e.name.clone()
                } else {
                    format!("{rel}/{}", e.name)
                };
                if e.kind == EntryKind::Dir {
                    subdirs.push((dir.join(&e.name), path.clone()));
                }
                if e.name.to_lowercase().contains(&q) {
                    seen += 1;
                    if seen > skip && hits.len() < SEARCH_PAGE {
                        hits.push(SearchHit {
                            share_id: *share,
                            path,
                            kind: e.kind,
                            size: e.size,
                            mtime_unix_ms: e.mtime_unix_ms,
                        });
                    }
                }
            }
            // Depth-first in name order: push in reverse so the first is popped first.
            stack.extend(subdirs.into_iter().rev());
        }
    }
    (hits, None)
}

/// Deletes a file or folder: to the trash (Recycle Bin, Trash, freedesktop trash), or
/// for good. Links are removed themselves, never what they point to.
pub fn delete(path: &Path, mode: DeleteMode) -> Result<(), FsError> {
    let meta = fs::symlink_metadata(path)?;
    match mode {
        DeleteMode::Deny => Err(FsError::Denied("deleting is off for this folder")),
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        DeleteMode::Trash => trash::delete(path).map_err(|e| FsError::Io(std::io::Error::other(e))),
        #[cfg(any(target_os = "android", target_os = "ios"))]
        DeleteMode::Trash => Err(FsError::Io(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "no system trash on this platform",
        ))),
        DeleteMode::Permanent => {
            if meta.is_dir() && !meta.file_type().is_symlink() {
                fs::remove_dir_all(path)?;
            } else {
                fs::remove_file(path).or_else(|e| {
                    // A directory symlink or junction on Windows is removed as a folder.
                    if meta.is_dir() || meta.file_type().is_symlink() {
                        fs::remove_dir(path)
                    } else {
                        Err(e)
                    }
                })?;
            }
            Ok(())
        }
    }
}

/// Creates a folder (and missing parents inside the share).
pub fn make_dir(path: &Path) -> Result<(), FsError> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_dir() => Ok(()),
        Ok(_) => Err(FsError::Denied("a file has that name")),
        Err(_) => Ok(fs::create_dir_all(path)?),
    }
}

/// Renames `from` to `to` (both already resolved in the same folder). Never replaces
/// anything: a name taken by another file or folder is refused; changing only the case
/// of a name is fine on case-insensitive volumes.
pub fn rename(from: &Path, to: &Path) -> Result<(), FsError> {
    fs::symlink_metadata(from)?;
    if fs::symlink_metadata(to).is_ok() {
        let same = matches!(
            (fs::canonicalize(from), fs::canonicalize(to)),
            (Ok(a), Ok(b)) if a == b
        );
        if !same {
            return Err(FsError::Denied("a file or folder has that name"));
        }
    }
    Ok(fs::rename(from, to)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::path::tests::tempdir;

    #[test]
    fn rename_never_replaces() {
        let root = tempdir();
        fs::write(root.join("a.txt"), b"a").unwrap();
        fs::write(root.join("b.txt"), b"b").unwrap();
        assert!(matches!(
            rename(&root.join("a.txt"), &root.join("b.txt")),
            Err(FsError::Denied(_))
        ));
        assert_eq!(fs::read(root.join("b.txt")).unwrap(), b"b");
        rename(&root.join("a.txt"), &root.join("c.txt")).unwrap();
        assert_eq!(fs::read(root.join("c.txt")).unwrap(), b"a");
        // Only the case changes.
        rename(&root.join("c.txt"), &root.join("C.txt")).unwrap();
        let names: Vec<_> = fs::read_dir(&root)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        assert!(names.contains(&"C.txt".to_owned()), "{names:?}");
        assert!(matches!(
            rename(&root.join("missing"), &root.join("x")),
            Err(FsError::NotFound)
        ));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn listing_hides_internal_files_and_pages() {
        let root = tempdir();
        fs::create_dir_all(root.join("Zeta")).unwrap();
        fs::create_dir_all(root.join("alpha")).unwrap();
        fs::create_dir_all(root.join(".localdrop/backups")).unwrap();
        fs::write(root.join("b.txt"), b"12345").unwrap();
        fs::write(root.join("A.txt"), b"1").unwrap();
        fs::write(root.join(".b.txt.ldpart"), b"part").unwrap();
        let (page, next) = list_dir(&root, None).unwrap();
        let names: Vec<_> = page.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["alpha", "Zeta", "A.txt", "b.txt"]);
        assert_eq!(page[3].size, 5);
        assert!(next.is_none());
        assert!(matches!(
            list_dir(&root.join("b.txt"), None),
            Err(FsError::NotFound)
        ));

        for i in 0..(DIR_PAGE_LEN + 5) {
            fs::write(root.join(format!("f{i:05}")), b"").unwrap();
        }
        let (first, next) = list_dir(&root, None).unwrap();
        assert_eq!(first.len(), DIR_PAGE_LEN);
        let (second, last) = list_dir(&root, next.as_deref()).unwrap();
        assert_eq!(second.len(), 9);
        assert!(last.is_none());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn search_finds_names_deep_and_pages() {
        let root = tempdir();
        fs::create_dir_all(root.join("Trips/Italy 2024")).unwrap();
        fs::write(root.join("Trips/Italy 2024/italy-01.jpg"), b"x").unwrap();
        fs::write(root.join("Trips/notes.txt"), b"x").unwrap();
        fs::write(root.join(".localdrop.ldpart"), b"x").unwrap();
        let id = ShareId([1; 16]);
        let (hits, next) = search(&[(id, root.clone())], "ITALY", None);
        let paths: Vec<_> = hits.iter().map(|h| h.path.as_str()).collect();
        assert_eq!(paths, ["Trips/Italy 2024", "Trips/Italy 2024/italy-01.jpg"]);
        assert!(next.is_none());
        let (rest, _) = search(&[(id, root.clone())], "italy", Some(&1u64.to_be_bytes()));
        assert_eq!(rest.len(), 1);
        assert!(search(&[(id, root.clone())], "  ", None).0.is_empty());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn delete_and_make_dir() {
        let root = tempdir();
        make_dir(&root.join("new/sub")).unwrap();
        make_dir(&root.join("new/sub")).unwrap();
        fs::write(root.join("new/sub/f"), b"x").unwrap();
        assert!(make_dir(&root.join("new/sub/f")).is_err());
        assert!(matches!(
            delete(&root.join("new"), DeleteMode::Deny),
            Err(FsError::Denied(_))
        ));
        delete(&root.join("new"), DeleteMode::Permanent).unwrap();
        assert!(!root.join("new").exists());
        assert!(matches!(
            delete(&root.join("new"), DeleteMode::Permanent),
            Err(FsError::NotFound)
        ));
        assert_eq!(stat(&root.join("nothing")).unwrap(), None);
        fs::remove_dir_all(root).unwrap();
    }
}

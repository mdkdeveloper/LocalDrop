//! Safe resolution of peer-supplied paths (`docs/shares.md#path-safety`).

use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use localdrop_protocol::{MAX_COMPONENT_LEN, MAX_PATH_LEN, is_reserved_name};

use crate::{INTERNAL_DIR, TEMP_EXT};

/// Why an operation on a share could not be done.
#[derive(Debug)]
pub enum FsError {
    /// The path does not exist.
    NotFound,
    /// The path is not allowed (outside the share, a link, hidden, malformed) or the
    /// permission is missing. The peer only learns "denied".
    Denied(&'static str),
    /// The file system said no.
    Io(std::io::Error),
}

impl std::fmt::Display for FsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotFound => write!(f, "not found"),
            Self::Denied(why) => write!(f, "not allowed: {why}"),
            Self::Io(e) => write!(f, "{e}"),
        }
    }
}

impl std::error::Error for FsError {}

impl From<std::io::Error> for FsError {
    fn from(e: std::io::Error) -> Self {
        match e.kind() {
            ErrorKind::NotFound => Self::NotFound,
            _ => Self::Io(e),
        }
    }
}

/// Whether a file name is hidden from peers: the internal folder and temp files.
pub fn is_hidden_name(name: &str) -> bool {
    name.eq_ignore_ascii_case(INTERNAL_DIR) || name.to_ascii_lowercase().ends_with(TEMP_EXT)
}

/// Checks one component of a peer-supplied path. Unlike
/// [`sanitize_file_name`](localdrop_protocol::sanitize_file_name) (which repairs names
/// of incoming files), a request with a bad component is refused: it names something
/// that can't be in a share.
fn check_component(c: &str) -> Result<(), FsError> {
    let bad = |why| Err(FsError::Denied(why));
    if c == "." || c == ".." {
        return bad("relative component");
    }
    if c.len() > MAX_COMPONENT_LEN {
        return bad("name too long");
    }
    if c.chars()
        .any(|ch| ch.is_control() || matches!(ch, '\\' | ':' | '<' | '>' | '"' | '|' | '?' | '*'))
    {
        // `:` would also reach NTFS alternate data streams.
        return bad("invalid character");
    }
    if c.ends_with('.') || c.ends_with(' ') {
        // Windows drops these, so `a.` would mean `a`.
        return bad("trailing dot or space");
    }
    if is_reserved_name(c) {
        return bad("reserved name");
    }
    if is_hidden_name(c) {
        return bad("internal file");
    }
    Ok(())
}

/// Joins a relative, `/`-separated `rel` to `root` and proves the result stays inside:
///
/// - every component is checked ([`check_component`]); empty components are ignored, so
///   `""` and `"/"` mean the root itself;
/// - every existing component is looked at without following links: a symlink or a
///   junction anywhere on the way is refused (listings show symlinks, requests never go
///   through them);
/// - the deepest existing part is canonicalized and must still be under the canonical
///   root (defence in depth, e.g. against a mount point swapped in), and its real names
///   must not be hidden ones: on Windows a short 8.3 name (`LOCALD~1`) opens
///   `.localdrop` without spelling it.
///
/// The result may not exist yet (new folders, upload targets). `root` should be
/// canonical.
pub fn resolve(root: &Path, rel: &str) -> Result<PathBuf, FsError> {
    if rel.len() > MAX_PATH_LEN {
        return Err(FsError::Denied("path too long"));
    }
    let mut path = root.to_path_buf();
    let mut existing = root.to_path_buf();
    let mut exists = true;
    for c in rel.split('/').filter(|c| !c.is_empty()) {
        check_component(c)?;
        path.push(c);
        if !exists {
            continue;
        }
        match fs::symlink_metadata(&path) {
            Ok(m) if m.file_type().is_symlink() => return Err(FsError::Denied("link")),
            Ok(m) if is_reparse_point(&m) => return Err(FsError::Denied("link")),
            Ok(_) => existing.clone_from(&path),
            Err(e) if e.kind() == ErrorKind::NotFound => exists = false,
            Err(e) => return Err(FsError::Io(e)),
        }
    }
    let real_root = fs::canonicalize(root)?;
    let real = fs::canonicalize(&existing)?;
    let Ok(inside) = real.strip_prefix(&real_root) else {
        return Err(FsError::Denied("outside the share"));
    };
    if inside
        .components()
        .any(|c| is_hidden_name(&c.as_os_str().to_string_lossy()))
    {
        return Err(FsError::Denied("internal file"));
    }
    Ok(path)
}

/// Junctions and mount points on Windows; std reports only true symlinks as links.
#[cfg(windows)]
fn is_reparse_point(m: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    // Cloud placeholders (OneDrive "files on demand") are reparse points too, but files:
    // only folders that are reparse points can lead somewhere else.
    m.is_dir() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

#[cfg(not(windows))]
fn is_reparse_point(_m: &fs::Metadata) -> bool {
    false
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn tempdir() -> PathBuf {
        let d = std::env::temp_dir().join(format!("ld-fs-{}", localdrop_core::ShareId::random()));
        fs::create_dir_all(&d).unwrap();
        fs::canonicalize(d).unwrap()
    }

    fn denied(r: Result<PathBuf, FsError>) -> bool {
        matches!(r, Err(FsError::Denied(_)))
    }

    #[test]
    fn traversal_and_bad_names_are_refused() {
        let root = tempdir();
        fs::create_dir_all(root.join("a/b")).unwrap();
        fs::create_dir_all(root.join(".localdrop/backups")).unwrap();
        assert_eq!(resolve(&root, "").unwrap(), root);
        assert_eq!(resolve(&root, "/a//b/").unwrap(), root.join("a").join("b"));
        assert_eq!(
            resolve(&root, "a/new/deeper").unwrap(),
            root.join("a/new/deeper")
        );
        for bad in [
            "..",
            "a/../..",
            "a/./b",
            "a\\..\\..\\x",
            "C:/Windows",
            "a/file.txt:stream",
            ".localdrop",
            ".LocalDrop/backups",
            "a/.x.jpg.ldpart",
            "CON",
            "a/com1.txt",
            "lpt9",
            "a/name.",
            "a/name ",
            "a/\u{0}b",
        ] {
            assert!(denied(resolve(&root, bad)), "{bad:?} must be refused");
        }
        assert!(denied(resolve(&root, &"a/".repeat(600))));
        fs::remove_dir_all(root).unwrap();
    }

    /// The 8.3 short name of `path`'s last component, if the volume makes them.
    #[cfg(windows)]
    fn short_name(path: &Path) -> Option<String> {
        let plain = path.display().to_string();
        let plain = plain.strip_prefix(r"\\?\").unwrap_or(&plain);
        // cmd has its own quoting rules: pass the line as it is.
        use std::os::windows::process::CommandExt;
        let out = std::process::Command::new("cmd")
            .raw_arg(format!("/C for %I in (\"{plain}\") do @echo %~snxI"))
            .output()
            .ok()?;
        let name = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        let long = path.file_name()?.to_string_lossy().into_owned();
        (!name.is_empty() && !name.contains('"') && !name.eq_ignore_ascii_case(&long))
            .then_some(name)
    }

    #[cfg(windows)]
    #[test]
    fn short_names_dont_reach_internal_files() {
        let root = tempdir();
        fs::create_dir_all(root.join(".localdrop/backups")).unwrap();
        fs::write(root.join(".a-long-name.jpg.ldpart"), b"x").unwrap();
        let Some(internal) = short_name(&root.join(".localdrop")) else {
            eprintln!("this volume makes no 8.3 names; nothing to test");
            fs::remove_dir_all(root).unwrap();
            return;
        };
        let temp = short_name(&root.join(".a-long-name.jpg.ldpart")).unwrap();
        for bad in [
            internal.clone(),
            format!("{internal}/backups"),
            format!("{internal}/backups/new"),
            format!("{internal}/new"),
            temp,
        ] {
            assert!(denied(resolve(&root, &bad)), "{bad:?} must be refused");
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn links_out_of_the_share_are_refused() {
        let root = tempdir();
        let outside = tempdir();
        fs::write(outside.join("secret.txt"), b"x").unwrap();
        fs::create_dir_all(root.join("in")).unwrap();
        let linked = {
            #[cfg(unix)]
            {
                std::os::unix::fs::symlink(&outside, root.join("in/link")).is_ok()
            }
            #[cfg(windows)]
            {
                // A junction needs no privileges (unlike a symlink).
                std::process::Command::new("cmd")
                    .args(["/C", "mklink", "/J"])
                    .arg(root.join("in").join("link"))
                    .arg(&outside)
                    .output()
                    .is_ok_and(|o| o.status.success())
            }
        };
        if linked {
            assert!(denied(resolve(&root, "in/link")));
            assert!(denied(resolve(&root, "in/link/secret.txt")));
            assert!(denied(resolve(&root, "in/link/new")));
        }
        assert!(resolve(&root, "in").is_ok());
        let _ = fs::remove_dir(root.join("in/link")); // the junction itself
        fs::remove_dir_all(root).unwrap();
        fs::remove_dir_all(outside).unwrap();
    }
}

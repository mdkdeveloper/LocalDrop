//! Shares (`docs/shares.md`): the whitelist of folders other group members may reach,
//! their permissions, safe resolution of peer-supplied paths, and the file operations
//! behind remote requests.
//!
//! - [`share`]: [`Share`] entries, app-wide defaults, inheritance and the rule that
//!   picks the entry that applies to a device and a path.
//! - [`path`]: turns `(share root, relative path)` into a local path that is provably
//!   inside the root: no `..`, no absolute paths, no symlinks or junctions, nothing in
//!   `.localdrop/`, no `.ldpart` temp files, no reserved Windows names.
//! - [`ops`]: listing, stat, name search, delete (to the trash or for good), new folders.
//!
//! Everything here is checked on the device that owns the files; a peer's view of its
//! permissions is a hint for its UI only.

pub mod backups;
pub mod ops;
pub mod path;
pub mod share;

pub use backups::{BackupSet, Restored, Retention, SetKind, SetMeta, delete_in_share};
pub use ops::{delete, list_dir, make_dir, rename, search, stat};
pub use path::{FsError, resolve};
pub use share::{Audience, ConflictPolicy, PermissionOverrides, Permissions, Share, ShareConfig};

/// Name of the hidden folder in every share root (backups, app trash).
pub const INTERNAL_DIR: &str = ".localdrop";
/// Extension of in-flight temp files (`docs/receiving.md`).
pub const TEMP_EXT: &str = ".ldpart";

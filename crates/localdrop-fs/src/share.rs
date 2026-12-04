//! Whitelist entries, permissions and inheritance (`docs/shares.md#permissions`).

use std::path::{Path, PathBuf};

use localdrop_core::{DeviceId, ShareId};
use localdrop_protocol::{ConflictMode, DeleteMode, EffectivePermissions};
use serde::{Deserialize, Serialize};

/// Who may see a share.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Audience {
    /// Every member of the group.
    AllMembers,
    /// Only these devices.
    Devices(Vec<DeviceId>),
}

impl Audience {
    fn includes(&self, device: &DeviceId) -> bool {
        match self {
            Self::AllMembers => true,
            Self::Devices(list) => list.contains(device),
        }
    }

    /// An explicit device list beats "all members".
    fn specificity(&self) -> u8 {
        match self {
            Self::AllMembers => 0,
            Self::Devices(_) => 1,
        }
    }
}

/// Permissions with a value for every field: the app-wide defaults, or a share's
/// effective permissions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Permissions {
    /// List folders and see metadata.
    pub browse: bool,
    /// Pull files (needs `browse`).
    pub download: bool,
    /// Push files and create folders.
    pub upload: bool,
    /// Delete requests and replacing conflict modes.
    pub delete: DeleteMode,
}

impl Default for Permissions {
    /// A newly added folder is read-only until the user opts in.
    fn default() -> Self {
        Self {
            browse: true,
            download: true,
            upload: false,
            delete: DeleteMode::Deny,
        }
    }
}

impl Permissions {
    /// What the peer may do: `download` only together with `browse`.
    pub fn effective(self) -> EffectivePermissions {
        EffectivePermissions {
            browse: self.browse,
            download: self.download && self.browse,
            upload: self.upload,
            delete: self.delete,
        }
    }

    /// The more permissive of two, field by field.
    fn max(self, o: Self) -> Self {
        Self {
            browse: self.browse || o.browse,
            download: self.download || o.download,
            upload: self.upload || o.upload,
            delete: if rank(o.delete) > rank(self.delete) {
                o.delete
            } else {
                self.delete
            },
        }
    }
}

fn rank(d: DeleteMode) -> u8 {
    match d {
        DeleteMode::Deny => 0,
        DeleteMode::Trash => 1,
        DeleteMode::Permanent => 2,
    }
}

/// A share's own settings; `None` = inherit the app-wide default.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PermissionOverrides {
    /// `browse`, or inherit.
    pub browse: Option<bool>,
    /// `download`, or inherit.
    pub download: Option<bool>,
    /// `upload`, or inherit.
    pub upload: Option<bool>,
    /// `delete`, or inherit.
    pub delete: Option<DeleteMode>,
}

impl PermissionOverrides {
    /// Fills the inherited fields from `defaults`.
    pub fn apply(self, defaults: Permissions) -> Permissions {
        Permissions {
            browse: self.browse.unwrap_or(defaults.browse),
            download: self.download.unwrap_or(defaults.download),
            upload: self.upload.unwrap_or(defaults.upload),
            delete: self.delete.unwrap_or(defaults.delete),
        }
    }
}

/// What happens when an upload meets existing files (`docs/shares.md#policy`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ConflictPolicy {
    /// Both sides are asked; the first answer wins.
    Ask,
    /// The owner applies this mode without asking.
    Auto(ConflictMode),
}

/// One whitelist entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Share {
    /// Random, stable id.
    pub id: ShareId,
    /// Name shown to peers, e.g. "Photos".
    pub name: String,
    /// The local folder (canonical).
    pub root: PathBuf,
    /// Who may see it.
    pub audience: Audience,
    /// Overrides of the app-wide permissions.
    pub permissions: PermissionOverrides,
    /// Conflict policy; `None` = the app-wide one.
    pub conflicts: Option<ConflictPolicy>,
    /// How long backups are kept; `None` = the app-wide setting.
    #[serde(default)]
    pub backups: Option<crate::Retention>,
}

/// All shares and the app-wide defaults they inherit from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShareConfig {
    /// App-wide permissions.
    pub defaults: Permissions,
    /// App-wide conflict policy.
    pub conflicts: ConflictPolicy,
    /// The whitelist.
    pub shares: Vec<Share>,
    /// App-wide backup retention (default: keep until cleared).
    #[serde(default)]
    pub backups: crate::Retention,
}

impl Default for ShareConfig {
    fn default() -> Self {
        Self {
            defaults: Permissions::default(),
            conflicts: ConflictPolicy::Ask,
            shares: Vec::new(),
            backups: crate::Retention::default(),
        }
    }
}

impl ShareConfig {
    /// A share's backup retention with the default filled in.
    pub fn retention_of(&self, share: &Share) -> crate::Retention {
        share.backups.unwrap_or(self.backups)
    }

    /// A share's permissions with the defaults filled in (what the owner's UI shows).
    pub fn permissions_of(&self, share: &Share) -> Permissions {
        share.permissions.apply(self.defaults)
    }

    /// The share `id` if `device` may see it.
    pub fn visible(&self, device: &DeviceId, id: &ShareId) -> Option<&Share> {
        self.shares
            .iter()
            .find(|s| &s.id == id && s.audience.includes(device))
    }

    /// The shares `device` may see, with its permissions at each share's root.
    pub fn visible_to(&self, device: &DeviceId) -> Vec<(&Share, EffectivePermissions)> {
        self.shares
            .iter()
            .filter(|s| s.audience.includes(device))
            .map(|s| {
                let p = self
                    .for_path(device, &s.root)
                    .unwrap_or_else(|| self.permissions_of(s));
                (s, p.effective())
            })
            .collect()
    }

    /// The permissions `device` has on `path` (`docs/shares.md#whitelist-entries`):
    /// among the shares that include the device and contain the path, the one with the
    /// deepest root applies; with several entries for that root, an explicit device list
    /// beats "all members", and between equals the more permissive wins.
    pub fn for_path(&self, device: &DeviceId, path: &Path) -> Option<Permissions> {
        let candidates: Vec<&Share> = self
            .shares
            .iter()
            .filter(|s| s.audience.includes(device) && path.starts_with(&s.root))
            .collect();
        let depth = candidates
            .iter()
            .map(|s| s.root.components().count())
            .max()?;
        let deepest: Vec<&Share> = candidates
            .into_iter()
            .filter(|s| s.root.components().count() == depth)
            .collect();
        let best = deepest.iter().map(|s| s.audience.specificity()).max()?;
        deepest
            .into_iter()
            .filter(|s| s.audience.specificity() == best)
            .map(|s| self.permissions_of(s))
            .reduce(Permissions::max)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn share(root: &str, audience: Audience, p: PermissionOverrides) -> Share {
        Share {
            id: ShareId::random(),
            name: root.into(),
            root: PathBuf::from(root),
            audience,
            permissions: p,
            conflicts: None,
            backups: None,
        }
    }

    #[test]
    fn inheritance_and_download_needs_browse() {
        let mut cfg = ShareConfig::default();
        cfg.shares.push(share(
            "/data",
            Audience::AllMembers,
            PermissionOverrides {
                browse: Some(false),
                ..Default::default()
            },
        ));
        let me = DeviceId([1; 16]);
        let p = cfg.for_path(&me, Path::new("/data/x")).unwrap();
        assert_eq!(
            p,
            Permissions {
                browse: false,
                ..Permissions::default()
            }
        );
        assert!(!p.effective().download, "download without browse");
        cfg.defaults.upload = true;
        assert!(cfg.for_path(&me, Path::new("/data")).unwrap().upload);
        assert!(cfg.for_path(&me, Path::new("/other")).is_none());
    }

    #[test]
    fn deepest_root_then_specific_audience_then_most_permissive() {
        let laptop = DeviceId([1; 16]);
        let phone = DeviceId([2; 16]);
        let rw = PermissionOverrides {
            upload: Some(true),
            delete: Some(DeleteMode::Trash),
            ..Default::default()
        };
        let mut cfg = ShareConfig::default();
        // "Photos" read-only for everyone, read-write for the laptop.
        cfg.shares
            .push(share("/photos", Audience::AllMembers, Default::default()));
        cfg.shares
            .push(share("/photos", Audience::Devices(vec![laptop]), rw));
        // A nested share that hides nothing but denies browsing to all.
        cfg.shares.push(share(
            "/photos/private",
            Audience::AllMembers,
            PermissionOverrides {
                browse: Some(false),
                ..Default::default()
            },
        ));

        let at = |d, p: &str| cfg.for_path(d, Path::new(p)).unwrap();
        assert!(at(&laptop, "/photos/2024").upload);
        assert!(!at(&phone, "/photos/2024").upload);
        assert!(
            !at(&laptop, "/photos/private/a.jpg").browse,
            "deepest root wins"
        );
        assert_eq!(cfg.visible_to(&phone).len(), 2);
        assert_eq!(cfg.visible_to(&laptop).len(), 3);
        let laptop_entry = &cfg.shares[1];
        assert!(cfg.visible(&phone, &laptop_entry.id).is_none());
        assert!(cfg.visible(&laptop, &laptop_entry.id).is_some());

        // Two entries with the same root and audience: the more permissive.
        cfg.shares.push(share(
            "/photos",
            Audience::Devices(vec![laptop]),
            PermissionOverrides {
                delete: Some(DeleteMode::Permanent),
                ..Default::default()
            },
        ));
        let p = cfg.for_path(&laptop, Path::new("/photos/a")).unwrap();
        assert_eq!(p.delete, DeleteMode::Permanent);
    }
}

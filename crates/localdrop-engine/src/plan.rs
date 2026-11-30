//! Unit planning (`docs/transfers.md#jobs-and-units`).

use std::collections::HashSet;

use localdrop_protocol::{
    BUNDLE_MAX_FILES, BUNDLE_TARGET, EntryKind, LARGE_FILE_THRESHOLD, ManifestEntry, SEGMENT_LEN,
    UnitKind,
};

/// Sizes the engine works with. [`Limits::default`] is protocol v1; tests use smaller
/// values so that several segments and bundles fit in a few kilobytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    /// Files of at least this size are a unit of their own.
    pub large_threshold: u64,
    /// Target size of a bundle.
    pub bundle_target: u64,
    /// Maximum files in a bundle.
    pub bundle_max_files: usize,
    /// Segment length (hash checkpoint).
    pub segment_len: u64,
    /// Size of one read or write on disk.
    pub chunk_len: usize,
    /// Chunks buffered between disk and network on each side.
    pub chunks_in_flight: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            large_threshold: LARGE_FILE_THRESHOLD,
            bundle_target: BUNDLE_TARGET,
            bundle_max_files: BUNDLE_MAX_FILES,
            segment_len: SEGMENT_LEN,
            chunk_len: 1024 * 1024,
            chunks_in_flight: if cfg!(any(target_os = "android", target_os = "ios")) {
                4
            } else {
                8
            },
        }
    }
}

/// What goes over one unit data stream.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unit {
    /// Unit number within the job.
    pub number: u32,
    /// Large file or bundle.
    pub kind: UnitKind,
    /// Manifest indices of the files, in manifest order.
    pub files: Vec<u32>,
    /// First segment to send (non-zero only for a large file that continues).
    pub first_segment: u64,
}

/// Splits the files of a manifest into units, numbered from `first_number`.
///
/// Folders need no unit (the receiver creates them from the manifest); indices in `skip`
/// are left out. Zero-byte files travel in bundles as entries without data.
pub fn plan_units(
    entries: &[ManifestEntry],
    skip: &HashSet<u32>,
    limits: &Limits,
    first_number: u32,
) -> Vec<Unit> {
    let mut units = Vec::new();
    let mut bundle: Vec<u32> = Vec::new();
    let mut bundle_bytes = 0u64;
    let mut number = first_number;
    let mut push = |units: &mut Vec<Unit>, kind, files| {
        units.push(Unit {
            number,
            kind,
            files,
            first_segment: 0,
        });
        number += 1;
    };
    for e in entries {
        if e.kind != EntryKind::File || skip.contains(&e.index) {
            continue;
        }
        if e.size >= limits.large_threshold {
            push(&mut units, UnitKind::Large, vec![e.index]);
            continue;
        }
        if !bundle.is_empty()
            && (bundle_bytes + e.size > limits.bundle_target
                || bundle.len() >= limits.bundle_max_files)
        {
            push(&mut units, UnitKind::Bundle, std::mem::take(&mut bundle));
            bundle_bytes = 0;
        }
        bundle.push(e.index);
        bundle_bytes += e.size;
    }
    if !bundle.is_empty() {
        push(&mut units, UnitKind::Bundle, bundle);
    }
    units
}

/// A unit that continues one partly received file at `first_segment`
/// (`JobAccept::resume`, `SegmentFailed`). It is always a large unit, whatever the
/// file's size, because `first_segment` applies to the unit's only entry.
pub fn resume_unit(index: u32, first_segment: u64, number: u32) -> Unit {
    Unit {
        number,
        kind: UnitKind::Large,
        files: vec![index],
        first_segment,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(index: u32, size: u64) -> ManifestEntry {
        ManifestEntry {
            index,
            path: format!("f{index}"),
            kind: EntryKind::File,
            size,
            mtime_unix_ms: 0,
            executable: false,
        }
    }

    fn limits() -> Limits {
        Limits {
            large_threshold: 100,
            bundle_target: 100,
            bundle_max_files: 3,
            ..Limits::default()
        }
    }

    #[test]
    fn large_files_alone_small_ones_bundled() {
        let mut entries = vec![
            file(0, 10),
            file(1, 150),
            file(2, 60),
            file(3, 50), // 60 + 50 > 100: new bundle
            file(4, 0),
            file(5, 0),
            file(6, 0), // fourth file: new bundle
        ];
        entries.insert(
            0,
            ManifestEntry {
                kind: EntryKind::Dir,
                ..file(7, 0)
            },
        );
        let units = plan_units(&entries, &HashSet::new(), &limits(), 0);
        let got: Vec<_> = units
            .iter()
            .map(|u| (u.number, u.kind, u.files.clone()))
            .collect();
        assert_eq!(
            got,
            [
                (0, UnitKind::Large, vec![1]),
                (1, UnitKind::Bundle, vec![0, 2]),
                (2, UnitKind::Bundle, vec![3, 4, 5]),
                (3, UnitKind::Bundle, vec![6]),
            ]
        );
    }

    #[test]
    fn skipped_files_and_numbering() {
        let entries = vec![file(0, 1), file(1, 1), file(2, 1)];
        let units = plan_units(&entries, &HashSet::from([1]), &limits(), 5);
        assert_eq!(units.len(), 1);
        assert_eq!((units[0].number, units[0].files.clone()), (5, vec![0, 2]));
        assert!(plan_units(&entries, &HashSet::from([0, 1, 2]), &limits(), 0).is_empty());
    }
}

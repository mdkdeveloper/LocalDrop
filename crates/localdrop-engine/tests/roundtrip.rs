//! Sender → receiver over an in-memory stream.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use localdrop_core::JobId;
use localdrop_engine::send::file_mtime_ms;
use localdrop_engine::{
    Limits, ReceivePlan, SourceFile, TargetFile, Unit, plan_units, read_unit_header, receive_unit,
    send_unit,
};
use localdrop_protocol::{EntryKind, FileFailReason, ManifestEntry, SkipReason, UnitHeader};

fn tempdir() -> PathBuf {
    let d = std::env::temp_dir().join(format!("ld-engine-{}", JobId::random()));
    fs::create_dir_all(&d).unwrap();
    d
}

fn small_limits() -> Limits {
    Limits {
        large_threshold: 64 * 1024,
        bundle_target: 64 * 1024,
        bundle_max_files: 100,
        segment_len: 10_000,
        chunk_len: 4096,
        chunks_in_flight: 2,
    }
}

struct Job {
    id: JobId,
    manifest: Vec<ManifestEntry>,
    sources: HashMap<u32, PathBuf>,
}

fn job(src: &Path, files: &[(&str, Vec<u8>)]) -> Job {
    let mut manifest = Vec::new();
    let mut sources = HashMap::new();
    for (i, (name, data)) in files.iter().enumerate() {
        let p = src.join(name);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, data).unwrap();
        let meta = fs::metadata(&p).unwrap();
        manifest.push(ManifestEntry {
            index: i as u32,
            path: (*name).into(),
            kind: EntryKind::File,
            size: meta.len(),
            mtime_unix_ms: file_mtime_ms(&meta),
            executable: false,
        });
        sources.insert(i as u32, p);
    }
    Job {
        id: JobId::random(),
        manifest,
        sources,
    }
}

fn plan_for(job: &Job, dest: &Path) -> Arc<ReceivePlan> {
    Arc::new(ReceivePlan {
        job_id: job.id,
        files: job
            .manifest
            .iter()
            .map(|e| {
                (
                    e.index,
                    TargetFile {
                        path: dest.join(&e.path),
                        size: e.size,
                        mtime_unix_ms: e.mtime_unix_ms,
                        executable: false,
                    },
                )
            })
            .collect(),
        written: AtomicU64::new(0),
    })
}

async fn encode(job: &Job, unit: &Unit, limits: Limits) -> (Vec<u8>, Vec<(u32, SkipReason)>) {
    let files = unit
        .files
        .iter()
        .map(|i| {
            let e = &job.manifest[*i as usize];
            SourceFile {
                index: *i,
                path: job.sources[i].clone(),
                size: e.size,
                mtime_unix_ms: e.mtime_unix_ms,
            }
        })
        .collect();
    let header = UnitHeader {
        job_id: job.id,
        unit: unit.number,
        kind: unit.kind,
        first_segment: 0,
    };
    let mut out = Vec::new();
    let sent = AtomicU64::new(0);
    let skipped = send_unit(&mut out, header, files, limits, &sent)
        .await
        .unwrap();
    (out, skipped)
}

async fn decode(
    bytes: &[u8],
    plan: Arc<ReceivePlan>,
    limits: Limits,
) -> localdrop_core::Result<localdrop_engine::UnitOutcome> {
    let mut r = bytes;
    let header = read_unit_header(&mut r).await?;
    receive_unit(&mut r, header, plan, limits).await
}

fn ldparts(dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for e in fs::read_dir(dir).unwrap() {
        let p = e.unwrap().path();
        if p.is_dir() {
            out.extend(ldparts(&p));
        } else if p.to_string_lossy().ends_with(".ldpart") {
            out.push(p);
        }
    }
    out
}

fn data(len: usize, seed: u8) -> Vec<u8> {
    (0..len)
        .map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed))
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn bundle_and_large_file_arrive_intact() {
    let root = tempdir();
    let (src, dest) = (root.join("src"), root.join("dest"));
    let limits = small_limits();
    let j = job(
        &src,
        &[
            ("a/one.txt", b"hello".to_vec()),
            ("a/empty", vec![]),
            ("b/two.bin", data(30_000, 1)), // 3 segments
            ("big.bin", data(100_000, 2)),  // large: 10 segments
        ],
    );
    let units = plan_units(&j.manifest, &HashSet::new(), &limits, 0);
    assert_eq!(units.len(), 2);
    let plan = plan_for(&j, &dest);
    let mut ok = Vec::new();
    for u in &units {
        let (bytes, skipped) = encode(&j, u, limits).await;
        assert!(skipped.is_empty());
        let out = decode(&bytes, Arc::clone(&plan), limits).await.unwrap();
        assert!(out.failed.is_empty() && out.skipped.is_empty(), "{out:?}");
        ok.extend(out.ok);
    }
    assert_eq!(ok.len(), 4);
    for e in &j.manifest {
        let got = fs::read(dest.join(&e.path)).unwrap();
        assert_eq!(got, fs::read(&j.sources[&e.index]).unwrap(), "{}", e.path);
        let mtime = file_mtime_ms(&fs::metadata(dest.join(&e.path)).unwrap());
        assert_eq!(mtime, e.mtime_unix_ms, "{}", e.path);
    }
    assert_eq!(plan.written.load(Ordering::Relaxed), 130_005);
    assert!(ldparts(&dest).is_empty());

    // The same files again: kept both, nothing replaced.
    let (bytes, _) = encode(&j, &units[1], limits).await;
    let out = decode(&bytes, plan_for(&j, &dest), limits).await.unwrap();
    let names: Vec<_> = out
        .ok
        .iter()
        .map(|(_, p)| p.file_name().unwrap().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names, ["one (1).txt", "empty (1)", "two (1).bin"]);
    assert_eq!(fs::read(dest.join("a/one.txt")).unwrap(), b"hello");
    fs::remove_dir_all(root).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn corrupted_segment_fails_only_that_file() {
    let root = tempdir();
    let (src, dest) = (root.join("src"), root.join("dest"));
    let limits = small_limits();
    let j = job(
        &src,
        &[("x.bin", data(25_000, 3)), ("y.txt", b"fine".to_vec())],
    );
    let units = plan_units(&j.manifest, &HashSet::new(), &limits, 0);
    let (mut bytes, _) = encode(&j, &units[0], limits).await;
    // Flip one byte of x.bin's second segment.
    let pos = bytes
        .windows(16)
        .position(|w| w == &data(25_000, 3)[12_000..12_016])
        .unwrap();
    bytes[pos] ^= 0xff;
    let out = decode(&bytes, plan_for(&j, &dest), limits).await.unwrap();
    assert_eq!(out.ok.len(), 1);
    assert_eq!(out.failed.len(), 1);
    assert_eq!(
        (out.failed[0].index, out.failed[0].reason),
        (0, FileFailReason::HashMismatch)
    );
    assert!(!dest.join("x.bin").exists());
    assert!(ldparts(&dest).is_empty());
    fs::remove_dir_all(root).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn changed_and_missing_sources_are_skipped() {
    let root = tempdir();
    let (src, dest) = (root.join("src"), root.join("dest"));
    let limits = small_limits();
    let j = job(
        &src,
        &[
            ("gone.txt", b"bye".to_vec()),
            ("changed.txt", b"before".to_vec()),
            ("same.txt", b"same".to_vec()),
        ],
    );
    fs::remove_file(src.join("gone.txt")).unwrap();
    fs::write(src.join("changed.txt"), b"after, and longer").unwrap();
    let units = plan_units(&j.manifest, &HashSet::new(), &limits, 0);
    let (bytes, skipped) = encode(&j, &units[0], limits).await;
    assert_eq!(
        skipped,
        [
            (0, SkipReason::SourceMissing),
            (1, SkipReason::SourceChanged)
        ]
    );
    let out = decode(&bytes, plan_for(&j, &dest), limits).await.unwrap();
    assert_eq!(out.ok.len(), 1);
    assert_eq!(fs::read(dest.join("same.txt")).unwrap(), b"same");
    fs::remove_dir_all(root).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn broken_stream_leaves_no_temp_files() {
    let root = tempdir();
    let (src, dest) = (root.join("src"), root.join("dest"));
    let limits = small_limits();
    let j = job(
        &src,
        &[("a.bin", data(5_000, 4)), ("b.bin", data(30_000, 5))],
    );
    let units = plan_units(&j.manifest, &HashSet::new(), &limits, 0);
    let (bytes, _) = encode(&j, &units[0], limits).await;
    let cut = &bytes[..bytes.len() - 20_000];
    assert!(decode(cut, plan_for(&j, &dest), limits).await.is_err());
    assert!(ldparts(&dest).is_empty());
    assert!(
        !dest.join("a.bin").exists(),
        "nothing is finalized before the unit ends"
    );
    fs::remove_dir_all(root).unwrap();
}

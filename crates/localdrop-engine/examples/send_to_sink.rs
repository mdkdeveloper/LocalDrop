//! Measures the sender pipeline alone: reads every file under a folder as one job and
//! streams it into nothing. `cargo run --release --example send_to_sink -- <folder>`

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicU64;
use std::time::Instant;

use localdrop_core::JobId;
use localdrop_engine::send::file_mtime_ms;
use localdrop_engine::{Limits, SourceFile, plan_units, send_unit};
use localdrop_protocol::{EntryKind, ManifestEntry, UnitHeader};

fn walk(dir: &Path, out: &mut Vec<PathBuf>) {
    for e in std::fs::read_dir(dir).expect("readable folder") {
        let p = e.expect("entry").path();
        if p.is_dir() {
            walk(&p, out);
        } else {
            out.push(p);
        }
    }
}

#[tokio::main(flavor = "multi_thread")]
async fn main() {
    let dir = PathBuf::from(
        std::env::args()
            .nth(1)
            .expect("usage: send_to_sink <folder>"),
    );
    let mut paths = Vec::new();
    walk(&dir, &mut paths);
    let manifest: Vec<_> = paths
        .iter()
        .enumerate()
        .map(|(i, p)| {
            let m = std::fs::metadata(p).expect("metadata");
            ManifestEntry {
                index: i as u32,
                path: p.to_string_lossy().into_owned(),
                kind: EntryKind::File,
                size: m.len(),
                mtime_unix_ms: file_mtime_ms(&m),
                executable: false,
            }
        })
        .collect();
    let limits = Limits::default();
    let start = Instant::now();
    let sent = AtomicU64::new(0);
    for unit in plan_units(&manifest, &HashSet::new(), &limits, 0) {
        let files = unit
            .files
            .iter()
            .map(|i| SourceFile {
                index: *i,
                path: paths[*i as usize].clone(),
                size: manifest[*i as usize].size,
                mtime_unix_ms: manifest[*i as usize].mtime_unix_ms,
            })
            .collect();
        let header = UnitHeader {
            job_id: JobId::random(),
            unit: unit.number,
            kind: unit.kind,
            first_segment: unit.first_segment,
        };
        send_unit(&mut tokio::io::sink(), header, files, limits, &sent)
            .await
            .expect("send");
    }
    let secs = start.elapsed().as_secs_f64();
    println!(
        "{} files, {} bytes in {secs:.2} s",
        paths.len(),
        sent.load(std::sync::atomic::Ordering::Relaxed)
    );
}

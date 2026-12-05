//! Remote requests on shares (M4a, `docs/protocol.md#remote-requests-shares`): one
//! short-lived bidirectional stream per request, independent of the pair queues, so
//! browsing stays responsive during a big transfer.
//!
//! The owner answers from its whitelist ([`ShareConfig`]): it finds the share, resolves
//! the path safely, checks the permission that applies to the requester and that path,
//! and only then touches files. A download becomes a normal job in the owner's
//! outgoing queue to the requester; the requester picks the job id, so it knows where
//! to put the files before the offer arrives.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use localdrop_core::{DeviceId, Error, JobId, Result};
use localdrop_fs::{FsError, ShareConfig};
use localdrop_protocol::{
    DeleteMode, Destination, EntryKind, MAX_FRAME_LEN, PathResult, Request, Response, ShareInfo,
    StatEntry, decode_frame, encode_frame,
};
use localdrop_store::{ReceiverState, SourceStorage};
use localdrop_transport::{RecvStream, SendStream};

use crate::manifest;
use crate::network::Shared;

/// How long a request may take, round trip.
pub(crate) const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

async fn read_frame<T: serde::de::DeserializeOwned>(r: &mut RecvStream) -> Result<T> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)
        .await
        .map_err(|e| Error::Transport(e.to_string()))?;
    let n = u32::from_be_bytes(len) as usize;
    if n > MAX_FRAME_LEN {
        return Err(Error::Protocol("frame too large".into()));
    }
    let mut buf = vec![0u8; 4 + n];
    buf[..4].copy_from_slice(&len);
    r.read_exact(&mut buf[4..])
        .await
        .map_err(|e| Error::Transport(e.to_string()))?;
    decode_frame(&buf)?
        .map(|(m, _)| m)
        .ok_or_else(|| Error::Protocol("short frame".into()))
}

async fn write_frame<T: serde::Serialize>(w: &mut SendStream, msg: &T) -> Result<()> {
    w.write_all(&encode_frame(msg)?)
        .await
        .map_err(|e| Error::Transport(e.to_string()))?;
    w.finish().map_err(|e| Error::Transport(e.to_string()))
}

fn fs_response(e: FsError) -> Response {
    match e {
        FsError::NotFound => Response::NotFound,
        FsError::Denied(why) => {
            tracing::debug!("request denied: {why}");
            Response::Denied
        }
        FsError::Io(e) => Response::Error(e.to_string()),
    }
}

/// Turns a non-answer into an error for the caller.
pub(crate) fn unexpected(r: Response) -> Error {
    match r {
        Response::Denied => Error::PermissionDenied,
        Response::NotFound => Error::NotFound,
        Response::Error(m) => Error::Io(std::io::Error::other(m)),
        other => Error::Protocol(format!("unexpected answer {other:?}")),
    }
}

impl Shared {
    /// Owner: answers one request stream from `peer`.
    pub(crate) async fn serve_request(
        self: Arc<Self>,
        peer: DeviceId,
        mut send: SendStream,
        mut recv: RecvStream,
    ) {
        let req = match read_frame::<Request>(&mut recv).await {
            Ok(r) => r,
            Err(e) => {
                tracing::debug!(%peer, "bad request stream: {e}");
                return;
            }
        };
        let me = Arc::clone(&self);
        let resp = tokio::task::spawn_blocking(move || me.answer(peer, req))
            .await
            .unwrap_or_else(|e| Response::Error(format!("internal error: {e}")));
        if let Err(e) = write_frame(&mut send, &resp).await {
            tracing::debug!(%peer, "answer not sent: {e}");
        }
    }

    /// The owner's answer to one request (runs on the blocking pool: it touches files).
    pub(crate) fn answer(&self, peer: DeviceId, req: Request) -> Response {
        let cfg = self.settings.lock().expect("poisoned").shares.clone();
        let res: std::result::Result<Response, FsError> = (|| match req {
            Request::ListShares => Ok(Response::Shares(
                cfg.visible_to(&peer)
                    .into_iter()
                    .map(|(s, permissions)| ShareInfo {
                        share_id: s.id,
                        name: s.name.clone(),
                        permissions,
                    })
                    .collect(),
            )),
            Request::ListDir {
                share_id,
                path,
                cursor,
            } => {
                let abs = locate(&cfg, &peer, &share_id, &path, |p| p.browse)?;
                let (entries, next_cursor) = localdrop_fs::list_dir(&abs, cursor.as_deref())?;
                Ok(Response::DirPage {
                    entries,
                    next_cursor,
                })
            }
            Request::Stat { share_id, paths } => {
                let mut out = Vec::new();
                for p in paths {
                    let entry = locate(&cfg, &peer, &share_id, &p, |p| p.browse)
                        .ok()
                        .and_then(|abs| localdrop_fs::stat(&abs).ok().flatten());
                    out.push(StatEntry { path: p, entry });
                }
                Ok(Response::Stats(out))
            }
            Request::Search {
                share_ids,
                query,
                cursor,
            } => {
                let roots: Vec<_> = cfg
                    .visible_to(&peer)
                    .into_iter()
                    .filter(|(s, p)| {
                        p.browse && (share_ids.is_empty() || share_ids.contains(&s.id))
                    })
                    .map(|(s, _)| (s.id, s.root.clone()))
                    .collect();
                let (hits, next_cursor) = localdrop_fs::search(&roots, &query, cursor.as_deref());
                // A nested share may hide parts of a browsable one.
                let hits = hits
                    .into_iter()
                    .filter(|h| {
                        roots.iter().any(|(id, root)| {
                            *id == h.share_id
                                && localdrop_fs::resolve(root, &h.path).is_ok_and(|abs| {
                                    cfg.for_path(&peer, &abs).is_some_and(|p| p.browse)
                                })
                        })
                    })
                    .collect();
                Ok(Response::SearchPage { hits, next_cursor })
            }
            Request::Download {
                share_id,
                paths,
                job_id,
            } => self.start_download(&cfg, peer, share_id, &paths, job_id),
            Request::Delete { share_id, paths } => {
                let mut out = Vec::new();
                for p in paths {
                    let error = (|| {
                        if p.split('/').all(str::is_empty) {
                            return Err(FsError::Denied("the shared folder itself"));
                        }
                        let abs =
                            locate(&cfg, &peer, &share_id, &p, |p| p.delete != DeleteMode::Deny)?;
                        let mode = cfg
                            .for_path(&peer, &abs)
                            .map_or(DeleteMode::Deny, |p| p.delete);
                        let root = cfg
                            .visible(&peer, &share_id)
                            .map(|s| s.root.clone())
                            .ok_or(FsError::NotFound)?;
                        localdrop_fs::delete_in_share(&root, &abs, mode)
                    })()
                    .err()
                    // The peer learns that it was refused, not why.
                    .map(|e| match e {
                        FsError::NotFound => "not found".to_owned(),
                        FsError::Denied(_) => "not allowed".to_owned(),
                        FsError::Io(e) => e.to_string(),
                    });
                    if error.is_none() {
                        tracing::info!(%peer, path = %p, "deleted on request");
                    }
                    out.push(PathResult { path: p, error });
                }
                Ok(Response::DeleteResult(out))
            }
            Request::MakeDir { share_id, path } => {
                let abs = locate(&cfg, &peer, &share_id, &path, |p| p.upload)?;
                Ok(match localdrop_fs::make_dir(&abs) {
                    Ok(()) => Response::Ok,
                    Err(e) => Response::Error(e.to_string()),
                })
            }
            Request::Rename {
                share_id,
                path,
                new_name,
            } => {
                // Renaming removes the old name and makes a new one: both permissions,
                // on both names (they may lie in different nested shares' reach).
                let may = |p: &localdrop_fs::Permissions| p.upload && p.delete != DeleteMode::Deny;
                let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
                let Some((_, parent)) = parts.split_last() else {
                    return Err(FsError::Denied("the shared folder itself"));
                };
                if new_name.contains(['/', '\\']) {
                    return Err(FsError::Denied("a name, not a path"));
                }
                let from = locate(&cfg, &peer, &share_id, &path, may)?;
                let to_rel = parent
                    .iter()
                    .copied()
                    .chain([new_name.as_str()])
                    .collect::<Vec<_>>()
                    .join("/");
                let to = locate(&cfg, &peer, &share_id, &to_rel, may)?;
                Ok(match localdrop_fs::rename(&from, &to) {
                    Ok(()) => {
                        tracing::info!(%peer, %path, %new_name, "renamed on request");
                        Response::Ok
                    }
                    Err(e) => Response::Error(e.to_string()),
                })
            }
        })();
        res.unwrap_or_else(fs_response)
    }

    /// Owner: a download request becomes a job to the requester with the files it may
    /// download (folders keep their structure; parts of a nested share it may not
    /// download, the internal folder and temp files are left out).
    fn start_download(
        &self,
        cfg: &ShareConfig,
        peer: DeviceId,
        share_id: localdrop_core::ShareId,
        paths: &[String],
        job_id: JobId,
    ) -> std::result::Result<Response, FsError> {
        if paths.is_empty() {
            return Err(FsError::Denied("nothing to download"));
        }
        let can = |p: &localdrop_fs::Permissions| p.effective().download;
        let mut sources = Vec::new();
        for p in paths {
            let abs = locate(cfg, &peer, &share_id, p, can)?;
            if !abs.exists() {
                return Err(FsError::NotFound);
            }
            sources.push(abs);
        }
        let mut scanned = manifest::scan(&sources).map_err(|e| match e {
            Error::Io(io) => FsError::from(io),
            _ => FsError::Denied("can't read"),
        })?;
        let allowed = |e: &localdrop_store::JobEntry| {
            let hidden = e
                .manifest
                .path
                .split('/')
                .any(localdrop_fs::path::is_hidden_name);
            !hidden
                && e.local_path
                    .as_ref()
                    .and_then(|lp| cfg.for_path(&peer, lp))
                    .is_some_and(|p| can(&p))
        };
        scanned.entries.retain(allowed);
        for (i, e) in scanned.entries.iter_mut().enumerate() {
            e.manifest.index = i as u32;
        }
        scanned.total_bytes = scanned
            .entries
            .iter()
            .filter(|e| e.manifest.kind == EntryKind::File)
            .map(|e| e.manifest.size)
            .sum();
        if scanned.entries.is_empty() {
            return Err(FsError::Denied("nothing it may download"));
        }
        if self.store.job(&job_id).ok().flatten().is_some() {
            return Err(FsError::Denied("job id in use"));
        }
        self.insert_outgoing(
            job_id,
            peer,
            scanned,
            Destination::Inbox,
            false,
            SourceStorage::Reference,
        )
        .map_err(|e| FsError::Io(std::io::Error::other(e.to_string())))?;
        tracing::info!(%peer, id = %job_id, files = paths.len(), "download requested");
        Ok(Response::DownloadStarted { job_id })
    }

    /// Requester: sends one request to a connected device and waits for the answer.
    pub(crate) async fn request(&self, peer: &DeviceId, req: Request) -> Result<Response> {
        let s = self
            .session(peer)
            .ok_or_else(|| Error::Transport("the device is not connected".into()))?;
        tokio::time::timeout(REQUEST_TIMEOUT, async {
            let (mut send, mut recv) = s.open_bi().await?;
            write_frame(&mut send, &req).await?;
            read_frame::<Response>(&mut recv).await
        })
        .await
        .map_err(|_| Error::Timeout)?
    }

    /// Requester: asks `peer` to send files of a share into `to`. The job's receiver
    /// state is created first (folder chosen, accepted), so the offer that follows is
    /// received there without asking.
    pub(crate) async fn download(
        &self,
        peer: DeviceId,
        share_id: localdrop_core::ShareId,
        paths: Vec<String>,
        to: PathBuf,
    ) -> Result<JobId> {
        std::fs::create_dir_all(&to)?;
        let job_id = JobId::random();
        self.store.put_receiver_state(
            &job_id,
            &ReceiverState {
                root: Some(to),
                accepted: true,
                ..ReceiverState::default()
            },
        )?;
        let r = self
            .request(
                &peer,
                Request::Download {
                    share_id,
                    paths,
                    job_id,
                },
            )
            .await;
        match r {
            Ok(Response::DownloadStarted { job_id: j }) if j == job_id => Ok(job_id),
            other => {
                let _ = self.store.remove_receiver_state(&job_id);
                Err(other.map_or_else(|e| e, unexpected))
            }
        }
    }
}

/// Finds the share (visible to `peer`), resolves `rel` in it and checks the permission
/// that applies there.
fn locate(
    cfg: &ShareConfig,
    peer: &DeviceId,
    share_id: &localdrop_core::ShareId,
    rel: &str,
    allowed: impl Fn(&localdrop_fs::Permissions) -> bool,
) -> std::result::Result<PathBuf, FsError> {
    let share = cfg.visible(peer, share_id).ok_or(FsError::NotFound)?;
    let abs = localdrop_fs::resolve(&share.root, rel)?;
    match cfg.for_path(peer, &abs) {
        Some(p) if allowed(&p) => Ok(abs),
        _ => Err(FsError::Denied("permission")),
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use localdrop_core::ShareId;
    use localdrop_fs::{Audience, PermissionOverrides, Share};
    use localdrop_store::JobState;

    use super::*;
    use crate::transfers::tests::{finished, pair};

    fn add_share(
        s: &Shared,
        root: &std::path::Path,
        audience: Audience,
        p: PermissionOverrides,
    ) -> ShareId {
        let id = ShareId::random();
        s.settings.lock().unwrap().shares.shares.push(Share {
            id,
            name: root.file_name().unwrap().to_string_lossy().into_owned(),
            root: fs::canonicalize(root).unwrap(),
            audience,
            permissions: p,
            conflicts: None,
            backups: None,
        });
        id
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn browse_search_and_audience() {
        let (a, _ea, b, _eb, root) = pair().await;
        let photos = root.join("Photos");
        fs::create_dir_all(photos.join("2024/Italy")).unwrap();
        fs::create_dir_all(photos.join(".localdrop/backups")).unwrap();
        fs::write(photos.join("2024/Italy/pisa.jpg"), b"pisa").unwrap();
        fs::write(photos.join("cover.jpg"), b"c").unwrap();
        let open = add_share(&b, &photos, Audience::AllMembers, Default::default());
        let secret = root.join("Secret");
        fs::create_dir_all(&secret).unwrap();
        let hidden = add_share(
            &b,
            &secret,
            Audience::Devices(vec![DeviceId([7; 16])]),
            Default::default(),
        );

        let Response::Shares(list) = a.request(&b.device_id, Request::ListShares).await.unwrap()
        else {
            panic!("shares");
        };
        assert_eq!(list.len(), 1);
        assert_eq!((list[0].share_id, list[0].name.as_str()), (open, "Photos"));
        assert!(list[0].permissions.browse && !list[0].permissions.upload);

        let ls = |share, path: &str| Request::ListDir {
            share_id: share,
            path: path.into(),
            cursor: None,
        };
        let Response::DirPage { entries, .. } =
            a.request(&b.device_id, ls(open, "")).await.unwrap()
        else {
            panic!("page");
        };
        let names: Vec<_> = entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["2024", "cover.jpg"]);
        for (share, path, want) in [
            (open, "..", Response::Denied),
            (open, ".localdrop", Response::Denied),
            (open, "nope", Response::NotFound),
            (hidden, "", Response::NotFound),
        ] {
            assert_eq!(
                a.request(&b.device_id, ls(share, path)).await.unwrap(),
                want,
                "{path}"
            );
        }

        let Response::SearchPage { hits, .. } = a
            .request(
                &b.device_id,
                Request::Search {
                    share_ids: vec![],
                    query: "pisa".into(),
                    cursor: None,
                },
            )
            .await
            .unwrap()
        else {
            panic!("search");
        };
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].path, "2024/Italy/pisa.jpg");
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn download_lands_in_the_chosen_folder_without_asking() {
        let (a, mut ea, b, _eb, root) = pair().await;
        a.recv_cfg.lock().unwrap().accept.default = localdrop_core::AcceptPolicy::Ask;
        let docs = root.join("Docs");
        fs::create_dir_all(docs.join("taxes/private")).unwrap();
        fs::write(docs.join("taxes/2024.pdf"), b"pdf").unwrap();
        fs::write(docs.join("taxes/private/pin.txt"), b"1234").unwrap();
        fs::write(docs.join("taxes/.x.ldpart"), b"part").unwrap();
        let share = add_share(&b, &docs, Audience::AllMembers, Default::default());
        // A nested share that may be browsed but not downloaded.
        add_share(
            &b,
            &docs.join("taxes/private"),
            Audience::AllMembers,
            PermissionOverrides {
                download: Some(false),
                ..Default::default()
            },
        );

        let to = root.join("got");
        let id = a
            .download(b.device_id, share, vec!["taxes".into()], to.clone())
            .await
            .unwrap();
        assert_eq!(finished(&mut ea, id).await, JobState::Completed);
        assert_eq!(fs::read(to.join("taxes/2024.pdf")).unwrap(), b"pdf");
        assert!(
            !to.join("taxes/private/pin.txt").exists(),
            "the nested share forbids it"
        );
        assert!(!to.join("taxes/.x.ldpart").exists());

        let err = a
            .download(b.device_id, share, vec!["../..".into()], to.clone())
            .await
            .unwrap_err();
        assert!(matches!(err, Error::PermissionDenied), "{err:?}");
        let err = a
            .download(b.device_id, share, vec!["missing".into()], to)
            .await
            .unwrap_err();
        assert!(matches!(err, Error::NotFound), "{err:?}");
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn delete_and_new_folder_follow_permissions() {
        let (a, _ea, b, _eb, root) = pair().await;
        let box_ = root.join("Box");
        fs::create_dir_all(&box_).unwrap();
        fs::write(box_.join("old.txt"), b"x").unwrap();
        let share = add_share(&b, &box_, Audience::AllMembers, Default::default());
        let del = |paths: Vec<&str>| Request::Delete {
            share_id: share,
            paths: paths.into_iter().map(Into::into).collect(),
        };
        let mk = Request::MakeDir {
            share_id: share,
            path: "new/sub".into(),
        };

        // Read-only by default.
        let Response::DeleteResult(r) =
            a.request(&b.device_id, del(vec!["old.txt"])).await.unwrap()
        else {
            panic!("delete");
        };
        assert!(r[0].error.is_some());
        assert_eq!(
            a.request(&b.device_id, mk.clone()).await.unwrap(),
            Response::Denied
        );
        assert!(box_.join("old.txt").exists());

        b.settings.lock().unwrap().shares.shares[0].permissions = PermissionOverrides {
            upload: Some(true),
            delete: Some(DeleteMode::Permanent),
            ..Default::default()
        };
        let Response::DeleteResult(r) = a
            .request(&b.device_id, del(vec!["old.txt", "", "../x"]))
            .await
            .unwrap()
        else {
            panic!("delete");
        };
        assert_eq!(r[0].error, None);
        assert!(r[1].error.is_some(), "the share itself can't be deleted");
        assert!(r[2].error.is_some());
        assert!(!box_.join("old.txt").exists());
        assert_eq!(a.request(&b.device_id, mk).await.unwrap(), Response::Ok);
        assert!(box_.join("new/sub").is_dir());

        // Rename: inside its folder, never over another name, never the share itself.
        let rn = |path: &str, new_name: &str| Request::Rename {
            share_id: share,
            path: path.into(),
            new_name: new_name.into(),
        };
        fs::write(box_.join("new/a.txt"), b"a").unwrap();
        fs::write(box_.join("new/b.txt"), b"b").unwrap();
        assert_eq!(
            a.request(&b.device_id, rn("new/a.txt", "c.txt"))
                .await
                .unwrap(),
            Response::Ok
        );
        assert!(box_.join("new/c.txt").exists());
        for (path, name) in [
            ("new/c.txt", "b.txt"),
            ("new/c.txt", "../c.txt"),
            ("new/c.txt", ".localdrop"),
            ("new/c.txt", "x.ldpart"),
            ("", "Other"),
        ] {
            let r = a.request(&b.device_id, rn(path, name)).await.unwrap();
            assert_ne!(r, Response::Ok, "{path} -> {name}");
        }
        assert_eq!(fs::read(box_.join("new/b.txt")).unwrap(), b"b");
        assert!(box_.join("new/c.txt").exists());

        // Without delete permission there is no renaming.
        b.settings.lock().unwrap().shares.shares[0].permissions = PermissionOverrides {
            upload: Some(true),
            ..Default::default()
        };
        assert_eq!(
            a.request(&b.device_id, rn("new/c.txt", "d.txt"))
                .await
                .unwrap(),
            Response::Denied
        );
        a.stop().await;
        b.stop().await;
        fs::remove_dir_all(root).unwrap();
    }
}

# Wire protocol (v1)

Transport: one QUIC connection per peer (ALPN `localdrop/1`), established after
discovery and authenticated by the membership handshake ([security.md](security.md)).
The connection is symmetric: both sides can send jobs and make requests.

Implemented as types in `localdrop-protocol` (`messages.rs`, limits and helpers in
`limits.rs`). The QUIC connection, handshake, `Hello` and `Ping`/`Pong` run over the
network since M2 (`localdrop-transport`). Since M3a jobs run over it too: `JobOffer`,
`ManifestChunk`, `JobPending{AwaitingAccept | LowSpace}`, `JobAccept` (with `resume` since
M3b), `JobReject`, `SegmentFailed`, `FileSkipped`, `UnitDone`, `JobDone`, `JobPause` /
`JobResume` / `JobCancel`, `Progress` and unit data streams. Since M4a request streams
carry all requests (`ListShares`, `ListDir`, `Stat`, `Search`, `Download`, `Delete`,
`MakeDir`, and `Rename` since the desktop browser); since M4b jobs with `Destination::Share` (uploads), `ConflictReport` and
`ConflictDecision`.

## Streams

| Stream | Opened by | Content |
|---|---|---|
| Handshake | client, first bidi | SPAKE2 messages + key confirmation |
| Control | client, second bidi | framed `ControlMessage`s, both directions, for the whole connection |
| Unit data | sender of a job, uni | one per [unit](transfers.md#jobs-and-units): framed header, then entries |
| Request | requester, bidi | one per remote request (list, delete, …): request frame → response frame(s) |

Each side runs one outgoing pair queue, so at most **one unit data stream per direction**
is open at a time ([transfers.md](transfers.md#pair-queues)).

### Handshake stream

Raw bytes, no framing (sizes are fixed):

```text
client → server   SPAKE2 message (33 bytes, Ed25519 group, symmetric)
server → client   SPAKE2 message (33 bytes)
client → server   HMAC-SHA256(K, "client" || ctx)   (32 bytes)
server → client   HMAC-SHA256(K, "server" || ctx)   (32 bytes, only after checking the client's)
```

`ctx = TLS-Exporter("EXPORTER-localdrop-v1", context = "", 32)`; the SPAKE2 identity is
`ctx || min(pk_c, pk_s) || max(pk_c, pk_s)` with the Ed25519 keys from the certificates.

### Close codes

| Code | Meaning |
|---|---|
| 0 | normal close |
| 1 | membership handshake failed (wrong group or password) |
| 2 | different protocol version (reason: our version) |
| 3 | key doesn't match the device claimed in `Hello` or expected from discovery |
| 4 | duplicate: another connection to this device is kept (reason: closer's device id) |
| 5 | protocol violation |

When both devices dial each other, the connection opened by the smaller device id is
kept and the other is closed with code 4.

## Framing

```text
frame = u32_be(len) || postcard(message)      len ≤ 1 MiB
```

`encode_frame` / `decode_frame` are incremental. Large lists (manifests, directory
listings) are split across several frames.

## Control messages

### Session

| Message | Meaning |
|---|---|
| `Hello{protocol_version, device_id, device_name, capabilities}` | First message from both sides. `device_id` must match the authenticated key. |
| `DeviceInfo{platform, form_factor}` | Right after `Hello`, from both sides, when both set capability bit 1 (`CAP_DEVICE_INFO`). `platform`: `windows`, `macos`, `linux`, `linux:<os-release ID>` (`linux:omarchy` for Arch with Omarchy), `android`, `ios`. `form_factor`: `phone`, `tablet`, `laptop`, `desktop` or empty. Unknown values are shown as unknown; they pick the device icon (shape + logo). |
| `Ping` / `Pong` | Liveness. |

### Jobs

| Message | From | Meaning |
|---|---|---|
| `JobOffer{job_id, name, destination, total_files, total_bytes, deferred}` | sender | Proposes a job. `destination = Inbox \| Share{share_id, path}`. `deferred` marks jobs from the offline queue (go to `deferred_inbox_dir` when `Inbox`). |
| `ManifestChunk{job_id, entries[], last}` | sender | Manifest: `{index, path, kind: File\|Dir, size, mtime_unix_ms, executable}`. Paths relative, `/`-separated; indices dense from 0. Chunks stay under ~512 KiB encoded (`manifest_chunks`). |
| `JobPending{job_id, reason: AwaitingAccept\|AwaitingConflictDecision\|LowSpace{free, needed}}` | receiver | Receiver waits for a human (accept requests time out after 10 min, see [security.md](security.md#accept-policy)) or for free space ([transfers.md](transfers.md#running-out-of-space)). Sender pauses the job and serves other jobs. A later `JobAccept{resume}` continues it. |
| `ConflictReport{job_id, conflicts[], allowed_modes[], removes_total, removes[], last}` | receiver | Files that already exist (and differ) as `{index, existing_size, existing_mtime_unix_ms}`, and the modes the owner's permissions allow (`KeepExisting`, `KeepBoth` for the inbox, `ReplaceWithBackup`, `ReplaceConflicting`, `Mirror`). `removes_total` / `removes`: how many files `Mirror` would remove and the first 20 of them (for its confirmation). Split in reports of 10 000 conflicts; followed by `JobPending{AwaitingConflictDecision}`. Shown in the sender's dialog. Files with the same size and mtime are not conflicts: they are skipped (`JobAccept.skip`). |
| `ConflictDecision{job_id, mode}` | sender | The sender's answer. The owner answers locally; the first valid decision on either side wins and the owner confirms with `JobAccept` (which closes the sender's dialog). Later or not allowed decisions are ignored. Either side may also answer `JobCancel`. |
| `JobAccept{job_id, skip[], resume}` | receiver | Start/continue sending. `skip`: manifest indices not to send (identical or `KeepExisting`). `resume`: `{unit, file_index, segment}` to continue from, absent = from the start. |
| `SegmentFailed{job_id, file_index, segment}` | receiver | Segment hash mismatch in a file with more than one segment; the receiver keeps segments `0..segment` (verified and flushed). Sent right before the unit's `UnitDone`, which lists the file as `HashMismatch`; the sender then continues the file from `segment` in a large unit of its own after the current one (`first_segment = segment`). Counts as one of the file's 3 attempts. |
| `JobReject{job_id, reason}` | receiver | `Declined`, `NoAnswer` (accept request timed out), `NoSpace`, `Denied` (no permission), `Other`. |
| `FileSkipped{job_id, file_index, reason}` | sender | The sender could not send a file of the current unit: `SourceChanged`, `SourceLocked`, `SourceMissing`, `ReadError`. The receiver drops its temp file; the rest of the unit continues. |
| `UnitDone{job_id, unit, files_ok[], files_failed[{index, reason}]}` | receiver | Unit written, synced and verified. `reason`: `HashMismatch` (re-sent by the sender, up to 3 times), `TargetLocked`, `WriteError`. |
| `FileRetry{job_id, file_indices[]}` | sender | User pressed *Retry* for failed files; they are sent as a new unit at the end of the job. *Not used yet:* since M3c a retry offers the finished job again (`JobOffer` + manifest with the files' current sizes); a receiver that has it as `CompletedWithErrors` forgets its failures and accepts, skipping the files it has. |
| `JobDone{job_id}` | receiver | Every file of the manifest has an outcome (written, failed for good, skipped by either side); mirror deletions (if any) done. The receiver sends it again when a finished job is offered again. |
| `JobPause` / `JobResume` / `JobCancel {job_id}` | either | User actions from the queue UI. Cancel is final on both sides. |
| `Progress{job_id, bytes_written}` | receiver | Optional, ~4 per second, so the sender shows the real written progress. |

Receiver state is keyed by `job_id`, so a deferred or interrupted job that is offered
again resumes where it stopped and decisions made while the sender was away
(accept, conflict mode) are applied immediately.

## Unit data streams

```text
uni stream:
  frame(UnitHeader{job_id, unit, kind: Large|Bundle, first_segment})
  entry*
entry:
  frame(EntryHeader{index, offset, len})
  segment*                                    // offset is always a segment boundary
  frame(EntryTrailer{index, content_hash})
segment:
  bytes[min(SEGMENT_LEN, remaining)]          // SEGMENT_LEN = 64 MiB, raw bytes, no framing
  frame(SegmentTrailer{segment, blake3, skip})  // hash of this segment only
```

An empty file is one segment of zero bytes (a trailer, no data).

- `content_hash = BLAKE3-derive-key("localdrop/v1/content", seg_hash_0 || … || seg_hash_n)`.
  A small file is one segment.
- A **large unit** has one entry for one file. On resume `first_segment > 0`: the sender
  seeks to `first_segment × SEGMENT_LEN`, the receiver continues the same partial file
  using its stored hashes of the already verified segments (no re-hashing of the prefix).
  Only a large unit may have `first_segment > 0` (it applies to its only entry); a file
  that continues is always sent in a large unit of its own, whatever its size.
- The `content_hash` in the `EntryTrailer` of a continued entry covers the segments sent
  in this unit (`first_segment..n`); the sender doesn't have the earlier hashes. The
  receiver compares it with the hashes of the segments it received in this unit; the
  earlier ones were verified when they arrived.
- After each `SegmentTrailer` of a file with more than one segment matches, the receiver
  flushes the file and persists "verified up to segment n" (except after the last
  segment: the end of the unit covers it). A mismatching segment stops the checkpoints
  for that file; the stream continues (the rest of the file is still read but will be
  sent again) and the receiver reports the first bad segment in `SegmentFailed`.
- `JobAccept{resume: {unit, file_index, segment}}` names at most one partly received
  file; `unit` is informational (the sender plans its units anew).
- **Giving up on a file mid-way.** If a source file changes, shrinks or can't be read
  any more while it is being sent, the sender pads the rest of the current segment with
  zeros and sets `skip: Some(SourceChanged | ReadError)` in its `SegmentTrailer`. The
  entry ends there: no further segments, no `EntryTrailer`. The receiver drops the
  temp file and records the file as skipped; the rest of the unit continues. A file
  that can't be opened or changed before its entry starts is simply absent from the
  stream. In both cases the sender also sends `FileSkipped` on the control stream.
- A **bundle** has many entries back to back, each a whole small file — the
  "in-memory archive": no compression, no temp files, streamed both ways.
- Entries appear in manifest order; skipped indices are simply absent.
- The receiver writes each entry to a hidden `.<name>.ldpart` next to its target, checks
  the trailer hash, then renames it into place (applying the conflict mode); see
  [receiving.md](receiving.md). After the last entry it
  syncs and sends `UnitDone`.

## Remote requests (shares)

Each request uses its own short-lived bidi stream, independent of the queues, so
browsing stays responsive during a large transfer.

| Request | Response | Permission |
|---|---|---|
| `ListShares` | `Shares[{share_id, name, effective_permissions}]` | — |
| `ListDir{share_id, path, cursor}` | `DirPage{entries[{name, kind, size, mtime}], next_cursor}` | `browse` |
| `Stat{share_id, paths[]}` | `Stats[...]` | `browse` |
| `Search{share_ids[], query, cursor}` | `SearchPage{hits[{share_id, path, kind, size, mtime}], next_cursor}` | `browse` on each share |
| `Download{share_id, paths[], job_id}` | `DownloadStarted{job_id}` — the owner creates a job with that id to the requester in its outgoing queue. The requester picks the id and records where the files go (accepted, no dialog) before asking, so the offer can't overtake the answer. Parts of the paths the requester may not download (nested shares), the internal folder and temp files are left out. | `browse` + `download` on every path |
| `Delete{share_id, paths[]}` | `DeleteResult[{path, ok \| error}]` | `delete ≠ Deny`; the owner applies `Trash`/`Permanent` |
| `MakeDir{share_id, path}` | `Ok \| Error` | `upload` |
| `Rename{share_id, path, new_name}` | `Ok \| Error` — never replaces an existing name; the share root can't be renamed | `upload` + `delete ≠ Deny` on the old and the new name |

`Search` matches **file and folder names only** (case-insensitive substring), runs on
the owner, and only inside shares the requester may browse; an empty `share_ids` means
all of them. The owner caps work per request (time and hits per page) so a search can't
stall it.

Every request stream carries exactly one request frame and one response frame; the
requester finishes its side after the request, the owner after the response. Per-path
errors in `DeleteResult` say only *not found* or *not allowed*, not why (a peer can't
probe what is outside the share).

`kind` is `File`, `Dir` or `Symlink` (listed, never followed); times are Unix
milliseconds; cursors are opaque bytes issued by the owner. Any request can be answered
with `Denied` or `NotFound`. Uploads are not a request:
they are a normal job with `destination = Share{..}`.

## File names and paths

Peer-supplied names and paths are sanitized with `sanitize_file_name` (no absolute
paths, no `..`, no reserved Windows names or invalid characters) and then resolved
inside the destination root as described in [shares.md](shares.md#path-safety).
Name collisions caused by sanitizing (e.g. `a:b` and `ab`) are handled like conflicts.

## Limits

| Limit | Value |
|---|---|
| Frame payload | 1 MiB |
| Manifest entries per job | 1 000 000 |
| Path length | 1 024 bytes (UTF-8), 255 per component |
| Large-file threshold / bundle target | 100 MiB / ~100 MiB or 10 000 files |
| Segment length | 64 MiB |
| Maximum file size | 2⁶³ bytes (protocol); in practice limited by the destination file system |
| Directory page | 1 000 entries |

## Versioning

- `PROTOCOL_VERSION` in `Hello`; peers with different versions refuse to connect (close
  code 2, the reason carries the closer's version). The node reports it once per device
  and version (`NodeEvent::VersionMismatch`), dials that device only every 10 minutes,
  and the app asks to update the side with the older version.
- So that a mismatch can be told from anything else, every version keeps the ALPN
  `localdrop/1`, the membership handshake and `Hello` as the first message on the
  control stream with this layout; a new version changes what comes after `Hello`.
- `capabilities` (bit set) allows optional features without a version bump. Bit 1:
  `DeviceInfo` after `Hello`. New control messages go at the end of `ControlMessage`
  (postcard numbers variants by position).
- Announcement format and key derivation are versioned separately (announcement byte 4,
  `v1` in HKDF labels).

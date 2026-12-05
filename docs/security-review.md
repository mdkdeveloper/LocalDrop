# Security review before 1.0 (Release c)

A short review of the three places where a peer's input meets this device's keys and
files: the **handshake**, **path resolution** in shares, and **finalizing** received
files. Reviewed against the [threat model](security.md#threat-model): an outsider on
the LAN without the password, and a group member using only the protocol (shares limit
what members may do). A compromised device and local attackers are out of scope, as is
denial of service on the LAN.

Method: read the code in `localdrop-transport` (`cert`, `handshake`, `session`, `quic`,
`limit`), `localdrop-fs` (`path`, `ops`), `localdrop-engine` (`recv`) and the parts of
`localdrop-node` that build targets (`transfers`, `uploads`, `manifest`, `requests`);
each finding was first shown with a test that failed, then fixed.

## Findings

| # | Severity | Finding | Status |
|---|---|---|---|
| 1 | High | **8.3 short names reached `.localdrop`.** `resolve` rejected `.localdrop` and `*.ldpart` by the names in the request. On Windows volumes that make 8.3 names (the system drive by default), `LOCALD~1/backups` opens `.localdrop/backups`, so a member could list and download backups and the trash, and with upload permission write into them. | Fixed: after canonicalizing, the real names of the existing part of the path are checked as well. Test `short_names_dont_reach_internal_files` (Windows; skipped on volumes without 8.3 names). |
| 2 | Medium | **Simultaneous handshakes got around the rate limit.** An address was blocked after 5 failures a minute, but failures were counted when handshakes ended, so 20 connections opened together got 20 password guesses. | Fixed: a running handshake counts as a failure until it ends, so at most 5 run at once per address. Test `guesses_at_the_same_time_are_rate_limited_too` (20 of 20 guesses were checked before, at most 5 now). |
| 3 | Low | **Extreme modification times failed receiving on Windows.** The time a peer sends was turned into a `SystemTime` with `+`/`-`, which panics outside Windows' range (before 1601, or far ahead); the unit's writer stopped and the files failed. | Fixed: checked arithmetic; an unrepresentable time is left as is. Test `any_modification_time_is_safe`. |
| 4 | Low | **Sending a folder included its `.localdrop` and `*.ldpart` files.** Sending a shared folder sent its backups and trash, and partly received files, to the other device; on the receiver they landed in its own internal folder if the target was a share root. | Fixed: the scanner leaves them out, and an offer naming them is refused. Tests in `scans_files_and_folders` and `offers_with_internal_names_are_refused`. |

Hardening done on the way:

- **Device certificate key.** The key was found by scanning the certificate's bytes
  for an Ed25519 key header. That was safe (exactly one match was required, and the
  TLS signature is checked against the real key), but fragile. The key is now read
  from the parsed `SubjectPublicKeyInfo`, with the same parser rustls verifies with.
  Test `a_key_elsewhere_in_the_certificate_is_not_taken`.
- **Reserved Windows names.** `CONIN$`, `CONOUT$` and `COM¹`–`LPT³` (superscript digits)
  are devices too; both the name sanitizer and `resolve` treat them as reserved now
  (`localdrop_protocol::is_reserved_name`, shared by both).
- **Device names from `Hello`** are cleaned before they reach the UI: no control or
  text-direction characters (a right-to-left override could make one name look like
  another), at most 64 characters.

## Checked and fine

**Handshake.** TLS 1.3 only, Ed25519 only, client certificates mandatory. SPAKE2 is
bound to the TLS exporter and both certificate keys, so it can't be relayed or used
with a substituted key. The server checks the client's confirmation before it sends
its own, so a client without the password learns nothing to test guesses offline; a
fake server gets one online guess per connection we open, and we only open connections
to addresses discovery decrypted with the group key (or that the user typed). Tags are
compared in constant time (`verify_slice`). `Hello` must name the device the
certificate belongs to, and the expected device if dialed by id. TLS, the handshake and
`Hello` together have 10 s. Only subnets discovery runs on may connect.

**Path resolution.** Every component is checked (no `.`/`..`, separators, `:` streams,
trailing dots or spaces, reserved names, internal names, length limits); every existing
component is looked at without following links, and symlinks and junctions are
refused; the canonical result must be under the canonical root. The share root itself
can't be deleted. Uploads go through the same `resolve` and the permission of the
folder they land in.

**Finalizing.** Temp files are created exclusively (`create_new`, which doesn't follow
links) next to the target; data is checked per segment and per file against the
sender's hashes; files are flushed before they get their name; "keep both" places with
a hard link, which never replaces anything; replacing keeps the old version under a
second name first, so a crash leaves the old file, the new one or both. Free space is
checked for the whole job before accepting.

## Not fixed (accepted)

- **Pushes to the inbox don't look for links inside it.** Uploads into shares refuse
  links on the way; a push into the inbox only sanitizes names. A link inside the inbox
  can only be made by someone using this computer, which is outside the threat model.
- **Check, then use.** `resolve` checks a path and the operation opens it afterwards;
  someone on the owner's computer could swap a folder for a link in between. Peers
  can't make links, so they can't use this.
- **Nested shares.** A member allowed to delete in an outer share can delete a folder
  that is the root of an inner share, with its `.localdrop` (backups). Shares that
  overlap give the outer one's permissions over the inner folder; that is how nesting is
  meant to work, so it is documented here rather than changed.
- **A leaked password makes a full member** (by design, [security.md](security.md#threat-model)).

//! The transfer engine (M3a, see `docs/transfers.md` and `docs/receiving.md`).
//!
//! - [`plan`]: splits a job's manifest into units: large files alone, small files in
//!   bundles.
//! - [`send`]: streams one unit from disk into a unit data stream. Files are read on
//!   the blocking pool in fixed chunks and hashed in the same pass.
//! - [`recv`]: reads one unit data stream, writes every file to a hidden
//!   `.<name>.ldpart` next to its target, verifies segment and content hashes, and
//!   finalizes the unit (flush, then rename into place).
//!
//! The engine knows nothing about sessions or queues: it works on any
//! `AsyncRead`/`AsyncWrite`, so it is tested over in-memory pipes. The node runs it on
//! QUIC streams and keeps the job state.

mod frame;
pub mod plan;
pub mod recv;
pub mod send;

pub use plan::{Limits, Unit, plan_units, resume_unit};
pub use recv::{
    Checkpoint, Existing, ReceivePlan, Resumable, TargetFile, UnitOutcome, read_unit_header,
    receive_unit,
};
pub use send::{SourceFile, send_unit};

/// How often a file whose segment hash failed is sent again before it fails for good
/// (`docs/transfers.md#resume-and-integrity`). Both sides count attempts.
pub const MAX_ATTEMPTS: u8 = 3;

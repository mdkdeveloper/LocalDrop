//! Rate limiting of handshakes per source IP (docs/security.md).
//!
//! Each failed handshake costs an attacker one online password guess. After
//! [`MAX_FAILURES`] failures within [`WINDOW`], connections from that address are
//! refused before TLS until the window has passed. Handshakes still running count as
//! failures until they end, so opening many connections at once doesn't buy more
//! guesses: at most [`MAX_FAILURES`] run at a time per address.

use std::collections::HashMap;
use std::net::IpAddr;
use std::time::{Duration, Instant};

/// Failures (plus handshakes still running) allowed per address within [`WINDOW`].
pub const MAX_FAILURES: u32 = 5;
/// Window for counting failures, and how long an address stays blocked.
pub const WINDOW: Duration = Duration::from_secs(60);
/// Addresses tracked at most (oldest entries are dropped first).
const MAX_TRACKED: usize = 4096;

#[derive(Debug, Clone, Copy)]
struct Entry {
    first: Instant,
    failures: u32,
    running: u32,
}

/// How a handshake let in by [`RateLimiter::start`] ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Authenticated: the address is forgiven.
    Succeeded,
    /// Wrong password (one guess used).
    Failed,
    /// Anything else (timeout, network error, dropped): no guess was checked.
    Other,
}

/// Counts handshakes per IP address.
#[derive(Debug, Default)]
pub struct RateLimiter {
    entries: HashMap<IpAddr, Entry>,
}

impl RateLimiter {
    /// Creates an empty limiter.
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether a new connection from `ip` may start a handshake. If so it counts as
    /// running until [`RateLimiter::end`].
    pub fn start(&mut self, ip: IpAddr, now: Instant) -> bool {
        if !self.entries.contains_key(&ip) {
            self.make_room(now);
        }
        let e = self.entries.entry(ip).or_insert(Entry {
            first: now,
            failures: 0,
            running: 0,
        });
        if now.duration_since(e.first) >= WINDOW {
            e.first = now;
            e.failures = 0;
        }
        if e.failures + e.running >= MAX_FAILURES {
            return false;
        }
        e.running += 1;
        true
    }

    /// Records how a handshake from [`RateLimiter::start`] ended.
    pub fn end(&mut self, ip: IpAddr, outcome: Outcome, now: Instant) {
        let Some(e) = self.entries.get_mut(&ip) else {
            return;
        };
        e.running = e.running.saturating_sub(1);
        match outcome {
            Outcome::Succeeded => e.failures = 0,
            Outcome::Failed => {
                if now.duration_since(e.first) >= WINDOW {
                    e.first = now;
                    e.failures = 0;
                }
                e.failures += 1;
            }
            Outcome::Other => {}
        }
        if e.failures == 0 && e.running == 0 {
            self.entries.remove(&ip);
        }
    }

    /// Keeps the table bounded: drops finished windows, then the oldest idle entry.
    fn make_room(&mut self, now: Instant) {
        if self.entries.len() < MAX_TRACKED {
            return;
        }
        self.entries
            .retain(|_, e| e.running > 0 || now.duration_since(e.first) < WINDOW);
        if self.entries.len() >= MAX_TRACKED {
            if let Some(oldest) = self
                .entries
                .iter()
                .filter(|(_, e)| e.running == 0)
                .min_by_key(|(_, e)| e.first)
                .map(|(k, _)| *k)
            {
                self.entries.remove(&oldest);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn failed_once(l: &mut RateLimiter, ip: IpAddr, t: Instant) -> bool {
        let ok = l.start(ip, t);
        if ok {
            l.end(ip, Outcome::Failed, t);
        }
        ok
    }

    #[test]
    fn blocks_after_max_failures_until_the_window_passes() {
        let mut l = RateLimiter::new();
        let ip: IpAddr = "192.168.1.9".parse().unwrap();
        let other: IpAddr = "192.168.1.10".parse().unwrap();
        let t0 = Instant::now();
        for i in 0..MAX_FAILURES {
            assert!(failed_once(&mut l, ip, t0), "attempt {i}");
        }
        assert!(!l.start(ip, t0 + Duration::from_secs(30)));
        assert!(l.start(other, t0), "other addresses are not affected");
        assert!(l.start(ip, t0 + WINDOW));
    }

    #[test]
    fn handshakes_at_once_count_until_they_end() {
        // Opening many connections together must not give more than MAX_FAILURES guesses.
        let mut l = RateLimiter::new();
        let ip: IpAddr = "192.168.1.9".parse().unwrap();
        let t0 = Instant::now();
        for i in 0..MAX_FAILURES {
            assert!(l.start(ip, t0), "handshake {i}");
        }
        assert!(!l.start(ip, t0), "a sixth one at the same time");
        l.end(ip, Outcome::Other, t0);
        assert!(l.start(ip, t0), "one ended without a guess: room again");
        for _ in 0..MAX_FAILURES {
            l.end(ip, Outcome::Failed, t0);
        }
        assert!(!l.start(ip, t0 + Duration::from_secs(59)));
        assert!(l.start(ip, t0 + WINDOW));
    }

    #[test]
    fn success_resets() {
        let mut l = RateLimiter::new();
        let ip: IpAddr = "10.0.0.2".parse().unwrap();
        let t0 = Instant::now();
        for _ in 0..MAX_FAILURES - 1 {
            failed_once(&mut l, ip, t0);
        }
        assert!(l.start(ip, t0));
        l.end(ip, Outcome::Succeeded, t0);
        assert!(failed_once(&mut l, ip, t0));
        assert!(l.start(ip, t0));
    }
}

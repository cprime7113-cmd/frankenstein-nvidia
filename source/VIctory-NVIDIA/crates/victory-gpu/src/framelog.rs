//! Per rendered frame times (`VICTORY_FRAME_LOG=<file>`; off without it).
//!
//! One line a rendered frame: the milliseconds since the previous one and the
//! draws it put, so that the tail of the distribution (p95, p99, 1% low) is
//! read from a run instead of guessed from the five-second averages of the log.

use std::io::Write;
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

struct Log {
    out: std::io::BufWriter<std::fs::File>,
    first: Instant,
    last: Instant,
    frames: u64,
    drawn: u64,
}

fn log() -> Option<&'static Mutex<Log>> {
    static LOG: OnceLock<Option<Mutex<Log>>> = OnceLock::new();
    LOG.get_or_init(|| {
        let path = std::env::var_os("VICTORY_FRAME_LOG").filter(|p| !p.is_empty())?;
        let file = std::fs::File::create(&path).ok()?;
        let mut out = std::io::BufWriter::new(file);
        let _ = writeln!(out, "TimeInMs,MsBetweenFrames,Draws");
        let now = Instant::now();
        Some(Mutex::new(Log {
            out,
            first: now,
            last: now,
            frames: 0,
            drawn: 0,
        }))
    })
    .as_ref()
}

/// A rendered frame was presented; `drawn` is the title's draw count so far.
pub(crate) fn frame(drawn: u64) {
    let Some(log) = log() else { return };
    let now = Instant::now();
    let mut l = log.lock().unwrap_or_else(|e| e.into_inner());
    let at = now.duration_since(l.first).as_secs_f64() * 1e3;
    let ms = now.duration_since(l.last).as_secs_f64() * 1e3;
    let draws = drawn.saturating_sub(l.drawn);
    l.last = now;
    l.drawn = drawn;
    l.frames += 1;
    if l.frames > 1 {
        let _ = writeln!(l.out, "{at:.3},{ms:.3},{draws}");
    }
    if l.frames % 64 == 0 {
        let _ = l.out.flush();
    }
}

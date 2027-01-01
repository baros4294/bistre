//! Wall-clock Unix millisecond helpers shared across workspace crates.

use std::time::{SystemTime, UNIX_EPOCH};

const MILLIS_PER_DAY: i64 = 86_400_000;

/// Returns the current UTC timestamp in Unix milliseconds.
pub fn utc_now_unix_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => i64::try_from(d.as_millis()).unwrap_or(i64::MAX),
        Err(_) => 0,
    }
}

/// Returns the Unix millisecond timestamp for the start of the current UTC day (`00:00:00Z`).
pub fn utc_day_start_unix_ms() -> i64 {
    let now = utc_now_unix_ms();
    now.saturating_sub(now.rem_euclid(MILLIS_PER_DAY))
}

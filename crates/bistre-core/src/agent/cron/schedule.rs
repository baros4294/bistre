//! Pure-Rust cron & interval schedule evaluator with `*/1` DOM/DOW semantics, misfire
//! coalescing, fixed UTC offsets, and major IANA timezone + DST transitions (`D4-7`).

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use super::tz::{CronTimezone, LocalResolution};
use crate::platform::civil_date::civil_from_days;

/// How far ahead a cron schedule is searched (four years covers every Feb 29 leap day).
const MAX_SEARCH_DAYS: i64 = 4 * 366;

/// Policy applied when a scheduled cron job wakes after one or more missed trigger slots (`D4-7`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MisfirePolicy {
    /// Fire at most one coalesced run after sleep/wake and advance strictly past `now_unix_ms`.
    CoalesceOne,
    /// Skip firing when overdue by more than `max_lateness_ms` and advance strictly past `now_unix_ms`.
    SkipIfStale { max_lateness_ms: i64 },
}

/// Result of applying a [`MisfirePolicy`] to a due cron job.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MisfireDecision {
    FireOnce { next_run_ms: i64 },
    SkipAndAdvance { next_run_ms: i64 },
}

/// Evaluates whether a due job should fire once (coalescing any burst of missed intervals)
/// or skip because it is stale beyond the configured misfire window (`D4-7`).
pub fn evaluate_misfire(
    schedule_expr: &str,
    scheduled_next_ms: i64,
    now_unix_ms: i64,
    policy: MisfirePolicy,
) -> BistreResult<MisfireDecision> {
    let next_run_ms = compute_next_run_unix_ms(schedule_expr, now_unix_ms)?;
    match policy {
        MisfirePolicy::CoalesceOne => Ok(MisfireDecision::FireOnce { next_run_ms }),
        MisfirePolicy::SkipIfStale { max_lateness_ms } => {
            let lateness = now_unix_ms.saturating_sub(scheduled_next_ms);
            if lateness > max_lateness_ms.max(0) {
                Ok(MisfireDecision::SkipAndAdvance { next_run_ms })
            } else {
                Ok(MisfireDecision::FireOnce { next_run_ms })
            }
        }
    }
}

/// Computes the next Unix millisecond trigger timestamp for `schedule_expr` after `from_unix_ms`.
///
/// Supported formats:
/// - Optional leading `TZ=<zone>` or `CRON_TZ=<zone>` (UTC, fixed `UTC+HH:MM`, or IANA zone).
/// - Interval shorthand: `every 30s`, `every 15m`, `every 2h`, `every 1d`.
/// - Standard 5-field cron (`min hour dom month dow`) with `*`, `*/N`, ranges, lists, and
///   correct Vixie DOM/DOW wildcard semantics (`*/1` is unrestricted).
pub fn compute_next_run_unix_ms(schedule_expr: &str, from_unix_ms: i64) -> BistreResult<i64> {
    compute_next_run_unix_ms_in_tz(schedule_expr, None, from_unix_ms)
}

/// Like [`compute_next_run_unix_ms`], applying `default_tz` when `schedule_expr` has no explicit
/// `TZ=` / `CRON_TZ=` prefix.
pub fn compute_next_run_unix_ms_in_tz(
    schedule_expr: &str,
    default_tz: Option<&str>,
    from_unix_ms: i64,
) -> BistreResult<i64> {
    let raw = schedule_expr.trim();
    if raw.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "empty_schedule",
        ));
    }
    let (explicit_tz, body) = split_tz_prefix(raw);
    let body_trimmed = body.trim();
    if body_trimmed.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "empty_schedule",
        ));
    }
    let tz = match explicit_tz.or(default_tz.map(str::trim).filter(|s| !s.is_empty())) {
        Some(name) => CronTimezone::parse(name)?,
        None => CronTimezone::FixedOffsetMinutes(0),
    };
    let lower = body_trimmed.to_ascii_lowercase();
    if let Some(rest) = lower.strip_prefix("every ") {
        let step_ms = parse_interval_ms(rest.trim())?;
        return Ok(from_unix_ms.saturating_add(step_ms));
    }
    let spec = CronSpec::parse(&lower)?;
    spec.next_after(from_unix_ms, tz)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "cron_never_matches"))
}

fn split_tz_prefix(raw: &str) -> (Option<&str>, &str) {
    let mut parts = raw.splitn(2, char::is_whitespace);
    let Some(first) = parts.next() else {
        return (None, raw);
    };
    let Some(rest) = parts.next() else {
        return (None, raw);
    };
    if let Some((key, val)) = first.split_once('=')
        && (key.eq_ignore_ascii_case("tz") || key.eq_ignore_ascii_case("cron_tz"))
    {
        return (Some(val.trim()), rest.trim_start());
    }
    (None, raw)
}

fn parse_interval_ms(spec: &str) -> BistreResult<i64> {
    let Some((num_part, unit)) = spec
        .len()
        .checked_sub(1)
        .filter(|&split| split > 0)
        .and_then(|split| spec.split_at_checked(split))
    else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_interval",
        ));
    };
    let count: i64 = num_part.trim().parse().map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_interval_num")
    })?;
    if count <= 0 {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "interval_must_be_positive",
        ));
    }
    let unit_ms = match unit {
        "s" => 1_000_i64,
        "m" => 60_000_i64,
        "h" => 3_600_000_i64,
        "d" => 86_400_000_i64,
        _ => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_interval_unit",
            ));
        }
    };
    Ok(count.saturating_mul(unit_ms))
}

/// Returns `true` when a cron day-of-month or day-of-week field is an unrestricted wildcard
/// (`*` or `*/1`), so Vixie union semantics trigger ONLY when both fields are restricted (`D4-7`).
fn is_unrestricted_cron_field(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed == "*" {
        return true;
    }
    trimmed
        .strip_prefix("*/")
        .is_some_and(|step| matches!(step.parse::<u32>(), Ok(1)))
}

#[derive(Debug, Clone, Copy)]
struct CronSpec {
    minutes: u64,
    hours: u64,
    days: u64,
    months: u64,
    weekdays: u64,
    days_restricted: bool,
    weekdays_restricted: bool,
}

impl CronSpec {
    fn parse(expr: &str) -> BistreResult<Self> {
        let fields: Vec<&str> = expr.split_whitespace().collect();
        let [min_f, hour_f, day_f, month_f, dow_f] = fields.as_slice() else {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_cron_expr",
            ));
        };
        let mut weekdays = parse_cron_field(dow_f, 0, 7)?;
        if weekdays & (1 << 7) != 0 {
            weekdays |= 1;
        }
        Ok(Self {
            minutes: parse_cron_field(min_f, 0, 59)?,
            hours: parse_cron_field(hour_f, 0, 23)?,
            days: parse_cron_field(day_f, 1, 31)?,
            months: parse_cron_field(month_f, 1, 12)?,
            weekdays: weekdays & 0x7f,
            days_restricted: !is_unrestricted_cron_field(day_f),
            weekdays_restricted: !is_unrestricted_cron_field(dow_f),
        })
    }

    fn day_matches(&self, day: u32, weekday: u32) -> bool {
        let dom = self.days & (1 << day) != 0;
        let dow = self.weekdays & (1 << weekday) != 0;
        match (self.days_restricted, self.weekdays_restricted) {
            (true, true) => dom || dow,
            (true, false) => dom,
            (false, true) => dow,
            (false, false) => true,
        }
    }

    /// Finds the first matching UTC minute strictly after `from_unix_ms` in `tz`.
    fn next_after(&self, from_unix_ms: i64, tz: CronTimezone) -> Option<i64> {
        let first_utc_min = from_unix_ms.div_euclid(60_000).saturating_add(1);
        let init_off = i64::from(tz.offset_minutes_at_utc(first_utc_min));
        let start_local_day = first_utc_min.saturating_add(init_off).div_euclid(1440);
        // Start one day earlier so a fall-back transition near midnight never skips a match.
        for day_offset in -1..=MAX_SEARCH_DAYS {
            let local_day = start_local_day.saturating_add(day_offset);
            let (_, month, day) = civil_from_days(local_day);
            let Ok(weekday) = u32::try_from((local_day + 4).rem_euclid(7)) else {
                return None;
            };
            if self.months & (1 << month) == 0 || !self.day_matches(day, weekday) {
                continue;
            }
            if let Some(best_utc_min) = self.earliest_match_on_day(local_day, first_utc_min, tz) {
                return Some(best_utc_min.saturating_mul(60_000));
            }
        }
        None
    }

    fn earliest_match_on_day(
        &self,
        local_day: i64,
        first_utc_min: i64,
        tz: CronTimezone,
    ) -> Option<i64> {
        let day_start_local = local_day.saturating_mul(1440);
        let mut best: Option<i64> = None;
        for hour in 0..24_i64 {
            if self.hours & (1 << hour) == 0 {
                continue;
            }
            for minute in 0..60_i64 {
                if self.minutes & (1 << minute) == 0 {
                    continue;
                }
                let local_min = day_start_local.saturating_add(hour * 60 + minute);
                let utc_min = match tz.resolve_local_minute(local_min) {
                    LocalResolution::Unique(u)
                    | LocalResolution::Ambiguous { first_utc_min: u }
                    | LocalResolution::Nonexistent {
                        transition_utc_min: u,
                    } => u,
                };
                if utc_min >= first_utc_min {
                    best = Some(best.map_or(utc_min, |cur| cur.min(utc_min)));
                }
            }
        }
        best
    }
}

fn parse_cron_field(raw: &str, min: u32, max: u32) -> BistreResult<u64> {
    let bad = |detail: &'static str| BistreError::with_detail(DiagnosticKey::InvalidInput, detail);
    let mut set = 0_u64;
    for part in raw.split(',') {
        let (range, step) = match part.split_once('/') {
            Some((r, s)) => {
                let step: u32 = s.parse().map_err(|_| bad("cron_step"))?;
                if step == 0 || step > max {
                    return Err(bad("cron_step_range"));
                }
                (r, step)
            }
            None => (part, 1),
        };
        let (lo, hi) = if range == "*" {
            (min, max)
        } else if let Some((a, b)) = range.split_once('-') {
            let a: u32 = a.parse().map_err(|_| bad("cron_exact"))?;
            let b: u32 = b.parse().map_err(|_| bad("cron_exact"))?;
            (a, b)
        } else {
            let v: u32 = range.parse().map_err(|_| bad("cron_exact"))?;
            (v, if part.contains('/') { max } else { v })
        };
        if lo < min || hi > max || lo > hi {
            return Err(bad("cron_value_range"));
        }
        let mut v = lo;
        while v <= hi {
            set |= 1 << v;
            v = v.saturating_add(step);
        }
    }
    Ok(set)
}

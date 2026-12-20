//! Pure-Rust timezone, DST transition, and Gregorian calendar helpers for cron scheduling (`D4-7`).

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Pure-Rust timezone evaluator supporting UTC, fixed offsets, and deterministic DST rules.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CronTimezone {
    FixedOffsetMinutes(i32),
    Dst {
        std_offset_min: i32,
        dst_offset_min: i32,
        rule: DstRule,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DstRule {
    /// US/Canada: 2nd Sunday of March 02:00 local -> +1h, 1st Sunday of November 02:00 local -> -1h.
    UsCanada,
    /// EU/UK: last Sunday of March 01:00 UTC -> +1h, last Sunday of October 01:00 UTC -> -1h.
    EuropeUtc,
    /// Australia: 1st Sunday of Oct 02:00 std -> +1h, 1st Sunday of Apr 03:00 dst -> -1h.
    Australia,
    /// New Zealand: last Sunday of Sep 02:00 std -> +1h, 1st Sunday of Apr 03:00 dst -> -1h.
    NewZealand,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LocalResolution {
    Unique(i64),
    /// Fall-back repeated hour: standard cron runs once on the first occurrence.
    Ambiguous {
        first_utc_min: i64,
    },
    /// Spring-forward skipped hour: runs once immediately at the transition instant.
    Nonexistent {
        transition_utc_min: i64,
    },
}

impl CronTimezone {
    pub(crate) fn parse(raw: &str) -> BistreResult<Self> {
        let lower = raw.trim().to_ascii_lowercase();
        if matches!(lower.as_str(), "utc" | "gmt" | "z" | "etc/utc" | "etc/gmt") {
            return Ok(Self::FixedOffsetMinutes(0));
        }
        if let Some(fixed) = parse_fixed_offset_minutes(&lower) {
            return Ok(Self::FixedOffsetMinutes(fixed));
        }
        lookup_iana_dst(&lower)
            .or_else(|| lookup_iana_fixed(&lower))
            .ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "unknown_timezone")
            })
    }

    fn dst_bounds_utc_minutes(
        year: i64,
        std_offset_min: i32,
        dst_offset_min: i32,
        rule: DstRule,
    ) -> (i64, i64) {
        match rule {
            DstRule::UsCanada => {
                let start_day = nth_weekday_of_month(year, 3, 0, 2);
                let end_day = nth_weekday_of_month(year, 11, 0, 1);
                let start_utc = start_day * 1440 + 2 * 60 - i64::from(std_offset_min);
                let end_utc = end_day * 1440 + 2 * 60 - i64::from(dst_offset_min);
                (start_utc, end_utc)
            }
            DstRule::EuropeUtc => {
                let start_day = last_weekday_of_month(year, 3, 0);
                let end_day = last_weekday_of_month(year, 10, 0);
                (start_day * 1440 + 60, end_day * 1440 + 60)
            }
            DstRule::Australia => {
                let end_day = nth_weekday_of_month(year, 4, 0, 1);
                let start_day = nth_weekday_of_month(year, 10, 0, 1);
                let start_utc = start_day * 1440 + 2 * 60 - i64::from(std_offset_min);
                let end_utc = end_day * 1440 + 3 * 60 - i64::from(dst_offset_min);
                (start_utc, end_utc)
            }
            DstRule::NewZealand => {
                let end_day = nth_weekday_of_month(year, 4, 0, 1);
                let start_day = last_weekday_of_month(year, 9, 0);
                let start_utc = start_day * 1440 + 2 * 60 - i64::from(std_offset_min);
                let end_utc = end_day * 1440 + 3 * 60 - i64::from(dst_offset_min);
                (start_utc, end_utc)
            }
        }
    }

    pub(crate) fn offset_minutes_at_utc(self, utc_min: i64) -> i32 {
        match self {
            Self::FixedOffsetMinutes(m) => m,
            Self::Dst {
                std_offset_min,
                dst_offset_min,
                rule,
            } => {
                let (year, _, _) = civil_from_days(utc_min.div_euclid(1440));
                let (start_utc, end_utc) =
                    Self::dst_bounds_utc_minutes(year, std_offset_min, dst_offset_min, rule);
                let in_dst = if start_utc < end_utc {
                    utc_min >= start_utc && utc_min < end_utc
                } else {
                    utc_min >= start_utc || utc_min < end_utc
                };
                if in_dst {
                    dst_offset_min
                } else {
                    std_offset_min
                }
            }
        }
    }

    pub(crate) fn resolve_local_minute(self, local_min: i64) -> LocalResolution {
        match self {
            Self::FixedOffsetMinutes(off) => LocalResolution::Unique(local_min - i64::from(off)),
            Self::Dst {
                std_offset_min,
                dst_offset_min,
                rule,
            } => {
                let cand_dst = local_min - i64::from(dst_offset_min);
                let cand_std = local_min - i64::from(std_offset_min);
                let dst_valid = self.offset_minutes_at_utc(cand_dst) == dst_offset_min;
                let std_valid = self.offset_minutes_at_utc(cand_std) == std_offset_min;
                match (dst_valid, std_valid) {
                    (true, true) => LocalResolution::Ambiguous {
                        first_utc_min: cand_dst.min(cand_std),
                    },
                    (true, false) => LocalResolution::Unique(cand_dst),
                    (false, true) => LocalResolution::Unique(cand_std),
                    (false, false) => {
                        let (year, _, _) = civil_from_days(cand_std.div_euclid(1440));
                        let (transition_utc_min, _) = Self::dst_bounds_utc_minutes(
                            year,
                            std_offset_min,
                            dst_offset_min,
                            rule,
                        );
                        LocalResolution::Nonexistent { transition_utc_min }
                    }
                }
            }
        }
    }
}

fn parse_fixed_offset_minutes(lower: &str) -> Option<i32> {
    if let Some(rest) = lower.strip_prefix("etc/gmt") {
        let sign = rest.chars().next()?;
        let hours: i32 = match rest.get(1..)?.parse() {
            Ok(h) => h,
            Err(_) => return None,
        };
        // POSIX Etc/GMT+N is west of Greenwich (negative UTC offset).
        let mins = match sign {
            '+' if (0..=12).contains(&hours) => -hours * 60,
            '-' if (0..=14).contains(&hours) => hours * 60,
            _ => return None,
        };
        return Some(mins);
    }
    let raw = lower
        .strip_prefix("utc")
        .or_else(|| lower.strip_prefix("gmt"))
        .unwrap_or(lower);
    let (sign, digits) = match raw.chars().next()? {
        '+' => (1_i32, raw.get(1..)?),
        '-' => (-1_i32, raw.get(1..)?),
        _ => return None,
    };
    let (h, m) = if let Some((hs, ms)) = digits.split_once(':') {
        (parse_u32_opt(hs)?, parse_u32_opt(ms)?)
    } else if digits.len() == 4 {
        (
            parse_u32_opt(digits.get(..2)?)?,
            parse_u32_opt(digits.get(2..)?)?,
        )
    } else if (1..=2).contains(&digits.len()) {
        (parse_u32_opt(digits)?, 0)
    } else {
        return None;
    };
    if h > 14 || m > 59 || (h == 14 && m > 0) {
        return None;
    }
    let Ok(total) = i32::try_from(h * 60 + m) else {
        return None;
    };
    Some(sign * total)
}

fn parse_u32_opt(raw: &str) -> Option<u32> {
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    match raw.parse::<u32>() {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn lookup_iana_dst(lower: &str) -> Option<CronTimezone> {
    use CronTimezone::Dst;
    use DstRule::{Australia, EuropeUtc, NewZealand, UsCanada};
    let (std_offset_min, dst_offset_min, rule) = match lower {
        "america/new_york" | "america/toronto" | "us/eastern" => (-300, -240, UsCanada),
        "america/chicago" | "america/winnipeg" | "us/central" => (-360, -300, UsCanada),
        "america/denver" | "america/edmonton" | "us/mountain" => (-420, -360, UsCanada),
        "america/los_angeles" | "america/vancouver" | "us/pacific" => (-480, -420, UsCanada),
        "america/anchorage" => (-540, -480, UsCanada),
        "america/halifax" => (-240, -180, UsCanada),
        "america/st_johns" => (-210, -150, UsCanada),
        "europe/london" | "europe/dublin" | "europe/lisbon" => (0, 60, EuropeUtc),
        "europe/paris" | "europe/berlin" | "europe/rome" | "europe/madrid" | "europe/amsterdam"
        | "europe/brussels" | "europe/vienna" | "europe/zurich" | "europe/stockholm"
        | "europe/warsaw" | "europe/prague" | "europe/budapest" | "europe/oslo"
        | "europe/copenhagen" => (60, 120, EuropeUtc),
        "europe/athens" | "europe/helsinki" | "europe/bucharest" | "europe/sofia"
        | "europe/kyiv" | "europe/kiev" => (120, 180, EuropeUtc),
        "australia/sydney" | "australia/melbourne" | "australia/hobart" => (600, 660, Australia),
        "australia/adelaide" => (570, 630, Australia),
        "pacific/auckland" => (720, 780, NewZealand),
        _ => return None,
    };
    Some(Dst {
        std_offset_min,
        dst_offset_min,
        rule,
    })
}

fn lookup_iana_fixed(lower: &str) -> Option<CronTimezone> {
    let mins = match lower {
        "pacific/honolulu" => -600,
        "america/phoenix" => -420,
        "america/mexico_city" => -360,
        "america/bogota" | "america/lima" => -300,
        "america/sao_paulo" | "america/argentina/buenos_aires" => -180,
        "africa/lagos" => 60,
        "africa/johannesburg" => 120,
        "europe/moscow" | "europe/istanbul" | "asia/riyadh" | "africa/nairobi" => 180,
        "asia/dubai" => 240,
        "asia/karachi" => 300,
        "asia/kolkata" | "asia/calcutta" => 330,
        "asia/bangkok" | "asia/jakarta" | "asia/ho_chi_minh" => 420,
        "asia/shanghai" | "asia/hong_kong" | "asia/singapore" | "asia/taipei" | "asia/manila"
        | "australia/perth" => 480,
        "asia/tokyo" | "asia/seoul" => 540,
        "australia/darwin" => 570,
        "australia/brisbane" => 600,
        _ => return None,
    };
    Some(CronTimezone::FixedOffsetMinutes(mins))
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm).
pub(crate) fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let m = i64::from(month);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The `(year, month, day)` of a day count since 1970-01-01.
pub(crate) fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = u32::try_from(doy - (153 * mp + 2) / 5 + 1).unwrap_or(1);
    let month = u32::try_from(if mp < 10 { mp + 3 } else { mp - 9 }).unwrap_or(1);
    let year = yoe + era * 400 + i64::from(month <= 2);
    (year, month, day)
}

fn nth_weekday_of_month(year: i64, month: u32, target_wd: i64, n: i64) -> i64 {
    let first = days_from_civil(year, month, 1);
    let first_wd = (first + 4).rem_euclid(7);
    let delta = (target_wd - first_wd).rem_euclid(7);
    first + delta + (n - 1) * 7
}

fn last_weekday_of_month(year: i64, month: u32, target_wd: i64) -> i64 {
    let (next_y, next_m) = if month == 12 {
        (year + 1, 1)
    } else {
        (year, month + 1)
    };
    let last = days_from_civil(next_y, next_m, 1) - 1;
    let last_wd = (last + 4).rem_euclid(7);
    let back = (last_wd - target_wd).rem_euclid(7);
    last - back
}

//! Proleptic Gregorian civil-date conversions (Howard Hinnant's algorithms) and UTC RFC 3339 parsing.

/// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm).
#[must_use]
pub fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let m = i64::from(month);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The `(year, month, day)` of a day count since 1970-01-01.
#[must_use]
pub fn civil_from_days(days: i64) -> (i64, u32, u32) {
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

/// Parses a UTC RFC 3339 timestamp (`YYYY-MM-DDTHH:MM:SSZ` or `+00:00`) into Unix milliseconds.
#[must_use]
pub fn parse_rfc3339_utc_ms(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    let core = trimmed
        .strip_suffix('Z')
        .or_else(|| trimmed.strip_suffix('z'))
        .or_else(|| trimmed.strip_suffix("+00:00"))
        .or_else(|| trimmed.strip_suffix("-00:00"))?;
    let (date_part, time_part) = core.split_once('T').or_else(|| core.split_once('t'))?;
    let time_whole = time_part.split('.').next()?;
    let (year, month, day) = parse_ymd(date_part)?;
    let (hour, minute, second) = parse_hms(time_whole)?;
    let days = days_from_civil(year, month, day);
    let secs = days
        .checked_mul(86_400)?
        .checked_add(i64::from(hour) * 3_600 + i64::from(minute) * 60 + i64::from(second))?;
    secs.checked_mul(1_000)
}

fn parse_part<T: core::str::FromStr>(part: Option<&str>) -> Option<T> {
    match part?.parse() {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn parse_ymd(raw: &str) -> Option<(i64, u32, u32)> {
    let mut it = raw.split('-');
    let y: i64 = parse_part(it.next())?;
    let mo: u32 = parse_part(it.next())?;
    let d: u32 = parse_part(it.next())?;
    (it.next().is_none() && (1..=12).contains(&mo) && (1..=31).contains(&d)).then_some((y, mo, d))
}

fn parse_hms(raw: &str) -> Option<(u32, u32, u32)> {
    let mut it = raw.split(':');
    let h: u32 = parse_part(it.next())?;
    let mi: u32 = parse_part(it.next())?;
    let s: u32 = parse_part(it.next())?;
    (it.next().is_none() && h <= 23 && mi <= 59 && s <= 60).then_some((h, mi, s.min(59)))
}

#[cfg(test)]
mod tests {
    use super::{civil_from_days, days_from_civil, parse_rfc3339_utc_ms};

    #[test]
    fn unix_epoch_and_adjacent_days() {
        assert_eq!(days_from_civil(1970, 1, 1), 0);
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(days_from_civil(1970, 1, 2), 1);
        assert_eq!(civil_from_days(1), (1970, 1, 2));
        assert_eq!(days_from_civil(1969, 12, 31), -1);
        assert_eq!(civil_from_days(-1), (1969, 12, 31));
        assert_eq!(parse_rfc3339_utc_ms("1970-01-01T00:00:00Z"), Some(0));
    }

    #[test]
    fn leap_years_and_century_rules() {
        let feb28_2024 = days_from_civil(2024, 2, 28);
        assert_eq!(days_from_civil(2024, 2, 29), feb28_2024 + 1);
        assert_eq!(days_from_civil(2024, 3, 1), feb28_2024 + 2);
        assert_eq!(civil_from_days(feb28_2024 + 1), (2024, 2, 29));

        assert_eq!(
            days_from_civil(1900, 3, 1) - days_from_civil(1900, 2, 28),
            1
        );
        assert_eq!(
            civil_from_days(days_from_civil(1900, 2, 28) + 1),
            (1900, 3, 1)
        );
        assert_eq!(
            days_from_civil(2100, 3, 1) - days_from_civil(2100, 2, 28),
            1
        );
        assert_eq!(
            civil_from_days(days_from_civil(2100, 2, 28) + 1),
            (2100, 3, 1)
        );

        for leap_century in [1600_i64, 2000, 2400] {
            let feb28 = days_from_civil(leap_century, 2, 28);
            assert_eq!(days_from_civil(leap_century, 2, 29), feb28 + 1);
            assert_eq!(days_from_civil(leap_century, 3, 1), feb28 + 2);
            assert_eq!(civil_from_days(feb28 + 1), (leap_century, 2, 29));
        }
    }

    #[test]
    fn pre_1970_negative_day_counts() {
        let cases = [
            (1969_i64, 12_u32, 31_u32, -1_i64),
            (1969, 1, 1, -365),
            (1968, 2, 29, -672),
            (1900, 1, 1, -25_567),
            (1600, 3, 1, -135_080),
            (1, 1, 1, -719_162),
        ];
        for (year, month, day, expected_days) in cases {
            assert_eq!(days_from_civil(year, month, day), expected_days);
            assert_eq!(civil_from_days(expected_days), (year, month, day));
        }
    }

    #[test]
    fn round_trip_equivalence_across_centuries() {
        for days in -160_000_i64..=200_000 {
            let (year, month, day) = civil_from_days(days);
            assert!((1..=12).contains(&month));
            assert!((1..=31).contains(&day));
            assert_eq!(days_from_civil(year, month, day), days);
        }
    }
}

//! Deterministic `proptest` suites for cron DST transitions (spring-forward nonexistent hours,
//! fall-back ambiguous hours), strict monotonicity, misfire policies, and invalid schedule rejection.

use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};

use super::schedule::{
    MisfireDecision, MisfirePolicy, compute_next_run_unix_ms, compute_next_run_unix_ms_in_tz,
    evaluate_misfire,
};
use super::tz::{CronTimezone, LocalResolution};
use crate::platform::civil_date::days_from_civil;

fn utc_ms(y: i64, mo: u32, d: u32, h: i64, mi: i64) -> i64 {
    (days_from_civil(y, mo, d) * 1440 + h * 60 + mi) * 60_000
}

fn nth_sunday(year: i64, month: u32, n: i64) -> i64 {
    let first = days_from_civil(year, month, 1);
    let wd = (first + 4).rem_euclid(7);
    let delta = (7 - wd).rem_euclid(7);
    first + delta + (n - 1) * 7
}

fn last_sunday(year: i64, month: u32) -> i64 {
    let (ny, nm) = if month == 12 {
        (year + 1, 1)
    } else {
        (year, month + 1)
    };
    let last = days_from_civil(ny, nm, 1) - 1;
    let wd = (last + 4).rem_euclid(7);
    last - wd
}

proptest! {
    #![proptest_config(Config {
        rng_seed: RngSeed::Fixed(0xC10D_5701),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn us_and_eu_spring_forward_nonexistent_minutes_fire_once_at_transition_and_advance(
        year in 2020_i64..=2035,
        minute in 0_u32..60,
        is_eu in any::<bool>(),
    ) {
        let (tz_name, spring_day, gap_hour, transition_utc_min) = if is_eu {
            let d = last_sunday(year, 3);
            ("Europe/London", d, 1_u32, d * 1440 + 60)
        } else {
            let d = nth_sunday(year, 3, 2);
            ("America/New_York", d, 2_u32, d * 1440 + 7 * 60)
        };
        let tz = CronTimezone::parse(tz_name)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let local_gap_min = spring_day * 1440 + i64::from(gap_hour) * 60 + i64::from(minute);
        prop_assert_eq!(
            tz.resolve_local_minute(local_gap_min),
            LocalResolution::Nonexistent { transition_utc_min }
        );

        let expr = format!("TZ={tz_name} {minute} {gap_hour} * * *");
        let before_ms = (transition_utc_min - 90) * 60_000;
        let first = compute_next_run_unix_ms(&expr, before_ms)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(first, transition_utc_min * 60_000);

        let second = compute_next_run_unix_ms(&expr, first)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert!(second > first);
        // Next day's run is ~23h-24h later, never re-firing on the same transition instant.
        prop_assert!(second - first >= 22 * 3_600_000);
        prop_assert!(second - first <= 25 * 3_600_000);
    }

    #[test]
    fn us_and_eu_fall_back_ambiguous_minutes_fire_once_on_first_occurrence(
        year in 2020_i64..=2035,
        minute in 0_u32..60,
        is_eu in any::<bool>(),
    ) {
        let (tz_name, fall_day, amb_hour, first_utc_min) = if is_eu {
            let d = last_sunday(year, 10);
            ("Europe/Berlin", d, 2_u32, d * 1440 + i64::from(minute))
        } else {
            let d = nth_sunday(year, 11, 1);
            ("America/New_York", d, 1_u32, d * 1440 + 5 * 60 + i64::from(minute))
        };
        let tz = CronTimezone::parse(tz_name)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let local_amb_min = fall_day * 1440 + i64::from(amb_hour) * 60 + i64::from(minute);
        prop_assert_eq!(
            tz.resolve_local_minute(local_amb_min),
            LocalResolution::Ambiguous { first_utc_min }
        );

        let expr = format!("TZ={tz_name} {minute} {amb_hour} * * *");
        let before_ms = (first_utc_min - 90) * 60_000;
        let first = compute_next_run_unix_ms(&expr, before_ms)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(first, first_utc_min * 60_000);

        let second = compute_next_run_unix_ms(&expr, first)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        // Must skip the repeated hour (+60m) and land on the next day (+25h).
        prop_assert_eq!(second - first, 25 * 3_600_000);
    }

    #[test]
    fn southern_hemisphere_and_general_schedules_are_strictly_monotonic(
        tz_idx in 0_usize..6,
        minute in 0_u32..60,
        hour in 0_u32..24,
        day_offset in 0_i64..400,
    ) {
        let zones = [
            "Australia/Sydney",
            "Pacific/Auckland",
            "America/Los_Angeles",
            "Europe/Paris",
            "UTC+05:30",
            "UTC",
        ];
        let tz_name = zones.get(tz_idx).copied().unwrap_or("UTC");
        let start = utc_ms(2026, 1, 1, 0, 0) + day_offset * 86_400_000;
        let expr = format!("{minute} {hour} * * *");
        let mut cursor = start;
        for _ in 0..4 {
            let next = compute_next_run_unix_ms_in_tz(&expr, Some(tz_name), cursor)
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            prop_assert!(next > cursor);
            prop_assert_eq!(next.rem_euclid(60_000), 0);
            cursor = next;
        }
    }

    #[test]
    fn misfire_policy_and_invalid_inputs_behave_deterministically(
        lateness_ms in 0_i64..1_000_000,
        max_lateness_ms in 0_i64..1_000_000,
        bad_tz in "[A-Z]{2,6}/[A-Z]{2,8}",
    ) {
        let now = utc_ms(2026, 6, 1, 12, 0);
        let scheduled = now - lateness_ms;
        let coalesced = evaluate_misfire("every 5m", scheduled, now, MisfirePolicy::CoalesceOne)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(
            coalesced,
            MisfireDecision::FireOnce {
                next_run_ms: now + 5 * 60_000
            }
        );

        let stale = evaluate_misfire(
            "every 5m",
            scheduled,
            now,
            MisfirePolicy::SkipIfStale { max_lateness_ms },
        )
        .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        if lateness_ms > max_lateness_ms {
            prop_assert_eq!(
                stale,
                MisfireDecision::SkipAndAdvance {
                    next_run_ms: now + 5 * 60_000
                }
            );
        } else {
            prop_assert_eq!(
                stale,
                MisfireDecision::FireOnce {
                    next_run_ms: now + 5 * 60_000
                }
            );
        }

        let bad_expr = format!("TZ=Invalid_{bad_tz} 0 9 * * *");
        prop_assert!(compute_next_run_unix_ms(&bad_expr, now).is_err());
    }
}

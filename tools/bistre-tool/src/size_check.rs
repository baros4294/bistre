//! Desktop binary and release bundle size ratchet checks (`bistre-tool size-check`).

use std::fmt::Write as _;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::io_util::{dir_size_bytes, file_size_bytes};

/// Committed Spec 11 desktop artifact budgets (bytes).
pub const DESKTOP_DAEMON_BUDGET_BYTES: u64 = 9_472 * 1024; // 9.25 MiB
pub const DESKTOP_DAEMON_HARD_FAIL_BYTES: u64 = 10_496 * 1024; // 10.25 MiB
pub const DESKTOP_FFI_BUDGET_BYTES: u64 = 1_894 * 1024; // 1.85 MiB
pub const DESKTOP_FFI_HARD_FAIL_BYTES: u64 = 2_099 * 1024; // 2.05 MiB
pub const DESKTOP_BUNDLE_BUDGET_BYTES: u64 = 33 * 1024 * 1024; // 33.0 MiB
pub const DESKTOP_BUNDLE_HARD_FAIL_BYTES: u64 = 38 * 1024 * 1024; // 38.0 MiB

/// Target desktop platform for artifact resolution.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TargetPlatform {
    Linux,
    Windows,
}

impl TargetPlatform {
    /// Detects the current host desktop platform (defaults to Linux on non-Windows Unix).
    pub const fn current() -> Self {
        if cfg!(windows) {
            Self::Windows
        } else {
            Self::Linux
        }
    }

    /// Parses a CLI platform flag (`linux` or `windows`).
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.to_ascii_lowercase().as_str() {
            "linux" => Ok(Self::Linux),
            "windows" | "win" => Ok(Self::Windows),
            other => Err(format!(
                "unsupported platform `{other}` (expected `linux` or `windows`)"
            )),
        }
    }

    /// Lowercase platform identifier.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Linux => "linux",
            Self::Windows => "windows",
        }
    }
}

/// Static specification for one release artifact size check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SizeBudget {
    pub name: &'static str,
    pub relative_path: &'static str,
    pub is_dir: bool,
    pub budget_bytes: u64,
    pub hard_fail_bytes: u64,
}

/// Verdict for one artifact size check.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum SizeStatus {
    Ok,
    Over,
    Fail,
}

/// Measured artifact size against its budget and hard-fail threshold.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SizeMeasurement {
    pub name: String,
    pub path: String,
    pub bytes: u64,
    pub budget_bytes: u64,
    pub hard_fail_bytes: u64,
    pub status: SizeStatus,
}

/// Complete `bistre-tool size-check` report.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SizeReport {
    pub platform: TargetPlatform,
    pub measurements: Vec<SizeMeasurement>,
    pub failures: usize,
}

/// Returns the committed desktop binary and bundle budgets for `platform`.
pub const fn desktop_budgets(platform: TargetPlatform) -> [SizeBudget; 3] {
    match platform {
        TargetPlatform::Linux => [
            SizeBudget {
                name: "binary_bistre_daemon",
                relative_path: "target/release/bistre-daemon",
                is_dir: false,
                budget_bytes: DESKTOP_DAEMON_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_DAEMON_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "binary_bistre_ffi",
                relative_path: "target/release/libbistre_ffi.so",
                is_dir: false,
                budget_bytes: DESKTOP_FFI_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_FFI_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "release_bundle_linux",
                relative_path: "apps/bistre_app/build/linux/x64/release/bundle",
                is_dir: true,
                budget_bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES,
            },
        ],
        TargetPlatform::Windows => [
            SizeBudget {
                name: "binary_bistre_daemon",
                relative_path: "target/release/bistre-daemon.exe",
                is_dir: false,
                budget_bytes: DESKTOP_DAEMON_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_DAEMON_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "binary_bistre_ffi",
                relative_path: "target/release/bistre_ffi.dll",
                is_dir: false,
                budget_bytes: DESKTOP_FFI_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_FFI_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "release_bundle_windows",
                relative_path: "apps/bistre_app/build/windows/x64/runner/Release",
                is_dir: true,
                budget_bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES,
            },
        ],
    }
}

/// Evaluates one measured artifact size against its budget and hard-fail limit.
pub fn evaluate_size(budget: &SizeBudget, bytes: u64) -> SizeMeasurement {
    let status = if bytes > budget.hard_fail_bytes {
        SizeStatus::Fail
    } else if bytes > budget.budget_bytes {
        SizeStatus::Over
    } else {
        SizeStatus::Ok
    };
    SizeMeasurement {
        name: budget.name.to_owned(),
        path: budget.relative_path.to_owned(),
        bytes,
        budget_bytes: budget.budget_bytes,
        hard_fail_bytes: budget.hard_fail_bytes,
        status,
    }
}

/// Measures all desktop release artifacts under `repo_root` for `platform`.
pub fn run_size_check(repo_root: &Path, platform: TargetPlatform) -> Result<SizeReport, String> {
    let budgets = desktop_budgets(platform);
    let mut measurements = Vec::with_capacity(budgets.len());
    let mut failures = 0_usize;

    for budget in &budgets {
        let full_path = repo_root.join(budget.relative_path);
        let bytes = if budget.is_dir {
            dir_size_bytes(&full_path)?
        } else {
            file_size_bytes(&full_path)?
        };
        let m = evaluate_size(budget, bytes);
        if m.status == SizeStatus::Fail {
            failures += 1;
        }
        measurements.push(m);
    }

    Ok(SizeReport {
        platform,
        measurements,
        failures,
    })
}

/// Formats a human-readable summary of `report`.
pub fn format_size_report(report: &SizeReport) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "bistre-tool size-check ({})", report.platform.as_str());
    for m in &report.measurements {
        let tag = match m.status {
            SizeStatus::Ok => "OK  ",
            SizeStatus::Over => "OVER",
            SizeStatus::Fail => "FAIL",
        };
        let kib = m.bytes / 1024;
        let budget_kib = m.budget_bytes / 1024;
        let fail_kib = m.hard_fail_bytes / 1024;
        let _ = writeln!(
            out,
            "  {tag} {:<24} {:>8} KiB ({:.2} MiB) [budget {} KiB, hard-fail {} KiB] ({})",
            m.name,
            kib,
            bytes_to_mib(m.bytes),
            budget_kib,
            fail_kib,
            m.path
        );
    }
    if report.failures == 0 {
        let _ = writeln!(out, "size-check: PASS");
    } else {
        let _ = writeln!(
            out,
            "size-check: FAIL ({} budget violation(s))",
            report.failures
        );
    }
    out
}

#[expect(
    clippy::cast_precision_loss,
    reason = "MiB display formatting only requires 2 decimal places of precision."
)]
fn bytes_to_mib(bytes: u64) -> f64 {
    (bytes as f64) / (1024.0 * 1024.0)
}

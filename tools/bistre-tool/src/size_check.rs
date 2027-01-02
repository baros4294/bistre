//! Desktop binary and release bundle size ratchet checks (`bistre-tool size-check`).

use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::io_util::{dir_file_sizes, file_size_bytes};

/// Maximum number of largest files reported when a directory is over budget or fails.
pub const TOP_FILES_LIMIT: usize = 15;

/// Default desktop artifact budgets (bytes) used when `.guard/size_baseline.json` is absent
/// in an isolated synthetic test directory.
pub const DESKTOP_DAEMON_BUDGET_BYTES: u64 = 5_888 * 1024; // 5.75 MiB
pub const DESKTOP_DAEMON_HARD_FAIL_BYTES: u64 = 6_144 * 1024; // 6.0 MiB
pub const DESKTOP_FFI_BUDGET_BYTES: u64 = 2_048 * 1024; // 2.0 MiB
pub const DESKTOP_FFI_HARD_FAIL_BYTES: u64 = 2_560 * 1024; // 2.5 MiB
pub const DESKTOP_APP_SO_BUDGET_BYTES: u64 = 8_192 * 1024; // 8.0 MiB
pub const DESKTOP_APP_SO_HARD_FAIL_BYTES: u64 = 8_704 * 1024; // 8.5 MiB
pub const DESKTOP_BUNDLE_BUDGET_BYTES: u64 = 33 * 1024 * 1024; // 33.0 MiB
pub const DESKTOP_BUNDLE_HARD_FAIL_BYTES: u64 = 38 * 1024 * 1024; // 38.0 MiB

#[derive(Debug, Deserialize)]
struct ArtifactBaselineEntry {
    budget_bytes: u64,
    hard_fail_bytes: u64,
}

#[derive(Debug, Deserialize)]
struct SizeBaselineFile {
    #[serde(default)]
    linux: std::collections::BTreeMap<String, ArtifactBaselineEntry>,
    #[serde(default)]
    windows: std::collections::BTreeMap<String, ArtifactBaselineEntry>,
    #[serde(default)]
    android: std::collections::BTreeMap<String, ArtifactBaselineEntry>,
}

fn parse_baseline_file(path: &Path) -> Result<Option<SizeBaselineFile>, String> {
    let Some(raw) = crate::io_util::read_string_opt(path) else {
        return Ok(None);
    };
    serde_json::from_str::<SizeBaselineFile>(&raw)
        .map(Some)
        .map_err(|err| format!("invalid {}: {err}", path.display()))
}

fn find_baseline_from_cwd() -> Result<Option<SizeBaselineFile>, String> {
    let Ok(mut dir) = std::env::current_dir() else {
        return Ok(None);
    };
    for _ in 0..6 {
        let candidate = dir.join(".guard/size_baseline.json");
        if let Some(parsed) = parse_baseline_file(&candidate)? {
            return Ok(Some(parsed));
        }
        if !dir.pop() {
            break;
        }
    }
    Ok(None)
}

fn apply_desktop_map(
    budgets: &mut [SizeBudget; 4],
    parsed: &SizeBaselineFile,
    platform: TargetPlatform,
) {
    let map = match platform {
        TargetPlatform::Linux => &parsed.linux,
        TargetPlatform::Windows => &parsed.windows,
    };
    for b in budgets {
        if let Some(entry) = map.get(b.name) {
            b.budget_bytes = entry.budget_bytes;
            b.hard_fail_bytes = entry.hard_fail_bytes;
        }
    }
}

/// Loads `.guard/size_baseline.json` overrides for `platform` when present under `repo_root`.
pub fn load_desktop_budgets(
    repo_root: &Path,
    platform: TargetPlatform,
) -> Result<[SizeBudget; 4], String> {
    let mut budgets = desktop_budgets(platform);
    let path = repo_root.join(".guard/size_baseline.json");
    if let Some(parsed) = parse_baseline_file(&path)? {
        apply_desktop_map(&mut budgets, &parsed, platform);
    }
    Ok(budgets)
}

/// Applies an optional `.guard/size_baseline.json` `android.<name>` override when invoked from
/// inside the repository tree, failing closed if the baseline JSON is malformed.
pub(crate) fn apply_android_baseline_override(
    mut budget: SizeBudget,
) -> Result<SizeBudget, String> {
    if let Some(parsed) = find_baseline_from_cwd()?
        && let Some(entry) = parsed.android.get(budget.name)
    {
        budget.budget_bytes = entry.budget_bytes;
        budget.hard_fail_bytes = entry.hard_fail_bytes;
    }
    Ok(budget)
}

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

/// Largest individual file entry reported when a directory size check is over budget or fails.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileSizeEntry {
    pub path: String,
    pub bytes: u64,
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub top_files: Vec<FileSizeEntry>,
}

/// Complete `bistre-tool size-check` report.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SizeReport {
    pub platform: TargetPlatform,
    pub measurements: Vec<SizeMeasurement>,
    pub failures: usize,
}

/// Returns the committed desktop binary and bundle budgets for `platform`.
pub const fn desktop_budgets(platform: TargetPlatform) -> [SizeBudget; 4] {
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
                name: "app_so",
                relative_path: "apps/bistre_app/build/linux/x64/release/bundle/lib/libapp.so",
                is_dir: false,
                budget_bytes: DESKTOP_APP_SO_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_APP_SO_HARD_FAIL_BYTES,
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
                name: "app_so",
                relative_path: "apps/bistre_app/build/windows/x64/runner/Release/data/app.so",
                is_dir: false,
                budget_bytes: DESKTOP_APP_SO_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_APP_SO_HARD_FAIL_BYTES,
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
        top_files: Vec::new(),
    }
}

/// Returns up to `limit` largest regular files under `dir`, sorted descending by size.
pub fn top_directory_files(dir: &Path, limit: usize) -> Result<Vec<FileSizeEntry>, String> {
    let (_, mut entries) = dir_file_sizes(dir)?;
    Ok(select_top_files(&mut entries, limit))
}

fn select_top_files(entries: &mut Vec<(String, u64)>, limit: usize) -> Vec<FileSizeEntry> {
    entries.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    entries.truncate(limit);
    entries
        .drain(..)
        .map(|(path, bytes)| FileSizeEntry { path, bytes })
        .collect()
}

/// Measures all desktop release artifacts under `repo_root` for `platform`, loading
/// `.guard/size_baseline.json` when present.
pub fn run_size_check(repo_root: &Path, platform: TargetPlatform) -> Result<SizeReport, String> {
    let budgets = load_desktop_budgets(repo_root, platform)?;
    let mut measurements = Vec::with_capacity(budgets.len());
    let mut failures = 0_usize;

    for budget in &budgets {
        let full_path = repo_root.join(budget.relative_path);
        let m = if budget.is_dir {
            let (bytes, mut entries) = dir_file_sizes(&full_path)?;
            let mut m = evaluate_size(budget, bytes);
            if matches!(m.status, SizeStatus::Over | SizeStatus::Fail) {
                m.top_files = select_top_files(&mut entries, TOP_FILES_LIMIT);
            }
            m
        } else {
            let bytes = file_size_bytes(&full_path)?;
            evaluate_size(budget, bytes)
        };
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

/// Returns staged bundle-relative artifact budgets for `platform` when checking an installed or staged directory.
pub const fn staged_bundle_budgets(platform: TargetPlatform) -> [SizeBudget; 4] {
    match platform {
        TargetPlatform::Linux => [
            SizeBudget {
                name: "binary_bistre_daemon",
                relative_path: "bistre-daemon",
                is_dir: false,
                budget_bytes: DESKTOP_DAEMON_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_DAEMON_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "binary_bistre_ffi",
                relative_path: "lib/libbistre_ffi.so",
                is_dir: false,
                budget_bytes: DESKTOP_FFI_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_FFI_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "app_so",
                relative_path: "lib/libapp.so",
                is_dir: false,
                budget_bytes: DESKTOP_APP_SO_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_APP_SO_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "release_bundle_linux",
                relative_path: ".",
                is_dir: true,
                budget_bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES,
            },
        ],
        TargetPlatform::Windows => [
            SizeBudget {
                name: "binary_bistre_daemon",
                relative_path: "bistre-daemon.exe",
                is_dir: false,
                budget_bytes: DESKTOP_DAEMON_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_DAEMON_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "binary_bistre_ffi",
                relative_path: "bistre_ffi.dll",
                is_dir: false,
                budget_bytes: DESKTOP_FFI_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_FFI_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "app_so",
                relative_path: "data/app.so",
                is_dir: false,
                budget_bytes: DESKTOP_APP_SO_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_APP_SO_HARD_FAIL_BYTES,
            },
            SizeBudget {
                name: "release_bundle_windows",
                relative_path: ".",
                is_dir: true,
                budget_bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
                hard_fail_bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES,
            },
        ],
    }
}

/// Measures all desktop release artifacts inside a staged/installed `bundle_dir` (e.g. `/opt/bistre`).
///
/// Excludes the separately budgeted daemon and FFI binaries from the Flutter bundle directory total
/// so the bundle ratchet matches `run_size_check` against the unstaged Flutter release output.
pub fn run_size_check_bundle(
    bundle_dir: &Path,
    platform: TargetPlatform,
) -> Result<SizeReport, String> {
    let mut budgets = staged_bundle_budgets(platform);
    if let Some(parsed) = find_baseline_from_cwd()? {
        apply_desktop_map(&mut budgets, &parsed, platform);
    }
    let excluded_bins = [budgets[0].relative_path, budgets[1].relative_path];
    let mut measurements = Vec::with_capacity(budgets.len());
    let mut failures = 0_usize;

    for budget in &budgets {
        let m = if budget.is_dir {
            let (_, all_entries) = dir_file_sizes(bundle_dir)?;
            let mut filtered: Vec<(String, u64)> = all_entries
                .into_iter()
                .filter(|(rel, _)| !excluded_bins.contains(&rel.as_str()))
                .collect();
            let bytes = filtered
                .iter()
                .fold(0_u64, |acc, (_, sz)| acc.saturating_add(*sz));
            let mut m = evaluate_size(budget, bytes);
            m.path = bundle_dir.display().to_string();
            if matches!(m.status, SizeStatus::Over | SizeStatus::Fail) {
                m.top_files = select_top_files(&mut filtered, TOP_FILES_LIMIT);
            }
            m
        } else {
            let full_path = bundle_dir.join(budget.relative_path);
            let bytes = file_size_bytes(&full_path)?;
            let mut m = evaluate_size(budget, bytes);
            m.path = full_path.display().to_string();
            m
        };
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
    let mut out = format!("bistre-tool size-check ({})\n", report.platform.as_str());
    for m in &report.measurements {
        let tag = match m.status {
            SizeStatus::Ok => "OK  ",
            SizeStatus::Over => "OVER",
            SizeStatus::Fail => "FAIL",
        };
        let kib = m.bytes / 1024;
        let budget_kib = m.budget_bytes / 1024;
        let fail_kib = m.hard_fail_bytes / 1024;
        crate::scan_util::push_fmt(
            &mut out,
            format_args!(
                "  {tag} {:<24} {:>8} KiB ({:.2} MiB) [budget {} KiB, hard-fail {} KiB] ({})\n",
                m.name,
                kib,
                bytes_to_mib(m.bytes),
                budget_kib,
                fail_kib,
                m.path
            ),
        );
        if matches!(m.status, SizeStatus::Over | SizeStatus::Fail) && !m.top_files.is_empty() {
            crate::scan_util::push_fmt(
                &mut out,
                format_args!("    top {} files in {}:\n", m.top_files.len(), m.path),
            );
            for entry in &m.top_files {
                crate::scan_util::push_fmt(
                    &mut out,
                    format_args!(
                        "      {:>8} KiB ({:.2} MiB)  {}\n",
                        entry.bytes / 1024,
                        bytes_to_mib(entry.bytes),
                        entry.path
                    ),
                );
            }
        }
    }
    if report.failures == 0 {
        out.push_str("size-check: PASS\n");
    } else {
        crate::scan_util::push_fmt(
            &mut out,
            format_args!(
                "size-check: FAIL ({} budget violation(s))\n",
                report.failures
            ),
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

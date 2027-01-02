//! Android release APK verification (`bistre-tool verify-apk`).
//!
//! Enforces Android APK hard-fail size budgets, stripped Flutter assets, 16 KiB ELF64
//! `PT_LOAD` alignment, `zipalign -c -P 16 4`, and `REQUEST_INSTALL_PACKAGES` permission
//! using pure-Rust ZIP central-directory inspection (`apk_zip`), `size_check`, and `elf`.

use std::fs::File;
use std::path::{Path, PathBuf};

use crate::apk_zip;
use crate::elf::verify_apk_elf_entries;
use crate::io_util::{file_size_bytes, path_is_file, run_program};
use crate::size_check::{SizeBudget, SizeStatus, apply_android_baseline_override, evaluate_size};

/// Hard-fail Android APK size budget (`25.0 MiB`).
pub const ANDROID_APK_HARD_FAIL_BYTES: u64 = 25 * 1024 * 1024;
/// Hard-fail `libbistre_ffi.so` (`arm64-v8a`) size budget (`4.0 MiB`).
pub const ANDROID_FFI_SO_HARD_FAIL_BYTES: u64 = 4 * 1024 * 1024;
/// Soft-warning `libapp.so` (`arm64-v8a`) size budget (`7.0 MiB`).
pub const ANDROID_APP_SO_BUDGET_BYTES: u64 = 7 * 1024 * 1024;
/// Hard-fail `libapp.so` (`arm64-v8a`) size budget (`7.2 MiB`).
pub const ANDROID_APP_SO_HARD_FAIL_BYTES: u64 = 7_548_928;

const FFI_SO_ENTRY: &str = "lib/arm64-v8a/libbistre_ffi.so";
const APP_SO_ENTRY: &str = "lib/arm64-v8a/libapp.so";

/// Flutter assets that release APKs must strip.
pub const STRIPPED_FLUTTER_ASSETS: &[&str] = &[
    "assets/flutter_assets/NOTICES.Z",
    "assets/flutter_assets/shaders/ink_sparkle.frag",
    "assets/flutter_assets/shaders/stretch_effect.frag",
];

const APK_BUDGET: SizeBudget = SizeBudget {
    name: "android_apk",
    relative_path: "app-release.apk",
    is_dir: false,
    budget_bytes: ANDROID_APK_HARD_FAIL_BYTES,
    hard_fail_bytes: ANDROID_APK_HARD_FAIL_BYTES,
};

const FFI_SO_BUDGET: SizeBudget = SizeBudget {
    name: "libbistre_ffi.so",
    relative_path: FFI_SO_ENTRY,
    is_dir: false,
    budget_bytes: ANDROID_FFI_SO_HARD_FAIL_BYTES,
    hard_fail_bytes: ANDROID_FFI_SO_HARD_FAIL_BYTES,
};

const APP_SO_BUDGET: SizeBudget = SizeBudget {
    name: "libapp.so",
    relative_path: APP_SO_ENTRY,
    is_dir: false,
    budget_bytes: ANDROID_APP_SO_BUDGET_BYTES,
    hard_fail_bytes: ANDROID_APP_SO_HARD_FAIL_BYTES,
};

/// External Android build-tools binary overrides and mode flags for `verify-apk`.
#[derive(Debug, Clone, Default)]
pub struct VerifyApkOptions {
    pub zipalign_bin: Option<PathBuf>,
    pub aapt2_bin: Option<PathBuf>,
    /// Skips `APK` and `libbistre_ffi.so` shipping size caps when Rust FFI is built with `--ci-fast`,
    /// while still enforcing `libapp.so`, stripped assets, 16 KiB ELF alignment, `zipalign`, and `aapt2`.
    pub ci_fast: bool,
}

/// Complete report from `bistre-tool verify-apk`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApkVerifyReport {
    pub lines: Vec<String>,
    pub errors: Vec<String>,
}

impl ApkVerifyReport {
    #[must_use]
    pub fn failures(&self) -> usize {
        self.errors.len()
    }
}

fn resolve_build_tool(override_path: Option<&Path>, tool_name: &str) -> Result<PathBuf, String> {
    let path = if let Some(explicit) = override_path {
        explicit.to_path_buf()
    } else {
        let android_home = std::env::var("ANDROID_HOME")
            .map_err(|_| format!("ANDROID_HOME is required to locate `{tool_name}`"))?;
        let build_tools = std::env::var("ANDROID_BUILD_TOOLS")
            .map_err(|_| format!("ANDROID_BUILD_TOOLS is required to locate `{tool_name}`"))?;
        let file_name = if cfg!(windows) {
            format!("{tool_name}.exe")
        } else {
            tool_name.to_owned()
        };
        PathBuf::from(android_home)
            .join("build-tools")
            .join(build_tools)
            .join(file_name)
    };
    if !path_is_file(&path) {
        return Err(format!(
            "Android build-tool `{tool_name}` not found at {}",
            path.display()
        ));
    }
    Ok(path)
}

#[expect(
    clippy::cast_precision_loss,
    reason = "Human-readable KiB headroom formatting only needs 1 decimal place."
)]
fn format_headroom_kib(bytes: u64, hard_fail_bytes: u64) -> String {
    if bytes <= hard_fail_bytes {
        let rem_kib = (hard_fail_bytes - bytes) as f64 / 1024.0;
        format!("+{rem_kib:.1} KiB headroom")
    } else {
        let over_kib = (bytes - hard_fail_bytes) as f64 / 1024.0;
        format!("-{over_kib:.1} KiB over cap")
    }
}

fn check_so_budget(
    entries: &[apk_zip::ZipEntry],
    entry_path: &str,
    budget: &SizeBudget,
    label: &str,
    apk_display: &str,
    enforce_cap: bool,
    report: &mut ApkVerifyReport,
) {
    let Some(entry) = entries.iter().find(|e| e.name == entry_path) else {
        report
            .errors
            .push(format!("ERROR: {} missing from {apk_display}", budget.name));
        return;
    };
    let measurement = evaluate_size(budget, entry.uncomp_size);
    let headroom = format_headroom_kib(measurement.bytes, budget.hard_fail_bytes);
    report.lines.push(format!(
        "{} size ({apk_display}): {} bytes ({headroom} vs {label} cap)",
        budget.name, measurement.bytes
    ));
    if enforce_cap && measurement.status == SizeStatus::Over {
        report.lines.push(format!(
            "WARN: {} exceeds soft warning budget ({} > {} bytes; {headroom})",
            budget.name, measurement.bytes, budget.budget_bytes
        ));
    }
    if enforce_cap && measurement.status == SizeStatus::Fail {
        report.errors.push(format!(
            "ERROR: {} exceeds {label} hard-fail budget ({} bytes)",
            budget.name, measurement.bytes
        ));
    }
}

fn verify_apk_archive_contents(
    apk_path: &Path,
    ci_fast: bool,
    report: &mut ApkVerifyReport,
) -> Result<(), String> {
    let apk_budget = apply_android_baseline_override(APK_BUDGET)?;
    let ffi_budget = apply_android_baseline_override(FFI_SO_BUDGET)?;
    let app_budget = apply_android_baseline_override(APP_SO_BUDGET)?;
    let apk_display = apk_path.display().to_string();
    let apk_bytes = file_size_bytes(apk_path)?;
    let apk_measurement = evaluate_size(&apk_budget, apk_bytes);
    let apk_headroom = format_headroom_kib(apk_bytes, apk_budget.hard_fail_bytes);
    report.lines.push(format!(
        "APK size ({apk_display}): {apk_bytes} bytes ({apk_headroom} vs 25.0 MiB cap)"
    ));
    if !ci_fast && apk_measurement.status == SizeStatus::Fail {
        report.errors.push(format!(
            "ERROR: {apk_display} exceeds 25.0 MiB hard-fail budget ({apk_bytes} bytes)"
        ));
    }

    let mut file =
        File::open(apk_path).map_err(|err| format!("failed to open APK {apk_display}: {err}"))?;
    let (file_len, entries) = apk_zip::read_entries(&mut file)
        .map_err(|err| format!("invalid APK/ZIP {apk_display}: {err}"))?;

    check_so_budget(
        &entries,
        FFI_SO_ENTRY,
        &ffi_budget,
        "4.0 MiB",
        &apk_display,
        !ci_fast,
        report,
    );
    check_so_budget(
        &entries,
        APP_SO_ENTRY,
        &app_budget,
        "7.2 MiB",
        &apk_display,
        true,
        report,
    );

    for stripped_asset in STRIPPED_FLUTTER_ASSETS {
        if entries.iter().any(|e| e.name == *stripped_asset) {
            report
                .errors
                .push(format!("ERROR: release APK must strip {stripped_asset}"));
        }
    }

    let elf_results = verify_apk_elf_entries(&mut file, file_len, &entries);
    if elf_results.is_empty() {
        report.errors.push(format!(
            "ERROR: {apk_display} contains no lib/arm64-v8a/*.so"
        ));
    }
    for res in &elf_results {
        report.lines.push(res.describe());
        if !res.is_valid() {
            report.errors.push(format!(
                "ERROR: ELF 16 KiB alignment check failed: {}",
                res.describe()
            ));
        }
    }
    Ok(())
}

/// Runs pure-Rust APK budget, stripped-asset, and 16 KiB ELF checks without external tools.
pub fn verify_apk_archive_only(apk_path: &Path) -> Result<ApkVerifyReport, String> {
    verify_apk_archive_mode(apk_path, false)
}

/// Runs pure-Rust APK archive checks with optional `--ci-fast` mode (enforcing `libapp.so` while
/// skipping shipping `APK` and `libbistre_ffi.so` caps).
pub fn verify_apk_archive_mode(apk_path: &Path, ci_fast: bool) -> Result<ApkVerifyReport, String> {
    let mut report = ApkVerifyReport {
        lines: Vec::new(),
        errors: Vec::new(),
    };
    verify_apk_archive_contents(apk_path, ci_fast, &mut report)?;
    Ok(report)
}

/// Runs full Android APK verification: pure-Rust size/asset/ELF checks plus `zipalign` and `aapt2`.
pub fn verify_apk(apk_path: &Path, opts: &VerifyApkOptions) -> Result<ApkVerifyReport, String> {
    let zipalign = resolve_build_tool(opts.zipalign_bin.as_deref(), "zipalign")?;
    let aapt2 = resolve_build_tool(opts.aapt2_bin.as_deref(), "aapt2")?;
    let apk_str = apk_path
        .to_str()
        .ok_or_else(|| format!("non-UTF-8 APK path: {}", apk_path.display()))?;

    let mut report = ApkVerifyReport {
        lines: Vec::new(),
        errors: Vec::new(),
    };
    verify_apk_archive_contents(apk_path, opts.ci_fast, &mut report)?;

    let zipalign_out = run_program(&zipalign, &["-c", "-P", "16", "4", apk_str])?;
    if zipalign_out.status.success() {
        report
            .lines
            .push(format!("OK   zipalign -c -P 16 4 {apk_str}"));
    } else {
        let stderr = String::from_utf8_lossy(&zipalign_out.stderr);
        let detail = stderr.trim();
        report.errors.push(if detail.is_empty() {
            format!("ERROR: zipalign failed for {apk_str}")
        } else {
            format!("ERROR: zipalign failed for {apk_str}: {detail}")
        });
    }

    let aapt2_out = run_program(&aapt2, &["dump", "permissions", apk_str])?;
    if aapt2_out.status.success() {
        let perms = String::from_utf8_lossy(&aapt2_out.stdout);
        if perms.contains("REQUEST_INSTALL_PACKAGES") {
            report
                .lines
                .push("OK   aapt2 permissions include REQUEST_INSTALL_PACKAGES".to_owned());
        } else {
            report
                .errors
                .push("ERROR: direct GitHub APK must declare REQUEST_INSTALL_PACKAGES".to_owned());
        }
    } else {
        let stderr = String::from_utf8_lossy(&aapt2_out.stderr);
        report.errors.push(format!(
            "ERROR: aapt2 dump permissions failed for {apk_str}: {}",
            stderr.trim()
        ));
    }

    Ok(report)
}

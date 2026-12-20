//! Cross-file architecture sprawl, skill supply-chain, and single-source-of-truth gates.

use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, read_string_opt};
use crate::guard::policy_lock::{MAX_ENGINE_CLIENT_METHODS, MAX_FOLIO_CONTROLLER_LINES};
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::EXACT_GENERATED_FILES;

lazy_re!(RE_MEMMAP_ROOT, r"(?m)^\s*memmap2?\s*=");
lazy_re!(RE_PART_OF, r"(?m)^part of\s+");
lazy_re!(RE_ENGINE_FN, r"(?m)^\s*fn\s+[a-z_]");
lazy_re!(
    RE_SKILL_REMOTE,
    r"(?i)(?:curl|wget)\s+[^|\n]*\|\s*(?:sh|bash|zsh|pwsh|powershell)|https?://[^\s)]+/SKILL\.md"
);

/// Returns true when a Dart file under `apps/bistre_app/lib/` declares `part of`.
pub(crate) fn has_dart_part_of(rel: &str, text: &str) -> bool {
    rel.starts_with("apps/bistre_app/lib/")
        && has_ext_ci(rel, "dart")
        && !EXACT_GENERATED_FILES.contains(&rel)
        && text.contains("part of")
        && RE_PART_OF.as_ref().is_some_and(|re| re.is_match(text))
}

/// Checks cross-file sprawl, root Cargo mmap, skill supply chain, and single-source invariants.
pub(crate) fn check_cross_file_code_gates(
    repo_root: &Path,
    files: &[String],
    folio_lines: usize,
    part_of_files: &[String],
    findings: &mut Vec<Finding>,
) {
    if let Some(root_cargo) = read_string_opt(&repo_root.join("Cargo.toml"))
        && RE_MEMMAP_ROOT
            .as_ref()
            .is_some_and(|re| re.is_match(&root_cargo))
    {
        findings.push(Finding::error(
            "Cargo.toml",
            1,
            "mmap-ban",
            "Cargo.toml declares a memmap workspace dependency.",
            "Remove memmap from root Cargo.toml.",
        ));
    }
    for rel in part_of_files {
        findings.push(Finding::error(
            rel,
            1,
            "sprawl",
            "adds a new `part of` file; extract a standalone class or notifier instead.",
            "Extract a standalone class/widget instead of adding `part of` files.",
        ));
    }
    if folio_lines > MAX_FOLIO_CONTROLLER_LINES {
        findings.push(Finding::error(
            "apps/bistre_app/lib/features/shell/controller/folio_controller.dart",
            1,
            "sprawl",
            format!("FolioController totals {folio_lines} lines (> {MAX_FOLIO_CONTROLLER_LINES} ratchet); extract domain state into a separate controller."),
            "Extract domain state out of FolioController into a separate controller.",
        ));
    }
    if let Some(client_text) =
        read_string_opt(&repo_root.join("crates/bistre-core/src/engine/engine_client.rs"))
    {
        let methods = RE_ENGINE_FN
            .as_ref()
            .map_or(0, |re| re.find_iter(&client_text).count());
        if methods > MAX_ENGINE_CLIENT_METHODS {
            findings.push(Finding::error(
                "crates/bistre-core/src/engine/engine_client.rs",
                1,
                "sprawl",
                format!("EngineClient defines {methods} trait methods (> {MAX_ENGINE_CLIENT_METHODS} ratchet); group related commands into a typed request struct."),
                "Group related RPC commands into typed request structs.",
            ));
        }
    }
    check_skills_and_single_source(repo_root, files, findings);
    check_win_theme_and_planner(repo_root, findings);
}

fn check_skills_and_single_source(repo_root: &Path, files: &[String], findings: &mut Vec<Finding>) {
    let ota_url = [
        "baros4294/bistre/",
        "releases/latest/download/manifest.json",
    ]
    .concat();
    for rel in files {
        if rel.starts_with(".agents/skills/") && rel.ends_with("/SKILL.md") {
            if let Some(text) = read_string_opt(&repo_root.join(rel)) {
                for (i, line) in text.split('\n').enumerate() {
                    if RE_SKILL_REMOTE.as_ref().is_some_and(|re| re.is_match(line)) {
                        findings.push(Finding::error(
                            rel,
                            i + 1,
                            "skill-security",
                            "references remote shell execution or remote SKILL.md fetch; keep skills repo-local and reviewed.",
                            "Keep skill instructions repo-local and remove remote pipe-to-shell commands.",
                        ));
                    }
                }
            }
        } else if rel.starts_with(".github/scripts/") && has_ext_ci(rel, "sh") {
            if let Some(text) = read_string_opt(&repo_root.join(rel))
                && text.contains("curl ")
                && !text.contains("sha256sum")
            {
                findings.push(Finding::error(
                    rel,
                    1,
                    "ci-security",
                    "downloads via curl without `sha256sum` integrity verification.",
                    "Verify every curl download with a pinned sha256sum check.",
                ));
            }
        } else if (has_ext_ci(rel, "rs") || has_ext_ci(rel, "dart"))
            && rel != "crates/bistre-protocol/src/settings.rs"
            && rel != "tools/bistre_guard/lib/static_gates.dart"
            && rel != "tools/bistre-lint-ast/src/guard/gates/sprawl_gates.rs"
            && !rel.contains("_test")
            && !rel.starts_with("docs/")
            && let Some(raw) = read_string_opt(&repo_root.join(rel))
            && raw.contains(&ota_url)
        {
            let src = if has_ext_ci(rel, "rs") {
                strip_rust_cfg_test_blocks(&raw)
            } else {
                raw
            };
            if src.contains(&ota_url) {
                findings.push(Finding::error(
                    rel,
                    1,
                    "single-source",
                    "hardcodes OTA manifest URL; import DEFAULT_OTA_MANIFEST_URL from bistre-protocol.",
                    "Import DEFAULT_OTA_MANIFEST_URL from bistre-protocol instead of duplicating it.",
                ));
            }
        }
    }
}

fn check_win_theme_and_planner(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let (Some(cpp), Some(theme)) = (
        read_string_opt(&repo_root.join("apps/bistre_app/windows/runner/flutter_window.cpp")),
        read_string_opt(&repo_root.join("apps/bistre_app/lib/design/theme/bistre_theme.dart")),
    ) {
        let cpp_upper = cpp.to_ascii_uppercase();
        let theme_upper = theme.to_ascii_uppercase();
        for hex in ["F6EFE2", "24160E", "D8C8B2"] {
            let needle = format!("0X{hex}");
            if cpp_upper.contains(&needle) && !theme_upper.contains(hex) {
                findings.push(Finding::error(
                    "apps/bistre_app/windows/runner/flutter_window.cpp",
                    1,
                    "single-source",
                    format!("flutter_window.cpp fallback color 0x{hex} drifted from bistre_theme.dart parchmentDay."),
                    "Keep Windows runner fallback colors synchronized with bistre_theme.dart.",
                ));
            }
        }
    }
    if let Some(planner) =
        read_string_opt(&repo_root.join("tools/bistre_guard/scripts/ci_planner.py"))
        && (!planner.contains("has_ffi_boundary") || !planner.contains("touches_android_cfg"))
    {
        findings.push(Finding::error(
            "tools/bistre_guard/scripts/ci_planner.py",
            1,
            "ci-security",
            "ci_planner.py must escalate FFI/ABI and Android platform-cfg edits to `android-arm64-16kb`.",
            "Ensure ci_planner.py keeps FFI and Android cfg escalation checks.",
        ));
    }
}

//! Spec 11 runtime budget & CI routing rules plus cross-doc Android FGS parity checks.

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, line_number_at};

use super::extractors::{
    ci_planner_has_targeted_script_routing, extract_dart_const_mib, extract_dart_image_cache_mib,
    find_line_containing, parse_bistre_service_fgs_type, parse_const_int, parse_u64_digits,
};
use super::rules_core_ast::SPEC_04_PATH;
use super::{DocCache, push_err, push_parse_error};

pub(super) const SPEC_11_PATH: &str = "docs/specs/11-performance-and-budgets.md";
const ADR_0012_PATH: &str = "docs/adr/adr-0012-android-fgs-run-scoped.md";
const ADR_0013_PATH: &str = "docs/adr/adr-0013-sleep-immunity-and-active-scoped-daemon.md";

const IPC_SERVER_SRC: &str = "crates/bistre-daemon/src/ipc_server.rs";
const MAIN_DART_SRC: &str = "apps/bistre_app/lib/main.dart";
const FOLIO_BOOT_SRC: &str =
    "apps/bistre_app/lib/features/shell/controller/folio_controller_boot.dart";
const HOST_MEMORY_SRC: &str = "apps/bistre_app/lib/platform/host_memory.dart";
const ANDROID_MANIFEST_SRC: &str = "apps/bistre_app/android/app/src/main/AndroidManifest.xml";
const CI_PLANNER_SRC: &str = "tools/bistre_guard/scripts/ci_planner.py";

const FGS_REQUIRED_DOCS: &[&str] = &[SPEC_04_PATH, SPEC_11_PATH, ADR_0012_PATH, ADR_0013_PATH];

lazy_re!(
    RE_SPEC11_IPC_CONN,
    r"at most\s+(\d+)\s+concurrent IPC connections"
);
lazy_re!(
    RE_SPEC11_IMAGE_CACHE,
    r"imageCache`\s+caps at\s+(\d+)\s+MiB\s*\((\d+)\s+MiB\s+in low-memory mode\)"
);
lazy_re!(
    RE_SPEC11_SKIA_CACHE,
    r"Skia GPU resource cache at\s+(\d+)\s+MiB\s*\((\d+)\s+MiB\s+on normal hosts"
);

pub(super) fn run_runtime_and_fgs_rules(
    docs: &mut DocCache<'_>,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    check_spec11_runtime_budgets(docs, findings);
    check_spec11_ci_routing(docs, findings);
    check_android_fgs_across_docs(docs, files, findings);
}

fn check_spec11_runtime_budgets(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let Some(spec11) = docs.get_owned(SPEC_11_PATH) else {
        return;
    };
    check_spec11_ipc_connections(docs, &spec11, findings);
    check_spec11_image_cache(docs, &spec11, findings);
    check_spec11_skia_cache(docs, &spec11, findings);
}

fn check_spec11_ipc_connections(
    docs: &mut DocCache<'_>,
    spec11: &str,
    findings: &mut Vec<Finding>,
) {
    let Some(ipc_src) = docs.get_owned(IPC_SERVER_SRC) else {
        return;
    };
    let Some(expected) = parse_const_int(&ipc_src, "MAX_IPC_CONNECTIONS") else {
        push_parse_error(IPC_SERVER_SRC, "MAX_IPC_CONNECTIONS", findings);
        return;
    };
    let actual_match = RE_SPEC11_IPC_CONN
        .as_ref()
        .and_then(|re| re.captures(spec11))
        .and_then(|c| c.get(1));
    match actual_match {
        Some(m) => {
            if parse_u64_digits(m.as_str()) != Some(expected) {
                push_err(
                    SPEC_11_PATH,
                    line_number_at(spec11, m.start()),
                    format!(
                        "Spec 11 documents {} concurrent IPC connections, but `{IPC_SERVER_SRC}` sets `MAX_IPC_CONNECTIONS = {expected}`.",
                        m.as_str()
                    ),
                    format!("Update Spec 11 to cite {expected} concurrent IPC connections."),
                    findings,
                );
            }
        }
        None => push_err(
            SPEC_11_PATH,
            1,
            format!(
                "Spec 11 is missing `at most {expected} concurrent IPC connections` matching `{IPC_SERVER_SRC}`."
            ),
            format!("Document `at most {expected} concurrent IPC connections` in Spec 11."),
            findings,
        ),
    }
}

fn check_spec11_image_cache(docs: &mut DocCache<'_>, spec11: &str, findings: &mut Vec<Finding>) {
    let (Some(main_src), Some(boot_src)) = (
        docs.get_owned(MAIN_DART_SRC),
        docs.get_owned(FOLIO_BOOT_SRC),
    ) else {
        return;
    };
    let Some(normal_mib) = extract_dart_image_cache_mib(&main_src) else {
        push_parse_error(MAIN_DART_SRC, "imageCache.maximumSizeBytes", findings);
        return;
    };
    let Some(low_mib) = extract_dart_image_cache_mib(&boot_src) else {
        push_parse_error(FOLIO_BOOT_SRC, "imageCache.maximumSizeBytes", findings);
        return;
    };
    let caps = RE_SPEC11_IMAGE_CACHE
        .as_ref()
        .and_then(|re| re.captures(spec11));
    match caps {
        Some(c) => {
            let doc_normal = c.get(1).and_then(|m| parse_u64_digits(m.as_str()));
            let doc_low = c.get(2).and_then(|m| parse_u64_digits(m.as_str()));
            if doc_normal != Some(normal_mib) || doc_low != Some(low_mib) {
                let line = c.get(0).map_or(1, |m| line_number_at(spec11, m.start()));
                push_err(
                    SPEC_11_PATH,
                    line,
                    format!(
                        "Spec 11 documents `imageCache` caps {doc_normal:?}/{doc_low:?} MiB, but live Dart sets {normal_mib} MiB normal (`{MAIN_DART_SRC}`) and {low_mib} MiB low-memory (`{FOLIO_BOOT_SRC}`)."
                    ),
                    format!(
                        "Update Spec 11 `imageCache` caps to {normal_mib} MiB ({low_mib} MiB in low-memory mode)."
                    ),
                    findings,
                );
            }
        }
        None => push_err(
            SPEC_11_PATH,
            1,
            format!("Spec 11 is missing `imageCache` caps ({normal_mib} MiB / {low_mib} MiB)."),
            format!(
                "Document `imageCache` caps of {normal_mib} MiB ({low_mib} MiB in low-memory mode) in Spec 11."
            ),
            findings,
        ),
    }
}

fn check_spec11_skia_cache(docs: &mut DocCache<'_>, spec11: &str, findings: &mut Vec<Finding>) {
    let Some(host_src) = docs.get_owned(HOST_MEMORY_SRC) else {
        return;
    };
    let Some(normal_mib) = extract_dart_const_mib(&host_src, "kGpuResourceCacheNormalBytes") else {
        push_parse_error(HOST_MEMORY_SRC, "kGpuResourceCacheNormalBytes", findings);
        return;
    };
    let Some(low_mib) = extract_dart_const_mib(&host_src, "kGpuResourceCacheLowMemoryBytes") else {
        push_parse_error(HOST_MEMORY_SRC, "kGpuResourceCacheLowMemoryBytes", findings);
        return;
    };
    let caps = RE_SPEC11_SKIA_CACHE
        .as_ref()
        .and_then(|re| re.captures(spec11));
    match caps {
        Some(c) => {
            let doc_low = c.get(1).and_then(|m| parse_u64_digits(m.as_str()));
            let doc_normal = c.get(2).and_then(|m| parse_u64_digits(m.as_str()));
            if doc_low != Some(low_mib) || doc_normal != Some(normal_mib) {
                let line = c.get(0).map_or(1, |m| line_number_at(spec11, m.start()));
                push_err(
                    SPEC_11_PATH,
                    line,
                    format!(
                        "Spec 11 documents Skia GPU cache caps {doc_low:?}/{doc_normal:?} MiB, but `{HOST_MEMORY_SRC}` defines {low_mib} MiB low-memory and {normal_mib} MiB normal."
                    ),
                    format!(
                        "Update Spec 11 Skia GPU resource cache caps to {low_mib} MiB ({normal_mib} MiB on normal hosts)."
                    ),
                    findings,
                );
            }
        }
        None => push_err(
            SPEC_11_PATH,
            1,
            format!("Spec 11 is missing Skia GPU cache caps ({low_mib} MiB / {normal_mib} MiB)."),
            format!(
                "Document Skia GPU resource cache caps of {low_mib} MiB ({normal_mib} MiB on normal hosts) in Spec 11."
            ),
            findings,
        ),
    }
}

fn check_spec11_ci_routing(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let (Some(planner_src), Some(spec11)) =
        (docs.get_owned(CI_PLANNER_SRC), docs.get_owned(SPEC_11_PATH))
    else {
        return;
    };
    if !ci_planner_has_targeted_script_routing(&planner_src) {
        return;
    }
    if let Some(line) = find_line_containing(&spec11, "any `.github/` change runs everything") {
        push_err(
            SPEC_11_PATH,
            line,
            format!(
                "Spec 11 claims `any `.github/` change runs everything`, but `{CI_PLANNER_SRC}` routes mapped `.github/scripts/*` via `GITHUB_SCRIPT_JOBS`."
            ),
            "Update Spec 11 §6 to document targeted `GITHUB_SCRIPT_JOBS` routing for `.github/scripts/*`.",
            findings,
        );
    }
    if !spec11.contains("GITHUB_SCRIPT_JOBS") && !spec11.contains(".github/scripts/*") {
        let line = find_line_containing(&spec11, "Plan Affected Jobs").unwrap_or(1);
        push_err(
            SPEC_11_PATH,
            line,
            format!(
                "Spec 11 does not document targeted `.github/scripts/*` (`GITHUB_SCRIPT_JOBS`) routing from `{CI_PLANNER_SRC}`."
            ),
            "Document `GITHUB_SCRIPT_JOBS` targeted `.github/scripts/*` routing in Spec 11 §6.",
            findings,
        );
    }
}

fn check_android_fgs_across_docs(
    docs: &mut DocCache<'_>,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let Some(manifest) = docs.get_owned(ANDROID_MANIFEST_SRC) else {
        return;
    };
    let Some(fgs_type) = parse_bistre_service_fgs_type(&manifest) else {
        push_parse_error(
            ANDROID_MANIFEST_SRC,
            "BistreAgentService android:foregroundServiceType",
            findings,
        );
        return;
    };
    let expected_token = format!("`{fgs_type}`");
    for &doc_path in FGS_REQUIRED_DOCS {
        let Some(text) = docs.get_owned(doc_path) else {
            continue;
        };
        let matched = text
            .lines()
            .any(|line| line.contains("BistreAgentService") && line.contains(&expected_token));
        if !matched {
            let line = find_line_containing(&text, "BistreAgentService").unwrap_or(1);
            push_err(
                doc_path,
                line,
                format!(
                    "{doc_path} does not document BistreAgentService foregroundServiceType `{fgs_type}`."
                ),
                "Update the doc to match AndroidManifest.xml android:foregroundServiceType.",
                findings,
            );
        }
    }
    if fgs_type.contains("specialUse") {
        return;
    }
    let mut active_docs: Vec<String> = files
        .iter()
        .filter(|rel| {
            (rel.starts_with("docs/specs/") || rel.starts_with("docs/adr/"))
                && has_ext_ci(rel, "md")
        })
        .cloned()
        .collect();
    if active_docs.is_empty() {
        active_docs.extend(FGS_REQUIRED_DOCS.iter().map(|s| (*s).to_owned()));
    }
    for doc_path in active_docs {
        let Some(text) = docs.get_owned(&doc_path) else {
            continue;
        };
        for (idx, line) in text.lines().enumerate() {
            for stale in ["specialUse", "FOREGROUND_SERVICE_SPECIAL_USE"] {
                if line.contains(stale) {
                    push_err(
                        &doc_path,
                        idx + 1,
                        format!(
                            "{doc_path} cites removed Android FGS token `{stale}` (live manifest has `{fgs_type}`)."
                        ),
                        "Replace stale `specialUse` references with the live AndroidManifest.xml foregroundServiceType.",
                        findings,
                    );
                }
            }
        }
    }
}

//! Spec-to-code parity gate for Specs 00, 02, 03, and 04.
//!
//! Parses live runtime constants, Tier-0 tool classifications, and Android
//! `foregroundServiceType` attributes directly from source files and verifies
//! that architecture specs stay synchronized without stale/removed identifiers.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{lazy_re, line_number_at, read_string_opt};

const SPEC_00_PATH: &str = "docs/specs/00-architecture.md";
const SPEC_02_PATH: &str = "docs/specs/02-providers-wire-and-self-healing.md";
const SPEC_03_PATH: &str = "docs/specs/03-aio-registry-and-slots.md";
const SPEC_04_PATH: &str = "docs/specs/04-agent-harness-tools-and-mcp.md";

const IDLE_TIMEOUT_SRC: &str = "crates/bistre-core/src/providers/idle_timeout.rs";
const REGISTRY_SRC: &str = "crates/bistre-core/src/catalog/registry.rs";
const TURN_CONTEXT_SRC: &str = "crates/bistre-core/src/context/turn_context.rs";
const AGENT_TOOLS_SRC: &str = "crates/bistre-core/src/agent/agent_tools.rs";
const BG_TASKS_SRC: &str = "crates/bistre-core/src/agent/bg_tasks.rs";
const DISPATCH_SRC: &str = "crates/bistre-core/src/tools/dispatch.rs";
const ANDROID_MANIFEST_SRC: &str = "apps/bistre_app/android/app/src/main/AndroidManifest.xml";

const LEGACY_TIER0_ALIASES: &[&str] = &["fs_list", "diff"];

lazy_re!(
    RE_CONST_SECS,
    r"pub(?:\(crate\))?\s+const\s+([A-Z0-9_]+)\s*:\s*Duration\s*=\s*Duration::from_secs\(\s*([0-9_]+)\s*\)"
);
lazy_re!(
    RE_CONST_INT,
    r"pub(?:\(crate\))?\s+const\s+([A-Z0-9_]+)\s*:\s*(?:u32|u64|usize)\s*=\s*([0-9_]+)\s*;"
);
lazy_re!(RE_VALUE_AFTER, r"^\s*(?:\(\s*|=\s*`?)(\d+)");
lazy_re!(RE_VALUE_BEFORE, r"(\d+)\s*s?\s*\(\s*$");
lazy_re!(RE_DIRECT_MCP_PHRASE, r"past\s+(\d+)\s+direct\s+tools");
lazy_re!(
    RE_TIER0_ARM,
    r"(?s)match\s+tool_name\s*\{(.*?)=>\s*\{\s*ToolRiskTier::Tier0ReadOnly\s*\}"
);
lazy_re!(
    RE_SUBAGENT_TIER0,
    r#"(?s)"subagent_control"\s*=>\s*match\s+args\.get\("action"\)[^{]*\{([^}]*)=>[\s\n]*ToolRiskTier::Tier0ReadOnly"#
);
lazy_re!(
    RE_AGENT_MEMORY_TIER0,
    r#"(?s)"agent_memory"\s*=>\s*\{\s*if\s+matches!\s*\([^,]*,\s*Some\(([^)]*)\)\s*\)\s*\{\s*ToolRiskTier::Tier0ReadOnly"#
);
lazy_re!(RE_QUOTED_IDENT, r#""([a-z0-9_]+)""#);
lazy_re!(
    RE_BISTRE_SERVICE_BLOCK,
    r#"(?s)<service\b[^>]*android:name="\.BistreAgentService"[^>]*>"#
);
lazy_re!(
    RE_FGS_TYPE_ATTR,
    r#"android:foregroundServiceType="([^"]+)""#
);

pub(crate) fn check_spec_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_spec02_idle_timeouts(repo_root, findings);
    check_spec03_registry(repo_root, findings);
    check_spec04_constants(repo_root, findings);
    check_spec04_dispatch_and_tiers(repo_root, findings);
    check_spec04_android_manifest(repo_root, findings);
}

fn push_err(file: &str, line: usize, msg: String, fix: &str, findings: &mut Vec<Finding>) {
    findings.push(Finding::error(file, line, "spec-parity", msg, fix));
}

fn push_parse_error(src_path: &str, symbol: &str, findings: &mut Vec<Finding>) {
    push_err(
        src_path,
        1,
        format!("Could not parse tracked symbol `{symbol}` from {src_path}."),
        "Keep the tracked constant/attribute parseable or update spec_parity.rs.",
        findings,
    );
}

fn check_spec02_idle_timeouts(repo_root: &Path, findings: &mut Vec<Finding>) {
    let (Some(src), Some(spec)) = (
        read_string_opt(&repo_root.join(IDLE_TIMEOUT_SRC)),
        read_string_opt(&repo_root.join(SPEC_02_PATH)),
    ) else {
        return;
    };
    for name in [
        "IDLE_AWAITING_DEFAULT",
        "IDLE_AWAITING_HIGH_EFFORT",
        "IDLE_IN_THINKING",
        "IDLE_IN_VISIBLE_TEXT",
    ] {
        match parse_const_secs(&src, name) {
            Some(secs) => verify_spec_const_value(SPEC_02_PATH, &spec, name, secs, " s", findings),
            None => push_parse_error(IDLE_TIMEOUT_SRC, name, findings),
        }
    }
}

fn check_spec03_registry(repo_root: &Path, findings: &mut Vec<Finding>) {
    let (Some(src), Some(spec)) = (
        read_string_opt(&repo_root.join(REGISTRY_SRC)),
        read_string_opt(&repo_root.join(SPEC_03_PATH)),
    ) else {
        return;
    };
    match parse_const_int(&src, "PRICE_CACHE_FORMAT") {
        Some(v) => {
            verify_spec_const_value(SPEC_03_PATH, &spec, "PRICE_CACHE_FORMAT", v, "", findings);
        }
        None => push_parse_error(REGISTRY_SRC, "PRICE_CACHE_FORMAT", findings),
    }
}

fn check_spec04_constants(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(spec04) = read_string_opt(&repo_root.join(SPEC_04_PATH)) else {
        return;
    };
    if let Some(turn_src) = read_string_opt(&repo_root.join(TURN_CONTEXT_SRC)) {
        match parse_const_int(&turn_src, "UNLIMITED_RUN_STEPS") {
            Some(v) => verify_spec_const_value(
                SPEC_04_PATH,
                &spec04,
                "UNLIMITED_RUN_STEPS",
                v,
                "",
                findings,
            ),
            None => push_parse_error(TURN_CONTEXT_SRC, "UNLIMITED_RUN_STEPS", findings),
        }
        reject_removed_ident(SPEC_04_PATH, &spec04, "MAX_RUN_STEPS", findings);
    }
    if let Some(mcp_src) = read_string_opt(&repo_root.join(AGENT_TOOLS_SRC)) {
        match parse_const_int(&mcp_src, "MAX_DIRECT_MCP_TOOLS") {
            Some(val) => {
                verify_spec_const_value(
                    SPEC_04_PATH,
                    &spec04,
                    "MAX_DIRECT_MCP_TOOLS",
                    val,
                    "",
                    findings,
                );
                verify_direct_mcp_phrase(SPEC_04_PATH, &spec04, val, findings);
                if let Some(spec00) = read_string_opt(&repo_root.join(SPEC_00_PATH)) {
                    verify_direct_mcp_phrase(SPEC_00_PATH, &spec00, val, findings);
                }
            }
            None => push_parse_error(AGENT_TOOLS_SRC, "MAX_DIRECT_MCP_TOOLS", findings),
        }
    }
    if let Some(bg_src) = read_string_opt(&repo_root.join(BG_TASKS_SRC)) {
        for name in ["DEFAULT_SHELL_WAIT_MS", "MAX_SHELL_WAIT_MS"] {
            match parse_const_int(&bg_src, name) {
                Some(ms) => {
                    verify_spec_const_value(SPEC_04_PATH, &spec04, name, ms / 1000, " s", findings);
                }
                None => push_parse_error(BG_TASKS_SRC, name, findings),
            }
        }
    }
}

fn check_spec04_dispatch_and_tiers(repo_root: &Path, findings: &mut Vec<Finding>) {
    let (Some(src), Some(spec)) = (
        read_string_opt(&repo_root.join(DISPATCH_SRC)),
        read_string_opt(&repo_root.join(SPEC_04_PATH)),
    ) else {
        return;
    };
    reject_removed_ident(SPEC_04_PATH, &spec, "grep-searcher", findings);
    for (needle, doc_token) in [
        ("regex::Regex", "`regex::Regex`"),
        ("WalkBuilder", "`ignore::WalkBuilder`"),
    ] {
        if src.contains(needle) && !spec.contains(doc_token) {
            push_err(
                SPEC_04_PATH,
                1,
                format!("Spec 04 must document {doc_token} matching live grep in {DISPATCH_SRC}."),
                "Update Spec 04 grep entry to cite the live regex/walker types.",
                findings,
            );
        }
    }
    verify_tier0_tools(&src, &spec, findings);
    verify_scoped_tier0_actions(
        &src,
        &spec,
        "agent_memory",
        RE_AGENT_MEMORY_TIER0.as_ref(),
        findings,
    );
    verify_scoped_tier0_actions(
        &src,
        &spec,
        "subagent_control",
        RE_SUBAGENT_TIER0.as_ref(),
        findings,
    );
}

fn check_spec04_android_manifest(repo_root: &Path, findings: &mut Vec<Finding>) {
    let (Some(manifest), Some(spec)) = (
        read_string_opt(&repo_root.join(ANDROID_MANIFEST_SRC)),
        read_string_opt(&repo_root.join(SPEC_04_PATH)),
    ) else {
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
    let mut matched = false;
    for (idx, line) in spec.lines().enumerate() {
        if !line.contains("BistreAgentService") {
            continue;
        }
        if line.contains(&expected_token) {
            matched = true;
        }
        if !fgs_type.contains("specialUse") && line.contains("specialUse") {
            push_err(
                SPEC_04_PATH,
                idx + 1,
                format!(
                    "Spec 04 cites stale `specialUse` FGS type (live manifest has `{fgs_type}`)."
                ),
                "Update Spec 04 to match AndroidManifest.xml android:foregroundServiceType.",
                findings,
            );
        }
    }
    if !matched {
        push_err(
            SPEC_04_PATH,
            1,
            format!(
                "Spec 04 does not document BistreAgentService foregroundServiceType `{fgs_type}`."
            ),
            "Update Spec 04 to match AndroidManifest.xml android:foregroundServiceType.",
            findings,
        );
    }
}

fn verify_tier0_tools(src: &str, spec: &str, findings: &mut Vec<Finding>) {
    let Some(arm) = RE_TIER0_ARM
        .as_ref()
        .and_then(|re| re.captures(src))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
    else {
        push_parse_error(DISPATCH_SRC, "classify_tool_risk Tier0ReadOnly", findings);
        return;
    };
    let tools = extract_quoted_idents(arm);
    if tools.is_empty() {
        push_parse_error(DISPATCH_SRC, "classify_tool_risk Tier0ReadOnly", findings);
        return;
    }
    for tool in tools {
        if LEGACY_TIER0_ALIASES.contains(&tool.as_str()) {
            continue;
        }
        if !spec.contains(&format!("`{tool}`")) && !spec.contains(&format!("`{tool}(")) {
            push_err(
                SPEC_04_PATH,
                1,
                format!(
                    "Tier-0 read-only tool `{tool}` from {DISPATCH_SRC} is missing from Spec 04."
                ),
                "Document every Tier-0 tool from classify_tool_risk in Spec 04.",
                findings,
            );
        }
    }
}

fn verify_scoped_tier0_actions(
    src: &str,
    spec: &str,
    tool_name: &str,
    re_opt: Option<&regex::Regex>,
    findings: &mut Vec<Finding>,
) {
    let Some(snippet) = re_opt
        .and_then(|re| re.captures(src))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
    else {
        push_parse_error(DISPATCH_SRC, tool_name, findings);
        return;
    };
    let actions = extract_quoted_idents(snippet);
    if actions.is_empty() {
        push_parse_error(DISPATCH_SRC, tool_name, findings);
        return;
    }
    let tool_token = format!("`{tool_name}`");
    let lines: Vec<&str> = spec.lines().filter(|l| l.contains(&tool_token)).collect();
    for action in actions {
        let tok = format!("`{action}`");
        if !lines
            .iter()
            .any(|l| l.contains(&tok) && l.contains("Tier-0"))
        {
            push_err(
                SPEC_04_PATH,
                1,
                format!("Spec 04 does not document `{tool_name}` action `{action}` as Tier-0."),
                "Update Spec 04 Tier-0 action list to match classify_tool_risk.",
                findings,
            );
        }
    }
}

fn verify_spec_const_value(
    spec_path: &str,
    spec_text: &str,
    name: &str,
    expected: u64,
    unit: &str,
    findings: &mut Vec<Finding>,
) {
    let needle = format!("`{name}`");
    let mut found_match = false;
    let mut found_mismatch = false;
    for (idx, line) in spec_text.lines().enumerate() {
        let mut from = 0;
        while let Some(rel) = line.get(from..).and_then(|s| s.find(&needle)) {
            let start = from + rel;
            let after = line.get(start + needle.len()..).unwrap_or("");
            let before = line.get(..start).unwrap_or("");
            let parsed = RE_VALUE_AFTER
                .as_ref()
                .and_then(|re| re.captures(after))
                .or_else(|| RE_VALUE_BEFORE.as_ref().and_then(|re| re.captures(before)))
                .and_then(|c| c.get(1))
                .and_then(|m| parse_u64_digits(m.as_str()));
            if let Some(actual) = parsed {
                if actual == expected {
                    found_match = true;
                } else {
                    found_mismatch = true;
                    push_err(
                        spec_path,
                        idx + 1,
                        format!(
                            "`{name}` is documented as {actual}{unit}, but live code defines {expected}{unit}."
                        ),
                        "Update the spec constant value to match live code.",
                        findings,
                    );
                }
            }
            from = start + needle.len();
        }
    }
    if !found_match && !found_mismatch {
        push_err(
            spec_path,
            1,
            format!("Missing `{name}` ({expected}{unit}) in {spec_path}."),
            "Document the live constant name and value in the spec.",
            findings,
        );
    }
}

fn verify_direct_mcp_phrase(
    spec_path: &str,
    spec_text: &str,
    expected: u64,
    findings: &mut Vec<Finding>,
) {
    let Some(re) = RE_DIRECT_MCP_PHRASE.as_ref() else {
        return;
    };
    let mut found_match = false;
    let mut found_mismatch = false;
    for caps in re.captures_iter(spec_text) {
        let Some(m) = caps.get(1) else {
            continue;
        };
        let Some(actual) = parse_u64_digits(m.as_str()) else {
            continue;
        };
        if actual == expected {
            found_match = true;
        } else {
            found_mismatch = true;
            push_err(
                spec_path,
                line_number_at(spec_text, m.start()),
                format!(
                    "Documented `past {actual} direct tools` disagrees with live MAX_DIRECT_MCP_TOOLS = {expected}."
                ),
                "Update the MCP direct-tool deferral count to match MAX_DIRECT_MCP_TOOLS.",
                findings,
            );
        }
    }
    if !found_match && !found_mismatch {
        push_err(
            spec_path,
            1,
            format!("Missing `past {expected} direct tools` MCP deferral count in {spec_path}."),
            "Document the live MAX_DIRECT_MCP_TOOLS count in the spec.",
            findings,
        );
    }
}

fn reject_removed_ident(
    spec_path: &str,
    spec_text: &str,
    ident: &str,
    findings: &mut Vec<Finding>,
) {
    for (idx, line) in spec_text.lines().enumerate() {
        if line.contains(ident) {
            push_err(
                spec_path,
                idx + 1,
                format!("Spec references removed identifier `{ident}`."),
                "Remove the stale identifier and cite the live implementation.",
                findings,
            );
        }
    }
}

fn parse_u64_digits(raw: &str) -> Option<u64> {
    match raw.replace('_', "").parse::<u64>() {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn parse_const_secs(src: &str, name: &str) -> Option<u64> {
    RE_CONST_SECS
        .as_ref()?
        .captures_iter(src)
        .find_map(|c| (c.get(1)?.as_str() == name).then(|| parse_u64_digits(c.get(2)?.as_str()))?)
}

fn parse_const_int(src: &str, name: &str) -> Option<u64> {
    RE_CONST_INT
        .as_ref()?
        .captures_iter(src)
        .find_map(|c| (c.get(1)?.as_str() == name).then(|| parse_u64_digits(c.get(2)?.as_str()))?)
}

fn parse_bistre_service_fgs_type(manifest: &str) -> Option<String> {
    let block = RE_BISTRE_SERVICE_BLOCK.as_ref()?.find(manifest)?.as_str();
    let fgs = RE_FGS_TYPE_ATTR.as_ref()?.captures(block)?.get(1)?.as_str();
    Some(fgs.to_owned())
}

fn extract_quoted_idents(snippet: &str) -> BTreeSet<String> {
    let Some(re) = RE_QUOTED_IDENT.as_ref() else {
        return BTreeSet::new();
    };
    re.captures_iter(snippet)
        .filter_map(|c| c.get(1).map(|m| m.as_str().to_owned()))
        .collect()
}

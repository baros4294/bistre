//! Declarative Specs 00, 02, 03, and 04 runtime constants, MCP deferral, and Tier-0 tool rules.

use crate::Finding;
use crate::guard::fs_util::{lazy_re, line_number_at};

use super::extractors::{
    extract_quoted_idents, parse_const_int, parse_const_secs, parse_u64_digits,
};
use super::rules_core_ast::{SPEC_00_PATH, SPEC_04_PATH};
use super::{DocCache, push_err, push_parse_error};

const SPEC_02_PATH: &str = "docs/specs/02-providers-wire-and-self-healing.md";
const SPEC_03_PATH: &str = "docs/specs/03-aio-registry-and-slots.md";

const IDLE_TIMEOUT_SRC: &str = "crates/bistre-core/src/providers/idle_timeout.rs";
const REGISTRY_SRC: &str = "crates/bistre-core/src/catalog/registry.rs";
const TURN_CONTEXT_SRC: &str = "crates/bistre-core/src/context/turn_context.rs";
const AGENT_TOOLS_SRC: &str = "crates/bistre-core/src/agent/agent_tools.rs";
const BG_TASKS_SRC: &str = "crates/bistre-core/src/agent/bg_tasks.rs";
const DISPATCH_SRC: &str = "crates/bistre-core/src/tools/dispatch.rs";

const LEGACY_TIER0_ALIASES: &[&str] = &["fs_list", "diff"];

#[derive(Clone, Copy)]
enum ConstKind {
    DurationSecs,
    IntRaw,
    IntMsToSecs,
}

struct RustConstRule {
    src_path: &'static str,
    spec_path: &'static str,
    name: &'static str,
    kind: ConstKind,
    unit: &'static str,
}

const RUST_CONST_RULES: &[RustConstRule] = &[
    RustConstRule {
        src_path: IDLE_TIMEOUT_SRC,
        spec_path: SPEC_02_PATH,
        name: "IDLE_AWAITING_DEFAULT",
        kind: ConstKind::DurationSecs,
        unit: " s",
    },
    RustConstRule {
        src_path: IDLE_TIMEOUT_SRC,
        spec_path: SPEC_02_PATH,
        name: "IDLE_AWAITING_HIGH_EFFORT",
        kind: ConstKind::DurationSecs,
        unit: " s",
    },
    RustConstRule {
        src_path: IDLE_TIMEOUT_SRC,
        spec_path: SPEC_02_PATH,
        name: "IDLE_IN_THINKING",
        kind: ConstKind::DurationSecs,
        unit: " s",
    },
    RustConstRule {
        src_path: IDLE_TIMEOUT_SRC,
        spec_path: SPEC_02_PATH,
        name: "IDLE_IN_VISIBLE_TEXT",
        kind: ConstKind::DurationSecs,
        unit: " s",
    },
    RustConstRule {
        src_path: REGISTRY_SRC,
        spec_path: SPEC_03_PATH,
        name: "PRICE_CACHE_FORMAT",
        kind: ConstKind::IntRaw,
        unit: "",
    },
    RustConstRule {
        src_path: TURN_CONTEXT_SRC,
        spec_path: SPEC_04_PATH,
        name: "UNLIMITED_RUN_STEPS",
        kind: ConstKind::IntRaw,
        unit: "",
    },
    RustConstRule {
        src_path: AGENT_TOOLS_SRC,
        spec_path: SPEC_04_PATH,
        name: "MAX_DIRECT_MCP_TOOLS",
        kind: ConstKind::IntRaw,
        unit: "",
    },
    RustConstRule {
        src_path: BG_TASKS_SRC,
        spec_path: SPEC_04_PATH,
        name: "DEFAULT_SHELL_WAIT_MS",
        kind: ConstKind::IntMsToSecs,
        unit: " s",
    },
    RustConstRule {
        src_path: BG_TASKS_SRC,
        spec_path: SPEC_04_PATH,
        name: "MAX_SHELL_WAIT_MS",
        kind: ConstKind::IntMsToSecs,
        unit: " s",
    },
];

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

pub(super) fn run_core_runtime_rules(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    check_rust_const_table(docs, findings);
    check_direct_mcp_phrases(docs, findings);
    check_spec04_dispatch_and_tiers(docs, findings);
}

fn check_rust_const_table(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    for rule in RUST_CONST_RULES {
        let (Some(src), Some(spec)) = (
            docs.get_owned(rule.src_path),
            docs.get_owned(rule.spec_path),
        ) else {
            continue;
        };
        let extracted = match rule.kind {
            ConstKind::DurationSecs => parse_const_secs(&src, rule.name),
            ConstKind::IntRaw => parse_const_int(&src, rule.name),
            ConstKind::IntMsToSecs => parse_const_int(&src, rule.name).map(|ms| ms / 1000),
        };
        match extracted {
            Some(expected) => {
                verify_spec_const_value(
                    rule.spec_path,
                    &spec,
                    rule.name,
                    expected,
                    rule.unit,
                    findings,
                );
            }
            None => push_parse_error(rule.src_path, rule.name, findings),
        }
    }
}

fn check_direct_mcp_phrases(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let Some(src) = docs.get_owned(AGENT_TOOLS_SRC) else {
        return;
    };
    let Some(expected) = parse_const_int(&src, "MAX_DIRECT_MCP_TOOLS") else {
        return;
    };
    for spec_path in [SPEC_04_PATH, SPEC_00_PATH] {
        if let Some(spec) = docs.get_owned(spec_path) {
            verify_direct_mcp_phrase(spec_path, &spec, expected, findings);
        }
    }
}

fn check_spec04_dispatch_and_tiers(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let (Some(src), Some(spec)) = (docs.get_owned(DISPATCH_SRC), docs.get_owned(SPEC_04_PATH))
    else {
        return;
    };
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

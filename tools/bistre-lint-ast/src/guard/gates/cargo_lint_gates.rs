//! Root `Cargo.toml` `[workspace.lints.*]` deny-rule integrity checks.

use std::collections::BTreeMap;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{lazy_re, read_string_opt};

const REQUIRED_WORKSPACE_DENY_LINTS: &[(&str, &[&str])] = &[
    (
        "workspace.lints.rust",
        &[
            "unsafe_code",
            "dead_code",
            "unused_imports",
            "unused_variables",
            "unused_mut",
            "unused_must_use",
            "unused_extern_crates",
            "noop_method_call",
            "unused_lifetimes",
            "unused_macro_rules",
            "unused_qualifications",
            "unreachable_pub",
        ],
    ),
    (
        "workspace.lints.clippy",
        &[
            "all",
            "unwrap_used",
            "expect_used",
            "panic",
            "dbg_macro",
            "todo",
            "unimplemented",
            "exit",
            "mem_forget",
            "get_unwrap",
            "unwrap_in_result",
            "print_stdout",
            "print_stderr",
            "allow_attributes",
            "allow_attributes_without_reason",
            "undocumented_unsafe_blocks",
            "lossy_float_literal",
            "rc_buffer",
            "rc_mutex",
            "await_holding_lock",
            "await_holding_refcell_ref",
            "assertions_on_constants",
            "bool_assert_comparison",
            "empty_drop",
            "empty_structs_with_brackets",
            "fn_to_numeric_cast_any",
            "large_futures",
            "rest_pat_in_fully_bound_structs",
            "try_err",
            "unneeded_field_pattern",
            "verbose_file_reads",
            "cognitive_complexity",
            "string_slice",
            "indexing_slicing",
            "filetype_is_file",
        ],
    ),
    (
        "workspace.lints.cargo",
        &[
            "unused_dependencies",
            "unused_workspace_dependencies",
            "unused_workspace_package_fields",
            "missing_lints_inheritance",
            "redundant_homepage",
        ],
    ),
];

lazy_re!(
    RE_INLINE_LINT_LEVEL,
    r#"\blevel\s*=\s*(?:"([A-Za-z_]+)"|'([A-Za-z_]+)')"#
);

fn strip_toml_comment(line: &str) -> &str {
    let mut in_double = false;
    let mut in_single = false;
    let mut escaped = false;
    for (idx, ch) in line.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if ch == '\\' && in_double {
            escaped = true;
        } else if ch == '"' && !in_single {
            in_double = !in_double;
        } else if ch == '\'' && !in_double {
            in_single = !in_single;
        } else if ch == '#' && !in_double && !in_single {
            if let Some(head) = line.get(..idx) {
                return head;
            }
            return line;
        }
    }
    line
}

fn parse_lint_level(raw: &str) -> &str {
    let val = raw.trim();
    if let Some(inner) = val
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .or_else(|| val.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
    {
        return inner.trim();
    }
    if val.starts_with('{') && val.ends_with('}') {
        return RE_INLINE_LINT_LEVEL
            .as_ref()
            .and_then(|re| re.captures(val))
            .and_then(|c| c.get(1).or_else(|| c.get(2)))
            .map_or("invalid", |m| m.as_str());
    }
    "invalid"
}

fn parse_workspace_lint_sections(
    text: &str,
) -> BTreeMap<String, BTreeMap<String, (String, usize)>> {
    let mut sections: BTreeMap<String, BTreeMap<String, (String, usize)>> = BTreeMap::new();
    let mut current_section: Option<String> = None;
    for (idx, raw_line) in text.lines().enumerate() {
        let trimmed = strip_toml_comment(raw_line).trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(header) = trimmed.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            let name = header.trim();
            current_section = (!name.starts_with('[')).then(|| name.to_owned());
            continue;
        }
        if let Some(section) = current_section.as_deref()
            && section.starts_with("workspace.lints.")
            && let Some((key, val)) = trimmed.split_once('=')
        {
            let lint_name = key.trim();
            if !lint_name.is_empty() {
                let level = parse_lint_level(val).to_owned();
                sections
                    .entry(section.to_owned())
                    .or_default()
                    .insert(lint_name.to_owned(), (level, idx + 1));
            }
        }
    }
    sections
}

/// Verifies root `Cargo.toml` preserves all required `deny` lints across
/// `[workspace.lints.rust]`, `[workspace.lints.clippy]`, and `[workspace.lints.cargo]`.
pub(crate) fn check_workspace_cargo_lints(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(text) = read_string_opt(&repo_root.join("Cargo.toml")) else {
        return;
    };
    let parsed = parse_workspace_lint_sections(&text);
    for &(section, required_lints) in REQUIRED_WORKSPACE_DENY_LINTS {
        let entries = parsed.get(section);
        for &lint in required_lints {
            match entries.and_then(|m| m.get(lint)) {
                Some((level, _)) if matches!(level.as_str(), "deny" | "forbid") => {}
                Some((level, line_no)) => {
                    findings.push(Finding::error(
                        "Cargo.toml",
                        *line_no,
                        "rust-lints",
                        format!(
                            "Cargo.toml [{section}] weakens required deny lint `{lint}` to `{level}`."
                        ),
                        format!("Restore `{lint} = \"deny\"` in [{section}] in root Cargo.toml."),
                    ));
                }
                None => {
                    findings.push(Finding::error(
                        "Cargo.toml",
                        1,
                        "rust-lints",
                        format!("Cargo.toml [{section}] is missing required deny lint `{lint}`."),
                        format!("Restore `{lint} = \"deny\"` in [{section}] in root Cargo.toml."),
                    ));
                }
            }
        }
    }
}

//! Static workflow and config parity checks:
//! - `workflow-just-recipe`: `just <recipe>` calls in `.github/workflows/*.yml` exist in `justfile`.
//! - `workflow-rust-version`: `RUST_VERSION` env pins match `rust-toolchain.toml`.
//! - `workflow-display-name`: clean workflow/job display names and `${{ matrix.label }}` templates.
//! - `flutter-test-tag-preset`: `--tags`/`--exclude-tags`/`-P`/`--preset` match `dart_test.yaml`.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use super::collect_workflow_paths;
use crate::Finding;
use crate::doc_checks::{
    extract_rust_toolchain_channel, parse_justfile_recipes, scan_just_invocations,
};
use crate::io_util::read_string_opt;
use crate::scan_util::{StaticRegex, clean_yaml_scalar, resolve_re};

const DART_TEST_YAML_REL: &str = "apps/bistre_app/dart_test.yaml";

pub(crate) static COMPOUND_AND_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)(?:^|[^A-Za-z0-9_])and(?:[^A-Za-z0-9_]|$)"));

pub(crate) static RUNNER_SLUG_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(
        r"(?i)\b(?:ubuntu-(?:latest|\d+\.\d+)|windows-(?:latest|\d{4})|macos-(?:latest|\d+))\b",
    )
});

pub(crate) static GHA_EXPR_RE: StaticRegex = LazyLock::new(|| Regex::new(r"\$\{\{([^}]*)\}\}"));

pub(crate) static FLUTTER_TEST_FLAG_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(r#"(?:^|\s)(--tags|--exclude-tags|-P|--preset)(?:=|\s+)([^\s"'`]+|"[^"]+"|'[^']+')"#)
});

pub(crate) static TAG_TOKEN_RE: StaticRegex = LazyLock::new(|| Regex::new(r"[A-Za-z0-9_-]+"));

pub(crate) static SEMVER_RE: StaticRegex = LazyLock::new(|| Regex::new(r"^\d+\.\d+\.\d+$"));

/// Verifies every `just <recipe>` command in `.github/workflows/*.yml` `run:` steps exists in root `justfile`.
pub fn check_workflow_just_recipes(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(justfile) = read_string_opt(&repo_root.join("justfile")) else {
        return;
    };
    let recipes = parse_justfile_recipes(&justfile);
    for rel in collect_workflow_paths(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        let mut run_block_indent: Option<usize> = None;
        for (idx, raw) in text.lines().enumerate() {
            let trimmed = raw.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            let indent = raw.len() - raw.trim_start().len();
            if let Some(block_indent) = run_block_indent {
                if indent > block_indent {
                    scan_just_invocations(
                        &rel,
                        idx + 1,
                        trimmed,
                        &recipes,
                        "workflow-just-recipe",
                        findings,
                    );
                    continue;
                }
                run_block_indent = None;
            }
            let after_dash = trimmed.strip_prefix("- ").map_or(trimmed, str::trim_start);
            let Some(rest) = after_dash.strip_prefix("run:") else {
                continue;
            };
            let cmd = rest.trim();
            if cmd.starts_with('|') || cmd.starts_with('>') {
                let key_indent = if trimmed.starts_with("- ") {
                    indent + 2
                } else {
                    indent
                };
                run_block_indent = Some(key_indent);
            } else if !cmd.is_empty() {
                let unquoted = clean_yaml_scalar(cmd);
                scan_just_invocations(
                    &rel,
                    idx + 1,
                    &unquoted,
                    &recipes,
                    "workflow-just-recipe",
                    findings,
                );
            }
        }
    }
}

/// Verifies every semver `RUST_VERSION` env var in `.github/workflows/*.yml` matches
/// `channel` in root `rust-toolchain.toml`.
pub fn check_workflow_rust_versions(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(toolchain) = read_string_opt(&repo_root.join("rust-toolchain.toml")) else {
        return;
    };
    let Some(expected) = extract_rust_toolchain_channel(&toolchain, findings) else {
        return;
    };
    let Some(semver_re) = resolve_re(&SEMVER_RE, "SEMVER_RE", findings) else {
        return;
    };

    for rel in collect_workflow_paths(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        for (idx, raw) in text.lines().enumerate() {
            let trimmed = raw.trim();
            if let Some(rest) = trimmed.strip_prefix("RUST_VERSION:") {
                let val = clean_yaml_scalar(rest);
                if semver_re.is_match(&val) && val != expected {
                    findings.push(Finding::error(
                        &rel,
                        idx + 1,
                        "workflow-rust-version",
                        format!(
                            "Workflow `RUST_VERSION` (`{val}`) differs from `rust-toolchain.toml` (`{expected}`)."
                        ),
                        format!(
                            "Update `RUST_VERSION` in `{rel}` to `\"{expected}\"` to match `rust-toolchain.toml`."
                        ),
                    ));
                }
            }
        }
    }
}

struct JobNameInfo {
    id: String,
    name: Option<(usize, String)>,
    has_matrix: bool,
}

fn check_display_label(
    rel: &str,
    line_no: usize,
    context: &str,
    label: &str,
    and_re: Option<&Regex>,
    runner_re: Option<&Regex>,
    findings: &mut Vec<Finding>,
) {
    if label.contains('&') || and_re.is_some_and(|re| re.is_match(label)) {
        findings.push(Finding::error(
            rel,
            line_no,
            "workflow-display-name",
            format!("{context} display name `{label}` uses compound `&` or `and`."),
            "Use a concise single-concern display name without `&` or `and`.",
        ));
    }
    if runner_re.is_some_and(|re| re.is_match(label)) {
        findings.push(Finding::error(
            rel,
            line_no,
            "workflow-display-name",
            format!("{context} display name `{label}` exposes a raw runner slug."),
            "Use a clean platform label (for example `Linux` or `Windows`) instead of a runner slug.",
        ));
    }
    if label.chars().next().is_none_or(|c| !c.is_uppercase()) {
        findings.push(Finding::error(
            rel,
            line_no,
            "workflow-display-name",
            format!("{context} display name `{label}` must start with an uppercase letter."),
            "Capitalize the workflow or job display name.",
        ));
    }
}

/// Validates workflow and job display names across `.github/workflows/*.yml`:
/// non-matrix jobs keep static display names, matrix jobs interpolate `${{ matrix.label }}`,
/// and labels avoid `&`, `and`, and raw runner slugs.
pub fn check_workflow_display_names(repo_root: &Path, findings: &mut Vec<Finding>) {
    let and_re = resolve_re(&COMPOUND_AND_RE, "COMPOUND_AND_RE", findings);
    let runner_re = resolve_re(&RUNNER_SLUG_RE, "RUNNER_SLUG_RE", findings);
    let expr_re = resolve_re(&GHA_EXPR_RE, "GHA_EXPR_RE", findings);

    for rel in collect_workflow_paths(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        validate_workflow_names(&rel, &text, and_re, runner_re, expr_re, findings);
    }
}

fn parse_workflow_names(text: &str) -> (Option<(usize, String)>, Vec<JobNameInfo>) {
    let mut top_name = None;
    let mut in_jobs = false;
    let mut in_strategy = false;
    let mut jobs: Vec<JobNameInfo> = Vec::new();

    for (idx, raw) in text.lines().enumerate() {
        let line_no = idx + 1;
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        if indent == 0 {
            if let Some(rest) = trimmed.strip_prefix("name:") {
                top_name = Some((line_no, clean_yaml_scalar(rest)));
            }
            in_jobs = trimmed == "jobs:" || trimmed.starts_with("jobs: #");
            in_strategy = false;
            continue;
        }
        if !in_jobs {
            continue;
        }
        if indent == 2 && trimmed.ends_with(':') {
            in_strategy = false;
            jobs.push(JobNameInfo {
                id: trimmed.trim_end_matches(':').to_owned(),
                name: None,
                has_matrix: false,
            });
            continue;
        }
        let Some(cur) = jobs.last_mut() else {
            continue;
        };
        if indent == 4 {
            in_strategy = trimmed == "strategy:" || trimmed.starts_with("strategy: #");
            if let Some(rest) = trimmed.strip_prefix("name:") {
                cur.name = Some((line_no, clean_yaml_scalar(rest)));
            }
        } else if in_strategy
            && indent == 6
            && (trimmed == "matrix:" || trimmed.starts_with("matrix: #"))
        {
            cur.has_matrix = true;
        }
    }
    (top_name, jobs)
}

fn validate_workflow_names(
    rel: &str,
    text: &str,
    and_re: Option<&Regex>,
    runner_re: Option<&Regex>,
    expr_re: Option<&Regex>,
    findings: &mut Vec<Finding>,
) {
    let (top_name, jobs) = parse_workflow_names(text);
    if let Some((line_no, ref name)) = top_name {
        if name.contains("${{") {
            findings.push(Finding::error(
                rel,
                line_no,
                "workflow-display-name",
                format!("Top-level workflow `name:` must stay static, got `{name}`."),
                "Remove `${{ ... }}` interpolation from top-level workflow `name:`.",
            ));
        }
        check_display_label(rel, line_no, "Workflow", name, and_re, runner_re, findings);
    } else {
        findings.push(Finding::error(
            rel,
            1,
            "workflow-display-name",
            "Workflow file is missing a top-level `name:` field.",
            "Add a concise static top-level `name:` field to the workflow.",
        ));
    }

    for job in &jobs {
        let Some((line_no, ref name)) = job.name else {
            continue;
        };
        if !(rel == ".github/workflows/ci.yml" && job.id == "ci-gate") {
            let ctx = format!("Job `{}`", job.id);
            check_display_label(rel, line_no, &ctx, name, and_re, runner_re, findings);
        }
        validate_job_matrix_template(rel, line_no, job, name, expr_re, findings);
    }
}

fn validate_job_matrix_template(
    rel: &str,
    line_no: usize,
    job: &JobNameInfo,
    name: &str,
    expr_re: Option<&Regex>,
    findings: &mut Vec<Finding>,
) {
    let has_expr = name.contains("${{");
    if !job.has_matrix {
        if has_expr {
            findings.push(Finding::error(
                rel,
                line_no,
                "workflow-display-name",
                format!(
                    "Non-matrix job `{}` embeds expression in `name: {name}`.",
                    job.id
                ),
                "Keep non-matrix job display names static without `${{ ... }}` expressions.",
            ));
        }
        return;
    }

    let mut has_matrix_label = false;
    if let Some(re) = expr_re {
        for caps in re.captures_iter(name) {
            let expr = caps.get(1).map_or("", |m| m.as_str()).trim();
            if expr == "matrix.label" {
                has_matrix_label = true;
            } else {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "workflow-display-name",
                    format!(
                        "Matrix job `{}` name interpolates `{expr}` instead of `matrix.label`.",
                        job.id
                    ),
                    "Use `${{ matrix.label }}` for matrix job display names.",
                ));
            }
        }
    }
    if !has_matrix_label {
        findings.push(Finding::error(
            rel,
            line_no,
            "workflow-display-name",
            format!(
                "Matrix job `{}` must interpolate `${{{{ matrix.label }}}}` in `name:`.",
                job.id
            ),
            "Include `${{ matrix.label }}` in the matrix job display name.",
        ));
    }
}

fn parse_dart_test_yaml(text: &str) -> (BTreeSet<String>, BTreeSet<String>) {
    let mut tags = BTreeSet::new();
    let mut presets = BTreeSet::new();
    let mut section: Option<&str> = None;

    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if !raw.starts_with(' ') {
            let key = trimmed.split(':').next().unwrap_or("").trim();
            section = matches!(key, "tags" | "presets").then_some(key);
            continue;
        }
        let Some(sec) = section else {
            continue;
        };
        if let Some(rest) = raw.strip_prefix("  ")
            && !rest.starts_with(' ')
            && let Some((name, _)) = rest.split_once(':')
        {
            let cleaned = name.trim();
            if !cleaned.is_empty() {
                if sec == "tags" {
                    tags.insert(cleaned.to_owned());
                } else {
                    presets.insert(cleaned.to_owned());
                }
            }
        }
    }
    (tags, presets)
}

/// Validates `--tags`, `--exclude-tags`, `-P`, and `--preset` flags passed to
/// `flutter test` in `justfile` and `.github/workflows/*.yml` against
/// `apps/bistre_app/dart_test.yaml`.
pub fn check_flutter_test_tags_presets(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(yaml) = read_string_opt(&repo_root.join(DART_TEST_YAML_REL)) else {
        return;
    };
    let (declared_tags, declared_presets) = parse_dart_test_yaml(&yaml);
    let Some(flag_re) = resolve_re(&FLUTTER_TEST_FLAG_RE, "FLUTTER_TEST_FLAG_RE", findings) else {
        return;
    };
    let Some(tok_re) = resolve_re(&TAG_TOKEN_RE, "TAG_TOKEN_RE", findings) else {
        return;
    };

    let mut targets = vec!["justfile".to_owned()];
    targets.extend(collect_workflow_paths(repo_root));

    for rel in targets {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        for (idx, line) in text.lines().enumerate() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') || !trimmed.contains("flutter test") {
                continue;
            }
            for caps in flag_re.captures_iter(trimmed) {
                let flag = caps.get(1).map_or("", |m| m.as_str());
                let raw_val = caps
                    .get(2)
                    .map_or("", |m| m.as_str())
                    .trim_matches(['"', '\'']);
                if matches!(flag, "-P" | "--preset") {
                    if !declared_presets.contains(raw_val) {
                        findings.push(Finding::error(
                            &rel,
                            idx + 1,
                            "flutter-test-tag-preset",
                            format!(
                                "Unknown Flutter test preset `{raw_val}` (`{flag}`) not declared in `{DART_TEST_YAML_REL}`."
                            ),
                            format!("Declare `{raw_val}` under `presets:` in `{DART_TEST_YAML_REL}` or fix the flag."),
                        ));
                    }
                    continue;
                }
                for m in tok_re.find_iter(raw_val) {
                    let tok = m.as_str();
                    if matches!(tok, "and" | "or" | "not") || declared_tags.contains(tok) {
                        continue;
                    }
                    findings.push(Finding::error(
                        &rel,
                        idx + 1,
                        "flutter-test-tag-preset",
                        format!(
                            "Unknown Flutter test tag `{tok}` (`{flag}`) not declared in `{DART_TEST_YAML_REL}`."
                        ),
                        format!("Declare `{tok}` under `tags:` in `{DART_TEST_YAML_REL}` or fix the flag."),
                    ));
                }
            }
        }
    }
}

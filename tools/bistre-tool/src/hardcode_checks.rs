//! Anti-hardcode, KISS, and smooth-motion CI guards for Rust and Dart production code.
//!
//! Enforces:
//! - `no-extra-provider-presets`: allows only the 4 built-in providers
//!   (`OpenRouter`, `OpenAI`, `Anthropic`, `Google`) and forbids hardcoded extra
//!   provider preset endpoints in production Rust code (Dart is enforced by
//!   `bistre_forbid_hardcoded_presets_and_templates`).
//! - `no-canned-prompt-templates`: forbids hardcoded canned prompt template
//!   catalogs in production Rust code (without flagging user-editable
//!   `title_prompt_template` settings; Dart is enforced by
//!   `bistre_forbid_hardcoded_presets_and_templates`).
//! - `no-instant-transition-bypass`: forbids instant route transition durations
//!   (`Duration.zero` / `BistreMotion.instant`) and `BouncingScrollPhysics` in
//!   production Dart code.

use std::path::Path;

use crate::Finding;

/// Narrow pre-migration baseline allowlist for legacy provider presets.
/// Removed once the default Ollama loopback URL is removed from `dialect.rs`.
pub(crate) const PRESETS_BASELINE_ALLOWLIST: &[&str] = &["crates/bistre-protocol/src/dialect.rs"];

const FORBIDDEN_EXTRA_PRESET_HOSTS: &[&str] = &[
    "api.deepseek.com",
    "api.groq.com",
    "api.x.ai",
    "api.mistral.ai",
    "api.perplexity.ai",
    "api.together.xyz",
    "api.fireworks.ai",
    "api.cohere.com",
    "127.0.0.1:11434",
    "127.0.0.1:1234",
    "127.0.0.1:8000",
];

const FORBIDDEN_TEMPLATE_IDENTIFIERS: &[&str] = &[
    "STARTER_PROMPTS",
    "PROMPT_TEMPLATES",
    "CANNED_PROMPTS",
    "SYSTEM_PROMPT_TEMPLATES",
    "starterTemplates",
    "promptTemplates",
    "cannedPrompts",
    "cannedPromptTemplates",
    "systemPromptTemplates",
    "_templateOptions",
];

fn is_prod_rust(rel: &str) -> bool {
    rel.starts_with("crates/")
        && rel.contains("/src/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs")
}

fn is_prod_dart(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/lib/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
}

fn contains_identifier(haystack: &str, ident: &str) -> bool {
    let bytes = haystack.as_bytes();
    let needle = ident.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return false;
    }
    let mut start = 0;
    while let Some(pos) = haystack.get(start..).and_then(|s| s.find(ident)) {
        let abs = start + pos;
        let before_ok = abs == 0
            || bytes
                .get(abs - 1)
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        let after_idx = abs + needle.len();
        let after_ok = after_idx >= bytes.len()
            || bytes
                .get(after_idx)
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        if before_ok && after_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

/// Returns true when production code in `rel` contains at least one forbidden
/// extra provider preset host (ignoring `PRESETS_BASELINE_ALLOWLIST`).
pub(crate) fn has_forbidden_preset_host_hit(rel: &str, text: &str) -> bool {
    if !is_prod_rust(rel) {
        return false;
    }
    let body = crate::checks::strip_inline_cfg_test(text);
    for line in body.lines() {
        if line.trim_start().starts_with("//") {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if FORBIDDEN_EXTRA_PRESET_HOSTS
            .iter()
            .any(|host| lower.contains(host))
        {
            return true;
        }
    }
    false
}

/// Scans production Rust files for extra hardcoded provider presets and canned
/// prompt templates, and production Dart files for instant transition or
/// bouncing scroll bypasses.
pub fn scan_hardcode_and_motion_guards(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let prod_rust = is_prod_rust(rel);
    let prod_dart = is_prod_dart(rel);
    if !prod_rust && !prod_dart {
        return;
    }

    let body = if prod_rust {
        crate::checks::strip_inline_cfg_test(text)
    } else {
        text
    };

    let check_presets = prod_rust && !PRESETS_BASELINE_ALLOWLIST.contains(&rel);
    let check_templates = prod_rust;
    let check_motion = prod_dart;

    for (idx, line) in body.lines().enumerate() {
        let trimmed = line.trim_start();
        if trimmed.starts_with("//") {
            continue;
        }
        let line_no = idx + 1;

        if check_presets {
            let lower = line.to_ascii_lowercase();
            for host in FORBIDDEN_EXTRA_PRESET_HOSTS {
                if lower.contains(host) {
                    findings.push(Finding::error(
                        rel,
                        line_no,
                        "no-extra-provider-presets",
                        format!(
                            "Forbidden hardcoded extra provider preset host `{host}` outside the 4 built-in providers."
                        ),
                        "Keep only the 4 built-in providers (OpenRouter, OpenAI, Anthropic, Google) and let users configure any other OpenAI-compatible URL manually.",
                    ));
                }
            }
        }

        if check_templates {
            for ident in FORBIDDEN_TEMPLATE_IDENTIFIERS {
                if contains_identifier(line, ident) {
                    findings.push(Finding::error(
                        rel,
                        line_no,
                        "no-canned-prompt-templates",
                        format!(
                            "Forbidden canned prompt template catalog identifier `{ident}` in production source."
                        ),
                        "Remove hardcoded starter or canned prompt templates; keep user-authored prompts and templates user-managed (KISS).",
                    ));
                }
            }
        }

        if check_motion {
            let compact: String = line.chars().filter(|c| !c.is_whitespace()).collect();
            let has_instant_route = compact.contains("transitionDuration:Duration.zero")
                || compact.contains("transitionDuration:BistreMotion.instant")
                || compact.contains("reverseTransitionDuration:Duration.zero")
                || compact.contains("reverseTransitionDuration:BistreMotion.instant");
            if has_instant_route {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "no-instant-transition-bypass",
                    "Forbidden instant route transition duration (`Duration.zero` or `BistreMotion.instant`) in production Dart UI.",
                    "Use smooth critically damped vsync transitions via `BistreMotion.resolve(context, ...)` with 0 ms only under reduced motion.",
                ));
            }
            if contains_identifier(line, "BouncingScrollPhysics") {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "no-instant-transition-bypass",
                    "Forbidden `BouncingScrollPhysics` in production Dart UI.",
                    "Inherit smooth, zero-bounce scrolling through `BistreScrollBehavior` (see `docs/UI_DESIGN.md` Section 6).",
                ));
            }
        }
    }
}

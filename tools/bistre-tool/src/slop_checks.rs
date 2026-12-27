//! Permanent anti-AI-slop guards for UI copy, docs, comments, docstrings, and compatibility shims.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

fn compile_re(pat: &str) -> Option<Regex> {
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

static AI_MARKETING_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
        "(?i)\\b(?:",
        "ai[- ]powered|",
        "supercharg(?:e|es|ed|ing)|",
        "seamless(?:ly)?|",
        "unlock(?:s|ed|ing)?\\s+(?:the\\s+power|your|full|new|endless|limitless)|",
        "elevat(?:e|es|ing)\\s+your|",
        "revolutioniz(?:e|es|ed|ing)|",
        "effortless(?:ly)?|",
        "next[- ]gen|",
        "game[- ]chang(?:er|ing)|",
        "delv(?:e|es|ed|ing)|",
        "tapestry|",
        "cutting[- ]edge|",
        "streamline\\s+your\\s+workflow|",
        "empowers?\\s+you\\s+to|",
        "everything\\s+you\\s+need",
        ")\\b"
    ))
});

static INSTRUCTIONAL_FILLER_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
        "(?i)\\b(?:",
        "click\\s+here\\s+to|",
        "tap\\s+here\\s+to|",
        "allows?\\s+you\\s+to|",
        "this\\s+lets\\s+you|",
        "here\\s+you\\s+can|",
        "use\\s+this\\s+to",
        ")\\b"
    ))
});

static LLM_NARRATION_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
        "(?i)^(?:",
        "here\\s+we\\s+|",
        "now\\s+we\\s+|",
        "step\\s+\\d+:|",
        "in\\s+a\\s+real\\s+implementation|",
        "placeholder\\s+for\\b|",
        "for\\s+now,\\s+we\\b|",
        "feel\\s+free\\s+to\\b|",
        "helper\\s+function\\s+to\\b",
        ")"
    ))
});

static DEAD_COMPAT_COMMENT_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
        "(?i)\\b(?:",
        "backwards?[\\s-]+compat(?:ible|ibility)?|",
        "legacy\\s+alias|",
        "kept\\s+for\\s+compatibility",
        ")\\b"
    ))
});

static RUST_FN_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(
        r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([a-zA-Z_][a-zA-Z0-9_]*)",
    )
});

static DART_FN_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(r"^\s*(?:static\s+)?(?:[\w<>?,\s]+\s+)?([a-zA-Z_][a-zA-Z0-9_]*)\s*\(")
});

static PARROT_NEW_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)^creates?\s+a\s+new\s+[a-z0-9_`]+(?:\s+instance)?$"));

/// Returns true if `text` contains a decorative emoji codepoint.
#[must_use]
pub fn contains_decorative_emoji(text: &str) -> bool {
    text.chars().any(|c| {
        let cp = c as u32;
        (0x1F300..=0x1FAFF).contains(&cp)
            || (0x1F000..=0x1F2FF).contains(&cp)
            || (0x2600..=0x26FF).contains(&cp)
            || (0x2700..=0x27BF).contains(&cp)
            || cp == 0xFE0F
    })
}

fn is_prod_rust(rel: &str) -> bool {
    rel.starts_with("crates/")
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
        && !rel.ends_with(".g.dart")
}

fn is_arb_file(rel: &str) -> bool {
    Path::new(rel)
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("arb"))
}

fn is_doc_markdown(rel: &str) -> bool {
    rel.starts_with("docs/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("md"))
}

/// Scans a single localization catalog message value for decorative emoji,
/// AI marketing buzzwords, and redundant instructional filler.
pub fn scan_l10n_message(rel: &str, key: &str, msg: &str, findings: &mut Vec<Finding>) {
    if contains_decorative_emoji(msg) {
        findings.push(Finding::error(
            rel,
            1,
            "no-decorative-emoji",
            format!("Decorative emoji found in localization key `{key}`."),
            "Remove decorative emoji and use pre-compiled `.vec` icons from `BistreUiIcon` (see `docs/UI_DESIGN.md`).",
        ));
    }
    if let Some(re) = AI_MARKETING_RE.as_ref()
        && let Some(m) = re.find(msg)
    {
        findings.push(Finding::error(
            rel,
            1,
            "no-ai-marketing-slop",
            format!(
                "AI marketing buzzword `{}` found in localization key `{key}`.",
                m.as_str()
            ),
            "Replace hype phrasing with plain, concrete words (see `SOUL.md` and `docs/UI_DESIGN.md`).",
        ));
    }
    if let Some(re) = INSTRUCTIONAL_FILLER_RE.as_ref()
        && let Some(m) = re.find(msg)
    {
        findings.push(Finding::error(
            rel,
            1,
            "no-instructional-filler",
            format!(
                "Redundant instructional filler `{}` found in localization key `{key}`.",
                m.as_str()
            ),
            "Communicate actions visually or name the action directly without filler (see `docs/UI_DESIGN.md` Show, Don't Tell).",
        ));
    }
}

/// Scans a tracked source, ARB, or documentation file for anti-AI-slop violations.
pub fn scan_slop_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let prod_rust = is_prod_rust(rel);
    let prod_dart = is_prod_dart(rel);
    let arb = is_arb_file(rel);
    let doc_md = is_doc_markdown(rel);

    if !(prod_rust || prod_dart || arb || doc_md) {
        return;
    }

    if prod_dart || arb {
        scan_ui_text_slop(rel, text, findings);
    }
    if doc_md {
        scan_doc_marketing_slop(rel, text, findings);
    }
    if prod_rust || prod_dart {
        scan_code_comment_and_compat_slop(rel, text, prod_rust, findings);
        scan_parrot_docstrings(rel, text, prod_rust, findings);
    }
}

fn scan_ui_text_slop(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        if contains_decorative_emoji(line) {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-decorative-emoji",
                "Decorative emoji found in UI source or localization file.",
                "Remove decorative emoji and use pre-compiled `.vec` icons from `BistreUiIcon` (see `docs/UI_DESIGN.md`).",
            ));
        }
        if let Some(re) = AI_MARKETING_RE.as_ref()
            && let Some(m) = re.find(line)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-ai-marketing-slop",
                format!("AI marketing buzzword `{}` found in UI source.", m.as_str()),
                "Replace hype phrasing with plain, concrete words (see `SOUL.md` and `docs/UI_DESIGN.md`).",
            ));
        }
        if let Some(re) = INSTRUCTIONAL_FILLER_RE.as_ref()
            && let Some(m) = re.find(line)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-instructional-filler",
                format!(
                    "Redundant instructional filler `{}` found in UI source.",
                    m.as_str()
                ),
                "Communicate actions visually or name the action directly without filler (see `docs/UI_DESIGN.md` Show, Don't Tell).",
            ));
        }
    }
}

fn scan_doc_marketing_slop(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(re) = AI_MARKETING_RE.as_ref() else {
        return;
    };
    for (idx, line) in text.lines().enumerate() {
        if let Some(m) = re.find(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-ai-marketing-slop",
                format!(
                    "AI marketing buzzword `{}` found in documentation.",
                    m.as_str()
                ),
                "Replace hype phrasing with plain, grounded engineering prose (see `SOUL.md`).",
            ));
        }
    }
}

fn extract_line_comment(line: &str) -> Option<&str> {
    let trimmed = line.trim_start();
    if let Some(rest) = trimmed.strip_prefix("///") {
        return Some(rest.trim());
    }
    if let Some(rest) = trimmed.strip_prefix("//!") {
        return Some(rest.trim());
    }
    if let Some(rest) = trimmed.strip_prefix("//") {
        return Some(rest.trim());
    }
    None
}

fn scan_code_comment_and_compat_slop(
    rel: &str,
    text: &str,
    prod_rust: bool,
    findings: &mut Vec<Finding>,
) {
    let mut in_cfg_test = false;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim();
        if prod_rust
            && (trimmed.starts_with("#[cfg(test)]") || trimmed.starts_with("#[cfg(all(test"))
        {
            in_cfg_test = true;
            continue;
        }
        if in_cfg_test {
            continue;
        }
        let line_no = idx + 1;

        if (prod_rust && trimmed.starts_with("#[deprecated"))
            || (!prod_rust
                && (trimmed.starts_with("@Deprecated") || trimmed.starts_with("@deprecated")))
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-dead-compat-shim",
                "Deprecated compatibility shim found in sole-user fresh-install repository.",
                "Delete dead aliases and update callers directly instead of keeping deprecated shims (see `SOUL.md`).",
            ));
        }

        if let Some(comment) = extract_line_comment(line) {
            if let Some(re) = LLM_NARRATION_RE.as_ref()
                && re.is_match(comment)
            {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "no-llm-narration-comment",
                    format!("LLM narration comment detected: `// {comment}`."),
                    "Delete narration filler or explain the non-obvious invariant/why directly.",
                ));
            }
            if let Some(re) = DEAD_COMPAT_COMMENT_RE.as_ref()
                && let Some(m) = re.find(comment)
            {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "no-dead-compat-shim",
                    format!(
                        "Backward-compatibility shim phrasing `{}` found in sole-user fresh-install codebase.",
                        m.as_str()
                    ),
                    "Delete legacy compatibility shims or describe the canonical wire/data format directly (see `SOUL.md`).",
                ));
            }
        }
    }
}

fn camel_to_words(name: &str) -> String {
    let mut out = String::with_capacity(name.len() + 4);
    let mut prev_lower = false;
    for ch in name.chars() {
        if ch.is_ascii_uppercase() && prev_lower {
            out.push(' ');
        }
        out.push(ch.to_ascii_lowercase());
        prev_lower = ch.is_ascii_lowercase() || ch.is_ascii_digit();
    }
    out
}

fn is_parrot_doc(fn_name: &str, doc: &str, prod_rust: bool) -> bool {
    let low = doc.trim().trim_end_matches('.').to_ascii_lowercase();
    let words = if prod_rust {
        if fn_name == "new" {
            return PARROT_NEW_RE.as_ref().is_some_and(|re| re.is_match(&low));
        }
        fn_name.replace('_', " ")
    } else {
        camel_to_words(fn_name)
    };
    if let Some(stem) = words.strip_prefix("get ") {
        return low == format!("gets the {stem}")
            || low == format!("get the {stem}")
            || low == format!("returns the {stem}")
            || low == format!("gets {stem}")
            || low == format!("returns {stem}");
    }
    if let Some(stem) = words.strip_prefix("set ") {
        return low == format!("sets the {stem}")
            || low == format!("set the {stem}")
            || low == format!("sets {stem}");
    }
    if let Some(stem) = words.strip_prefix("is ") {
        return low == format!("returns true if {stem}")
            || low == format!("returns whether {stem}")
            || low == format!("checks if {stem}")
            || low == format!("checks whether {stem}");
    }
    false
}

fn scan_parrot_docstrings(rel: &str, text: &str, prod_rust: bool, findings: &mut Vec<Finding>) {
    let lines: Vec<&str> = text.lines().collect();
    let Some(fn_re) = (if prod_rust {
        RUST_FN_RE.as_ref()
    } else {
        DART_FN_RE.as_ref()
    }) else {
        return;
    };

    let mut in_cfg_test = false;
    for (i, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if prod_rust
            && (trimmed.starts_with("#[cfg(test)]") || trimmed.starts_with("#[cfg(all(test"))
        {
            in_cfg_test = true;
            continue;
        }
        if in_cfg_test {
            continue;
        }
        let Some(fn_name) = fn_re
            .captures(line)
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
        else {
            continue;
        };
        if !prod_rust
            && matches!(
                fn_name,
                "if" | "for" | "while" | "switch" | "return" | "catch" | "super"
            )
        {
            continue;
        }

        let mut j = i;
        while j > 0 {
            let prev = lines.get(j - 1).map_or("", |s| s.trim());
            let is_attr = if prod_rust {
                prev.starts_with("#[")
            } else {
                prev.starts_with('@')
            };
            if is_attr {
                j -= 1;
            } else {
                break;
            }
        }
        let mut docs: Vec<(usize, &str)> = Vec::new();
        while j > 0 {
            let prev = lines.get(j - 1).map_or("", |s| s.trim());
            if let Some(rest) = prev.strip_prefix("///") {
                docs.push((j, rest.trim()));
                j -= 1;
            } else {
                break;
            }
        }
        if docs.len() == 1
            && let Some(&(doc_line, doc_text)) = docs.first()
            && is_parrot_doc(fn_name, doc_text, prod_rust)
        {
            findings.push(Finding::error(
                rel,
                doc_line,
                "no-parrot-docstring",
                format!(
                    "Tautological docstring `/// {doc_text}` trivially restates `{fn_name}`."
                ),
                "Delete the parrot docstring or document a non-obvious invariant, error condition, or side effect.",
            ));
        }
    }
}

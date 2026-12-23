//! File naming conventions, structural doc budgets, Markdown relative links, and heading anchors.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Component, Path, PathBuf};

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, path_exists, read_bytes_opt, read_string_opt};
use crate::guard::policy_lock::{
    MAX_AGENTS_BYTES, MAX_AGENTS_INVARIANTS, MAX_AGENTS_LINES, MAX_DOCS_TOTAL_BYTES,
    MAX_SESSION_STATE_BYTES, MAX_SESSION_STATE_LINES,
};

const TOOL_REQUIRED_NAMES: &[&str] = &[
    "AGENTS.md",
    "SOUL.md",
    "CHANGELOG.md",
    "DESIGN.md",
    "STACK.md",
    "README.md",
    "LICENSE",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "CODE_OF_CONDUCT.md",
    "THIRD_PARTY_NOTICES.md",
    "SKILL.md",
    "PULL_REQUEST_TEMPLATE.md",
    "ISSUE_TEMPLATE",
    "Cargo.toml",
    "Cargo.lock",
    "CMakeLists.txt",
    "AndroidManifest.xml",
];

lazy_re!(RE_VALID_NAME, r"^\.?[a-z0-9][a-z0-9._-]*$");
lazy_re!(RE_NUMBERED_INV, r"^\d+\.\s+");
lazy_re!(RE_H1, r"(?m)^#\s+\S");
lazy_re!(RE_H2_ONE, r"(?m)^##\s+1\.\s+\S");
lazy_re!(RE_MD_HEADING, r"^#{1,6}\s+(.+?)\s*#*\s*$");
lazy_re!(RE_MD_LINK_INLINE, r"\[([^\]]*)\]\([^)]*\)");
lazy_re!(RE_ANCHOR_LINK, r"\[[^\]]*\]\(([^)\s]+)\)");
lazy_re!(RE_REL_LINK, r"!?\[[^\]]*\]\(([^)]+)\)");

pub(crate) fn check_file_names(files: &[String], findings: &mut Vec<Finding>) {
    let Some(re) = RE_VALID_NAME.as_ref() else {
        return;
    };
    let mut seen_lower: BTreeMap<String, &str> = BTreeMap::new();
    for rel in files {
        let lower = rel.to_ascii_lowercase();
        if let Some(prev) = seen_lower.insert(lower, rel.as_str()) {
            findings.push(Finding::error(
                rel,
                1,
                "naming",
                format!("NTFS case-collision: `{rel}` collides case-insensitively with `{prev}`."),
                "Rename one of the colliding paths so every tracked path is unique case-insensitively.",
            ));
        }
        let segs: Vec<&str> = rel.split('/').collect();
        for (i, &name) in segs.iter().enumerate() {
            let is_file = i + 1 == segs.len();
            if re.is_match(name) || TOOL_REQUIRED_NAMES.contains(&name) {
                continue;
            }
            if is_file && has_ext_ci(name, "kt") && rel.contains("/kotlin/") {
                continue;
            }
            findings.push(Finding::error(
                rel,
                1,
                "naming",
                format!("\"{name}\" must be lowercase with \"-\", \"_\" or \".\" only."),
                "Rename files and directories to lowercase ASCII with '-', '_', or '.'.",
            ));
            break;
        }
    }
}

pub(crate) fn check_doc_budgets(
    repo_root: &Path,
    files: &[String],
    max_docs_override: Option<usize>,
    findings: &mut Vec<Finding>,
) {
    check_agents_and_session_budgets(repo_root, findings);
    check_docs_bytes_and_spec_headings(repo_root, files, max_docs_override, findings);
}

fn check_agents_and_session_budgets(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(bytes) = read_bytes_opt(&repo_root.join("AGENTS.md")) {
        let text = String::from_utf8_lossy(&bytes);
        let lines: Vec<&str> = text.trim_end().split('\n').collect();
        if lines.len() > MAX_AGENTS_LINES {
            findings.push(Finding::error(
                "AGENTS.md",
                1,
                "doc-budget",
                format!("AGENTS.md has {} lines (> {MAX_AGENTS_LINES}); move stack details to docs/STACK.md.", lines.len()),
                "Keep AGENTS.md <= 70 lines by moving stack details to docs/STACK.md.",
            ));
        }
        if bytes.len() > MAX_AGENTS_BYTES {
            findings.push(Finding::error(
                "AGENTS.md",
                1,
                "doc-budget",
                format!("AGENTS.md is {} bytes (> {MAX_AGENTS_BYTES} cap); tighten prose instead of line-stuffing.", bytes.len()),
                "Tighten AGENTS.md prose under 7000 bytes.",
            ));
        }
        let numbered = lines
            .iter()
            .filter(|l| RE_NUMBERED_INV.as_ref().is_some_and(|re| re.is_match(l)))
            .count();
        if numbered > MAX_AGENTS_INVARIANTS {
            findings.push(Finding::error(
                "AGENTS.md",
                1,
                "doc-budget",
                format!(
                    "AGENTS.md lists {numbered} numbered invariants (> {MAX_AGENTS_INVARIANTS})."
                ),
                "Keep AGENTS.md to at most 10 numbered invariants.",
            ));
        }
    }
    if let Some(bytes) = read_bytes_opt(&repo_root.join("state/SESSION_STATE.md")) {
        let text = String::from_utf8_lossy(&bytes);
        let lines = text.trim_end().split('\n').count();
        if lines > MAX_SESSION_STATE_LINES {
            findings.push(Finding::error(
                "state/SESSION_STATE.md",
                1,
                "doc-budget",
                format!(
                    "state/SESSION_STATE.md has {lines} lines (> {MAX_SESSION_STATE_LINES} cap)."
                ),
                "Keep state/SESSION_STATE.md <= 65 lines.",
            ));
        }
        if bytes.len() > MAX_SESSION_STATE_BYTES {
            findings.push(Finding::error(
                "state/SESSION_STATE.md",
                1,
                "doc-budget",
                format!(
                    "state/SESSION_STATE.md is {} bytes (> {MAX_SESSION_STATE_BYTES} cap).",
                    bytes.len()
                ),
                "Keep state/SESSION_STATE.md <= 6500 bytes.",
            ));
        }
    }
}

fn check_docs_bytes_and_spec_headings(
    repo_root: &Path,
    files: &[String],
    max_docs_override: Option<usize>,
    findings: &mut Vec<Finding>,
) {
    let mut docs_bytes = 0usize;
    for rel in files {
        if !rel.starts_with("docs/") {
            continue;
        }
        let full = repo_root.join(rel);
        let Ok(meta) = fs::metadata(&full) else {
            continue;
        };
        docs_bytes = docs_bytes.saturating_add(usize::try_from(meta.len()).unwrap_or(0));
        if rel.starts_with("docs/specs/") && has_ext_ci(rel, "md") {
            let Some(text) = read_string_opt(&full) else {
                continue;
            };
            if !RE_H1.as_ref().is_some_and(|re| re.is_match(&text)) {
                findings.push(Finding::error(
                    rel,
                    1,
                    "doc-budget",
                    "missing required top-level `# ` title heading.",
                    "Add a top-level `# Title` heading.",
                ));
            }
            if !RE_H2_ONE.as_ref().is_some_and(|re| re.is_match(&text)) {
                findings.push(Finding::error(
                    rel,
                    1,
                    "doc-budget",
                    "missing required numbered `## 1.` section heading.",
                    "Add a numbered `## 1.` section heading.",
                ));
            }
            if rel == "docs/specs/00-architecture.md" {
                for heading in [
                    "## 1. Layer Boundaries",
                    "## 5. Source Module Layout & Structural Guards",
                    "## 6. Implementation Status",
                ] {
                    if !text.contains(heading) {
                        findings.push(Finding::error(
                            rel,
                            1,
                            "doc-budget",
                            format!("missing required section heading `{heading}`."),
                            "Restore the required architecture spec heading.",
                        ));
                    }
                }
            }
        }
    }
    let cap = max_docs_override.unwrap_or(MAX_DOCS_TOTAL_BYTES);
    if docs_bytes > cap {
        findings.push(Finding::error(
            "docs",
            1,
            "doc-budget",
            format!("docs/ totals {docs_bytes} bytes (> {cap} monotonic ratchet)."),
            "Tighten docs prose or prune obsolete text to stay within the monotonic byte ratchet.",
        ));
    }
}

pub(crate) fn heading_slug(heading: &str) -> String {
    let no_ticks = heading.replace('`', "");
    let unwrapped = match RE_MD_LINK_INLINE.as_ref() {
        Some(re) => re.replace_all(&no_ticks, "$1").into_owned(),
        None => no_ticks,
    };
    let mut out = String::new();
    for ch in unwrapped.trim().to_lowercase().chars() {
        let code = ch as u32;
        if ch == ' ' {
            out.push('-');
        } else if ch == '-'
            || ch == '_'
            || ch.is_ascii_lowercase()
            || ch.is_ascii_digit()
            || (code > 0x7F && !is_unicode_punctuation(code))
        {
            out.push(ch);
        }
    }
    out
}

const fn is_unicode_punctuation(code: u32) -> bool {
    (code >= 0x2000 && code <= 0x206F)
        || (code >= 0x2190 && code <= 0x21FF)
        || (code >= 0x2200 && code <= 0x22FF)
        || (code >= 0x2500 && code <= 0x27BF)
        || code >= 0x1F000
}

pub(crate) fn markdown_anchors(content: &str) -> BTreeSet<String> {
    let mut anchors = BTreeSet::new();
    let mut counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut in_fence = false;
    for line in content.split('\n') {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        if let Some(caps) = RE_MD_HEADING.as_ref().and_then(|re| re.captures(line))
            && let Some(m) = caps.get(1)
        {
            let slug = heading_slug(m.as_str());
            let count = counts.get(&slug).copied().unwrap_or(0);
            anchors.insert(if count == 0 {
                slug.clone()
            } else {
                format!("{slug}-{count}")
            });
            counts.insert(slug, count + 1);
        }
    }
    anchors
}

pub(crate) fn check_markdown_links_and_anchors(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let mut anchor_cache: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut checked = BTreeSet::new();
    for name in ["AGENTS.md", "README.md", "CONTRIBUTING.md", "SECURITY.md"] {
        if path_exists(&repo_root.join(name)) {
            checked.insert(name.to_owned());
        }
    }
    for rel in files {
        if rel.starts_with("docs/") && has_ext_ci(rel, "md") {
            checked.insert(rel.clone());
        }
    }
    for rel in &checked {
        check_relative_links_in_file(repo_root, rel, findings);
    }
    for rel in files {
        if has_ext_ci(rel, "md") {
            check_anchors_in_file(repo_root, rel, &mut anchor_cache, findings);
        }
    }
}

fn check_relative_links_in_file(repo_root: &Path, rel: &str, findings: &mut Vec<Finding>) {
    let (Some(content), Some(re)) = (read_string_opt(&repo_root.join(rel)), RE_REL_LINK.as_ref())
    else {
        return;
    };
    let parent_rel = Path::new(rel).parent().unwrap_or_else(|| Path::new(""));
    let mut in_fence = false;
    for (idx, line) in content.split('\n').enumerate() {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        for caps in re.captures_iter(line) {
            let raw = caps.get(1).map_or("", |m| m.as_str()).trim();
            if raw.is_empty()
                || raw.starts_with('#')
                || raw.starts_with("http://")
                || raw.starts_with("https://")
                || raw.starts_with("mailto:")
            {
                continue;
            }
            let target = raw
                .split('#')
                .next()
                .unwrap_or("")
                .split('?')
                .next()
                .unwrap_or("")
                .trim();
            if !target.is_empty() && !path_exists(&resolve_rel_path(repo_root, parent_rel, target))
            {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "doc-link",
                    format!("broken relative link \"{raw}\""),
                    "Fix or remove the broken relative Markdown link.",
                ));
            }
        }
    }
}

fn check_anchors_in_file(
    repo_root: &Path,
    rel: &str,
    cache: &mut BTreeMap<String, BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    let (Some(content), Some(re)) = (
        read_string_opt(&repo_root.join(rel)),
        RE_ANCHOR_LINK.as_ref(),
    ) else {
        return;
    };
    let parent_rel = Path::new(rel).parent().unwrap_or_else(|| Path::new(""));
    let mut in_fence = false;
    for (idx, line) in content.split('\n').enumerate() {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        for caps in re.captures_iter(line) {
            let target = caps.get(1).map_or("", |m| m.as_str());
            if target.starts_with("http://") || target.starts_with("https://") {
                continue;
            }
            let Some((path_part, anchor)) = target.split_once('#') else {
                continue;
            };
            if !path_part.is_empty() && !has_ext_ci(path_part, "md") {
                continue;
            }
            let target_rel = if path_part.is_empty() {
                rel.to_owned()
            } else {
                normalize_rel_join(parent_rel, path_part)
            };
            let target_full = repo_root.join(&target_rel);
            if !path_exists(&target_full) {
                continue;
            }
            let anchors = cache.entry(target_rel.clone()).or_insert_with(|| {
                read_string_opt(&target_full).map_or_else(BTreeSet::new, |s| markdown_anchors(&s))
            });
            if !anchors.contains(&percent_decode(anchor).to_lowercase()) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "doc-anchor",
                    format!("links to missing heading \"#{anchor}\" in {target_rel}."),
                    "Update the anchor link to match an existing Markdown heading.",
                ));
            }
        }
    }
}

fn resolve_rel_path(repo_root: &Path, parent_rel: &Path, target: &str) -> PathBuf {
    repo_root.join(normalize_rel_join(parent_rel, target))
}

fn normalize_rel_join(parent_rel: &Path, target: &str) -> String {
    let mut parts: Vec<String> = Vec::new();
    for comp in parent_rel.join(target).components() {
        match comp {
            Component::CurDir | Component::RootDir | Component::Prefix(_) => {}
            Component::ParentDir => {
                parts.pop();
            }
            Component::Normal(seg) => parts.push(seg.to_string_lossy().into_owned()),
        }
    }
    parts.join("/")
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes.get(i) == Some(&b'%')
            && let (Some(&hi), Some(&lo)) = (bytes.get(i + 1), bytes.get(i + 2))
            && let (Some(h), Some(l)) = (hex_val(hi), hex_val(lo))
        {
            out.push((h << 4) | l);
            i += 3;
            continue;
        }
        if let Some(&b) = bytes.get(i) {
            out.push(b);
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

const fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

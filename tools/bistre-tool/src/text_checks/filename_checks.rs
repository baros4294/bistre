//! Permanent repository filename hygiene checks:
//! - `filename-no-bundling`: bans `&` and standalone `and`/`And` tokens in file/directory names.
//! - `filename-concise`: enforces ASCII-only, space-free, recognizable stems (`<= 32` chars)
//!   without vague filler names or version-creep suffixes (`_v2`, `_v3`).

use std::path::Path;

use crate::Finding;

/// Maximum permitted basename stem length (excluding extension).
pub(crate) const MAX_FILENAME_STEM_CHARS: usize = 32;

const VAGUE_WHOLE_STEMS: &[&str] = &[
    "misc", "stuff", "temp", "tmp", "helpers2", "utils2", "extra", "legacy", "compat", "old",
];

/// Checks a single repo-relative path for `&`/`and` bundling and concise naming hygiene.
pub fn check_filename(rel: &str, findings: &mut Vec<Finding>) {
    if rel.is_empty()
        || Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lock"))
    {
        return;
    }

    if rel.contains('&') {
        findings.push(Finding::error(
            rel,
            1,
            "filename-no-bundling",
            format!("Forbidden `&` in filename: `{rel}` bundles concepts with `&`."),
            "Split unrelated concerns into separate files or use one concise domain noun (see `AGENTS.md` invariant 4 and `SOUL.md`).",
        ));
    }

    let file_name = Path::new(rel)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(rel);
    let stem = file_stem_all(file_name);

    let total_segments = rel.split('/').count();
    let has_bundled_segment = rel.split('/').enumerate().any(|(idx, seg)| {
        let check = if idx + 1 == total_segments {
            file_stem_all(seg)
        } else {
            seg
        };
        has_bundled_conjunction(check)
    });
    if has_bundled_segment {
        findings.push(Finding::error(
            rel,
            1,
            "filename-no-bundling",
            format!("Forbidden `and` bundling in filename: `{rel}` bundles multiple topics with `and`."),
            "Split unrelated concerns into dedicated files or choose one concise domain name without `and` (see `AGENTS.md` invariant 4 and `SOUL.md`).",
        ));
    }

    if !rel.is_ascii() || rel.contains(' ') {
        findings.push(Finding::error(
            rel,
            1,
            "filename-concise",
            format!("Non-ASCII or whitespace filename: `{rel}` must use ASCII characters without spaces."),
            "Rename the file using concise ASCII lowercase snake_case or kebab-case (see `docs/CI_RELEASE.md`).",
        ));
    }

    if stem.len() > MAX_FILENAME_STEM_CHARS {
        findings.push(Finding::error(
            rel,
            1,
            "filename-concise",
            format!(
                "Overly long filename stem: `{stem}` is {} chars (max {MAX_FILENAME_STEM_CHARS}).",
                stem.len()
            ),
            "Shorten to a concise, immediately recognizable domain name without redundant qualifiers (see `docs/CI_RELEASE.md`).",
        ));
    }

    let lower_stem = stem.to_ascii_lowercase();
    if VAGUE_WHOLE_STEMS.contains(&lower_stem.as_str()) || has_version_creep_suffix(&lower_stem) {
        findings.push(Finding::error(
            rel,
            1,
            "filename-concise",
            format!("Vague or version-crept filename: `{file_name}` does not name a clear domain responsibility."),
            "Rename to a concrete domain noun and drop temporal/version suffixes such as `_v2` or `legacy` (see `SOUL.md`).",
        ));
    }
}

fn file_stem_all(file_name: &str) -> &str {
    // Strip known double extensions (`*.g.dart`, `*.bistre-l10n.json`, `*.bin.gz`, `*.tar.gz`).
    for suffix in [".g.dart", ".bistre-l10n.json", ".bin.gz", ".tar.gz"] {
        if let Some(stripped) = file_name.strip_suffix(suffix) {
            return stripped;
        }
    }
    match file_name.rsplit_once('.') {
        Some((stem, _)) if !stem.is_empty() => stem,
        _ => file_name,
    }
}

pub(crate) fn has_bundled_conjunction(stem: &str) -> bool {
    for raw_part in stem.split(['_', '-', '.']) {
        if raw_part.is_empty() {
            continue;
        }
        if raw_part.eq_ignore_ascii_case("and") {
            return true;
        }
        if has_camel_conjunction(raw_part) {
            return true;
        }
    }
    false
}

/// Detects camelCase/PascalCase standalone `And`/`and` tokens (e.g. `SafHardeningAndServiceTest`,
/// `andThen`) without matching `Android`, `Handoff`, `Sandbox`, `Command`, `Expanded`, or `Standalone`.
fn has_camel_conjunction(word: &str) -> bool {
    let bytes = word.as_bytes();
    let mut start = 0_usize;
    while start < bytes.len() {
        let mut end = start + 1;
        while bytes.get(end).is_some_and(|b| !b.is_ascii_uppercase()) {
            end += 1;
        }
        let seg = word.get(start..end);
        let is_and = seg == Some("And") || (start == 0 && end < bytes.len() && seg == Some("and"));
        if is_and && (start > 0 || end < bytes.len()) {
            return true;
        }
        start = end;
    }
    false
}

fn has_version_creep_suffix(lower_stem: &str) -> bool {
    for sep in ['_', '-'] {
        if let Some((_, tail)) = lower_stem.rsplit_once(sep)
            && let Some(digits) = tail.strip_prefix('v')
            && !digits.is_empty()
            && digits.bytes().all(|b| b.is_ascii_digit())
            && digits != "1"
            && !lower_stem.contains("anydpi")
        {
            return true;
        }
    }
    false
}

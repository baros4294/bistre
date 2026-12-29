//! Changelog section extraction and normalization for deterministic GitHub release notes.

use std::path::Path;

use bistre_protocol::read_bounded_to_string;

use super::artifacts::MAX_TEXT_BYTES;

fn fence_marker(trimmed: &str) -> Option<(char, usize)> {
    let first = trimmed.chars().next()?;
    if first != '`' && first != '~' {
        return None;
    }
    let count = trimmed.chars().take_while(|&c| c == first).count();
    (count >= 3).then_some((first, count))
}

fn update_fence_state(active_fence: &mut Option<(char, usize)>, trimmed: &str) -> bool {
    let Some((ch, count)) = fence_marker(trimmed) else {
        return false;
    };
    match *active_fence {
        None => {
            *active_fence = Some((ch, count));
            true
        }
        Some((open_ch, open_len))
            if open_ch == ch
                && count >= open_len
                && trimmed.chars().skip(count).all(char::is_whitespace) =>
        {
            *active_fence = None;
            true
        }
        Some(_) => false,
    }
}

/// Extracts the curated `## vX.Y.Z` (or `## X.Y.Z`) section from `CHANGELOG.md`.
///
/// Tracks Markdown fenced code blocks so `## ` lines inside code snippets never terminate
/// a section early.
pub(crate) fn extract_changelog_section(changelog_path: &Path, tag: &str) -> String {
    let Ok(text) = read_bounded_to_string(changelog_path, MAX_TEXT_BYTES) else {
        return String::new();
    };
    extract_changelog_section_str(&text, tag)
}

pub(crate) fn extract_changelog_section_str(text: &str, tag: &str) -> String {
    let clean_tag = tag.trim();
    let bare = clean_tag.trim_start_matches(['v', 'V']);
    let wanted = [
        format!("v{bare}").to_ascii_lowercase(),
        bare.to_ascii_lowercase(),
        clean_tag.to_ascii_lowercase(),
    ];
    let lines: Vec<&str> = text.lines().collect();
    let mut active_fence = None;
    let mut start_idx = None;
    for (idx, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if update_fence_state(&mut active_fence, trimmed) || active_fence.is_some() {
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("##")
            && rest.starts_with(char::is_whitespace)
        {
            let heading = rest.trim();
            if !heading.contains(char::is_whitespace)
                && !heading.contains('#')
                && wanted.iter().any(|w| w == &heading.to_ascii_lowercase())
            {
                start_idx = Some(idx + 1);
                break;
            }
        }
    }
    let Some(start) = start_idx else {
        return String::new();
    };
    let mut end = lines.len();
    for (idx, line) in lines.iter().enumerate().skip(start) {
        let trimmed = line.trim();
        if update_fence_state(&mut active_fence, trimmed) || active_fence.is_some() {
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("##")
            && rest.starts_with(char::is_whitespace)
        {
            end = idx;
            break;
        }
    }
    lines
        .get(start..end)
        .map_or_else(String::new, |slice| slice.join("\n").trim().to_owned())
}

pub(crate) fn extract_full_changelog_line(raw_text: &str) -> String {
    for line in raw_text.lines() {
        let stripped = line.trim();
        let lower = stripped.to_ascii_lowercase();
        let is_bold = lower.starts_with("**full")
            && lower
                .strip_prefix("**full")
                .is_some_and(|r| r.trim_start().starts_with("changelog**:"));
        let is_plain = lower.starts_with("full")
            && lower
                .strip_prefix("full")
                .is_some_and(|r| r.trim_start().starts_with("changelog:"));
        if is_bold || is_plain {
            return stripped.to_owned();
        }
    }
    String::new()
}

fn is_whats_changed_heading(line: &str) -> bool {
    let trimmed = line.trim();
    let Some(rest) = trimmed.strip_prefix("##") else {
        return false;
    };
    if !rest.starts_with(char::is_whitespace) {
        return false;
    }
    let lower = rest.trim().to_ascii_lowercase();
    let words: Vec<&str> = lower.split_whitespace().collect();
    matches!(
        words.as_slice(),
        ["what's" | "what\u{2019}s" | "whats", "changed"]
    )
}

pub(crate) fn normalize_changelog(raw_text: &str, tag: &str, curated_section: &str) -> String {
    let curated = curated_section.trim();
    if !curated.is_empty() {
        let compare_line = extract_full_changelog_line(raw_text);
        if !compare_line.is_empty() && !curated.contains(&compare_line) {
            return format!("{curated}\n\n{compare_line}");
        }
        return curated.to_owned();
    }
    let cleaned = raw_text.trim();
    if cleaned.is_empty() {
        return format!("Bistre {tag} release.");
    }
    let lines: Vec<&str> = cleaned.lines().collect();
    if let Some(first) = lines.first()
        && is_whats_changed_heading(first)
    {
        let body = lines
            .get(1..)
            .map_or_else(String::new, |rest| rest.join("\n").trim().to_owned());
        return if body.is_empty() {
            format!("Bistre {tag} release.")
        } else {
            body
        };
    }
    cleaned.to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_changelog_section_ignores_headings_inside_fenced_code_blocks() {
        let md = "\
## v2.9.0

- First change.

```bash
## verify checksum inside fence
sha256sum -c sha256sums-linux-x64.txt
```

- Second change after fence.

## v2.8.0

- Older release.
";
        let section = extract_changelog_section_str(md, "v2.9.0");
        assert!(section.contains("- First change."));
        assert!(section.contains("## verify checksum inside fence"));
        assert!(section.contains("- Second change after fence."));
        assert!(!section.contains("Older release."));
    }
}

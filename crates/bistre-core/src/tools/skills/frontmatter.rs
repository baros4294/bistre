//! YAML frontmatter parsing and field sanitization for `SKILL.md` index entries.

/// Maximum byte length of a sanitized skill `name` in frontmatter / index entries.
pub(crate) const MAX_SKILL_NAME_BYTES: usize = 64;
/// Maximum byte length of a sanitized skill `description` in frontmatter / index entries.
pub(crate) const MAX_SKILL_DESCRIPTION_BYTES: usize = 256;

#[derive(Clone, Copy)]
enum FrontmatterField {
    Name,
    Description,
}

pub(super) fn sanitize_frontmatter_field(raw: &str, max_bytes: usize) -> String {
    let mut out = String::with_capacity(raw.len().min(max_bytes));
    let mut prev_space = true;
    for ch in raw.chars() {
        let is_break_or_space = ch.is_whitespace()
            || ch.is_control()
            || matches!(ch, '\u{0085}' | '\u{2028}' | '\u{2029}');
        if is_break_or_space {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    let trimmed = out.trim_end();
    let cut = trimmed.floor_char_boundary(max_bytes);
    trimmed.get(..cut).unwrap_or("").trim_end().to_owned()
}

fn is_yaml_block_indicator(val: &str) -> bool {
    matches!(val, "|" | ">" | "|-" | ">-" | "|+" | ">+")
}

pub(crate) fn parse_skill_frontmatter(raw: &str, fallback_name: &str) -> (String, String) {
    let mut raw_name = String::new();
    let mut raw_description = String::new();
    let trimmed = raw.trim_start();
    if let Some(rest) = trimmed.strip_prefix("---")
        && let Some(end) = rest.find("\n---")
        && let Some(block) = rest.get(..end)
    {
        let mut active: Option<FrontmatterField> = None;
        for line in block.lines() {
            let is_indented = line.starts_with(char::is_whitespace);
            if !is_indented
                && let Some((k, v)) = line.split_once(':')
                && !k.trim().is_empty()
                && k.trim()
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
            {
                let key = k.trim();
                let val = v.trim().trim_matches('"').trim_matches('\'').trim();
                if key.eq_ignore_ascii_case("name") {
                    active = Some(FrontmatterField::Name);
                    raw_name.clear();
                    if !is_yaml_block_indicator(val) {
                        raw_name.push_str(val);
                    }
                } else if key.eq_ignore_ascii_case("description") {
                    active = Some(FrontmatterField::Description);
                    raw_description.clear();
                    if !is_yaml_block_indicator(val) {
                        raw_description.push_str(val);
                    }
                } else {
                    active = None;
                }
            } else if let Some(field) = active {
                let cont = line.trim().trim_matches('"').trim_matches('\'').trim();
                if !cont.is_empty() {
                    let dst = match field {
                        FrontmatterField::Name => &mut raw_name,
                        FrontmatterField::Description => &mut raw_description,
                    };
                    if !dst.is_empty() {
                        dst.push(' ');
                    }
                    dst.push_str(cont);
                }
            }
        }
    }
    let clean_name = sanitize_frontmatter_field(&raw_name, MAX_SKILL_NAME_BYTES);
    let name = if clean_name.is_empty() {
        sanitize_frontmatter_field(fallback_name, MAX_SKILL_NAME_BYTES)
    } else {
        clean_name
    };
    let description = sanitize_frontmatter_field(&raw_description, MAX_SKILL_DESCRIPTION_BYTES);
    (name, description)
}

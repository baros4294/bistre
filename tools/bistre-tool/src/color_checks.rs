//! Dark brown soot-and-sepia pigment palette and critical-only red guards.
//!
//! Verifies that canonical palette definitions (`docs/tokens/sepia_palettes.json`,
//! `apps/bistre_app/lib/design/theme/bistre_theme.dart`) reserve red strictly for
//! critical/error/destructive semantic tokens and never assign aggressive or
//! decorative red hues to everyday accents, buttons, badges, surfaces, or inks.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;
use serde::Deserialize;

use crate::Finding;
use crate::io_util::read_string_opt;

const PALETTE_RULE: &str = "bistre-palette-critical-red";
const SEPIA_PALETTES_REL: &str = "docs/tokens/sepia_palettes.json";
const BISTRE_THEME_REL: &str = "apps/bistre_app/lib/design/theme/bistre_theme.dart";
const FIX_HINT: &str = "Preserve Bistre's dark brown soot-and-sepia pigment palette and reserve red strictly for critical/destructive semantic tokens such as `status_err` / `statusErr` (see `docs/UI_DESIGN.md`).";

/// Positional index of `statusErr` in `BistreThemeData._p(bool isDark, String hex)`.
const THEME_PRESET_STATUS_ERR_IDX: usize = 11;

fn compile_re(pattern: &str) -> Option<Regex> {
    match Regex::new(pattern) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

fn parse_hex_byte(raw: &str) -> Option<u8> {
    match u8::from_str_radix(raw, 16) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

static NAMED_COLOR_ARG_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(
        r"\b([a-zA-Z_][a-zA-Z0-9_]*)\s*:\s*(?:const\s+)?Color\(\s*0[xX]([0-9a-fA-F]{8})\s*\)",
    )
});

static ACCENT_PRESET_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"BistreAccentOption\._p\(\s*'([^']+)'\s*,\s*'([^']+)'\s*\)"));

static THEME_PRESET_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"_\s*p\(\s*'([^']+)'\s*,\s*(?:true|false)\s*,\s*'([^']+)'\s*\)"));

#[derive(Deserialize)]
struct SepiaPaletteDoc {
    presets: BTreeMap<String, BTreeMap<String, serde_json::Value>>,
}

/// Returns true when a token identifier represents a critical, error, or destructive state.
#[must_use]
pub(crate) fn is_critical_token_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("err")
        || lower.contains("danger")
        || lower.contains("destructive")
        || lower.contains("critical")
        || lower.contains("fatal")
        || lower.contains("alert")
}

/// Parses `#RRGGBB`, `#AARRGGBB`, `RRGGBB`, or `AARRGGBB` into `(a, r, g, b)`.
#[must_use]
pub(crate) fn parse_hex_argb(raw: &str) -> Option<(u8, u8, u8, u8)> {
    let hex = raw.trim().trim_start_matches('#');
    match hex.len() {
        6 => {
            let r = parse_hex_byte(hex.get(0..2)?)?;
            let g = parse_hex_byte(hex.get(2..4)?)?;
            let b = parse_hex_byte(hex.get(4..6)?)?;
            Some((0xFF, r, g, b))
        }
        8 => {
            let a = parse_hex_byte(hex.get(0..2)?)?;
            let r = parse_hex_byte(hex.get(2..4)?)?;
            let g = parse_hex_byte(hex.get(4..6)?)?;
            let b = parse_hex_byte(hex.get(6..8)?)?;
            Some((a, r, g, b))
        }
        _ => None,
    }
}

/// Returns true when an ARGB color is an aggressive/vivid red hue unsuitable for
/// non-critical UI tokens, while allowing Bistre's archival sealing-wax and warm amber tones.
#[must_use]
pub(crate) fn is_aggressive_red_argb(a: u8, r: u8, g: u8, b: u8) -> bool {
    if a < 0x40 {
        return false;
    }
    let rf = f64::from(r) / 255.0;
    let gf = f64::from(g) / 255.0;
    let bf = f64::from(b) / 255.0;
    let max = rf.max(gf).max(bf);
    let min = rf.min(gf).min(bf);
    let delta = max - min;
    if delta <= f64::EPSILON {
        return false;
    }
    let lightness = f64::midpoint(max, min);
    let saturation = delta / (1.0 - (2.0 * lightness - 1.0).abs());
    let mut hue = if (max - rf).abs() <= f64::EPSILON {
        60.0 * (((gf - bf) / delta) % 6.0)
    } else if (max - gf).abs() <= f64::EPSILON {
        60.0 * (((bf - rf) / delta) + 2.0)
    } else {
        60.0 * (((rf - gf) / delta) + 4.0)
    };
    if hue < 0.0 {
        hue += 360.0;
    }
    let in_red_hue = hue <= 14.0 || hue >= 342.0;
    let red_lead = i16::from(r) - i16::from(g.max(b));
    in_red_hue
        && r >= 170
        && red_lead >= 120
        && saturation >= 0.62
        && (0.30..=0.68).contains(&lightness)
}

fn line_number_at(text: &str, byte_offset: usize) -> usize {
    text.get(..byte_offset).map_or(1, |prefix| {
        prefix.bytes().filter(|&b| b == b'\n').count() + 1
    })
}

fn check_sepia_palettes_json(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Ok(doc) = serde_json::from_str::<SepiaPaletteDoc>(text) else {
        return;
    };
    for (preset_name, tokens) in &doc.presets {
        for (token_name, val) in tokens {
            if is_critical_token_name(token_name) {
                continue;
            }
            let Some(hex) = val.as_str() else {
                continue;
            };
            let Some((a, r, g, b)) = parse_hex_argb(hex) else {
                continue;
            };
            if is_aggressive_red_argb(a, r, g, b) {
                let line = find_token_line(text, token_name, hex);
                findings.push(Finding::error(
                    rel,
                    line,
                    PALETTE_RULE,
                    format!(
                        "Non-critical palette token `{preset_name}.{token_name}` uses aggressive red `{hex}`."
                    ),
                    FIX_HINT,
                ));
            }
        }
    }
}

fn find_token_line(text: &str, token_name: &str, hex: &str) -> usize {
    for (idx, line) in text.lines().enumerate() {
        if line.contains(token_name) && line.contains(hex) {
            return idx + 1;
        }
    }
    1
}

fn check_bistre_theme_dart(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if let Some(re) = NAMED_COLOR_ARG_RE.as_ref() {
        for caps in re.captures_iter(text) {
            let Some(m) = caps.get(0) else {
                continue;
            };
            let token_name = caps.get(1).map_or("", |c| c.as_str());
            let hex = caps.get(2).map_or("", |c| c.as_str());
            if is_critical_token_name(token_name) {
                continue;
            }
            if let Some((a, r, g, b)) = parse_hex_argb(hex)
                && is_aggressive_red_argb(a, r, g, b)
            {
                findings.push(Finding::error(
                    rel,
                    line_number_at(text, m.start()),
                    PALETTE_RULE,
                    format!(
                        "Non-critical theme token `{token_name}` uses aggressive red `0x{hex}`."
                    ),
                    FIX_HINT,
                ));
            }
        }
    }

    if let Some(re) = ACCENT_PRESET_RE.as_ref() {
        for caps in re.captures_iter(text) {
            let Some(m) = caps.get(0) else {
                continue;
            };
            let preset_id = caps.get(1).map_or("", |c| c.as_str());
            let csv = caps.get(2).map_or("", |c| c.as_str());
            for (idx, part) in csv.split(',').enumerate() {
                if let Some((a, r, g, b)) = parse_hex_argb(part)
                    && is_aggressive_red_argb(a, r, g, b)
                {
                    findings.push(Finding::error(
                        rel,
                        line_number_at(text, m.start()),
                        PALETTE_RULE,
                        format!(
                            "Accent preset `{preset_id}` slot {idx} uses aggressive red `{part}`."
                        ),
                        FIX_HINT,
                    ));
                }
            }
        }
    }

    if let Some(re) = THEME_PRESET_RE.as_ref() {
        for caps in re.captures_iter(text) {
            let Some(m) = caps.get(0) else {
                continue;
            };
            let preset_id = caps.get(1).map_or("", |c| c.as_str());
            let csv = caps.get(2).map_or("", |c| c.as_str());
            for (idx, part) in csv.split(',').enumerate() {
                if idx == THEME_PRESET_STATUS_ERR_IDX {
                    continue;
                }
                if let Some((a, r, g, b)) = parse_hex_argb(part)
                    && is_aggressive_red_argb(a, r, g, b)
                {
                    findings.push(Finding::error(
                        rel,
                        line_number_at(text, m.start()),
                        PALETTE_RULE,
                        format!(
                            "Theme preset `{preset_id}` non-critical slot {idx} uses aggressive red `{part}`."
                        ),
                        FIX_HINT,
                    ));
                }
            }
        }
    }
}

/// Checks `docs/tokens/sepia_palettes.json` and `apps/bistre_app/lib/design/theme/bistre_theme.dart`
/// to ensure non-critical theme and accent tokens do not use aggressive red hues.
pub fn check_bistre_palette_colors(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(json_text) = read_string_opt(&repo_root.join(SEPIA_PALETTES_REL)) {
        check_sepia_palettes_json(SEPIA_PALETTES_REL, &json_text, findings);
    }
    if let Some(dart_text) = read_string_opt(&repo_root.join(BISTRE_THEME_REL)) {
        check_bistre_theme_dart(BISTRE_THEME_REL, &dart_text, findings);
    }
}

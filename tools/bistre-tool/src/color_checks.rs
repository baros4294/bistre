//! Dark brown soot-and-sepia pigment palette and critical-only red guard for
//! `docs/tokens/sepia_palettes.json`.
//!
//! Dart theme token colors in `apps/bistre_app/lib/design/theme/bistre_theme.dart`
//! are guarded by `bistre_forbid_non_critical_red` in `tools/bistre_lints`.

use std::collections::BTreeMap;
use std::path::Path;

use serde::Deserialize;

use crate::Finding;
use crate::io_util::read_string_opt;

const PALETTE_RULE: &str = "bistre-palette-critical-red";
const SEPIA_PALETTES_REL: &str = "docs/tokens/sepia_palettes.json";
const FIX_HINT: &str = "Preserve Bistre's dark brown soot-and-sepia pigment palette and reserve red strictly for critical/destructive semantic tokens such as `status_err` / `statusErr` (see `docs/UI_DESIGN.md`).";

#[derive(Deserialize)]
struct SepiaPaletteDoc {
    presets: BTreeMap<String, BTreeMap<String, serde_json::Value>>,
}

fn parse_hex_byte(raw: &str) -> Option<u8> {
    match u8::from_str_radix(raw, 16) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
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
        6 => Some((
            0xFF,
            parse_hex_byte(hex.get(0..2)?)?,
            parse_hex_byte(hex.get(2..4)?)?,
            parse_hex_byte(hex.get(4..6)?)?,
        )),
        8 => Some((
            parse_hex_byte(hex.get(0..2)?)?,
            parse_hex_byte(hex.get(2..4)?)?,
            parse_hex_byte(hex.get(4..6)?)?,
            parse_hex_byte(hex.get(6..8)?)?,
        )),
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

fn find_token_line(text: &str, token_name: &str, hex: &str) -> usize {
    for (idx, line) in text.lines().enumerate() {
        if line.contains(token_name) && line.contains(hex) {
            return idx + 1;
        }
    }
    1
}

/// Validates `docs/tokens/sepia_palettes.json` contents directly.
pub(crate) fn check_sepia_palettes_json(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Ok(doc) = serde_json::from_str::<SepiaPaletteDoc>(text) else {
        findings.push(Finding::error(
            rel,
            1,
            PALETTE_RULE,
            "Failed to parse `docs/tokens/sepia_palettes.json`.",
            "Fix JSON syntax in `docs/tokens/sepia_palettes.json`.",
        ));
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

/// Checks `docs/tokens/sepia_palettes.json` to ensure non-critical palette tokens
/// do not use aggressive red hues.
pub fn check_bistre_palette_colors(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(json_text) = read_string_opt(&repo_root.join(SEPIA_PALETTES_REL)) {
        check_sepia_palettes_json(SEPIA_PALETTES_REL, &json_text, findings);
    }
}

//! Warm Editorial Bistre terminal palette, glyph tables, layout constants, and capabilities.
//!
//! 1:1 mirror of `tools/cli_ui/tokens.json` and `terminal_theme.dart`.

use std::collections::BTreeMap;
use std::io::IsTerminal;

use crate::guard::fs_util::{lazy_re, push_fmt};

pub(crate) const DEFAULT_WIDTH: usize = 78;
pub(crate) const MIN_CARD_WIDTH: usize = 52;
pub(crate) const MAX_CARD_WIDTH: usize = 96;
pub(crate) const SNIPPET_CONTEXT_LINES: usize = 1;
pub(crate) const DEFAULT_MAX_VIOLATIONS: usize = 25;
pub(crate) const SLOW_CHECK_THRESHOLD_MS: u128 = 3000;

lazy_re!(RE_OSC8, "\x1b\\]8;;[^\x1b\x07]*(?:\x1b\\\\|\x07)");
lazy_re!(RE_CSI, "\x1b\\[[0-9;]*[A-Za-z]");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ColorMode {
    Truecolor,
    Ansi16,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum GlyphMode {
    Unicode,
    Ascii,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CheckStatus {
    Pass,
    Fail,
    Warn,
    Skip,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct PaletteColor {
    #[cfg(test)]
    pub(crate) name: &'static str,
    #[cfg(test)]
    pub(crate) hex: &'static str,
    pub(crate) r: u8,
    pub(crate) g: u8,
    pub(crate) b: u8,
    pub(crate) ansi16: u8,
}

pub(crate) const PALETTE_ACCENT: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "accent",
    #[cfg(test)]
    hex: "#D4945A",
    r: 212,
    g: 148,
    b: 90,
    ansi16: 33,
};
pub(crate) const PALETTE_ACCENT_SOFT: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "accentSoft",
    #[cfg(test)]
    hex: "#E6C39A",
    r: 230,
    g: 195,
    b: 154,
    ansi16: 93,
};
pub(crate) const PALETTE_SUCCESS: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "success",
    #[cfg(test)]
    hex: "#7EB88A",
    r: 126,
    g: 184,
    b: 138,
    ansi16: 32,
};
pub(crate) const PALETTE_ERROR: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "error",
    #[cfg(test)]
    hex: "#D96B52",
    r: 217,
    g: 107,
    b: 82,
    ansi16: 31,
};
pub(crate) const PALETTE_WARNING: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "warning",
    #[cfg(test)]
    hex: "#E0B054",
    r: 224,
    g: 176,
    b: 84,
    ansi16: 33,
};
pub(crate) const PALETTE_MUTED: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "muted",
    #[cfg(test)]
    hex: "#8C857B",
    r: 140,
    g: 133,
    b: 123,
    ansi16: 90,
};
pub(crate) const PALETTE_BORDER: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "border",
    #[cfg(test)]
    hex: "#5C5349",
    r: 92,
    g: 83,
    b: 73,
    ansi16: 90,
};
pub(crate) const PALETTE_TEXT: PaletteColor = PaletteColor {
    #[cfg(test)]
    name: "text",
    #[cfg(test)]
    hex: "#EAE3D9",
    r: 234,
    g: 227,
    b: 217,
    ansi16: 37,
};

#[cfg(test)]
pub(crate) const ALL_PALETTE: [PaletteColor; 8] = [
    PALETTE_ACCENT,
    PALETTE_ACCENT_SOFT,
    PALETTE_SUCCESS,
    PALETTE_ERROR,
    PALETTE_WARNING,
    PALETTE_MUTED,
    PALETTE_BORDER,
    PALETTE_TEXT,
];

#[derive(Debug, Clone, Copy)]
pub(crate) struct TerminalGlyphs {
    pub(crate) pass: &'static str,
    pub(crate) fail: &'static str,
    pub(crate) warn: &'static str,
    pub(crate) skip: &'static str,
    pub(crate) pointer: &'static str,
    pub(crate) top_left: &'static str,
    pub(crate) top_right: &'static str,
    pub(crate) bottom_left: &'static str,
    pub(crate) bottom_right: &'static str,
    pub(crate) horizontal: &'static str,
    pub(crate) vertical: &'static str,
    pub(crate) caret: &'static str,
}

pub(crate) const GLYPHS_UNICODE: TerminalGlyphs = TerminalGlyphs {
    pass: "\u{2713}",
    fail: "\u{2717}",
    warn: "\u{25B2}",
    skip: "\u{25CB}",
    pointer: "\u{25B8}",
    top_left: "\u{256D}",
    top_right: "\u{256E}",
    bottom_left: "\u{2570}",
    bottom_right: "\u{256F}",
    horizontal: "\u{2500}",
    vertical: "\u{2502}",
    caret: "^",
};

pub(crate) const GLYPHS_ASCII: TerminalGlyphs = TerminalGlyphs {
    pass: "[ok]",
    fail: "[fail]",
    warn: "[warn]",
    skip: "[skip]",
    pointer: ">",
    top_left: "+",
    top_right: "+",
    bottom_left: "+",
    bottom_right: "+",
    horizontal: "-",
    vertical: "|",
    caret: "^",
};

#[derive(Debug, Clone)]
pub(crate) struct TerminalCapabilities {
    pub(crate) color_mode: ColorMode,
    pub(crate) glyph_mode: GlyphMode,
    pub(crate) hyperlinks: bool,
    pub(crate) verbose: bool,
    pub(crate) width: usize,
}

impl TerminalCapabilities {
    pub(crate) fn detect(force_verbose: Option<bool>) -> Self {
        let env_map: BTreeMap<String, String> = std::env::vars().collect();
        let tty = std::io::stdout().is_terminal();
        Self::detect_from(&env_map, tty, None, force_verbose, cfg!(windows))
    }

    pub(crate) fn detect_from(
        env: &BTreeMap<String, String>,
        tty: bool,
        columns: Option<usize>,
        force_verbose: Option<bool>,
        is_windows: bool,
    ) -> Self {
        let get = |k: &str| env.get(k).map_or("", String::as_str).trim();
        let no_color = !get("NO_COLOR").is_empty();
        let is_dumb = get("TERM").eq_ignore_ascii_case("dumb");
        let force_color = !no_color
            && !is_dumb
            && (is_truthy(get("FORCE_COLOR")) || is_truthy(get("CLICOLOR_FORCE")));
        let colorterm = get("COLORTERM").to_ascii_lowercase();
        let term_program = get("TERM_PROGRAM").to_ascii_lowercase();
        let supports_truecolor = colorterm.contains("truecolor")
            || colorterm.contains("24bit")
            || !get("WT_SESSION").is_empty()
            || matches!(
                term_program.as_str(),
                "wezterm" | "iterm.app" | "vscode" | "ghostty" | "kitty" | "alacritty"
            );
        let color_mode = if no_color || is_dumb || (!tty && !force_color) {
            ColorMode::None
        } else if supports_truecolor {
            ColorMode::Truecolor
        } else {
            ColorMode::Ansi16
        };
        let locale = env
            .get("LC_ALL")
            .or_else(|| env.get("LC_CTYPE"))
            .or_else(|| env.get("LANG"))
            .map_or("", String::as_str)
            .trim()
            .to_ascii_lowercase();
        let non_utf8 = !is_windows && !locale.is_empty() && !locale.contains("utf");
        let glyph_mode =
            if color_mode == ColorMode::None || is_dumb || get("BISTRE_ASCII") == "1" || non_utf8 {
                GlyphMode::Ascii
            } else {
                GlyphMode::Unicode
            };
        let ci_val = get("CI").to_ascii_lowercase();
        let is_ci = ci_val == "true" || ci_val == "1";
        let hyperlinks = tty && !no_color && !is_ci && !is_dumb && color_mode != ColorMode::None;
        let verbose = force_verbose.unwrap_or_else(|| get("BISTRE_VERBOSE") == "1");
        let env_cols = match get("COLUMNS").parse::<usize>() {
            Ok(c) if c > 0 => Some(c),
            _ => None,
        };
        Self {
            color_mode,
            glyph_mode,
            hyperlinks,
            verbose,
            width: columns
                .or(env_cols)
                .unwrap_or(DEFAULT_WIDTH)
                .clamp(MIN_CARD_WIDTH, MAX_CARD_WIDTH),
        }
    }
}

fn is_truthy(val: &str) -> bool {
    !val.is_empty() && val != "0"
}

#[derive(Debug, Clone)]
pub(crate) struct TerminalStyle {
    pub(crate) caps: TerminalCapabilities,
    pub(crate) glyphs: TerminalGlyphs,
}

impl TerminalStyle {
    pub(crate) fn new(caps: TerminalCapabilities) -> Self {
        let glyphs = match caps.glyph_mode {
            GlyphMode::Unicode => GLYPHS_UNICODE,
            GlyphMode::Ascii => GLYPHS_ASCII,
        };
        Self { caps, glyphs }
    }

    pub(crate) fn paint(&self, text: &str, color: PaletteColor, bold: bool) -> String {
        if text.is_empty() || self.caps.color_mode == ColorMode::None {
            return text.to_owned();
        }
        let b = if bold { "1;" } else { "" };
        match self.caps.color_mode {
            ColorMode::Truecolor => {
                format!(
                    "\x1b[{b}38;2;{};{};{}m{text}\x1b[0m",
                    color.r, color.g, color.b
                )
            }
            ColorMode::Ansi16 => format!("\x1b[{b}{}m{text}\x1b[0m", color.ansi16),
            ColorMode::None => text.to_owned(),
        }
    }

    pub(crate) fn pill(&self, label: &str, color: PaletteColor) -> String {
        self.paint(&format!("[{label}]"), color, true)
    }

    pub(crate) fn file_link(&self, display: &str, abs_path: &str) -> String {
        if !self.caps.hyperlinks || abs_path.is_empty() {
            return display.to_owned();
        }
        let norm = abs_path.replace('\\', "/");
        let prefixed = if norm.starts_with('/') {
            norm
        } else {
            format!("/{norm}")
        };
        let encoded = encode_file_uri_path(&prefixed);
        format!("\x1b]8;;file://{encoded}\x1b\\{display}\x1b]8;;\x1b\\")
    }
}

fn encode_file_uri_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~' | b':') {
            out.push(char::from(b));
        } else {
            push_fmt(&mut out, format_args!("%{b:02X}"));
        }
    }
    out
}

pub(crate) fn strip_ansi(input: &str) -> String {
    let s1 = match RE_OSC8.as_ref() {
        Some(re) => re.replace_all(input, "").into_owned(),
        None => input.to_owned(),
    };
    match RE_CSI.as_ref() {
        Some(re) => re.replace_all(&s1, "").into_owned(),
        None => s1,
    }
}

pub(crate) fn visible_len(input: &str) -> usize {
    strip_ansi(input).chars().count()
}

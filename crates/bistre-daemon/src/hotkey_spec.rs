//! Platform-neutral shortcut combo parser for Linux global hotkey registration.

#![cfg(any(target_os = "linux", test))]

const MOD_CTRL: u8 = 1 << 0;
const MOD_ALT: u8 = 1 << 1;
const MOD_SHIFT: u8 = 1 << 2;
const MOD_META: u8 = 1 << 3;

/// Parsed modifier + key specification for Linux global hotkey registration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct HotkeySpec {
    mods: u8,
    pub(crate) key: HotkeyKey,
}

/// Supported main key for global quick-entry shortcuts (matches Windows `host_hotkey.cpp`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HotkeyKey {
    Letter(char),
    Digit(char),
    Function(u8),
    Comma,
    Period,
    Slash,
    Semicolon,
}

impl HotkeySpec {
    /// Parses Bistre's saved combo form (`Ctrl+Alt+Shift+B`, `Meta+F2`, etc.).
    /// Requires at least one of `Ctrl`, `Alt`, or `Meta` so typing in other apps is never hijacked.
    pub(crate) fn parse(combo: &str) -> Option<Self> {
        let trimmed = combo.trim();
        if trimmed.is_empty() || trimmed.len() > 32 {
            return None;
        }
        let mut mods = 0_u8;
        let mut key: Option<HotkeyKey> = None;
        for raw_part in trimmed.split('+') {
            let part = raw_part.trim();
            if part.is_empty() {
                continue;
            }
            match part.to_ascii_lowercase().as_str() {
                "ctrl" | "control" => mods |= MOD_CTRL,
                "alt" => mods |= MOD_ALT,
                "shift" => mods |= MOD_SHIFT,
                "meta" | "win" | "super" => mods |= MOD_META,
                _ => {
                    if key.is_some() {
                        return None;
                    }
                    key = Some(parse_hotkey_key(part)?);
                }
            }
        }
        if (mods & (MOD_CTRL | MOD_ALT | MOD_META)) == 0 {
            return None;
        }
        Some(Self { mods, key: key? })
    }

    /// Formats this combo as an XDG Desktop Portal `GlobalShortcuts` `preferred_trigger` string
    /// (GTK accelerator syntax, e.g. `<Control><Alt><Shift>b`).
    pub(crate) fn to_xdg_trigger(&self) -> String {
        let mut out = String::new();
        if (self.mods & MOD_CTRL) != 0 {
            out.push_str("<Control>");
        }
        if (self.mods & MOD_ALT) != 0 {
            out.push_str("<Alt>");
        }
        if (self.mods & MOD_SHIFT) != 0 {
            out.push_str("<Shift>");
        }
        if (self.mods & MOD_META) != 0 {
            out.push_str("<Super>");
        }
        match self.key {
            HotkeyKey::Letter(c) => out.push(c.to_ascii_lowercase()),
            HotkeyKey::Digit(c) => out.push(c),
            HotkeyKey::Function(n) => {
                out.push('F');
                out.push_str(&n.to_string());
            }
            HotkeyKey::Comma => out.push_str("comma"),
            HotkeyKey::Period => out.push_str("period"),
            HotkeyKey::Slash => out.push_str("slash"),
            HotkeyKey::Semicolon => out.push_str("semicolon"),
        }
        out
    }

    /// Returns the X11 keysym for the main key.
    pub(crate) const fn x11_keysym(&self) -> u32 {
        match self.key {
            HotkeyKey::Letter(c) => c.to_ascii_lowercase() as u32,
            HotkeyKey::Digit(c) => c as u32,
            HotkeyKey::Function(n) => 0xFFBD_u32 + (n as u32),
            HotkeyKey::Comma => 0x002C,
            HotkeyKey::Period => 0x002E,
            HotkeyKey::Slash => 0x002F,
            HotkeyKey::Semicolon => 0x003B,
        }
    }

    /// Returns the X11 modifier bitmask (`Shift=1`, `Control=4`, `Mod1/Alt=8`, `Mod4/Super=64`).
    pub(crate) const fn x11_modifiers(&self) -> u16 {
        let mut mask = 0_u16;
        if (self.mods & MOD_SHIFT) != 0 {
            mask |= 1 << 0;
        }
        if (self.mods & MOD_CTRL) != 0 {
            mask |= 1 << 2;
        }
        if (self.mods & MOD_ALT) != 0 {
            mask |= 1 << 3;
        }
        if (self.mods & MOD_META) != 0 {
            mask |= 1 << 6;
        }
        mask
    }
}

fn parse_hotkey_key(part: &str) -> Option<HotkeyKey> {
    let bytes = part.as_bytes();
    if bytes.len() == 1 {
        let ch = char::from(*bytes.first()?);
        return match ch.to_ascii_uppercase() {
            'A'..='Z' => Some(HotkeyKey::Letter(ch.to_ascii_uppercase())),
            '0'..='9' => Some(HotkeyKey::Digit(ch)),
            ',' => Some(HotkeyKey::Comma),
            '.' => Some(HotkeyKey::Period),
            '/' => Some(HotkeyKey::Slash),
            ';' => Some(HotkeyKey::Semicolon),
            _ => None,
        };
    }
    let rest = part.strip_prefix('F').or_else(|| part.strip_prefix('f'))?;
    let n = match rest.parse::<u8>() {
        Ok(v) if (1..=12).contains(&v) => v,
        _ => return None,
    };
    Some(HotkeyKey::Function(n))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_combos_and_formats_xdg_trigger() {
        let spec = HotkeySpec::parse("Ctrl+Alt+Shift+B");
        assert!(spec.is_some());
        if let Some(s) = spec {
            assert_eq!(s.to_xdg_trigger(), "<Control><Alt><Shift>b");
            assert_eq!(s.x11_keysym(), u32::from(b'b'));
            assert_eq!(s.x11_modifiers(), (1 << 0) | (1 << 2) | (1 << 3));
        }
        let fn_spec = HotkeySpec::parse("Meta+F10");
        assert!(fn_spec.is_some());
        if let Some(s) = fn_spec {
            assert_eq!(s.to_xdg_trigger(), "<Super>F10");
            assert_eq!(s.x11_keysym(), 0xFFC7);
        }
        assert!(HotkeySpec::parse("").is_none());
        assert!(HotkeySpec::parse("Shift+B").is_none());
        assert!(HotkeySpec::parse("B").is_none());
    }
}

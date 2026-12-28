//! Typed custom theme color token overrides persisted under `settings.ui_prefs["customTheme"]`.

use std::fmt;

use serde::de::{self, Deserializer, MapAccess, Visitor};
use serde::{Deserialize, Serialize};

/// Typed custom theme overrides matching the canonical 12 color token keys and `autoContrast`.
///
/// Serializes to the exact `customTheme` JSON wire shape (`camelCase` token keys, `None` tokens
/// omitted, `autoContrast` always present when non-default).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CustomThemeOverrides {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bg_canvas: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bg_surface: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bg_elevated: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ink_primary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ink_secondary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ink_muted: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accent_wax: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accent_brass: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub border_hairline: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_ok: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_warn: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_err: Option<String>,
    pub auto_contrast: bool,
}

impl<'de> Deserialize<'de> for CustomThemeOverrides {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct CustomThemeVisitor;

        impl<'de> Visitor<'de> for CustomThemeVisitor {
            type Value = CustomThemeOverrides;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a custom theme JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CustomThemeOverrides::default();
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "bgCanvas" => out.bg_canvas = map.next_value()?,
                        "bgSurface" => out.bg_surface = map.next_value()?,
                        "bgElevated" => out.bg_elevated = map.next_value()?,
                        "inkPrimary" => out.ink_primary = map.next_value()?,
                        "inkSecondary" => out.ink_secondary = map.next_value()?,
                        "inkMuted" => out.ink_muted = map.next_value()?,
                        "accentWax" => out.accent_wax = map.next_value()?,
                        "accentBrass" => out.accent_brass = map.next_value()?,
                        "borderHairline" => out.border_hairline = map.next_value()?,
                        "statusOk" => out.status_ok = map.next_value()?,
                        "statusWarn" => out.status_warn = map.next_value()?,
                        "statusErr" => out.status_err = map.next_value()?,
                        "autoContrast" => out.auto_contrast = map.next_value()?,
                        other => return Err(de::Error::unknown_field(other, &[])),
                    }
                }
                Ok(out)
            }
        }

        deserializer.deserialize_map(CustomThemeVisitor)
    }
}

impl Default for CustomThemeOverrides {
    fn default() -> Self {
        Self {
            bg_canvas: None,
            bg_surface: None,
            bg_elevated: None,
            ink_primary: None,
            ink_secondary: None,
            ink_muted: None,
            accent_wax: None,
            accent_brass: None,
            border_hairline: None,
            status_ok: None,
            status_warn: None,
            status_err: None,
            auto_contrast: true,
        }
    }
}

impl CustomThemeOverrides {
    /// Returns the 12 color token slots in canonical wire order.
    #[must_use]
    pub const fn token_slots(&self) -> [&Option<String>; 12] {
        [
            &self.bg_canvas,
            &self.bg_surface,
            &self.bg_elevated,
            &self.ink_primary,
            &self.ink_secondary,
            &self.ink_muted,
            &self.accent_wax,
            &self.accent_brass,
            &self.border_hairline,
            &self.status_ok,
            &self.status_warn,
            &self.status_err,
        ]
    }

    /// Returns mutable references to the 12 color token slots in canonical wire order.
    pub const fn token_slots_mut(&mut self) -> [&mut Option<String>; 12] {
        [
            &mut self.bg_canvas,
            &mut self.bg_surface,
            &mut self.bg_elevated,
            &mut self.ink_primary,
            &mut self.ink_secondary,
            &mut self.ink_muted,
            &mut self.accent_wax,
            &mut self.accent_brass,
            &mut self.border_hairline,
            &mut self.status_ok,
            &mut self.status_warn,
            &mut self.status_err,
        ]
    }

    /// Returns `true` when none of the 12 color token overrides are set.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.token_slots().into_iter().all(Option::is_none)
    }

    /// Returns `true` when all color token overrides are empty and `auto_contrast` is `true`.
    #[must_use]
    pub fn is_default(&self) -> bool {
        self.is_empty() && self.auto_contrast
    }
}

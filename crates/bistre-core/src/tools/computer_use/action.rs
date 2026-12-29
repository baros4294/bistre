//! Pure parse-don't-validate types, coordinate/display bounds, and wire parsing for `computer_use`.

use std::borrow::Cow;

use bistre_protocol::BistreResult;
use serde::Serialize;
use serde_json::Value;

/// Maximum characters accepted by the `type` action.
pub(crate) const MAX_TYPE_CHARS: usize = 4_000;
/// Maximum byte length accepted by the `key` chord action.
pub(crate) const MAX_KEY_LEN: usize = 64;
/// Maximum coordinate value accepted on either axis.
pub(crate) const MAX_COORD: i64 = 16_384;
/// Maximum absolute scroll delta accepted on either axis.
pub(crate) const MAX_SCROLL_DELTA: i64 = 10_000;
/// Maximum base64 screenshot bytes kept transiently for the next turn (`2 MiB`).
pub(crate) const MAX_TRANSIENT_SCREENSHOT_B64_BYTES: usize = 2 * 1024 * 1024;
/// Minimum allowed display scale factor in milli-units (`0.25x`).
pub(crate) const MIN_DISPLAY_SCALE_MILLI: u32 = 250;
/// Maximum allowed display scale factor in milli-units (`8.0x`).
pub(crate) const MAX_DISPLAY_SCALE_MILLI: u32 = 8_000;
/// Maximum characters accepted by the Android Termux shell action.
pub(crate) const MAX_TERMUX_CMD_CHARS: usize = 16_384;

/// Coordinate guaranteed to lie within `0..=MAX_COORD`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub(crate) struct ScreenCoord(i64);

impl ScreenCoord {
    pub(crate) fn try_new(value: i64) -> BistreResult<Self> {
        if !(0..=MAX_COORD).contains(&value) {
            return Err(crate::tool_spill::err_invalid("coord_out_of_bounds"));
        }
        Ok(Self(value))
    }

    pub(crate) const fn value(self) -> i64 {
        self.0
    }
}

/// Validated 2D logical screen point with both coordinates in `0..=MAX_COORD`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ScreenPoint {
    pub(crate) x: ScreenCoord,
    pub(crate) y: ScreenCoord,
}

impl ScreenPoint {
    pub(crate) fn try_new(x: i64, y: i64) -> BistreResult<Self> {
        Ok(Self {
            x: ScreenCoord::try_new(x)?,
            y: ScreenCoord::try_new(y)?,
        })
    }
}

/// Scroll delta guaranteed to lie within `-MAX_SCROLL_DELTA..=MAX_SCROLL_DELTA`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub(crate) struct ScrollDelta(i64);

impl ScrollDelta {
    pub(crate) fn try_new(value: i64) -> BistreResult<Self> {
        if !(-MAX_SCROLL_DELTA..=MAX_SCROLL_DELTA).contains(&value) {
            return Err(crate::tool_spill::err_invalid("scroll_out_of_bounds"));
        }
        Ok(Self(value))
    }
}

/// Deterministic display dimensions and fixed-point milli-scale (`1000 == 1.0x`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct DisplayBounds {
    width: u32,
    height: u32,
    scale_factor_milli: u32,
}

impl DisplayBounds {
    /// Validates display dimensions (`1..=MAX_COORD`) and milli-scale (`250..=8000`).
    pub(crate) fn try_new(width: u32, height: u32, scale_factor_milli: u32) -> BistreResult<Self> {
        let max_dim = u32::try_from(MAX_COORD).unwrap_or(16_384);
        if width == 0 || height == 0 || width > max_dim || height > max_dim {
            return Err(crate::tool_spill::err_invalid("display_bounds_invalid"));
        }
        if !(MIN_DISPLAY_SCALE_MILLI..=MAX_DISPLAY_SCALE_MILLI).contains(&scale_factor_milli) {
            return Err(crate::tool_spill::err_invalid("display_scale_invalid"));
        }
        Ok(Self {
            width,
            height,
            scale_factor_milli,
        })
    }

    /// Parses optional `display` object (`width`, `height`, optional `scale_factor_milli`) from
    /// tool arguments, failing closed when partially specified or out of bounds.
    pub(crate) fn parse_optional(args: &Value) -> BistreResult<Option<Self>> {
        let Some(display) = args.get("display") else {
            return Ok(None);
        };
        if display.is_null() {
            return Ok(None);
        }
        let width_raw = display
            .get("width")
            .and_then(Value::as_u64)
            .ok_or_else(|| crate::tool_spill::err_invalid("display_bounds_invalid"))?;
        let width = u32::try_from(width_raw)
            .map_err(|_| crate::tool_spill::err_invalid("display_bounds_invalid"))?;
        let height_raw = display
            .get("height")
            .and_then(Value::as_u64)
            .ok_or_else(|| crate::tool_spill::err_invalid("display_bounds_invalid"))?;
        let height = u32::try_from(height_raw)
            .map_err(|_| crate::tool_spill::err_invalid("display_bounds_invalid"))?;
        let scale = match display.get("scale_factor_milli") {
            None | Some(Value::Null) => 1_000,
            Some(v) => {
                let raw = v
                    .as_u64()
                    .ok_or_else(|| crate::tool_spill::err_invalid("display_scale_invalid"))?;
                u32::try_from(raw)
                    .map_err(|_| crate::tool_spill::err_invalid("display_scale_invalid"))?
            }
        };
        Ok(Some(Self::try_new(width, height, scale)?))
    }

    /// Verifies that `point` falls strictly inside `[0, width) x [0, height)` and converts it to
    /// physical pixels using deterministic integer arithmetic (round half up).
    pub(crate) fn scale_to_physical(&self, point: ScreenPoint) -> BistreResult<(u32, u32)> {
        let x = u32::try_from(point.x.value())
            .map_err(|_| crate::tool_spill::err_invalid("coord_out_of_bounds"))?;
        let y = u32::try_from(point.y.value())
            .map_err(|_| crate::tool_spill::err_invalid("coord_out_of_bounds"))?;
        if x >= self.width || y >= self.height {
            return Err(crate::tool_spill::err_invalid("coord_outside_display"));
        }
        Ok((
            scale_axis(x, self.scale_factor_milli)?,
            scale_axis(y, self.scale_factor_milli)?,
        ))
    }
}

fn scale_axis(coord: u32, scale_milli: u32) -> BistreResult<u32> {
    let scaled = u64::from(coord)
        .checked_mul(u64::from(scale_milli))
        .and_then(|v| v.checked_add(500))
        .map(|v| v / 1_000)
        .ok_or_else(|| crate::tool_spill::err_invalid("display_scale_overflow"))?;
    u32::try_from(scaled).map_err(|_| crate::tool_spill::err_invalid("display_scale_overflow"))
}

/// Text payload guaranteed non-empty, `<= MAX_TYPE_CHARS`, and free of forbidden control chars.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub(crate) struct TypeText(String);

impl TypeText {
    pub(crate) fn try_new(text: String) -> BistreResult<Self> {
        if text.is_empty() || text.chars().count() > MAX_TYPE_CHARS {
            return Err(crate::tool_spill::err_invalid("text_out_of_bounds"));
        }
        if text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
        {
            return Err(crate::tool_spill::err_invalid("control_chars_forbidden"));
        }
        Ok(Self(text))
    }
}

/// Trimmed ASCII-graphic key chord guaranteed non-empty and `<= MAX_KEY_LEN` bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub(crate) struct KeyChord(String);

impl KeyChord {
    pub(crate) fn try_new(raw: &str) -> BistreResult<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(crate::tool_spill::err_invalid("missing_key"));
        }
        if trimmed.len() > MAX_KEY_LEN || !trimmed.bytes().all(|b| b.is_ascii_graphic()) {
            return Err(crate::tool_spill::err_invalid("key_out_of_bounds"));
        }
        Ok(Self(trimmed.to_owned()))
    }
}

/// Bounded base64 screenshot string kept strictly in memory for the next turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TransientScreenshotB64(String);

impl TransientScreenshotB64 {
    pub(crate) fn parse(raw: String) -> BistreResult<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_screenshot_base64"));
        }
        if trimmed.len() > MAX_TRANSIENT_SCREENSHOT_B64_BYTES {
            return Err(crate::tool_spill::err_invalid("screenshot_too_large"));
        }
        let valid_b64 = trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'-' | b'_'));
        if !valid_b64 {
            return Err(crate::tool_spill::err_invalid("invalid_screenshot_base64"));
        }
        Ok(Self(if trimmed.len() == raw.len() {
            raw
        } else {
            trimmed.to_owned()
        }))
    }

    pub(crate) fn into_inner(self) -> String {
        self.0
    }
}

/// Strictly validated `computer_use` action parsed from tool arguments.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub(crate) enum ComputerUseAction {
    Screenshot,
    Click {
        x: ScreenCoord,
        y: ScreenCoord,
    },
    DoubleClick {
        x: ScreenCoord,
        y: ScreenCoord,
    },
    RightClick {
        x: ScreenCoord,
        y: ScreenCoord,
    },
    Move {
        x: ScreenCoord,
        y: ScreenCoord,
    },
    Type {
        text: TypeText,
    },
    Key {
        key: KeyChord,
    },
    Scroll {
        x: ScreenCoord,
        y: ScreenCoord,
        delta_x: ScrollDelta,
        delta_y: ScrollDelta,
    },
}

impl ComputerUseAction {
    pub(crate) const fn action_name(&self) -> &'static str {
        match self {
            Self::Screenshot => "screenshot",
            Self::Click { .. } => "click",
            Self::DoubleClick { .. } => "double_click",
            Self::RightClick { .. } => "right_click",
            Self::Move { .. } => "move",
            Self::Type { .. } => "type",
            Self::Key { .. } => "key",
            Self::Scroll { .. } => "scroll",
        }
    }

    pub(crate) const fn point(&self) -> Option<ScreenPoint> {
        match *self {
            Self::Click { x, y }
            | Self::DoubleClick { x, y }
            | Self::RightClick { x, y }
            | Self::Move { x, y }
            | Self::Scroll { x, y, .. } => Some(ScreenPoint { x, y }),
            Self::Screenshot | Self::Type { .. } | Self::Key { .. } => None,
        }
    }
}

fn req_i64(obj: &serde_json::Map<String, Value>, key: &str) -> BistreResult<i64> {
    obj.get(key)
        .and_then(Value::as_i64)
        .ok_or_else(|| crate::tool_spill::err_invalid("invalid_computer_action"))
}

fn opt_i64_or_zero(obj: &serde_json::Map<String, Value>, key: &str) -> BistreResult<i64> {
    match obj.get(key) {
        None => Ok(0),
        Some(v) => v
            .as_i64()
            .ok_or_else(|| crate::tool_spill::err_invalid("invalid_computer_action")),
    }
}

fn req_str<'a>(obj: &'a serde_json::Map<String, Value>, key: &str) -> BistreResult<&'a str> {
    obj.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| crate::tool_spill::err_invalid("invalid_computer_action"))
}

fn parse_point_fields(obj: &serde_json::Map<String, Value>) -> BistreResult<ScreenPoint> {
    ScreenPoint::try_new(req_i64(obj, "x")?, req_i64(obj, "y")?)
}

/// Parses untrusted JSON tool arguments into a validated [`ComputerUseAction`].
pub(crate) fn parse_action(args: &Value) -> BistreResult<ComputerUseAction> {
    let display = DisplayBounds::parse_optional(args)?;
    let obj = args
        .as_object()
        .ok_or_else(|| crate::tool_spill::err_invalid("invalid_computer_action"))?;
    let action_name = req_str(obj, "action")?;
    let action = match action_name {
        "screenshot" => ComputerUseAction::Screenshot,
        "click" => {
            let p = parse_point_fields(obj)?;
            ComputerUseAction::Click { x: p.x, y: p.y }
        }
        "double_click" => {
            let p = parse_point_fields(obj)?;
            ComputerUseAction::DoubleClick { x: p.x, y: p.y }
        }
        "right_click" => {
            let p = parse_point_fields(obj)?;
            ComputerUseAction::RightClick { x: p.x, y: p.y }
        }
        "move" => {
            let p = parse_point_fields(obj)?;
            ComputerUseAction::Move { x: p.x, y: p.y }
        }
        "type" => ComputerUseAction::Type {
            text: TypeText::try_new(req_str(obj, "text")?.to_owned())?,
        },
        "key" => ComputerUseAction::Key {
            key: KeyChord::try_new(req_str(obj, "key")?)?,
        },
        "scroll" => {
            let p = parse_point_fields(obj)?;
            ComputerUseAction::Scroll {
                x: p.x,
                y: p.y,
                delta_x: ScrollDelta::try_new(opt_i64_or_zero(obj, "delta_x")?)?,
                delta_y: ScrollDelta::try_new(opt_i64_or_zero(obj, "delta_y")?)?,
            }
        }
        _ => return Err(crate::tool_spill::err_invalid("invalid_computer_action")),
    };
    if let (Some(bounds), Some(point)) = (display, action.point()) {
        let _physical = bounds.scale_to_physical(point)?;
    }
    Ok(action)
}

/// Wire payload for Android Termux shell execution over the native host bridge.
#[derive(Serialize)]
pub(crate) struct TermuxShellAction<'a> {
    pub(crate) action: &'static str,
    pub(crate) command: &'a str,
    pub(crate) work_dir: Option<Cow<'a, str>>,
    pub(crate) timeout_secs: u64,
}

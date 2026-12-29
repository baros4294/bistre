//! Fail-closed Computer use (desktop) and Phone use (Android) tool contract and host-action
//! broker (Spec 04 & Spec 06).
//!
//! Safety invariants:
//! - Off by default (`settings.ui_prefs.computerUseEnabled == true` required to expose the tool).
//! - Never exposed to sub-agents, read-only Plan mode, or Write mode.
//! - Every single call requires explicit user approval (never auto-approved by preset, tool-allow
//!   policy, or `ApproveForThread`).
//! - All inputs are parsed and bounded at the boundary (`text <= 4,000` chars, `key <= 64` chars,
//!   coordinates `0..=16_384`, scroll delta `-10_000..=10_000`).
//! - Screenshots returned by the host stay strictly in memory for the immediate next model step
//!   and are never persisted to SQLite or disk.

mod action;
mod broker;

#[cfg(test)]
mod tests;

use bistre_storage::StorageHandle;
#[cfg(test)]
use serde_json::{Value, json};

#[cfg(test)]
use action::{
    ComputerUseAction, DisplayBounds, KeyChord, MAX_TRANSIENT_SCREENSHOT_B64_BYTES, ScreenCoord,
    ScreenPoint, ScrollDelta, parse_action,
};
use action::{MAX_COORD, MAX_KEY_LEN, MAX_SCROLL_DELTA, MAX_TYPE_CHARS};
pub(crate) use broker::{HostActionBroker, HostActionResponse};

pub(crate) const TRANSIENT_SCREENSHOT_LABEL: &str =
    "Transient screen capture from the previous computer_use action:";

/// Returns `true` only when `kv_meta["settings.ui_prefs"]` explicitly enables `computerUseEnabled`.
/// Fails closed (`false`) on missing or unreadable preferences.
pub(crate) fn is_computer_use_enabled(storage: &StorageHandle) -> bool {
    crate::catalog::settings_import_guard::read_ui_pref_bool(
        storage,
        crate::catalog::settings_import_guard::UI_PREF_COMPUTER_USE_ENABLED,
    )
}

static COMPUTER_USE_PARAMS_SCHEMA: std::sync::LazyLock<crate::agent_tools::WireSchema> =
    std::sync::LazyLock::new(|| {
        let schema = format!(
            r#"{{"type":"object","properties":{{"action":{{"type":"string","enum":["screenshot","click","double_click","right_click","move","type","key","scroll"]}},"x":{{"type":"integer","minimum":0,"maximum":{MAX_COORD}}},"y":{{"type":"integer","minimum":0,"maximum":{MAX_COORD}}},"text":{{"type":"string","maxLength":{MAX_TYPE_CHARS}}},"key":{{"type":"string","maxLength":{MAX_KEY_LEN}}},"delta_x":{{"type":"integer","minimum":-{MAX_SCROLL_DELTA},"maximum":{MAX_SCROLL_DELTA}}},"delta_y":{{"type":"integer","minimum":-{MAX_SCROLL_DELTA},"maximum":{MAX_SCROLL_DELTA}}}}},"required":["action"]}}"#
        );
        crate::tools::dispatch::parse_wire_schema(&schema)
    });

static COMPUTER_USE_DESKTOP_SCHEMA: std::sync::LazyLock<crate::agent_tools::WireFunctionDef> =
    std::sync::LazyLock::new(|| {
        crate::agent_tools::WireFunctionDef::new(
            "computer_use",
            "Computer use: inspect or interact with the desktop screen (screenshot, click, double_click, right_click, move, type, key chords, scroll). Every call requires explicit user approval.",
            COMPUTER_USE_PARAMS_SCHEMA.clone(),
        )
    });

static COMPUTER_USE_ANDROID_SCHEMA: std::sync::LazyLock<crate::agent_tools::WireFunctionDef> =
    std::sync::LazyLock::new(|| {
        crate::agent_tools::WireFunctionDef::new(
            "computer_use",
            "Phone use: inspect or interact with the Android screen via Accessibility (screenshot, click, double_click, right_click, move, type, key including back/home/recents/notifications, scroll). Every call requires explicit user approval.",
            COMPUTER_USE_PARAMS_SCHEMA.clone(),
        )
    });

/// Canonical tool definition for `computer_use` (adapts wording for Android Phone use).
pub(crate) fn computer_use_schema(is_android: bool) -> crate::agent_tools::WireFunctionDef {
    if is_android {
        COMPUTER_USE_ANDROID_SCHEMA.clone()
    } else {
        COMPUTER_USE_DESKTOP_SCHEMA.clone()
    }
}

/// Appends ephemeral `computer_use` PNG screenshots (never stored to disk or SQLite) to the
/// outbound request turns for the next model step only.
#[cfg(test)]
pub(crate) fn append_transient_images(
    dialect: bistre_protocol::ProviderDialect,
    items: &mut Vec<Value>,
    shots: &[String],
) {
    if shots.is_empty() {
        return;
    }
    match dialect {
        bistre_protocol::ProviderDialect::OpenAi => {
            let mut parts =
                vec![json!({ "type": "input_text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                parts.push(json!({ "type": "input_image", "image_url": format!("data:image/png;base64,{b64}") }));
            }
            items.push(json!({ "role": "user", "content": parts }));
        }
        bistre_protocol::ProviderDialect::CustomOpenAi => {
            let mut parts = vec![json!({ "type": "text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                parts.push(json!({ "type": "image_url", "image_url": { "url": format!("data:image/png;base64,{b64}") } }));
            }
            items.push(json!({ "role": "user", "content": parts }));
        }
        bistre_protocol::ProviderDialect::Anthropic => {
            let mut blocks = vec![json!({ "type": "text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                blocks.push(json!({ "type": "image", "source": { "type": "base64", "media_type": "image/png", "data": b64 } }));
            }
            if let Some(last) = items.last_mut()
                && last.get("role").and_then(Value::as_str) == Some("user")
                && let Some(arr) = last.get_mut("content").and_then(Value::as_array_mut)
            {
                arr.extend(blocks);
            } else {
                items.push(json!({ "role": "user", "content": blocks }));
            }
        }
        bistre_protocol::ProviderDialect::GoogleGemini => {
            let mut parts = vec![json!({ "type": "text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                parts.push(json!({ "type": "image", "data": b64, "mime_type": "image/png" }));
            }
            if let Some(last) = items.last_mut()
                && last.get("type").and_then(Value::as_str) == Some("user_input")
                && let Some(arr) = last.get_mut("content").and_then(Value::as_array_mut)
            {
                arr.extend(parts);
            } else if items
                .iter()
                .any(|item| item.get("role").is_some() && item.get("type").is_none())
            {
                items.push(json!({ "role": "user", "content": parts }));
            } else {
                items.push(json!({ "type": "user_input", "content": parts }));
            }
        }
        bistre_protocol::ProviderDialect::Unknown => {}
    }
}

/// Appends ephemeral `computer_use` PNG screenshots to a Gemini `generateContent` `contents` array.
#[cfg(test)]
pub(crate) fn append_transient_images_gemini_gc(contents: &mut Vec<Value>, shots: &[String]) {
    if shots.is_empty() {
        return;
    }
    let mut parts = vec![json!({ "text": TRANSIENT_SCREENSHOT_LABEL })];
    for b64 in shots {
        parts.push(json!({ "inlineData": { "mimeType": "image/png", "data": b64 } }));
    }
    if let Some(last) = contents.last_mut()
        && last.get("role").and_then(Value::as_str) == Some("user")
        && let Some(arr) = last.get_mut("parts").and_then(Value::as_array_mut)
    {
        arr.extend(parts);
    } else {
        contents.push(json!({ "role": "user", "parts": parts }));
    }
}

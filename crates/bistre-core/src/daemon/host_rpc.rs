//! Daemon-side dispatch for Linux desktop helper IPC methods (`_host_linux_*`),
//! allowing IPC-only desktop `bistre-ffi` builds to forward desktop helper actions
//! to `bistre-daemon` without linking `bistre-core` or spawning subprocesses directly.

use base64::Engine as _;
use bistre_protocol::BistreResult;
use serde_json::{Value, value::RawValue};

use crate::engine_rpc::to_payload;

/// Handles daemon-side desktop helper IPC methods, returning `Some(result)` when `method`
/// is a host helper action or `None` when it belongs to `dispatch_engine_rpc`.
pub(crate) async fn try_dispatch_host_rpc(
    method: &str,
    params: &RawValue,
) -> Option<BistreResult<Box<RawValue>>> {
    match method {
        "_host_linux_call" => Some(dispatch_linux_host_call(params).await),
        "_host_linux_play_wav" => Some(dispatch_linux_play_wav(params).await),
        "_host_linux_clipboard" => Some(dispatch_linux_clipboard().await),
        _ => None,
    }
}

async fn dispatch_linux_play_wav(params: &RawValue) -> BistreResult<Box<RawValue>> {
    let (wav_b64,): (String,) = serde_json::from_str(params.get())
        .map_err(|_| crate::tool_spill::err_invalid("rpc_params"))?;
    let wav = base64::engine::general_purpose::STANDARD
        .decode(wav_b64)
        .map_err(|_| crate::tool_spill::err_invalid("rpc_base64"))?;
    let played = crate::desktop_helpers::play_wav_bytes(&wav).await?;
    to_payload(&played)
}

#[derive(serde::Serialize)]
struct LinuxClipboardPayload {
    files: Vec<String>,
    png_base64: Option<String>,
}

async fn dispatch_linux_clipboard() -> BistreResult<Box<RawValue>> {
    let got = crate::desktop_helpers::clipboard_attachments().await?;
    let png_base64 = got
        .png
        .map(|bytes| base64::engine::general_purpose::STANDARD.encode(bytes));
    to_payload(&LinuxClipboardPayload {
        files: got.files,
        png_base64,
    })
}

async fn dispatch_linux_host_call(params: &RawValue) -> BistreResult<Box<RawValue>> {
    let (action, args): (String, Value) = serde_json::from_str(params.get())
        .map_err(|_| crate::tool_spill::err_invalid("rpc_params"))?;
    let str_arg = |k: &str| args.get(k).and_then(Value::as_str).unwrap_or_default();
    match action.as_str() {
        "pick_folder" => to_payload(&crate::desktop_helpers::pick_folder(str_arg("title")).await?),
        "notify" => {
            let sound = args
                .get("play_sound")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let (t, b, u) = (str_arg("title"), str_arg("body"), str_arg("urgency"));
            crate::desktop_helpers::notify(t, b, sound, u).await?;
            Ok(Box::default())
        }
        "open_file" => {
            crate::desktop_helpers::open_file(str_arg("path")).await?;
            Ok(Box::default())
        }
        "open_web_link" => {
            crate::desktop_helpers::open_web_link(str_arg("url")).await?;
            Ok(Box::default())
        }
        "open_folder" => {
            crate::desktop_helpers::open_folder(str_arg("path")).await?;
            Ok(Box::default())
        }
        "speak_text_aloud" => {
            to_payload(&crate::desktop_helpers::speak_text_aloud(str_arg("text")).await?)
        }
        "stop_speaking" => {
            crate::desktop_helpers::stop_speaking();
            Ok(Box::default())
        }
        _ => Err(crate::tool_spill::err_invalid("unknown_linux_action")),
    }
}

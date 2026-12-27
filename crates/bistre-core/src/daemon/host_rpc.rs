//! Daemon-side dispatch for Linux desktop helper IPC methods (`_host_linux_*`),
//! allowing IPC-only desktop `bistre-ffi` builds to forward desktop helper actions
//! to `bistre-daemon` without linking `bistre-core` or spawning subprocesses directly.

use bistre_protocol::{BinaryRpcPayload, BistreResult, DaemonRpcResponse, encode_linux_clipboard};
use serde_json::{Value, value::RawValue};

use crate::engine_rpc::to_payload;

/// Handles daemon-side desktop helper IPC methods, returning `Some(response)` when `method`
/// is a host helper action or `None` when it belongs to `dispatch_engine_rpc`.
pub(crate) async fn try_dispatch_host_rpc(
    request_id: u64,
    method: &str,
    params: &RawValue,
    binary_body: Option<Vec<u8>>,
) -> Option<DaemonRpcResponse> {
    match method {
        "_host_linux_call" => Some(json_or_err(
            request_id,
            dispatch_linux_host_call(params).await,
        )),
        "_host_linux_play_wav" => Some(json_or_err(
            request_id,
            dispatch_linux_play_wav(binary_body).await,
        )),
        "_host_linux_clipboard" => Some(match dispatch_linux_clipboard().await {
            Ok(payload) => DaemonRpcResponse::ok_binary(request_id, payload),
            Err(err) => DaemonRpcResponse::from_error(request_id, err),
        }),
        _ => None,
    }
}

fn json_or_err(request_id: u64, res: BistreResult<Box<RawValue>>) -> DaemonRpcResponse {
    match res {
        Ok(payload) => DaemonRpcResponse::ok_json(request_id, payload),
        Err(err) => DaemonRpcResponse::from_error(request_id, err),
    }
}

async fn dispatch_linux_play_wav(binary_body: Option<Vec<u8>>) -> BistreResult<Box<RawValue>> {
    let wav = binary_body.ok_or_else(|| crate::tool_spill::err_invalid("rpc_params"))?;
    let played = crate::desktop_helpers::play_wav_bytes(&wav).await?;
    to_payload(&played)
}

async fn dispatch_linux_clipboard() -> BistreResult<BinaryRpcPayload> {
    let got = crate::desktop_helpers::clipboard_attachments().await?;
    let encoded = encode_linux_clipboard(&got.files, got.png.as_deref())?;
    Ok(BinaryRpcPayload::LinuxClipboardBytes(encoded))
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
        "is_system_quiet" => to_payload(&crate::desktop_helpers::is_system_quiet().await),
        _ => Err(crate::tool_spill::err_invalid("unknown_linux_action")),
    }
}

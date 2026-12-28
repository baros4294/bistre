//! Daemon-side dispatch for Linux desktop helper IPC methods (`_host_linux_*`),
//! allowing IPC-only desktop `bistre-ffi` builds to forward desktop helper actions
//! to `bistre-daemon` without linking `bistre-core` or spawning subprocesses directly.

use std::borrow::Cow;

use bistre_protocol::{BinaryRpcPayload, BistreResult, DaemonRpcResponse, encode_linux_clipboard};
use serde::Deserialize;
use serde_json::value::RawValue;

use crate::engine_rpc::to_payload;

fn de_opt_cow_str<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Cow<'de, str>, D::Error> {
    struct OptCowVisitor;
    impl<'de> serde::de::Visitor<'de> for OptCowVisitor {
        type Value = Cow<'de, str>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("an optional string")
        }
        fn visit_borrowed_str<E: serde::de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
            Ok(Cow::Borrowed(v))
        }
        fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Cow::Owned(v.to_owned()))
        }
        fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
            Ok(Cow::Owned(v))
        }
        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(Cow::Borrowed(""))
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(Cow::Borrowed(""))
        }
        fn visit_some<D2: serde::Deserializer<'de>>(
            self,
            deserializer: D2,
        ) -> Result<Self::Value, D2::Error> {
            deserializer.deserialize_str(self)
        }
    }
    d.deserialize_option(OptCowVisitor)
}

#[derive(Deserialize)]
struct LinuxHostCall<'a>(#[serde(borrow)] Cow<'a, str>, &'a RawValue);

#[derive(Default, bistre_protocol::MapDeserialize)]
struct PickFolderArgs<'a> {
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    title: Cow<'a, str>,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
struct NotifyArgs<'a> {
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    title: Cow<'a, str>,
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    body: Cow<'a, str>,
    #[serde(default)]
    play_sound: Option<bool>,
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    urgency: Cow<'a, str>,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
struct PathArgs<'a> {
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    path: Cow<'a, str>,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
struct OpenWebLinkArgs<'a> {
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    url: Cow<'a, str>,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
struct SpeakTextArgs<'a> {
    #[serde(default, borrow, deserialize_with = "de_opt_cow_str")]
    text: Cow<'a, str>,
}

fn parse_host_args<'a, T: Deserialize<'a> + Default>(raw: &'a RawValue) -> BistreResult<T> {
    serde_json::from_str::<Option<T>>(raw.get())
        .map(Option::unwrap_or_default)
        .map_err(|_| crate::tool_spill::err_invalid("rpc_params"))
}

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
    let LinuxHostCall(action, raw_args): LinuxHostCall<'_> = serde_json::from_str(params.get())
        .map_err(|_| crate::tool_spill::err_invalid("rpc_params"))?;
    match action.as_ref() {
        "pick_folder" => {
            let args: PickFolderArgs<'_> = parse_host_args(raw_args)?;
            to_payload(&crate::desktop_helpers::pick_folder(&args.title).await?)
        }
        "notify" => {
            let args: NotifyArgs<'_> = parse_host_args(raw_args)?;
            let sound = args.play_sound.unwrap_or(false);
            crate::desktop_helpers::notify(&args.title, &args.body, sound, &args.urgency).await?;
            Ok(Box::default())
        }
        "open_file" => {
            let args: PathArgs<'_> = parse_host_args(raw_args)?;
            crate::desktop_helpers::open_file(&args.path).await?;
            Ok(Box::default())
        }
        "open_web_link" => {
            let args: OpenWebLinkArgs<'_> = parse_host_args(raw_args)?;
            crate::desktop_helpers::open_web_link(&args.url).await?;
            Ok(Box::default())
        }
        "open_folder" => {
            let args: PathArgs<'_> = parse_host_args(raw_args)?;
            crate::desktop_helpers::open_folder(&args.path).await?;
            Ok(Box::default())
        }
        "speak_text_aloud" => {
            let args: SpeakTextArgs<'_> = parse_host_args(raw_args)?;
            to_payload(&crate::desktop_helpers::speak_text_aloud(&args.text).await?)
        }
        "stop_speaking" => {
            crate::desktop_helpers::stop_speaking();
            Ok(Box::default())
        }
        "is_system_quiet" => to_payload(&crate::desktop_helpers::is_system_quiet().await),
        _ => Err(crate::tool_spill::err_invalid("unknown_linux_action")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::DiagnosticKey;

    fn raw(json: &str) -> Result<Box<RawValue>, Box<dyn std::error::Error>> {
        Ok(RawValue::from_string(json.to_owned())?)
    }

    #[test]
    fn linux_host_args_borrow_unescaped_fields_and_default_missing_or_null()
    -> Result<(), Box<dyn std::error::Error>> {
        let notify_raw = raw(
            r#"["notify",{"title":"Done","body":"Line 1\nLine 2","play_sound":true,"urgency":"normal","extra":1}]"#,
        )?;
        let LinuxHostCall(action, args_raw): LinuxHostCall<'_> =
            serde_json::from_str(notify_raw.get())?;
        assert!(matches!(action, Cow::Borrowed("notify")));
        let notify: NotifyArgs<'_> = parse_host_args(args_raw)?;
        assert!(matches!(notify.title, Cow::Borrowed("Done")));
        assert!(matches!(notify.body, Cow::Owned(ref s) if s == "Line 1\nLine 2"));
        assert_eq!(notify.play_sound, Some(true));
        assert!(matches!(notify.urgency, Cow::Borrowed("normal")));

        let pick_null = raw("null")?;
        let pick: PickFolderArgs<'_> = parse_host_args(&pick_null)?;
        assert!(pick.title.is_empty());

        let pick_null_field = raw(r#"{"title":null}"#)?;
        let pick2: PickFolderArgs<'_> = parse_host_args(&pick_null_field)?;
        assert!(matches!(pick2.title, Cow::Borrowed("")));

        let path_raw = raw(r#"{"path":"/tmp/a.txt"}"#)?;
        let path: PathArgs<'_> = parse_host_args(&path_raw)?;
        assert!(matches!(path.path, Cow::Borrowed("/tmp/a.txt")));

        let url_raw = raw(r#"{"url":"https://example.com"}"#)?;
        let url: OpenWebLinkArgs<'_> = parse_host_args(&url_raw)?;
        assert!(matches!(url.url, Cow::Borrowed("https://example.com")));

        let speak_raw = raw(r#"{"text":"hello"}"#)?;
        let speak: SpeakTextArgs<'_> = parse_host_args(&speak_raw)?;
        assert!(matches!(speak.text, Cow::Borrowed("hello")));
        Ok(())
    }

    #[tokio::test]
    async fn dispatch_linux_host_call_handles_stop_unknown_and_invalid_params()
    -> Result<(), Box<dyn std::error::Error>> {
        let stop_ok = dispatch_linux_host_call(&raw(r#"["stop_speaking",{}]"#)?).await?;
        assert_eq!(stop_ok.get(), "null");

        let unknown = dispatch_linux_host_call(&raw(r#"["nonexistent_action",{}]"#)?)
            .await
            .err()
            .ok_or("expected unknown action error")?;
        assert_eq!(unknown.key, DiagnosticKey::InvalidInput);
        assert_eq!(unknown.detail_code.as_deref(), Some("unknown_linux_action"));

        for bad in [
            "{}",
            r#"["notify"]"#,
            "[123,{}]",
            r#"["notify",{"title":42}]"#,
            r#"["open_file",123]"#,
        ] {
            let err = dispatch_linux_host_call(&raw(bad)?)
                .await
                .err()
                .ok_or("expected rpc_params error")?;
            assert_eq!(err.key, DiagnosticKey::InvalidInput);
            assert_eq!(err.detail_code.as_deref(), Some("rpc_params"));
        }
        Ok(())
    }
}

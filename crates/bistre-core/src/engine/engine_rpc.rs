//! The one table of `EngineClient` methods the daemon answers, and `LocalIpcEngine`, the app's
//! side of that connection (ADR-0003).
//!
//! [`with_engine_rpc_table`] lists every method once. It generates both the daemon's dispatch
//! ([`dispatch_engine_rpc`]) and `LocalIpcEngine`'s `EngineClient` impl, so the compiler refuses
//! a trait method missing from the table, and the daemon answers every method the app can call.
//! Arguments travel as a JSON array in parameter order; byte payloads travel as base64.

use base64::Engine as _;
use bistre_protocol::{
    SubagentControlRequest, SubagentInspectMode, ToolApprovalDecision, ToolApprovalResponse,
};
use serde::{Serialize, de::DeserializeOwned};

#[cfg(feature = "desktop-ipc")]
#[path = "../daemon/local_ipc.rs"]
mod local_ipc;
pub(crate) use crate::engine_client::with_engine_rpc_table;
use crate::tool_spill::{err_internal, err_invalid};
use crate::{
    AppSettings, AssistantPatch, AttachmentInput, BistreResult, CronJobRecord, EngineClient,
    NodeRole, ProviderDialect, ProviderPatch, SearchNodesFilter, SteeringLane, SystemPowerEvent,
    ThreadMode, ThreadPatch, mcp,
};
#[cfg(feature = "desktop-ipc")]
pub(crate) use bistre_ipc_client::SUBSCRIBE_EVENTS;
#[cfg(feature = "desktop-ipc")]
pub(crate) use local_ipc::LocalIpcEngine;

/// The methods written by hand on both sides, because their bytes travel as base64.
#[cfg(any(feature = "desktop-ipc", test))]
pub(crate) const BYTE_METHODS: [&str; 3] = [
    "synthesize_speech",
    "get_checkpoint_blob",
    "transcribe_dictation_audio",
];

macro_rules! rpc_method_names {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_METHODS: &[&str] = &[$(stringify!($name),)* BYTE_METHODS[0], BYTE_METHODS[1], BYTE_METHODS[2]];
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_CLASSIFICATIONS: &[(&str, bistre_protocol::RpcWaitKind, bistre_protocol::RpcMutabilityKind)] = &[
            $((stringify!($name), bistre_protocol::RpcWaitKind::$wait, bistre_protocol::RpcMutabilityKind::$mutability),)*
            (BYTE_METHODS[0], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
            (BYTE_METHODS[1], bistre_protocol::RpcWaitKind::Reply, bistre_protocol::RpcMutabilityKind::Idempotent),
            (BYTE_METHODS[2], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
        ];
    };
}
with_engine_rpc_table!(rpc_method_names);

#[cold]
#[inline(never)]
fn rpc_params_err() -> bistre_protocol::BistreError {
    err_invalid("rpc_params")
}

#[cold]
#[inline(never)]
fn rpc_encode_err() -> bistre_protocol::BistreError {
    err_internal("rpc_encode")
}

use serde_json::value::RawValue;

pub(crate) fn parse_params<T: DeserializeOwned>(params: &RawValue) -> BistreResult<T> {
    serde_json::from_str(params.get()).map_err(|_| rpc_params_err())
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum ScopedApprovalPayload {
    Full(ToolApprovalResponse),
    DecisionOnly(ToolApprovalDecision),
}

pub(crate) fn to_payload<T: Serialize>(value: &T) -> BistreResult<Box<RawValue>> {
    serde_json::value::to_raw_value(value).map_err(|_| rpc_encode_err())
}

pub(crate) fn from_base64(raw: &str) -> BistreResult<Vec<u8>> {
    base64::engine::general_purpose::STANDARD
        .decode(raw)
        .map_err(|_| err_invalid("rpc_base64"))
}

pub(crate) fn to_base64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

async fn finish_rpc<T: Serialize>(
    fut: crate::BoxFuture<'_, BistreResult<T>>,
) -> BistreResult<Box<RawValue>> {
    to_payload(&fut.await?)
}

async fn finish_rpc_base64(
    fut: crate::BoxFuture<'_, BistreResult<Vec<u8>>>,
) -> BistreResult<Box<RawValue>> {
    to_payload(&to_base64(&fut.await?))
}

async fn finish_rpc_opt_base64(
    fut: crate::BoxFuture<'_, BistreResult<Option<Vec<u8>>>>,
) -> BistreResult<Box<RawValue>> {
    to_payload(&fut.await?.map(|b| to_base64(&b)))
}

type RpcBoxFuture<'a> = crate::BoxFuture<'a, BistreResult<Box<RawValue>>>;

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum ExportThreadParams {
    Full(String, String, Option<String>, Option<bool>, Option<bool>),
    Legacy(String, String),
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum EnqueueSteeringParams {
    Full(
        String,
        String,
        SteeringLane,
        Vec<AttachmentInput>,
        Vec<bistre_protocol::ResolvedContextItem>,
    ),
    Legacy(String, String, SteeringLane),
}

pub async fn dispatch_engine_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params: &RawValue,
) -> BistreResult<Box<RawValue>> {
    if method == "export_thread" {
        let (thread_id, format, branch_scope, include_thinking, include_tools) =
            match parse_params::<ExportThreadParams>(params)? {
                ExportThreadParams::Full(t, f, b, th, tl) => (t, f, b, th, tl),
                ExportThreadParams::Legacy(t, f) => (t, f, None, None, None),
            };
        return finish_rpc(engine.export_thread(
            thread_id,
            format,
            branch_scope,
            include_thinking,
            include_tools,
        ))
        .await;
    }
    if method == "enqueue_steering" {
        let (thread_id, content, lane, attachments, context_items) =
            match parse_params::<EnqueueSteeringParams>(params)? {
                EnqueueSteeringParams::Full(t, c, l, a, ctx) => (t, c, l, a, ctx),
                EnqueueSteeringParams::Legacy(t, c, l) => (t, c, l, Vec::new(), Vec::new()),
            };
        return finish_rpc(engine.enqueue_steering(
            thread_id,
            content,
            lane,
            attachments,
            context_items,
        ))
        .await;
    }
    dispatch_engine_rpc_inner(engine, method, params)?.await
}

macro_rules! rpc_dispatch {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        #[inline(never)]
        fn dispatch_engine_rpc_inner<'a>(
            engine: &'a dyn EngineClient,
            method: &str,
            params: &RawValue,
        ) -> BistreResult<RpcBoxFuture<'a>> {
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    Ok(Box::pin(finish_rpc(engine.$name($($arg),*))))
                })*
                "synthesize_speech" => {
                    let (p, m, t, v): (String, String, String, Option<String>) = parse_params(params)?;
                    Ok(Box::pin(finish_rpc_base64(engine.synthesize_speech(p, m, t, v))))
                }
                "get_checkpoint_blob" => {
                    let (id,): (String,) = parse_params(params)?;
                    Ok(Box::pin(finish_rpc_opt_base64(engine.get_checkpoint_blob(id))))
                }
                "transcribe_dictation_audio" => {
                    let (b64,): (String,) = parse_params(params)?;
                    let bytes = from_base64(&b64)?;
                    Ok(Box::pin(finish_rpc(engine.transcribe_dictation_audio(bytes))))
                }
                "respond_tool_approval_scoped" => {
                    let (t, r, c, p): (String, String, String, ScopedApprovalPayload) = parse_params(params)?;
                    let resp = match p {
                        ScopedApprovalPayload::Full(f) => ToolApprovalResponse::new(f.decision, f.feedback, f.save_allowlist),
                        ScopedApprovalPayload::DecisionOnly(d) => d.into(),
                    };
                    Ok(Box::pin(finish_rpc(engine.respond_tool_approval(t, r, c, resp))))
                }
                _ => dispatch_prompt_rpc(engine, method, params),
            }
        }
    };
}
with_engine_rpc_table!(rpc_dispatch);

fn unknown_rpc_method<'a>(
    _engine: &'a dyn EngineClient,
    _method: &str,
    _params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    Err(err_invalid("unknown_rpc_method"))
}

macro_rules! companion_rpc_dispatch {
    ($fn_name:ident, $fallback:expr; $($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        #[inline(never)]
        fn $fn_name<'a>(
            engine: &'a dyn EngineClient,
            method: &str,
            params: &RawValue,
        ) -> BistreResult<RpcBoxFuture<'a>> {
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    Ok(Box::pin(finish_rpc(engine.$name($($arg),*))))
                })*
                _ => $fallback(engine, method, params),
            }
        }
    };
}
macro_rules! prompt_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_prompt_rpc, dispatch_rewind_rpc; $($t)*); }; }
macro_rules! rewind_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_rewind_rpc, dispatch_settings_rpc; $($t)*); }; }
macro_rules! settings_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_settings_rpc, dispatch_render_rpc; $($t)*); }; }
macro_rules! render_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_render_rpc, unknown_rpc_method; $($t)*); }; }
crate::catalog::prompts::with_prompt_rpc_table!(prompt_rpc_dispatch);
crate::tools::engine_ops::with_rewind_rpc_table!(rewind_rpc_dispatch);
crate::catalog::settings_projection::with_settings_rpc_table!(settings_rpc_dispatch);
crate::engine::render_projection::with_render_rpc_table!(render_rpc_dispatch);

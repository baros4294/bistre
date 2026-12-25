//! The one table of `EngineClient` methods the daemon answers, and `LocalIpcEngine`, the app's
//! side of that connection (ADR-0003).
//!
//! [`with_engine_rpc_table`] lists every method once. It generates both the daemon's dispatch
//! ([`dispatch_engine_rpc`]) and `LocalIpcEngine`'s `EngineClient` impl, so the compiler refuses
//! a trait method missing from the table, and the daemon answers every method the app can call.
//! Arguments travel as a JSON array in parameter order; byte payloads travel as base64.

use base64::Engine as _;
use bistre_protocol::{
    SubagentControlRequest, SubagentInspectMode, SyncConfigInput, ToolApprovalDecision,
    ToolApprovalResponse,
};
use serde::{Serialize, de::DeserializeOwned};

#[cfg(feature = "desktop-ipc")]
#[path = "../daemon/local_ipc.rs"]
mod local_ipc;
pub(crate) use crate::engine_client::with_engine_rpc_table;
use crate::tool_spill::{err_internal, err_invalid};
use crate::{
    AppSettings, AssistantPatch, AttachmentInput, BistreResult, CronJobRecord, EngineClient,
    NodeRole, ProjectRecord, ProviderDialect, ProviderPatch, SearchNodesFilter, SteeringLane,
    SystemPowerEvent, ThreadMode, ThreadPatch, mcp,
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

pub(crate) fn parse_params<T: DeserializeOwned>(params: serde_json::Value) -> BistreResult<T> {
    serde_json::from_value(params).map_err(|_| rpc_params_err())
}

fn normalize_legacy_rpc_params(method: &str, mut params: serde_json::Value) -> serde_json::Value {
    if let ("export_thread", serde_json::Value::Array(arr)) = (method, &mut params)
        && arr.len() == 2
    {
        arr.resize(5, serde_json::Value::Null);
    }
    params
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum ScopedApprovalPayload {
    Full(ToolApprovalResponse),
    DecisionOnly(ToolApprovalDecision),
}

pub(crate) fn to_payload<T: Serialize>(value: &T) -> BistreResult<serde_json::Value> {
    serde_json::to_value(value).map_err(|_| rpc_encode_err())
}

pub(crate) fn from_base64(raw: &str) -> BistreResult<Vec<u8>> {
    base64::engine::general_purpose::STANDARD
        .decode(raw)
        .map_err(|_| err_invalid("rpc_base64"))
}

pub(crate) fn to_base64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

macro_rules! rpc_dispatch {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        pub async fn dispatch_engine_rpc(engine: &dyn EngineClient, method: &str, params: serde_json::Value) -> BistreResult<serde_json::Value> {
            let params = normalize_legacy_rpc_params(method, params);
            match method {
                $(stringify!($name) => { let ($($arg,)*): ($($ty,)*) = parse_params(params)?; to_payload(&engine.$name($($arg),*).await?) })*
                "synthesize_speech" => { let (p, m, t, v): (String, String, String, Option<String>) = parse_params(params)?; to_payload(&to_base64(&engine.synthesize_speech(p, m, t, v).await?)) }
                "get_checkpoint_blob" => { let (id,): (String,) = parse_params(params)?; to_payload(&engine.get_checkpoint_blob(id).await?.map(|b| to_base64(&b))) }
                "transcribe_dictation_audio" => { let (b64,): (String,) = parse_params(params)?; to_payload(&engine.transcribe_dictation_audio(from_base64(&b64)?).await?) }
                "respond_tool_approval_scoped" => { let (t, r, c, p): (String, String, String, ScopedApprovalPayload) = parse_params(params)?; let resp = match p { ScopedApprovalPayload::Full(f) => ToolApprovalResponse::new(f.decision, f.feedback, f.save_allowlist), ScopedApprovalPayload::DecisionOnly(d) => d.into() }; to_payload(&engine.respond_tool_approval(t, r, c, resp).await?) }
                "apply_subagent_worktree" | "discard_subagent_worktree" | "get_subagent_conflict_diff" => { let (id,): (String,) = parse_params(params)?; let act = match method { "apply_subagent_worktree" => "apply", "discard_subagent_worktree" => "discard", _ => "diff" }; to_payload(&engine.manage_subagent_worktree(act.to_owned(), Some(id)).await?) }
                "gc_subagent_worktrees" => to_payload(&engine.manage_subagent_worktree("gc".to_owned(), None).await?.message.parse::<u32>().unwrap_or(0)),
                _ => dispatch_sync_rpc(engine, method, params).await,
            }
        }
    };
}
with_engine_rpc_table!(rpc_dispatch);

macro_rules! companion_rpc_dispatch {
    ($fn_name:ident, $fallback:expr; $($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        async fn $fn_name(engine: &dyn EngineClient, method: &str, params: serde_json::Value) -> BistreResult<serde_json::Value> {
            match method {
                $(stringify!($name) => { let ($($arg,)*): ($($ty,)*) = parse_params(params)?; to_payload(&engine.$name($($arg),*).await?) })*
                _ => $fallback(engine, method, params).await,
            }
        }
    };
}
macro_rules! sync_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_sync_rpc, dispatch_prompt_rpc; $($t)*); }; }
macro_rules! prompt_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_prompt_rpc, dispatch_rewind_rpc; $($t)*); }; }
macro_rules! rewind_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_rewind_rpc, dispatch_settings_rpc; $($t)*); }; }
macro_rules! settings_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_settings_rpc, dispatch_render_rpc; $($t)*); }; }
macro_rules! render_rpc_dispatch { ($($t:tt)*) => { companion_rpc_dispatch!(dispatch_render_rpc, |_, _, _| async { Err(err_invalid("unknown_rpc_method")) }; $($t)*); }; }
crate::sync::engine_ops::with_sync_rpc_table!(sync_rpc_dispatch);
crate::catalog::prompts::with_prompt_rpc_table!(prompt_rpc_dispatch);
crate::tools::engine_ops::with_rewind_rpc_table!(rewind_rpc_dispatch);
crate::catalog::settings_projection::with_settings_rpc_table!(settings_rpc_dispatch);
crate::engine::render_projection::with_render_rpc_table!(render_rpc_dispatch);

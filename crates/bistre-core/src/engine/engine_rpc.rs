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
        /// Every method name the daemon answers once (the event stream is [`SUBSCRIBE_EVENTS`]).
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_METHODS: &[&str] = &[
            $(stringify!($name),)*
            BYTE_METHODS[0],
            BYTE_METHODS[1],
            BYTE_METHODS[2],
        ];
        /// Exact `(method, wait, mutability)` metadata generated from `with_engine_rpc_table!`
        /// for parity tests against `bistre_protocol::classify_rpc_method`.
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

pub(crate) fn parse_params<T: DeserializeOwned>(params: serde_json::Value) -> BistreResult<T> {
    serde_json::from_value(params).map_err(|_| err_invalid("rpc_params"))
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
    serde_json::to_value(value).map_err(|_| err_internal("rpc_encode"))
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
        /// Answers one call by name with the engine's own method. An unknown name is refused
        /// (`unknown_rpc_method`); arguments that do not parse are refused (`rpc_params`).
        pub async fn dispatch_engine_rpc(
            engine: &dyn EngineClient,
            method: &str,
            params: serde_json::Value,
        ) -> BistreResult<serde_json::Value> {
            let params = normalize_legacy_rpc_params(method, params);
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    to_payload(&engine.$name($($arg),*).await?)
                })*
                "synthesize_speech" => {
                    let (provider_id, model_id, text, voice): (String, String, String, Option<String>) =
                        parse_params(params)?;
                    let audio = engine.synthesize_speech(provider_id, model_id, text, voice).await?;
                    to_payload(&to_base64(&audio))
                }
                "get_checkpoint_blob" => {
                    let (checkpoint_id,): (String,) = parse_params(params)?;
                    let blob = engine.get_checkpoint_blob(checkpoint_id).await?;
                    to_payload(&blob.map(|bytes| to_base64(&bytes)))
                }
                "transcribe_dictation_audio" => {
                    let (wav_b64,): (String,) = parse_params(params)?;
                    let wav_bytes = from_base64(&wav_b64)?;
                    to_payload(&engine.transcribe_dictation_audio(wav_bytes).await?)
                }
                "respond_tool_approval_scoped" => {
                    let (thread_id, run_id, call_id, payload): (
                        String,
                        String,
                        String,
                        ScopedApprovalPayload,
                    ) = parse_params(params)?;
                    let response = match payload {
                        ScopedApprovalPayload::Full(r) => {
                            ToolApprovalResponse::new(r.decision, r.feedback, r.save_allowlist)
                        }
                        ScopedApprovalPayload::DecisionOnly(d) => d.into(),
                    };
                    to_payload(
                        &engine
                            .respond_tool_approval(thread_id, run_id, call_id, response)
                            .await?,
                    )
                }
                "apply_subagent_worktree" | "discard_subagent_worktree" | "get_subagent_conflict_diff" => {
                    let (sub_run_id,): (String,) = parse_params(params)?;
                    let action = match method {
                        "apply_subagent_worktree" => "apply",
                        "discard_subagent_worktree" => "discard",
                        _ => "diff",
                    };
                    to_payload(&engine.manage_subagent_worktree(action.to_owned(), Some(sub_run_id)).await?)
                }
                "gc_subagent_worktrees" => {
                    let res = engine.manage_subagent_worktree("gc".to_owned(), None).await?;
                    to_payload(&res.message.parse::<u32>().unwrap_or(0))
                }
                _ => dispatch_sync_rpc(engine, method, params).await,
            }
        }
    };
}
with_engine_rpc_table!(rpc_dispatch);

macro_rules! sync_rpc_dispatch {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        async fn dispatch_sync_rpc(
            engine: &dyn EngineClient,
            method: &str,
            params: serde_json::Value,
        ) -> BistreResult<serde_json::Value> {
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    to_payload(&engine.$name($($arg),*).await?)
                })*
                _ => crate::catalog::prompts::dispatch_prompt_rpc(engine, method, params).await,
            }
        }
    };
}
crate::sync::engine_ops::with_sync_rpc_table!(sync_rpc_dispatch);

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

#[inline(never)]
pub(crate) fn parse_params<T: DeserializeOwned>(params: &RawValue) -> BistreResult<T> {
    serde_json::from_str(params.get()).map_err(|_| rpc_params_err())
}

fn parse_scoped_approval_payload(raw: &RawValue) -> BistreResult<ToolApprovalResponse> {
    if raw.get().trim_start().starts_with('{') {
        let f: ToolApprovalResponse = parse_params(raw)?;
        Ok(ToolApprovalResponse::new(
            f.decision,
            f.feedback,
            f.save_allowlist,
        ))
    } else {
        let d: ToolApprovalDecision = parse_params(raw)?;
        Ok(d.into())
    }
}

#[inline(never)]
fn split_param_array<'a>(params: &'a RawValue, expected: usize) -> BistreResult<Vec<&'a RawValue>> {
    let items: Vec<&'a RawValue> =
        serde_json::from_str(params.get()).map_err(|_| rpc_params_err())?;
    if items.len() != expected {
        return Err(rpc_params_err());
    }
    Ok(items)
}

#[inline(never)]
fn parse_param_at<T: DeserializeOwned>(items: &[&RawValue], idx: usize) -> BistreResult<T> {
    let raw = items.get(idx).ok_or_else(rpc_params_err)?;
    serde_json::from_str(raw.get()).map_err(|_| rpc_params_err())
}

macro_rules! parse_rpc_args {
    ($params:expr;) => {
        let (): () = parse_params($params)?;
    };
    ($params:expr; $($arg:ident : $ty:ty),+ $(,)?) => {
        let _rpc_items = split_param_array($params, count_rpc_args!($($arg),+))?;
        let mut _rpc_idx: usize = 0;
        $(
            let $arg: $ty = parse_param_at(&_rpc_items, _rpc_idx)?;
            _rpc_idx += 1;
        )+
        let _ = _rpc_idx;
    };
}

macro_rules! count_rpc_args {
    ($single:ident) => { 1usize };
    ($first:ident, $($rest:ident),+) => { 1usize + count_rpc_args!($($rest),+) };
}

#[inline(never)]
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

type RpcBoxFuture<'a> = crate::BoxFuture<'a, BistreResult<Box<RawValue>>>;
type RpcHandler = for<'a> fn(&'a dyn EngineClient, &RawValue) -> BistreResult<RpcBoxFuture<'a>>;

struct RpcJsonFuture<'a, T>(crate::BoxFuture<'a, BistreResult<T>>);

impl<T: Serialize> Future for RpcJsonFuture<'_, T> {
    type Output = BistreResult<Box<RawValue>>;

    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        self.0
            .as_mut()
            .poll(cx)
            .map(|res| res.and_then(|val| to_payload(&val)))
    }
}

#[inline(never)]
fn finish_rpc<'a, T: Serialize + 'a>(
    fut: crate::BoxFuture<'a, BistreResult<T>>,
) -> RpcBoxFuture<'a> {
    Box::pin(RpcJsonFuture(fut))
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

pub async fn dispatch_engine_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params: &RawValue,
) -> BistreResult<Box<RawValue>> {
    dispatch_engine_rpc_inner(engine, method, params)?.await
}

fn dispatch_export_thread<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let items: Vec<&RawValue> = serde_json::from_str(params.get()).map_err(|_| rpc_params_err())?;
    let (thread_id, format, branch_scope, include_thinking, include_tools) = match items.len() {
        5 => (
            parse_param_at(&items, 0)?,
            parse_param_at(&items, 1)?,
            parse_param_at(&items, 2)?,
            parse_param_at(&items, 3)?,
            parse_param_at(&items, 4)?,
        ),
        2 => (
            parse_param_at(&items, 0)?,
            parse_param_at(&items, 1)?,
            None,
            None,
            None,
        ),
        _ => return Err(rpc_params_err()),
    };
    Ok(finish_rpc(engine.export_thread(
        thread_id,
        format,
        branch_scope,
        include_thinking,
        include_tools,
    )))
}

fn dispatch_enqueue_steering<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let items: Vec<&RawValue> = serde_json::from_str(params.get()).map_err(|_| rpc_params_err())?;
    let (thread_id, content, lane, attachments, context_items) = match items.len() {
        5 => (
            parse_param_at(&items, 0)?,
            parse_param_at(&items, 1)?,
            parse_param_at(&items, 2)?,
            parse_param_at(&items, 3)?,
            parse_param_at(&items, 4)?,
        ),
        3 => (
            parse_param_at(&items, 0)?,
            parse_param_at(&items, 1)?,
            parse_param_at(&items, 2)?,
            Vec::new(),
            Vec::new(),
        ),
        _ => return Err(rpc_params_err()),
    };
    Ok(finish_rpc(engine.enqueue_steering(
        thread_id,
        content,
        lane,
        attachments,
        context_items,
    )))
}

fn dispatch_synthesize_speech<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    parse_rpc_args!(params; p: String, m: String, t: String, v: Option<String>);
    Ok(Box::pin(finish_rpc_base64(
        engine.synthesize_speech(p, m, t, v),
    )))
}

fn dispatch_get_checkpoint_blob<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    parse_rpc_args!(params; id: String);
    Ok(Box::pin(finish_rpc_opt_base64(
        engine.get_checkpoint_blob(id),
    )))
}

fn dispatch_transcribe_dictation_audio<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    parse_rpc_args!(params; b64: String);
    let bytes = from_base64(&b64)?;
    Ok(finish_rpc(engine.transcribe_dictation_audio(bytes)))
}

fn dispatch_respond_tool_approval_scoped<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let items = split_param_array(params, 4)?;
    let t: String = parse_param_at(&items, 0)?;
    let r: String = parse_param_at(&items, 1)?;
    let c: String = parse_param_at(&items, 2)?;
    let raw = items.get(3).ok_or_else(rpc_params_err)?;
    let resp = parse_scoped_approval_payload(raw)?;
    Ok(finish_rpc(engine.respond_tool_approval(t, r, c, resp)))
}

const SPECIAL_RPC_HANDLERS: &[(&str, RpcHandler)] = &[
    ("export_thread", dispatch_export_thread),
    ("enqueue_steering", dispatch_enqueue_steering),
    ("synthesize_speech", dispatch_synthesize_speech),
    ("get_checkpoint_blob", dispatch_get_checkpoint_blob),
    (
        "transcribe_dictation_audio",
        dispatch_transcribe_dictation_audio,
    ),
    (
        "respond_tool_approval_scoped",
        dispatch_respond_tool_approval_scoped,
    ),
];

macro_rules! rpc_handler_table {
    ($const_name:ident; $($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        const $const_name: &[(&str, RpcHandler)] = &[
            $((
                stringify!($name),
                |engine, params| {
                    parse_rpc_args!(params; $($arg : $ty),*);
                    Ok(finish_rpc(engine.$name($($arg),*)))
                },
            ),)*
        ];
    };
}

macro_rules! main_rpc_table { ($($t:tt)*) => { rpc_handler_table!(MAIN_RPC_HANDLERS; $($t)*); }; }
macro_rules! prompt_rpc_table { ($($t:tt)*) => { rpc_handler_table!(PROMPT_RPC_HANDLERS; $($t)*); }; }
macro_rules! rewind_rpc_table { ($($t:tt)*) => { rpc_handler_table!(REWIND_RPC_HANDLERS; $($t)*); }; }
macro_rules! settings_rpc_table { ($($t:tt)*) => { rpc_handler_table!(SETTINGS_RPC_HANDLERS; $($t)*); }; }
macro_rules! render_rpc_table { ($($t:tt)*) => { rpc_handler_table!(RENDER_RPC_HANDLERS; $($t)*); }; }

with_engine_rpc_table!(main_rpc_table);
crate::catalog::prompts::with_prompt_rpc_table!(prompt_rpc_table);
crate::tools::engine_ops::with_rewind_rpc_table!(rewind_rpc_table);
crate::catalog::settings_projection::with_settings_rpc_table!(settings_rpc_table);
crate::engine::render_projection::with_render_rpc_table!(render_rpc_table);

#[inline(never)]
fn dispatch_engine_rpc_inner<'a>(
    engine: &'a dyn EngineClient,
    method: &str,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    const ALL_TABLES: &[&[(&str, RpcHandler)]] = &[
        SPECIAL_RPC_HANDLERS,
        MAIN_RPC_HANDLERS,
        PROMPT_RPC_HANDLERS,
        REWIND_RPC_HANDLERS,
        SETTINGS_RPC_HANDLERS,
        RENDER_RPC_HANDLERS,
    ];
    for table in ALL_TABLES {
        for &(name, handler) in *table {
            if name == method {
                return handler(engine, params);
            }
        }
    }
    Err(err_invalid("unknown_rpc_method"))
}

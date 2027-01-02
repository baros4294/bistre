//! The one table of `EngineClient` methods the daemon answers, and `LocalIpcEngine`, the app's
//! side of that connection (ADR-0003).
//!
//! [`with_engine_rpc_table`] lists every method once. It generates the daemon's JSON dispatch
//! ([`dispatch_engine_rpc`]) and `LocalIpcEngine`'s `EngineClient` impl, so the compiler refuses
//! a trait method missing from the table, and the daemon answers every method the app can call.
//!
//! Wire tags control dispatch table membership:
//! - `Bin` (53 core methods): dispatched exclusively via `bin_rpc` and omitted from JSON dispatch.
//! - `BinExtra` (38 secondary DTO methods): dispatched via `bin_rpc_extra` (`RpcBytes`), omitted
//!   from JSON dispatch in shipped non-`desktop-ipc` builds (`bistre-daemon`, Android
//!   `libbistre_ffi.so`), and retained in JSON dispatch when `feature = "desktop-ipc"` is enabled
//!   for `LocalIpcEngine`.
//! - `Json`: dispatched via `dispatch_engine_rpc`.
//!
//! Arguments travel as a JSON array in parameter order; raw byte payloads travel natively via
//! binary IPC frames without base64 encoding.

use bistre_protocol::{ToolApprovalDecision, ToolApprovalResponse};
use serde::{Serialize, de::DeserializeOwned};

#[cfg(feature = "desktop-ipc")]
#[path = "local_ipc.rs"]
mod local_ipc;
pub(crate) use crate::engine_client::with_engine_rpc_table;
use crate::tool_spill::{err_internal, err_invalid};
use crate::{BistreResult, CronJobRecord, EngineClient, SystemPowerEvent};
#[cfg(feature = "desktop-ipc")]
use crate::{SearchNodesFilter, mcp};
#[cfg(feature = "desktop-ipc")]
pub use local_ipc::LocalIpcEngine;

/// The methods written by hand on both sides, because their bytes travel via binary IPC frames.
#[cfg(feature = "desktop-ipc")]
pub(crate) const BYTE_METHODS: [&str; 4] = [
    "synthesize_speech",
    "get_checkpoint_blob",
    "transcribe_dictation_audio",
    "send_live_voice_pcm_chunk",
];

#[cfg(feature = "desktop-ipc")]
macro_rules! rpc_method_names {
    ($($wait:ident $mutability:ident $wire:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        pub const ENGINE_RPC_METHODS: &[&str] = &[$(stringify!($name),)* BYTE_METHODS[0], BYTE_METHODS[1], BYTE_METHODS[2], BYTE_METHODS[3]];
        pub const ENGINE_RPC_CLASSIFICATIONS: &[(&str, bistre_protocol::RpcWaitKind, bistre_protocol::RpcMutabilityKind)] = &[
            $((stringify!($name), bistre_protocol::RpcWaitKind::$wait, bistre_protocol::RpcMutabilityKind::$mutability),)*
            (BYTE_METHODS[0], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
            (BYTE_METHODS[1], bistre_protocol::RpcWaitKind::Reply, bistre_protocol::RpcMutabilityKind::Idempotent),
            (BYTE_METHODS[2], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
            (BYTE_METHODS[3], bistre_protocol::RpcWaitKind::Reply, bistre_protocol::RpcMutabilityKind::Mutating),
        ];
    };
}
#[cfg(feature = "desktop-ipc")]
with_engine_rpc_table!(rpc_method_names);

#[cold]
#[inline(never)]
pub(crate) fn rpc_params_err() -> bistre_protocol::BistreError {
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
pub(crate) fn split_param_array_str<'a>(
    params: &'a str,
    expected: usize,
) -> BistreResult<Vec<&'a RawValue>> {
    let items: Vec<&'a RawValue> = serde_json::from_str(params).map_err(|_| rpc_params_err())?;
    if items.len() != expected {
        return Err(rpc_params_err());
    }
    Ok(items)
}

#[inline(never)]
pub(crate) fn parse_param_at<T: DeserializeOwned>(
    items: &[&RawValue],
    idx: usize,
) -> BistreResult<T> {
    let raw = items.get(idx).ok_or_else(rpc_params_err)?;
    serde_json::from_str(raw.get()).map_err(|_| rpc_params_err())
}

macro_rules! parse_rpc_args {
    ($params:expr;) => {
        let (): () = parse_params($params)?;
    };
    ($params:expr; $($arg:ident : $ty:ty),+ $(,)?) => {
        let _rpc_items = split_param_array_str($params.get(), count_rpc_args!($($arg),+))?;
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
pub fn to_payload<T: Serialize>(value: &T) -> BistreResult<Box<RawValue>> {
    serde_json::value::to_raw_value(value).map_err(|_| rpc_encode_err())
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

/// Dispatches engine RPCs that carry raw binary request payloads (`FrameKind::RpcRequestBin`).
#[cfg(any(feature = "desktop-host", test))]
pub async fn try_dispatch_binary_body_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params: &RawValue,
    binary_body: &mut Option<Vec<u8>>,
) -> Option<BistreResult<Box<RawValue>>> {
    match method {
        "transcribe_dictation_audio" => {
            let Some(bytes) = binary_body.take() else {
                return Some(Err(rpc_params_err()));
            };
            Some(finish_rpc(engine.transcribe_dictation_audio(bytes)).await)
        }
        "send_live_voice_pcm_chunk" => {
            let items = match split_param_array_str(params.get(), 1) {
                Ok(items) => items,
                Err(err) => return Some(Err(err)),
            };
            let session_id: String = match parse_param_at(&items, 0) {
                Ok(sid) => sid,
                Err(err) => return Some(Err(err)),
            };
            let Some(bytes) = binary_body.take() else {
                return Some(Err(rpc_params_err()));
            };
            Some(finish_rpc(engine.send_live_voice_pcm_chunk(session_id, bytes)).await)
        }
        _ => None,
    }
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

fn dispatch_respond_tool_approval_scoped<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let items = split_param_array_str(params.get(), 4)?;
    let t: String = parse_param_at(&items, 0)?;
    let r: String = parse_param_at(&items, 1)?;
    let c: String = parse_param_at(&items, 2)?;
    let raw = items.get(3).ok_or_else(rpc_params_err)?;
    let resp = parse_scoped_approval_payload(raw)?;
    Ok(finish_rpc(engine.respond_tool_approval(t, r, c, resp)))
}

const SPECIAL_RPC_HANDLERS: &[(&str, RpcHandler)] = &[
    ("export_thread", dispatch_export_thread),
    (
        "respond_tool_approval_scoped",
        dispatch_respond_tool_approval_scoped,
    ),
];

macro_rules! rpc_json_handler_table {
    (@acc $const_name:ident; [$($out:tt)*];) => {
        const $const_name: &[(&str, RpcHandler)] = &[$($out)*];
    };
    (@acc $const_name:ident; [$($out:tt)*];
        $wait:ident $mutability:ident Json fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty; $($rest:tt)*
    ) => {
        rpc_json_handler_table!(@acc $const_name; [
            $($out)*
            (
                stringify!($name),
                |engine, params| {
                    parse_rpc_args!(params; $($arg : $ty),*);
                    Ok(finish_rpc(engine.$name($($arg),*)))
                },
            ),
        ]; $($rest)*);
    };
    (@acc $const_name:ident; [$($out:tt)*];
        $wait:ident $mutability:ident BinExtra fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty; $($rest:tt)*
    ) => {
        rpc_json_handler_table!(@acc $const_name; [
            $($out)*
            #[cfg(feature = "desktop-ipc")]
            (
                stringify!($name),
                |engine, params| {
                    parse_rpc_args!(params; $($arg : $ty),*);
                    Ok(finish_rpc(engine.$name($($arg),*)))
                },
            ),
        ]; $($rest)*);
    };
    (@acc $const_name:ident; [$($out:tt)*];
        $wait:ident $mutability:ident Bin fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty; $($rest:tt)*
    ) => {
        rpc_json_handler_table!(@acc $const_name; [$($out)*]; $($rest)*);
    };
    ($const_name:ident; $($items:tt)*) => {
        rpc_json_handler_table!(@acc $const_name; []; $($items)*);
    };
}

macro_rules! main_rpc_table { ($($t:tt)*) => { rpc_json_handler_table!(MAIN_RPC_HANDLERS; $($t)*); }; }
macro_rules! rewind_rpc_table { ($($t:tt)*) => { rpc_json_handler_table!(REWIND_RPC_HANDLERS; $($t)*); }; }
macro_rules! settings_rpc_table { ($($t:tt)*) => { rpc_json_handler_table!(SETTINGS_RPC_HANDLERS; $($t)*); }; }
macro_rules! render_rpc_table { ($($t:tt)*) => { rpc_json_handler_table!(RENDER_RPC_HANDLERS; $($t)*); }; }

with_engine_rpc_table!(main_rpc_table);
crate::tools::engine_ops::with_rewind_rpc_table!(rewind_rpc_table);
crate::catalog::settings_projection::with_settings_rpc_table!(settings_rpc_table);
crate::engine::render_projection::with_render_rpc_table!(render_rpc_table);

const ALL_JSON_TABLES: &[&[(&str, RpcHandler)]] = &[
    SPECIAL_RPC_HANDLERS,
    MAIN_RPC_HANDLERS,
    REWIND_RPC_HANDLERS,
    SETTINGS_RPC_HANDLERS,
    RENDER_RPC_HANDLERS,
];

#[cfg(test)]
macro_rules! rpc_bin_extra_names_table {
    (@acc $const_name:ident; [$($out:tt)*];) => {
        const $const_name: &[&str] = &[$($out)*];
    };
    (@acc $const_name:ident; [$($out:tt)*];
        $wait:ident $mutability:ident BinExtra fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty; $($rest:tt)*
    ) => {
        rpc_bin_extra_names_table!(@acc $const_name; [$($out)* stringify!($name),]; $($rest)*);
    };
    (@acc $const_name:ident; [$($out:tt)*];
        $wait:ident $mutability:ident $wire:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty; $($rest:tt)*
    ) => {
        rpc_bin_extra_names_table!(@acc $const_name; [$($out)*]; $($rest)*);
    };
    ($const_name:ident; $($items:tt)*) => {
        rpc_bin_extra_names_table!(@acc $const_name; []; $($items)*);
    };
}

#[cfg(test)]
macro_rules! main_bin_extra_names { ($($t:tt)*) => { rpc_bin_extra_names_table!(MAIN_BIN_EXTRA_NAMES; $($t)*); }; }
#[cfg(test)]
macro_rules! rewind_bin_extra_names { ($($t:tt)*) => { rpc_bin_extra_names_table!(REWIND_BIN_EXTRA_NAMES; $($t)*); }; }
#[cfg(test)]
macro_rules! settings_bin_extra_names { ($($t:tt)*) => { rpc_bin_extra_names_table!(SETTINGS_BIN_EXTRA_NAMES; $($t)*); }; }
#[cfg(test)]
macro_rules! render_bin_extra_names { ($($t:tt)*) => { rpc_bin_extra_names_table!(RENDER_BIN_EXTRA_NAMES; $($t)*); }; }

#[cfg(test)]
with_engine_rpc_table!(main_bin_extra_names);
#[cfg(test)]
crate::tools::engine_ops::with_rewind_rpc_table!(rewind_bin_extra_names);
#[cfg(test)]
crate::catalog::settings_projection::with_settings_rpc_table!(settings_bin_extra_names);
#[cfg(test)]
crate::engine::render_projection::with_render_rpc_table!(render_bin_extra_names);

#[cfg(test)]
pub(crate) fn bin_extra_rpc_method_names() -> Vec<&'static str> {
    [
        MAIN_BIN_EXTRA_NAMES,
        REWIND_BIN_EXTRA_NAMES,
        SETTINGS_BIN_EXTRA_NAMES,
        RENDER_BIN_EXTRA_NAMES,
    ]
    .into_iter()
    .flat_map(|t| t.iter().copied())
    .collect()
}

#[cfg(any(test, feature = "desktop-ipc"))]
pub fn json_rpc_handler_names() -> Vec<&'static str> {
    ALL_JSON_TABLES
        .iter()
        .flat_map(|t| t.iter().map(|&(name, _)| name))
        .collect()
}

#[inline(never)]
fn dispatch_engine_rpc_inner<'a>(
    engine: &'a dyn EngineClient,
    method: &str,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    for table in ALL_JSON_TABLES {
        for &(name, handler) in *table {
            if name == method {
                return handler(engine, params);
            }
        }
    }
    Err(err_invalid("unknown_rpc_method"))
}

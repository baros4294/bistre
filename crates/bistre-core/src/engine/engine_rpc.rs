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

struct ExportThreadParams {
    thread_id: String,
    format: String,
    branch_scope: Option<String>,
    include_thinking: Option<bool>,
    include_tools: Option<bool>,
}

impl<'de> serde::Deserialize<'de> for ExportThreadParams {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ExportVisitor;

        impl<'de> serde::de::Visitor<'de> for ExportVisitor {
            type Value = ExportThreadParams;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a 2-element or 5-element export_thread parameter array")
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                use serde::de::Error as _;
                let thread_id = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(0, &self))?;
                let format = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(1, &self))?;
                let Some(branch_scope) = seq.next_element::<Option<String>>()? else {
                    return Ok(ExportThreadParams {
                        thread_id,
                        format,
                        branch_scope: None,
                        include_thinking: None,
                        include_tools: None,
                    });
                };
                let include_thinking = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(3, &self))?;
                let include_tools = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(4, &self))?;
                if seq.next_element::<serde::de::IgnoredAny>()?.is_some() {
                    return Err(A::Error::invalid_length(6, &self));
                }
                Ok(ExportThreadParams {
                    thread_id,
                    format,
                    branch_scope,
                    include_thinking,
                    include_tools,
                })
            }
        }

        deserializer.deserialize_seq(ExportVisitor)
    }
}

struct EnqueueSteeringParams {
    thread_id: String,
    content: String,
    lane: SteeringLane,
    attachments: Vec<AttachmentInput>,
    context_items: Vec<bistre_protocol::ResolvedContextItem>,
}

impl<'de> serde::Deserialize<'de> for EnqueueSteeringParams {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct SteeringVisitor;

        impl<'de> serde::de::Visitor<'de> for SteeringVisitor {
            type Value = EnqueueSteeringParams;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a 3-element or 5-element enqueue_steering parameter array")
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                use serde::de::Error as _;
                let thread_id = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(0, &self))?;
                let content = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(1, &self))?;
                let lane = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(2, &self))?;
                let Some(attachments) = seq.next_element::<Vec<AttachmentInput>>()? else {
                    return Ok(EnqueueSteeringParams {
                        thread_id,
                        content,
                        lane,
                        attachments: Vec::new(),
                        context_items: Vec::new(),
                    });
                };
                let context_items = seq
                    .next_element()?
                    .ok_or_else(|| A::Error::invalid_length(4, &self))?;
                if seq.next_element::<serde::de::IgnoredAny>()?.is_some() {
                    return Err(A::Error::invalid_length(6, &self));
                }
                Ok(EnqueueSteeringParams {
                    thread_id,
                    content,
                    lane,
                    attachments,
                    context_items,
                })
            }
        }

        deserializer.deserialize_seq(SteeringVisitor)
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
    let p: ExportThreadParams = parse_params(params)?;
    Ok(finish_rpc(engine.export_thread(
        p.thread_id,
        p.format,
        p.branch_scope,
        p.include_thinking,
        p.include_tools,
    )))
}

fn dispatch_enqueue_steering<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let p: EnqueueSteeringParams = parse_params(params)?;
    Ok(finish_rpc(engine.enqueue_steering(
        p.thread_id,
        p.content,
        p.lane,
        p.attachments,
        p.context_items,
    )))
}

fn dispatch_synthesize_speech<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let (p, m, t, v): (String, String, String, Option<String>) = parse_params(params)?;
    Ok(Box::pin(finish_rpc_base64(
        engine.synthesize_speech(p, m, t, v),
    )))
}

fn dispatch_get_checkpoint_blob<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let (id,): (String,) = parse_params(params)?;
    Ok(Box::pin(finish_rpc_opt_base64(
        engine.get_checkpoint_blob(id),
    )))
}

fn dispatch_transcribe_dictation_audio<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let (b64,): (String,) = parse_params(params)?;
    let bytes = from_base64(&b64)?;
    Ok(finish_rpc(engine.transcribe_dictation_audio(bytes)))
}

fn dispatch_respond_tool_approval_scoped<'a>(
    engine: &'a dyn EngineClient,
    params: &RawValue,
) -> BistreResult<RpcBoxFuture<'a>> {
    let (t, r, c, raw): (String, String, String, Box<RawValue>) = parse_params(params)?;
    let resp = parse_scoped_approval_payload(&raw)?;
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
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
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

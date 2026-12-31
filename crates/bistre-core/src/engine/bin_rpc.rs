//! Flat table-driven binary RPC dispatch shared by desktop daemon IPC (`daemon_serve`)
//! and in-process FFI (`bistre-ffi` `dispatch_in_process_rpc_bin`).
//!
//! Each of the 54 core typed binary methods (`BINARY_RPC_HANDLERS`) and 39 secondary DTO
//! methods (`bin_rpc_extra::EXTRA_BINARY_RPC_HANDLERS`) maps to a non-generic function
//! pointer returning a boxed future, avoiding fused multi-arm async state machines and
//! sharing per-argument deserialization with `engine_rpc`.

use std::pin::Pin;
use std::task::{Context, Poll};

use bistre_protocol::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BackgroundTaskRecord, BinaryRpcPayload, BistreResult, BootSnapshot,
    CheckpointMetadata, DefaultModelsPrefs, NodeRecord, NodeRole, ProviderDialect, ProviderPatch,
    ProviderProfile, RenderProjection, RenderProjectionRequest, ResolvedContextItem,
    SettingMutation, SettingMutationResult, SettingsProjection, SteeringMessage, ThreadMode,
    ThreadNodeSummary, ThreadPatch, ThreadSnapshotRequest, ThreadSummary, TodoItemRecord,
    TreeOutlineNode, UnfoldBranchRequest, UnfoldBranchResponse, encode_assistant,
    encode_assistants, encode_background_tasks, encode_boot_snapshot_ui, encode_checkpoints,
    encode_default_models, encode_health, encode_opt_background_task, encode_opt_goal,
    encode_opt_raw_bytes, encode_opt_steering_message, encode_projected_agent_run,
    encode_projected_agent_runs, encode_projected_node, encode_projected_nodes,
    encode_projected_provider, encode_projected_providers, encode_render_projection,
    encode_setting_mutation_result, encode_settings, encode_settings_projection,
    encode_steering_message, encode_steering_messages, encode_thread_node_summary,
    encode_thread_snapshot_ui, encode_thread_summaries, encode_thread_summary, encode_todos,
    encode_tree_outline, encode_unfold_branch_response,
};
use serde_json::value::RawValue;

use crate::EngineClient;
use crate::engine_rpc::{parse_param_at, rpc_params_err};
use crate::goal::ThreadGoal;

pub(super) type BinRpcFuture<'a> = crate::BoxFuture<'a, BistreResult<BinaryRpcPayload>>;
pub(super) type BinRpcHandler =
    for<'a> fn(&'a dyn EngineClient, &str) -> BistreResult<BinRpcFuture<'a>>;

struct BinRpcEncodeFuture<'a, T> {
    fut: crate::BoxFuture<'a, BistreResult<T>>,
    encode: fn(&T) -> BistreResult<BinaryRpcPayload>,
}

impl<T> Future for BinRpcEncodeFuture<'_, T> {
    type Output = BistreResult<BinaryRpcPayload>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let encode = self.encode;
        self.fut
            .as_mut()
            .poll(cx)
            .map(|res| res.and_then(|val| encode(&val)))
    }
}

struct BinRpcSliceFuture<'a, T> {
    fut: crate::BoxFuture<'a, BistreResult<Vec<T>>>,
    encode: fn(&[T]) -> BistreResult<BinaryRpcPayload>,
}

impl<T> Future for BinRpcSliceFuture<'_, T> {
    type Output = BistreResult<BinaryRpcPayload>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let encode = self.encode;
        self.fut
            .as_mut()
            .poll(cx)
            .map(|res| res.and_then(|val| encode(&val)))
    }
}

struct BinRpcOptFuture<'a, T> {
    fut: crate::BoxFuture<'a, BistreResult<Option<T>>>,
    encode: fn(Option<&T>) -> BistreResult<BinaryRpcPayload>,
}

impl<T> Future for BinRpcOptFuture<'_, T> {
    type Output = BistreResult<BinaryRpcPayload>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let encode = self.encode;
        self.fut
            .as_mut()
            .poll(cx)
            .map(|res| res.and_then(|val| encode(val.as_ref())))
    }
}

struct RawBytesFuture<'a>(crate::BoxFuture<'a, BistreResult<Vec<u8>>>);

impl Future for RawBytesFuture<'_> {
    type Output = BistreResult<BinaryRpcPayload>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        self.0
            .as_mut()
            .poll(cx)
            .map(|res| res.map(BinaryRpcPayload::RawBytes))
    }
}

#[inline(never)]
pub(super) fn finish_bin<'a, T: 'a>(
    fut: crate::BoxFuture<'a, BistreResult<T>>,
    encode: fn(&T) -> BistreResult<BinaryRpcPayload>,
) -> BinRpcFuture<'a> {
    Box::pin(BinRpcEncodeFuture { fut, encode })
}

#[inline(never)]
pub(super) fn finish_bin_slice<'a, T: 'a>(
    fut: crate::BoxFuture<'a, BistreResult<Vec<T>>>,
    encode: fn(&[T]) -> BistreResult<BinaryRpcPayload>,
) -> BinRpcFuture<'a> {
    Box::pin(BinRpcSliceFuture { fut, encode })
}

#[inline(never)]
pub(super) fn finish_bin_opt<'a, T: 'a>(
    fut: crate::BoxFuture<'a, BistreResult<Option<T>>>,
    encode: fn(Option<&T>) -> BistreResult<BinaryRpcPayload>,
) -> BinRpcFuture<'a> {
    Box::pin(BinRpcOptFuture { fut, encode })
}

#[inline(never)]
pub(super) fn parse_empty_params(params_json: &str) -> BistreResult<()> {
    let trimmed = params_json.trim();
    if trimmed.is_empty() || trimmed == "[]" || trimmed == "null" {
        return Ok(());
    }
    serde_json::from_str::<()>(trimmed).map_err(|_| rpc_params_err())
}

fn encode_slice<T>(
    items: &[T],
    encode: fn(&[T], &mut Vec<u8>) -> BistreResult<()>,
) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    encode(items, &mut out)?;
    Ok(out)
}

fn enc_threads(t: &[ThreadSummary]) -> BistreResult<BinaryRpcPayload> {
    encode_slice(t, encode_thread_summaries).map(BinaryRpcPayload::ThreadsBytes)
}
fn enc_thread(t: &ThreadSummary) -> BistreResult<BinaryRpcPayload> {
    let mut out = Vec::new();
    encode_thread_summary(t, &mut out)?;
    Ok(BinaryRpcPayload::ThreadBytes(out))
}
fn enc_nodes(n: &[NodeRecord]) -> BistreResult<BinaryRpcPayload> {
    encode_slice(n, encode_projected_nodes).map(BinaryRpcPayload::ProjectedNodesBytes)
}
fn enc_node(n: &NodeRecord) -> BistreResult<BinaryRpcPayload> {
    let mut out = Vec::new();
    encode_projected_node(n, &mut out)?;
    Ok(BinaryRpcPayload::ProjectedNodeBytes(out))
}
fn enc_tree_outline(o: &[TreeOutlineNode]) -> BistreResult<BinaryRpcPayload> {
    encode_slice(o, encode_tree_outline).map(BinaryRpcPayload::TreeOutlineBytes)
}
fn enc_render_proj(p: &RenderProjection) -> BistreResult<BinaryRpcPayload> {
    encode_render_projection(p).map(BinaryRpcPayload::RenderProjectionBytes)
}
fn enc_settings_proj(p: &SettingsProjection) -> BistreResult<BinaryRpcPayload> {
    encode_settings_projection(p).map(BinaryRpcPayload::SettingsProjectionBytes)
}
fn enc_setting_mut(r: &SettingMutationResult) -> BistreResult<BinaryRpcPayload> {
    encode_setting_mutation_result(r).map(BinaryRpcPayload::SettingMutationResultBytes)
}
fn enc_boot_snap(s: &BootSnapshot) -> BistreResult<BinaryRpcPayload> {
    encode_boot_snapshot_ui(s).map(BinaryRpcPayload::BootSnapshotBytes)
}
fn enc_thread_snap(s: &crate::ThreadSnapshot) -> BistreResult<BinaryRpcPayload> {
    encode_thread_snapshot_ui(s).map(BinaryRpcPayload::ThreadSnapshotBytes)
}
fn enc_unfold(r: &UnfoldBranchResponse) -> BistreResult<BinaryRpcPayload> {
    encode_unfold_branch_response(r).map(BinaryRpcPayload::UnfoldBranchBytes)
}
fn enc_health(h: &AppHealthSnapshot) -> BistreResult<BinaryRpcPayload> {
    encode_health(h).map(BinaryRpcPayload::HealthBytes)
}
fn enc_settings(s: &AppSettings) -> BistreResult<BinaryRpcPayload> {
    encode_settings(s).map(BinaryRpcPayload::SettingsBytes)
}
fn enc_default_models(raw: Option<&String>) -> BistreResult<BinaryRpcPayload> {
    encode_default_models(&DefaultModelsPrefs::from_json(raw.map(String::as_str)))
        .map(BinaryRpcPayload::DefaultModelsBytes)
}
fn enc_providers(p: &[ProviderProfile]) -> BistreResult<BinaryRpcPayload> {
    encode_projected_providers(p).map(BinaryRpcPayload::ProvidersBytes)
}
fn enc_provider(p: &ProviderProfile) -> BistreResult<BinaryRpcPayload> {
    encode_projected_provider(p).map(BinaryRpcPayload::ProviderBytes)
}
fn enc_assistants(a: &[AssistantRecord]) -> BistreResult<BinaryRpcPayload> {
    encode_assistants(a).map(BinaryRpcPayload::AssistantsBytes)
}
fn enc_assistant(a: &AssistantRecord) -> BistreResult<BinaryRpcPayload> {
    encode_assistant(a).map(BinaryRpcPayload::AssistantBytes)
}
fn enc_thread_node_summary(s: &ThreadNodeSummary) -> BistreResult<BinaryRpcPayload> {
    encode_thread_node_summary(s).map(BinaryRpcPayload::ThreadNodeSummaryBytes)
}
fn enc_steering(s: &SteeringMessage) -> BistreResult<BinaryRpcPayload> {
    encode_steering_message(s).map(BinaryRpcPayload::SteeringMessageBytes)
}
fn enc_steering_list(s: &[SteeringMessage]) -> BistreResult<BinaryRpcPayload> {
    encode_steering_messages(s).map(BinaryRpcPayload::SteeringMessagesBytes)
}
fn enc_opt_steering(s: Option<&SteeringMessage>) -> BistreResult<BinaryRpcPayload> {
    encode_opt_steering_message(s).map(BinaryRpcPayload::OptSteeringMessageBytes)
}
fn enc_checkpoints(c: &[CheckpointMetadata]) -> BistreResult<BinaryRpcPayload> {
    encode_checkpoints(c).map(BinaryRpcPayload::CheckpointsBytes)
}
fn enc_todos(t: &[TodoItemRecord]) -> BistreResult<BinaryRpcPayload> {
    encode_todos(t).map(BinaryRpcPayload::TodosBytes)
}
fn enc_bg_tasks(b: &[BackgroundTaskRecord]) -> BistreResult<BinaryRpcPayload> {
    encode_background_tasks(b).map(BinaryRpcPayload::BackgroundTasksBytes)
}
fn enc_opt_bg_task(b: Option<&BackgroundTaskRecord>) -> BistreResult<BinaryRpcPayload> {
    encode_opt_background_task(b).map(BinaryRpcPayload::OptBackgroundTaskBytes)
}
fn enc_opt_goal(g: Option<&ThreadGoal>) -> BistreResult<BinaryRpcPayload> {
    encode_opt_goal(g).map(BinaryRpcPayload::OptGoalBytes)
}
fn enc_agent_runs(r: &[AgentRunRecord]) -> BistreResult<BinaryRpcPayload> {
    encode_projected_agent_runs(r).map(BinaryRpcPayload::AgentRunsBytes)
}
fn enc_agent_run(r: &AgentRunRecord) -> BistreResult<BinaryRpcPayload> {
    encode_projected_agent_run(r).map(BinaryRpcPayload::AgentRunBytes)
}
fn enc_opt_raw_bytes(b: Option<&Vec<u8>>) -> BistreResult<BinaryRpcPayload> {
    encode_opt_raw_bytes(b.map(Vec::as_slice)).map(BinaryRpcPayload::OptRawBytes)
}

macro_rules! count_bin_args {
    ($single:ident) => { 1usize };
    ($first:ident, $($rest:ident),+) => { 1usize + $crate::engine::bin_rpc::count_bin_args!($($rest),+) };
}
pub(super) use count_bin_args;

macro_rules! parse_bin_args {
    ($params:expr;) => {
        $crate::engine::bin_rpc::parse_empty_params($params)?;
    };
    ($params:expr; $($arg:ident : $ty:ty),+ $(,)?) => {
        let _bin_items = $crate::engine_rpc::split_param_array_str(
            $params,
            $crate::engine::bin_rpc::count_bin_args!($($arg),+),
        )?;
        let mut _bin_idx: usize = 0;
        $(
            let $arg: $ty = $crate::engine_rpc::parse_param_at(&_bin_items, _bin_idx)?;
            _bin_idx += 1;
        )+
        let _ = _bin_idx;
    };
}
pub(super) use parse_bin_args;

macro_rules! bin_entry {
    ($method:ident ($($arg:ident : $ty:ty),* $(,)?) => $enc:ident) => {
        (
            stringify!($method),
            (|engine, params| {
                parse_bin_args!(params; $($arg : $ty),*);
                Ok(finish_bin(engine.$method($($arg),*), $enc))
            }) as BinRpcHandler,
        )
    };
    (slice $method:ident ($($arg:ident : $ty:ty),* $(,)?) => $enc:ident) => {
        (
            stringify!($method),
            (|engine, params| {
                parse_bin_args!(params; $($arg : $ty),*);
                Ok(finish_bin_slice(engine.$method($($arg),*), $enc))
            }) as BinRpcHandler,
        )
    };
    (opt $method:ident ($($arg:ident : $ty:ty),* $(,)?) => $enc:ident) => {
        (
            stringify!($method),
            (|engine, params| {
                parse_bin_args!(params; $($arg : $ty),*);
                Ok(finish_bin_opt(engine.$method($($arg),*), $enc))
            }) as BinRpcHandler,
        )
    };
}

fn dispatch_get_default_models<'a>(
    engine: &'a dyn EngineClient,
    params: &str,
) -> BistreResult<BinRpcFuture<'a>> {
    parse_empty_params(params)?;
    Ok(finish_bin_opt(
        engine.get_kv_meta("settings.default_models".to_owned()),
        enc_default_models,
    ))
}

fn dispatch_synthesize_speech<'a>(
    engine: &'a dyn EngineClient,
    params: &str,
) -> BistreResult<BinRpcFuture<'a>> {
    parse_bin_args!(params; p: String, m: String, t: String, v: Option<String>);
    Ok(Box::pin(RawBytesFuture(
        engine.synthesize_speech(p, m, t, v),
    )))
}

fn dispatch_enqueue_steering<'a>(
    engine: &'a dyn EngineClient,
    params: &str,
) -> BistreResult<BinRpcFuture<'a>> {
    let items: Vec<&RawValue> = serde_json::from_str(params).map_err(|_| rpc_params_err())?;
    let (tid, content, lane, atts, ctx) = match items.len() {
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
            Vec::<AttachmentInput>::new(),
            Vec::<ResolvedContextItem>::new(),
        ),
        _ => return Err(rpc_params_err()),
    };
    Ok(finish_bin(
        engine.enqueue_steering(tid, content, lane, atts, ctx),
        enc_steering,
    ))
}

const BINARY_RPC_HANDLERS: &[(&str, BinRpcHandler)] = &[
    bin_entry!(slice list_threads(ws: Option<String>) => enc_threads),
    bin_entry!(slice list_threads_page(ws: Option<String>, limit: usize, offset: usize) => enc_threads),
    bin_entry!(slice list_nodes(tid: String) => enc_nodes),
    bin_entry!(slice list_nodes_window(tid: String, before: Option<String>, limit: usize) => enc_nodes),
    bin_entry!(slice list_nodes_window_around(tid: String, anchor: String, before: u32, after: u32) => enc_nodes),
    bin_entry!(slice list_pinned_nodes(tid: String) => enc_nodes),
    bin_entry!(slice list_tree_outline(tid: String) => enc_tree_outline),
    bin_entry!(get_thread_render_projection(req: RenderProjectionRequest) => enc_render_proj),
    bin_entry!(get_settings_projection() => enc_settings_proj),
    bin_entry!(apply_setting_mutation(m: SettingMutation) => enc_setting_mut),
    bin_entry!(boot_snapshot(limit: usize) => enc_boot_snap),
    bin_entry!(load_thread_snapshot(req: ThreadSnapshotRequest) => enc_thread_snap),
    bin_entry!(unfold_branch(req: UnfoldBranchRequest) => enc_unfold),
    bin_entry!(health() => enc_health),
    bin_entry!(load_settings() => enc_settings),
    bin_entry!(save_settings(s: AppSettings) => enc_settings),
    bin_entry!(import_settings_json(raw: String, allow: bool) => enc_settings),
    bin_entry!(reset_user_settings() => enc_settings),
    ("get_default_models", dispatch_get_default_models),
    bin_entry!(slice list_providers() => enc_providers),
    bin_entry!(create_provider(name: String, dialect: ProviderDialect, base_url: String, default_model: String, icon_slug: String, custom_icon_path: String, api_key: Option<String>) => enc_provider),
    bin_entry!(update_provider(id: String, patch: ProviderPatch) => enc_provider),
    bin_entry!(set_provider_api_key(id: String, key: String) => enc_provider),
    bin_entry!(clear_provider_api_key(id: String) => enc_provider),
    bin_entry!(import_provider_share_code(code: String) => enc_provider),
    bin_entry!(slice list_assistants() => enc_assistants),
    bin_entry!(create_assistant(name: String, sub: String, prompt: String, mode: ThreadMode, badge: String) => enc_assistant),
    bin_entry!(update_assistant(id: String, patch: AssistantPatch) => enc_assistant),
    bin_entry!(create_thread(ws: Option<String>, title: String, mode: ThreadMode, topic: Option<String>, asst: Option<String>) => enc_thread),
    bin_entry!(update_thread(id: String, patch: ThreadPatch) => enc_thread),
    bin_entry!(fork_thread(tid: String, nid: String) => enc_thread),
    bin_entry!(generate_thread_title(tid: String) => enc_thread),
    bin_entry!(list_thread_summary(tid: String) => enc_thread_node_summary),
    bin_entry!(append_node(tid: String, pid: Option<String>, role: NodeRole, content: String, meta: Option<String>) => enc_node),
    bin_entry!(send_and_stream_reply(tid: String, pid: Option<String>, content: String) => enc_node),
    bin_entry!(send_and_stream_reply_with_attachments(tid: String, pid: Option<String>, content: String, atts: Vec<AttachmentInput>) => enc_node),
    bin_entry!(send_and_stream_reply_with_context(tid: String, pid: Option<String>, content: String, atts: Vec<AttachmentInput>, ctx: Vec<ResolvedContextItem>) => enc_node),
    bin_entry!(edit_user_node_and_stream(tid: String, nid: String, content: String) => enc_node),
    bin_entry!(edit_reply(tid: String, nid: String, content: String) => enc_node),
    bin_entry!(translate_node(tid: String, nid: String, lang: Option<String>) => enc_node),
    ("enqueue_steering", dispatch_enqueue_steering),
    bin_entry!(slice list_pending_steering(tid: String) => enc_steering_list),
    bin_entry!(opt promote_steering(sid: String) => enc_opt_steering),
    bin_entry!(opt take_steering_message(tid: String, sid: Option<String>) => enc_opt_steering),
    bin_entry!(slice list_checkpoints(tid: String, limit: u32) => enc_checkpoints),
    bin_entry!(slice list_todos_for_branch(tid: String, head: Option<String>) => enc_todos),
    bin_entry!(slice list_background_tasks(tid: Option<String>, limit: u32) => enc_bg_tasks),
    bin_entry!(opt get_background_task_output(task_id: String) => enc_opt_bg_task),
    bin_entry!(opt get_thread_goal(tid: String) => enc_opt_goal),
    bin_entry!(opt set_thread_goal(tid: String, objective: String) => enc_opt_goal),
    bin_entry!(slice list_agent_runs(tid: Option<String>, only_active: bool, limit: u32) => enc_agent_runs),
    bin_entry!(resolve_indeterminate_run(run_id: String, confirm_completed: bool) => enc_agent_run),
    ("synthesize_speech", dispatch_synthesize_speech),
    bin_entry!(opt get_checkpoint_blob(id: String) => enc_opt_raw_bytes),
];

#[cfg(test)]
pub(crate) fn binary_rpc_handler_names() -> Vec<&'static str> {
    BINARY_RPC_HANDLERS.iter().map(|&(name, _)| name).collect()
}

#[cfg(test)]
pub(crate) fn extra_binary_rpc_handler_names() -> Vec<&'static str> {
    super::bin_rpc_extra::extra_binary_rpc_handler_names()
}

/// Returns every method name registered in `BINARY_RPC_HANDLERS` and
/// `EXTRA_BINARY_RPC_HANDLERS` for cross-crate FFI binary-RPC parity checks.
#[doc(hidden)]
pub fn all_binary_rpc_handler_names() -> impl Iterator<Item = &'static str> {
    BINARY_RPC_HANDLERS
        .iter()
        .chain(super::bin_rpc_extra::EXTRA_BINARY_RPC_HANDLERS.iter())
        .map(|&(name, _)| name)
}

#[inline(never)]
fn lookup_in_table<'a>(
    handlers: &[(&str, BinRpcHandler)],
    engine: &'a dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinRpcFuture<'a>>> {
    for &(name, handler) in handlers {
        if name == method {
            return Some(handler(engine, params_json));
        }
    }
    None
}

/// Dispatches the 53 core typed binary RPCs decoded by both `LocalIpcEngine` and `bistre-ffi`.
#[cfg(feature = "daemon-server")]
pub(crate) async fn try_dispatch_core_binary_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    let fut_res = lookup_in_table(BINARY_RPC_HANDLERS, engine, method, params_json)?;
    Some(match fut_res {
        Ok(fut) => fut.await,
        Err(err) => Err(err),
    })
}

/// Dispatches all 53 core typed binary RPCs and 38 secondary DTO binary RPCs.
/// Returns `None` when `method` is not a binary-backed RPC.
pub async fn try_dispatch_binary_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    let fut_res =
        lookup_in_table(BINARY_RPC_HANDLERS, engine, method, params_json).or_else(|| {
            lookup_in_table(
                super::bin_rpc_extra::EXTRA_BINARY_RPC_HANDLERS,
                engine,
                method,
                params_json,
            )
        })?;
    Some(match fut_res {
        Ok(fut) => fut.await,
        Err(err) => Err(err),
    })
}

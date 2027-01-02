//! MCP tasks extension (`io.modelcontextprotocol/tasks`, checked against the extension's
//! `2026-07-28` schema). A modern server may answer `tools/call` with a task handle
//! (`resultType: "task"`, flat `taskId`, `status`, `pollIntervalMs`) instead of the result;
//! Bistre then polls `tasks/get` until the task ends and reads its `result` as the tool's
//! answer. Bistre answers no server requests, so a task that needs input fails closed like an
//! `input_required` result, and is cancelled.

use bistre_protocol::ThinDeserialize;
use std::path::Path;
use std::time::Duration;

use bistre_protocol::BistreResult;
use bistre_protocol::finish::{OptStr, OptU64};
use serde_json::value::RawValue;

use crate::mcp::mcp_support::{CancellationToken, mcp_err};
use crate::mcp::mcp_wire::{JsonRpcResponse, TaskIdParams, rpc_error_from_raw};
use crate::mcp::sanitize::{McpToolCallOutput, parse_mcp_call_result_raw};
use crate::mcp_era::complete_result;

/// Best-effort budget for sending `tasks/cancel` when a run is cancelled.
const CANCEL_RPC_TIMEOUT: Duration = Duration::from_millis(150);

/// Longest Bistre follows one task before cancelling it.
pub(crate) const MAX_TASK_WAIT: Duration = Duration::from_mins(30);
/// Poll interval when the server suggests none.
const DEFAULT_POLL: Duration = Duration::from_secs(1);
/// Bounds on a server's `pollIntervalMs`, so a task is neither hammered nor forgotten.
const MIN_POLL: Duration = Duration::from_millis(250);
const MAX_POLL: Duration = Duration::from_secs(10);
/// Longest task id accepted from a server.
const MAX_TASK_ID_CHARS: usize = 256;

/// How a `tools/call` was answered.
#[derive(Debug)]
pub(crate) enum CallAnswer<'a> {
    /// The tool's result.
    Result(&'a RawValue),
    /// A task to poll, first after `poll`.
    Task { task_id: String, poll: Duration },
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct CallAnswerWire<'a> {
    #[thin_serde(rename = "resultType")]
    result_type: OptStr<'a>,
    #[thin_serde(rename = "taskId")]
    task_id: OptStr<'a>,
    #[thin_serde(rename = "pollIntervalMs")]
    poll_interval_ms: OptU64,
}

/// Reads a `tools/call` response: the complete result, or a task handle.
pub(crate) fn read_call_answer(resp: &JsonRpcResponse) -> BistreResult<CallAnswer<'_>> {
    let Some(raw) = resp.result.as_deref() else {
        return complete_result(resp).map(CallAnswer::Result);
    };
    let wire = crate::ok_opt(serde_json::from_str::<CallAnswerWire<'_>>(raw.get()));
    if wire.as_ref().and_then(|w| w.result_type.as_deref()) != Some("task") {
        return complete_result(resp).map(CallAnswer::Result);
    }
    let Some(task) = wire else {
        return Err(mcp_err("mcp_no_result"));
    };
    let task_id = task
        .task_id
        .as_deref()
        .filter(|id| !id.is_empty() && id.chars().count() <= MAX_TASK_ID_CHARS)
        .ok_or_else(|| mcp_err("mcp_task_id_invalid"))?;
    Ok(CallAnswer::Task {
        task_id: task_id.to_owned(),
        poll: poll_interval(task.poll_interval_ms.0),
    })
}

fn poll_interval(ms: Option<u64>) -> Duration {
    ms.map_or(DEFAULT_POLL, |ms| {
        Duration::from_millis(ms).clamp(MIN_POLL, MAX_POLL)
    })
}

/// One `tasks/get` answer.
#[derive(Debug)]
enum TaskState {
    /// Finished: what `tools/call` would have returned.
    Done(Box<RawValue>),
    /// Still working: ask again after this long.
    Wait(Duration),
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct TaskGetWire<'a> {
    status: OptStr<'a>,
    #[thin_serde(rename = "pollIntervalMs")]
    poll_interval_ms: OptU64,
    result: Option<Box<RawValue>>,
    error: Option<Box<RawValue>>,
}

fn read_task_state(resp: &JsonRpcResponse) -> BistreResult<TaskState> {
    let raw = complete_result(resp)?;
    let task = serde_json::from_str::<TaskGetWire<'_>>(raw.get())
        .map_err(|_| mcp_err("mcp_task_status_unknown"))?;
    match task.status.as_deref() {
        Some("working") => Ok(TaskState::Wait(poll_interval(task.poll_interval_ms.0))),
        Some("completed") => task
            .result
            .filter(|r| r.get().trim_start().starts_with('{'))
            .map(TaskState::Done)
            .ok_or_else(|| mcp_err("mcp_task_no_result")),
        Some("failed") => {
            if let Some(error) = task.error.as_deref() {
                return Err(rpc_error_from_raw(error));
            }
            Err(mcp_err("mcp_task_failed"))
        }
        Some("cancelled") => Err(mcp_err("mcp_task_cancelled")),
        Some("input_required") => Err(mcp_err("mcp_input_required")),
        _ => Err(mcp_err("mcp_task_status_unknown")),
    }
}

/// One request to the server that runs the task (`tasks/get`, `tasks/cancel`), on the
/// transport and session the call used.
pub(crate) trait TaskRpc {
    fn call(
        &mut self,
        method: &'static str,
        params: TaskIdParams<'_>,
        cancel: &CancellationToken,
    ) -> impl Future<Output = BistreResult<JsonRpcResponse>> + Send;
}

/// Resolves a `tools/call` response (either an immediate result or an async task) into a parsed
/// [`McpToolCallOutput`]. Offloads media base64 decoding, MIME sniffing, disk writes, and large
/// payload parsing off the async Tokio worker.
pub(super) async fn resolve_call_output(
    resp: &JsonRpcResponse,
    rpc: &mut (impl TaskRpc + Send),
    data_dir: Option<&Path>,
    cancel: &CancellationToken,
) -> BistreResult<McpToolCallOutput> {
    let raw_owned: Box<RawValue> = match read_call_answer(resp)? {
        CallAnswer::Result(result) => {
            if data_dir.is_none() && result.get().len() <= 64 * 1024 {
                return parse_mcp_call_result_raw(result, None);
            }
            result.to_owned()
        }
        CallAnswer::Task { task_id, poll } => {
            let owned = await_task(rpc, &task_id, poll, MAX_TASK_WAIT, cancel).await?;
            if data_dir.is_none() && owned.get().len() <= 64 * 1024 {
                return parse_mcp_call_result_raw(owned.as_ref(), None);
            }
            owned
        }
    };
    let dir_owned = data_dir.map(Path::to_path_buf);
    crate::off_worker::blocking(move || {
        parse_mcp_call_result_raw(raw_owned.as_ref(), dir_owned.as_deref())
    })
    .await
}

/// Follows `task_id` until it ends and returns its result. It polls at the server's interval
/// (clamped to 250 ms to 10 s) for at most `max_wait`; a task that needs input, outlives
/// `max_wait`, or is cancelled via `cancel` sends best-effort `tasks/cancel` and fails.
pub(crate) async fn await_task(
    rpc: &mut (impl TaskRpc + Send),
    task_id: &str,
    first_poll: Duration,
    max_wait: Duration,
    cancel: &CancellationToken,
) -> BistreResult<Box<RawValue>> {
    let deadline = tokio::time::Instant::now() + max_wait;
    let mut wait = first_poll;
    loop {
        if tokio::time::Instant::now() + wait > deadline {
            cancel_best_effort(rpc, task_id).await;
            return Err(mcp_err("mcp_task_timeout"));
        }
        let resp = tokio::select! {
            biased;
            () = cancel.cancelled() => {
                cancel_best_effort(rpc, task_id).await;
                return Err(mcp_err("mcp_cancelled"));
            }
            res = async {
                tokio::time::sleep(wait).await;
                rpc.call("tasks/get", TaskIdParams { task_id }, cancel).await
            } => res?,
        };
        match read_task_state(&resp) {
            Ok(TaskState::Done(result)) => return Ok(result),
            Ok(TaskState::Wait(next)) => wait = next,
            Err(err) => {
                if err.detail_code.as_deref() == Some("mcp_input_required") {
                    cancel_best_effort(rpc, task_id).await;
                }
                return Err(err);
            }
        }
    }
}

async fn cancel_best_effort(rpc: &mut (impl TaskRpc + Send), task_id: &str) {
    let uncanceled = CancellationToken::new();
    let req = rpc.call("tasks/cancel", TaskIdParams { task_id }, &uncanceled);
    match tokio::time::timeout(CANCEL_RPC_TIMEOUT, req).await {
        Ok(Ok(_)) => {}
        Ok(Err(err)) => {
            tracing::debug!(key = err.key.as_key(), "mcp tasks/cancel not acknowledged");
        }
        Err(_) => {
            tracing::debug!("mcp tasks/cancel timed out");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    /// Answers each request with the next scripted `tasks/get` state, recording methods.
    struct Script {
        states: std::collections::VecDeque<Value>,
        methods: Vec<&'static str>,
    }

    impl TaskRpc for Script {
        fn call(
            &mut self,
            method: &'static str,
            _params: TaskIdParams<'_>,
            _cancel: &CancellationToken,
        ) -> impl Future<Output = BistreResult<JsonRpcResponse>> + Send {
            self.methods.push(method);
            let answer = if method == "tasks/cancel" {
                JsonRpcResponse::from_json_str(r#"{ "result": { "resultType": "complete" } }"#)
            } else {
                self.states
                    .pop_front()
                    .ok_or_else(|| mcp_err("script_done"))
                    .and_then(|state| {
                        JsonRpcResponse::from_json_str(&json!({ "result": state }).to_string())
                    })
            };
            std::future::ready(answer)
        }
    }

    fn script(states: &[Value]) -> Script {
        Script {
            states: states.iter().cloned().collect(),
            methods: Vec::new(),
        }
    }

    fn state(status: &str) -> Value {
        json!({ "resultType": "complete", "taskId": "t1", "status": status, "pollIntervalMs": 1 })
    }

    #[test]
    fn a_task_handle_told_apart_result() -> TestResult {
        let plain = JsonRpcResponse::from_json_str(r#"{ "result": { "content": [] } }"#)?;
        assert!(matches!(read_call_answer(&plain)?, CallAnswer::Result(_)));
        let task = JsonRpcResponse::from_json_str(
            r#"{ "result": { "resultType": "task", "taskId": "t1", "status": "working", "pollIntervalMs": 60000 } }"#,
        )?;
        assert!(matches!(
            read_call_answer(&task)?,
            CallAnswer::Task { ref task_id, poll } if task_id == "t1" && poll == MAX_POLL
        ));
        let no_id = JsonRpcResponse::from_json_str(
            r#"{ "result": { "resultType": "task", "status": "working" } }"#,
        )?;
        assert_eq!(
            read_call_answer(&no_id)
                .err()
                .and_then(|e| e.detail_code)
                .as_deref(),
            Some("mcp_task_id_invalid")
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn a_task_polled_until_it_completes() -> TestResult {
        let mut done = state("completed");
        if let Some(obj) = done.as_object_mut() {
            obj.insert(
                "result".to_owned(),
                json!({ "content": [{ "type": "text", "text": "built" }] }),
            );
        }
        let mut rpc = script(&[state("working"), state("working"), done]);
        let cancel = CancellationToken::new();
        let raw = await_task(&mut rpc, "t1", MIN_POLL, MAX_TASK_WAIT, &cancel).await?;
        let result: Value = serde_json::from_str(raw.get())?;
        assert_eq!(
            result.pointer("/content/0/text").and_then(Value::as_str),
            Some("built")
        );
        assert_eq!(rpc.methods, ["tasks/get"; 3]);
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn a_task_fails_needs_inp_or_runs() -> TestResult {
        let mut failed = state("failed");
        if let Some(obj) = failed.as_object_mut() {
            obj.insert(
                "error".to_owned(),
                json!({ "code": -32603, "message": "build broke" }),
            );
        }
        let mut rpc = script(&[failed]);
        let cancel = CancellationToken::new();
        let err = await_task(&mut rpc, "t1", MIN_POLL, MAX_TASK_WAIT, &cancel)
            .await
            .err();
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some("mcp_rpc_error_-32603;reason=build broke")
        );

        let mut rpc = script(&[state("input_required")]);
        let err = await_task(&mut rpc, "t1", MIN_POLL, MAX_TASK_WAIT, &cancel)
            .await
            .err();
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some("mcp_input_required")
        );
        assert_eq!(
            rpc.methods,
            ["tasks/get", "tasks/cancel"],
            "input is never answered"
        );

        let mut rpc = script(&[state("working"), state("working")]);
        let err = await_task(
            &mut rpc,
            "t1",
            MIN_POLL,
            Duration::from_millis(600),
            &cancel,
        )
        .await
        .err();
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some("mcp_task_timeout")
        );
        assert_eq!(rpc.methods, ["tasks/get", "tasks/get", "tasks/cancel"]);
        Ok(())
    }
}

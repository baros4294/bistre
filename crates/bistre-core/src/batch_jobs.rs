//! Asynchronous Batch API adapter (`OpenAI` `/v1/batches`, Anthropic `/v1/messages/batches`,
//! Google Gemini `:batchGenerateContent`).
//!
//! Persists active and recent batch jobs in SQLite `kv_meta` (`batch_jobs.v1`, bounded to
//! [`MAX_BATCH_JOBS`]) so scheduled jobs and opt-in `Queue as batch` chat prompts can submit
//! at discounted batch pricing, survive app restarts, and commit their final reply on poll.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GenerationParams, NodeRecord, ProviderDialect,
    ProviderProfile, UsageMetrics,
};
use bistre_storage::StorageHandle;
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;

use crate::credentials::KeyRing;
use crate::providers::{AuthMode, StreamRequestOptions, WireRequest, dispatch};

const BATCH_JOBS_KV_KEY: &str = "batch_jobs.v1";
const MAX_BATCH_JOBS: usize = 64;

/// Lifecycle state of one persisted provider batch job.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BatchJobStatus {
    Submitted,
    InProgress,
    Completed,
    Failed,
    Cancelled,
}

/// Persisted batch job metadata linking a provider batch handle back to its thread branch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatchJobRecord {
    pub id: String,
    pub thread_id: String,
    pub parent_node_id: String,
    pub provider_id: String,
    pub dialect: ProviderDialect,
    pub model_id: String,
    pub remote_batch_id: String,
    pub custom_id: String,
    pub status: BatchJobStatus,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub committed_node_id: Option<String>,
}

/// Result of polling one batch job against its provider.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BatchPollOutcome {
    Pending(BatchJobStatus),
    Completed {
        text: String,
        thinking: String,
        usage: UsageMetrics,
    },
    Failed(String),
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct BatchStore {
    v: u32,
    jobs: Vec<BatchJobRecord>,
}

/// Loads all persisted batch jobs, newest first.
#[must_use]
pub fn list_batch_jobs(storage: &StorageHandle) -> Vec<BatchJobRecord> {
    let Ok(Some(raw)) = storage.get_kv_meta(BATCH_JOBS_KV_KEY) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<BatchStore>(&raw) else {
        return Vec::new();
    };
    if parsed.v != 1 {
        return Vec::new();
    }
    parsed.jobs
}

/// Persists or updates one batch job record, enforcing [`MAX_BATCH_JOBS`].
pub fn upsert_batch_job(storage: &StorageHandle, record: BatchJobRecord) -> BistreResult<()> {
    let mut jobs = list_batch_jobs(storage);
    if let Some(existing) = jobs.iter_mut().find(|j| j.id == record.id) {
        *existing = record;
    } else {
        jobs.insert(0, record);
    }
    jobs.truncate(MAX_BATCH_JOBS);
    let json = serde_json::to_string(&BatchStore { v: 1, jobs })
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "batch_json"))?;
    storage.set_kv_meta(BATCH_JOBS_KV_KEY.to_owned(), json)
}

/// Builds a non-streaming dialect payload suitable for batch submission.
#[must_use]
pub fn build_batch_item_body(
    dialect: ProviderDialect,
    base: &str,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    options: &StreamRequestOptions<'_>,
) -> Value {
    let mut wire = crate::request_body::build_stream_request_full(
        dialect,
        base,
        model,
        system_prompt,
        history,
        gen_params,
        false,
        None,
        &std::collections::HashMap::<String, String>::new(),
        options,
    );
    // Gemini batch uses generateContent payload shape; take its fallback body when present.
    if dialect == ProviderDialect::GoogleGemini
        && let Some(gc) = wire.fallback.take()
    {
        wire = *gc;
    }
    let mut body = wire.body.unwrap_or_else(|| json!({}));
    if let Some(obj) = body.as_object_mut() {
        obj.remove("stream");
        obj.remove("stream_options");
        obj.remove("background");
    }
    body
}

/// Submits a single-request batch job to `OpenAI`, Anthropic, or Google Gemini.
#[expect(
    clippy::too_many_arguments,
    reason = "Batch submission requires transport, provider profile, keys, history, and options."
)]
pub async fn submit_batch_job(
    client: &reqwest::Client,
    provider: &ProviderProfile,
    keys: &KeyRing,
    auth: AuthMode,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    options: &StreamRequestOptions<'_>,
    thread_id: &str,
    parent_node_id: &str,
    now_ms: i64,
) -> BistreResult<BatchJobRecord> {
    let custom_id = format!("bistre_{}", Uuid::now_v7().simple());
    let base = provider.dialect.api_root(&provider.base_url);
    let item_body = build_batch_item_body(
        provider.dialect,
        base,
        model,
        system_prompt,
        history,
        gen_params,
        options,
    );
    let mut notices = Vec::new();
    let remote_batch_id = match provider.dialect {
        ProviderDialect::OpenAi => {
            submit_openai_batch(
                client,
                base,
                keys,
                auth,
                &custom_id,
                item_body,
                &mut notices,
            )
            .await?
        }
        ProviderDialect::Anthropic => {
            submit_anthropic_batch(
                client,
                base,
                keys,
                auth,
                &custom_id,
                item_body,
                &mut notices,
            )
            .await?
        }
        ProviderDialect::GoogleGemini => {
            submit_gemini_batch(
                client,
                base,
                keys,
                auth,
                model,
                &custom_id,
                item_body,
                &mut notices,
            )
            .await?
        }
        ProviderDialect::CustomOpenAi => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "batch_unsupported_dialect",
            ));
        }
    };

    Ok(BatchJobRecord {
        id: Uuid::now_v7().to_string(),
        thread_id: thread_id.to_owned(),
        parent_node_id: parent_node_id.to_owned(),
        provider_id: provider.id.clone(),
        dialect: provider.dialect,
        model_id: model.to_owned(),
        remote_batch_id,
        custom_id,
        status: BatchJobStatus::Submitted,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        error_detail: None,
        committed_node_id: None,
    })
}

async fn submit_openai_batch(
    client: &reqwest::Client,
    base: &str,
    keys: &KeyRing,
    auth: AuthMode,
    custom_id: &str,
    item_body: Value,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> BistreResult<String> {
    let line = json!({
        "custom_id": custom_id,
        "method": "POST",
        "url": "/v1/responses",
        "body": item_body,
    })
    .to_string();
    let input_file_id = upload_openai_batch_jsonl(client, base, keys, auth, &line).await?;
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    let wire = WireRequest {
        dialect: ProviderDialect::OpenAi,
        method: reqwest::Method::POST,
        url: format!("{}/batches", base.trim_end_matches('/')),
        headers,
        body: Some(json!({
            "input_file_id": input_file_id,
            "endpoint": "/v1/responses",
            "completion_window": "24h",
        })),
        auth,
        fallback: None,
    };
    let resp = dispatch(client, wire, keys, notices).await?;
    let val: Value = resp.json().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_json")
    })?;
    val.get("id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_no_id")
        })
}

async fn submit_anthropic_batch(
    client: &reqwest::Client,
    base: &str,
    keys: &KeyRing,
    auth: AuthMode,
    custom_id: &str,
    item_body: Value,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> BistreResult<String> {
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    headers.insert(
        "anthropic-version",
        HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION),
    );
    let wire = WireRequest {
        dialect: ProviderDialect::Anthropic,
        method: reqwest::Method::POST,
        url: format!("{}/messages/batches", base.trim_end_matches('/')),
        headers,
        body: Some(json!({
            "requests": [{
                "custom_id": custom_id,
                "params": item_body,
            }]
        })),
        auth,
        fallback: None,
    };
    let resp = dispatch(client, wire, keys, notices).await?;
    let val: Value = resp.json().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_json")
    })?;
    val.get("id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_no_id")
        })
}

#[expect(
    clippy::too_many_arguments,
    reason = "Gemini batch endpoint requires model id in the URL alongside transport and payload."
)]
async fn submit_gemini_batch(
    client: &reqwest::Client,
    base: &str,
    keys: &KeyRing,
    auth: AuthMode,
    model: &str,
    custom_id: &str,
    item_body: Value,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> BistreResult<String> {
    let clean_model = model.strip_prefix("models/").unwrap_or(model);
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    let wire = WireRequest {
        dialect: ProviderDialect::GoogleGemini,
        method: reqwest::Method::POST,
        url: format!(
            "{}/v1beta/models/{clean_model}:batchGenerateContent",
            base.trim_end_matches('/')
        ),
        headers,
        body: Some(json!({
            "batch": {
                "display_name": custom_id,
                "input_config": {
                    "requests": {
                        "requests": [{
                            "request": item_body,
                            "metadata": { "key": custom_id }
                        }]
                    }
                }
            }
        })),
        auth,
        fallback: None,
    };
    let resp = dispatch(client, wire, keys, notices).await?;
    let val: Value = resp.json().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_json")
    })?;
    val.get("name")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_no_name")
        })
}

async fn upload_openai_batch_jsonl(
    client: &reqwest::Client,
    base: &str,
    keys: &KeyRing,
    auth: AuthMode,
    jsonl_line: &str,
) -> BistreResult<String> {
    let key = keys.primary().ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, "missing_key")
    })?;
    let boundary = format!("bistre_batch_{}", Uuid::now_v7().simple());
    let mut body = Vec::with_capacity(jsonl_line.len() + 256);
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(b"Content-Disposition: form-data; name=\"purpose\"\r\n\r\nbatch\r\n");
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        b"Content-Disposition: form-data; name=\"file\"; filename=\"batch.jsonl\"\r\n",
    );
    body.extend_from_slice(b"Content-Type: application/jsonl\r\n\r\n");
    body.extend_from_slice(jsonl_line.as_bytes());
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());

    let mut headers = HeaderMap::new();
    let ct = HeaderValue::from_str(&format!("multipart/form-data; boundary={boundary}"))
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "batch_boundary"))?;
    headers.insert(CONTENT_TYPE, ct);
    match auth {
        AuthMode::Native | AuthMode::Bearer => {
            crate::credentials::apply_auth_header(ProviderDialect::OpenAi, key, &mut headers)?;
        }
        AuthMode::Query => {}
    }
    let url = format!("{}/files", base.trim_end_matches('/'));
    let resp = client
        .post(&url)
        .headers(headers)
        .body(body)
        .send()
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_upload")
        })?;
    if !resp.status().is_success() {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            format!("http_{}", resp.status().as_u16()),
        ));
    }
    let val: Value = resp.json().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_file_json")
    })?;
    val.get("id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_file_no_id")
        })
}

/// Polls one submitted batch job and parses its completed assistant output if ready.
pub async fn poll_batch_job(
    client: &reqwest::Client,
    provider: &ProviderProfile,
    keys: &KeyRing,
    auth: AuthMode,
    job: &BatchJobRecord,
) -> BistreResult<BatchPollOutcome> {
    let base = provider.dialect.api_root(&provider.base_url);
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    if job.dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION),
        );
    }
    let poll_url = match job.dialect {
        ProviderDialect::OpenAi => {
            format!(
                "{}/batches/{}",
                base.trim_end_matches('/'),
                job.remote_batch_id
            )
        }
        ProviderDialect::Anthropic => {
            format!(
                "{}/messages/batches/{}",
                base.trim_end_matches('/'),
                job.remote_batch_id
            )
        }
        ProviderDialect::GoogleGemini => {
            format!(
                "{}/v1beta/{}",
                base.trim_end_matches('/'),
                job.remote_batch_id.trim_start_matches('/')
            )
        }
        ProviderDialect::CustomOpenAi => {
            return Ok(BatchPollOutcome::Failed("unsupported_dialect".to_owned()));
        }
    };
    let wire = WireRequest {
        dialect: job.dialect,
        method: reqwest::Method::GET,
        url: poll_url,
        headers,
        body: None,
        auth,
        fallback: None,
    };
    let mut notices = Vec::new();
    let resp = dispatch(client, wire, keys, &mut notices).await?;
    let val: Value = resp.json().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_poll_json")
    })?;
    parse_batch_poll_response(client, base, keys, auth, job, &val).await
}

async fn parse_batch_poll_response(
    client: &reqwest::Client,
    base: &str,
    keys: &KeyRing,
    auth: AuthMode,
    job: &BatchJobRecord,
    val: &Value,
) -> BistreResult<BatchPollOutcome> {
    match job.dialect {
        ProviderDialect::OpenAi => {
            let status = val.get("status").and_then(Value::as_str).unwrap_or("");
            match status {
                "completed" => {
                    let Some(out_id) = val.get("output_file_id").and_then(Value::as_str) else {
                        return Ok(BatchPollOutcome::Failed("missing_output_file".to_owned()));
                    };
                    let raw = fetch_batch_text(
                        client,
                        ProviderDialect::OpenAi,
                        format!("{}/files/{out_id}/content", base.trim_end_matches('/')),
                        keys,
                        auth,
                    )
                    .await?;
                    Ok(extract_jsonl_response(ProviderDialect::OpenAi, &raw))
                }
                "failed" | "expired" | "cancelled" => {
                    Ok(BatchPollOutcome::Failed(status.to_owned()))
                }
                _ => Ok(BatchPollOutcome::Pending(BatchJobStatus::InProgress)),
            }
        }
        ProviderDialect::Anthropic => {
            let status = val
                .get("processing_status")
                .and_then(Value::as_str)
                .unwrap_or("");
            if status != "ended" {
                return Ok(BatchPollOutcome::Pending(BatchJobStatus::InProgress));
            }
            let Some(results_url) = val.get("results_url").and_then(Value::as_str) else {
                return Ok(BatchPollOutcome::Failed("missing_results_url".to_owned()));
            };
            let raw = fetch_batch_text(
                client,
                ProviderDialect::Anthropic,
                results_url.to_owned(),
                keys,
                auth,
            )
            .await?;
            Ok(extract_jsonl_response(ProviderDialect::Anthropic, &raw))
        }
        ProviderDialect::GoogleGemini => {
            if val.get("done").and_then(Value::as_bool) != Some(true) {
                return Ok(BatchPollOutcome::Pending(BatchJobStatus::InProgress));
            }
            if let Some(err) = val.get("error") {
                return Ok(BatchPollOutcome::Failed(
                    crate::finish::provider_reason(&err.to_string())
                        .unwrap_or_else(|| "batch_error".to_owned()),
                ));
            }
            let inner = val
                .pointer("/response/inlinedResponses/inlinedResponses/0/response")
                .or_else(|| val.pointer("/response/inlinedResponses/0/response"))
                .unwrap_or(val);
            Ok(extract_single_body(ProviderDialect::GoogleGemini, inner))
        }
        ProviderDialect::CustomOpenAi => Ok(BatchPollOutcome::Failed("unsupported".to_owned())),
    }
}

async fn fetch_batch_text(
    client: &reqwest::Client,
    dialect: ProviderDialect,
    url: String,
    keys: &KeyRing,
    auth: AuthMode,
) -> BistreResult<String> {
    let mut headers = HeaderMap::new();
    if dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION),
        );
    }
    let wire = WireRequest {
        dialect,
        method: reqwest::Method::GET,
        url,
        headers,
        body: None,
        auth,
        fallback: None,
    };
    let mut notices = Vec::new();
    let resp = dispatch(client, wire, keys, &mut notices).await?;
    resp.text().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "batch_download")
    })
}

fn extract_jsonl_response(dialect: ProviderDialect, raw: &str) -> BatchPollOutcome {
    for line in raw.lines().map(str::trim).filter(|l| !l.is_empty()) {
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let body = match dialect {
            ProviderDialect::OpenAi => val.pointer("/response/body").unwrap_or(&val),
            ProviderDialect::Anthropic => val.pointer("/result/message").unwrap_or(&val),
            _ => &val,
        };
        return extract_single_body(dialect, body);
    }
    BatchPollOutcome::Failed("empty_batch_output".to_owned())
}

fn extract_single_body(dialect: ProviderDialect, body: &Value) -> BatchPollOutcome {
    let mut usage = UsageMetrics::default();
    crate::wire_parse::merge_usage_of_frame(dialect, body, &mut usage);
    let text = crate::wire_parse::delta_of_frame(dialect, body).unwrap_or_default();
    let thinking = crate::wire_parse::thinking_delta_of_frame(dialect, body).unwrap_or_default();
    if text.is_empty() && thinking.is_empty() {
        return BatchPollOutcome::Failed("empty_batch_reply".to_owned());
    }
    BatchPollOutcome::Completed {
        text,
        thinking,
        usage,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batch_job_store_persists_and_extracts_responses() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("batch.db"))?;
        let job = BatchJobRecord {
            id: "j1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_node_id: "n1".to_owned(),
            provider_id: "p1".to_owned(),
            dialect: ProviderDialect::Anthropic,
            model_id: "m1".to_owned(),
            remote_batch_id: "msgbatch_1".to_owned(),
            custom_id: "bistre_1".to_owned(),
            status: BatchJobStatus::Submitted,
            created_at_ms: 10,
            updated_at_ms: 10,
            error_detail: None,
            committed_node_id: None,
        };
        upsert_batch_job(&storage, job.clone())?;
        assert_eq!(list_batch_jobs(&storage), vec![job]);

        let sample_jsonl = json!({
            "custom_id": "bistre_1",
            "result": {
                "type": "succeeded",
                "message": {
                    "type": "message",
                    "content": [{"type": "text", "text": "Batch answer"}],
                    "usage": {"input_tokens": 12, "output_tokens": 5}
                }
            }
        })
        .to_string();
        let parsed = extract_jsonl_response(ProviderDialect::Anthropic, &sample_jsonl);
        assert!(matches!(
            parsed,
            BatchPollOutcome::Completed { ref text, .. } if text == "Batch answer"
        ));
        Ok(())
    }
}

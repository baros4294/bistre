//! Engine entrypoints for asynchronous provider Batch API jobs (`submit_batch_prompt`,
//! `list_batch_jobs`, `poll_batch_job`).

use serde_json::json;

use crate::batch_jobs::{self, BatchJobRecord, BatchJobStatus, BatchPollOutcome};
use crate::engine_runs::utc_now_unix_ms;
use crate::events::emit;
use crate::providers::StreamRequestOptions;
use crate::{BistreError, BistreResult, BoxFuture, DiagnosticKey, EngineEvent, InProcessEngine};
use bistre_protocol::{NodeRole, ServiceTier};

impl InProcessEngine {
    /// Persists the user prompt on `thread_id` and submits a single-request async Batch API
    /// job to the thread's active provider (`OpenAI`, Anthropic, or Google Gemini).
    pub fn submit_batch_prompt(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: String,
    ) -> BoxFuture<'_, BistreResult<BatchJobRecord>> {
        Box::pin(async move {
            let trimmed = user_content.trim();
            if trimmed.is_empty() {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "empty_batch_prompt",
                ));
            }
            let settings = self.storage.load_settings()?;
            let thread = self
                .storage
                .get_thread(&thread_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let provider_id = thread
                .provider_id_override
                .as_deref()
                .filter(|s| !s.is_empty())
                .map_or_else(|| settings.active_provider_id.clone(), ToOwned::to_owned);
            let raw_provider = self
                .storage
                .get_provider(&provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let adv = crate::provider_prefs::load_provider_advanced(&self.storage, &provider_id);
            let provider = adv.speaking(&self.hydrate_provider(raw_provider));
            let model_id = thread
                .model_id_override
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .or_else(|| {
                    (!settings.active_model_id.is_empty()).then(|| settings.active_model_id.clone())
                })
                .unwrap_or_else(|| provider.default_model.clone());
            if model_id.is_empty() {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "missing_model",
                ));
            }
            let keys = self.load_key_ring(&provider.id)?;
            let user_node = self.storage.append_node(
                thread_id.clone(),
                parent_id,
                NodeRole::User,
                trimmed.to_owned(),
                None,
            )?;
            emit(
                &self.events_tx,
                EngineEvent::NodeCommitted {
                    node: user_node.clone(),
                },
            );
            let history = crate::turn_context::project_turn_history(
                &self.storage,
                &thread_id,
                &user_node.id,
                false,
            )?;
            let overrides =
                crate::provider_prefs::load_provider_overrides(&self.storage, &provider.id)?;
            let system_prompt = thread.system_prompt_override.as_deref().unwrap_or_default();
            let gen_params = bistre_protocol::GenerationParams::default();
            let options = StreamRequestOptions {
                auth_mode: adv.auth_mode,
                endpoint_path: adv.endpoint_path.as_deref(),
                extra_headers: overrides.headers,
                extra_body_fields: overrides.body_fields,
                service_tier: ServiceTier::Auto,
                ..StreamRequestOptions::default()
            };
            let now_ms = utc_now_unix_ms();
            let job = batch_jobs::submit_batch_job(
                &self.http,
                &provider,
                &keys,
                adv.auth_mode,
                &model_id,
                system_prompt,
                &history,
                gen_params,
                &options,
                &thread_id,
                &user_node.id,
                now_ms,
            )
            .await?;
            batch_jobs::upsert_batch_job(&self.storage, job.clone())?;
            Ok(job)
        })
    }

    /// Lists persisted batch jobs, optionally filtered to one thread.
    pub fn list_batch_jobs(
        &self,
        thread_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<Vec<BatchJobRecord>>> {
        Box::pin(async move {
            let mut jobs = batch_jobs::list_batch_jobs(&self.storage);
            if let Some(tid) = thread_id {
                jobs.retain(|j| j.thread_id == tid);
            }
            Ok(jobs)
        })
    }

    /// Polls one batch job against its provider and commits its completed reply onto its branch.
    pub fn poll_batch_job(&self, job_id: String) -> BoxFuture<'_, BistreResult<BatchJobRecord>> {
        Box::pin(async move {
            let mut job = batch_jobs::list_batch_jobs(&self.storage)
                .into_iter()
                .find(|j| j.id == job_id)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            if matches!(
                job.status,
                BatchJobStatus::Completed | BatchJobStatus::Failed | BatchJobStatus::Cancelled
            ) {
                return Ok(job);
            }
            let raw_provider = self
                .storage
                .get_provider(&job.provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let adv =
                crate::provider_prefs::load_provider_advanced(&self.storage, &job.provider_id);
            let provider = adv.speaking(&self.hydrate_provider(raw_provider));
            let keys = self.load_key_ring(&provider.id)?;
            let outcome =
                batch_jobs::poll_batch_job(&self.http, &provider, &keys, adv.auth_mode, &job)
                    .await?;
            job.updated_at_ms = utc_now_unix_ms();
            match outcome {
                BatchPollOutcome::Pending(status) => {
                    job.status = status;
                }
                BatchPollOutcome::Failed(reason) => {
                    job.status = BatchJobStatus::Failed;
                    job.error_detail = Some(reason);
                }
                BatchPollOutcome::Completed {
                    text,
                    thinking,
                    usage,
                } => {
                    let mut meta = serde_json::Map::new();
                    meta.insert("provider_id".to_owned(), json!(job.provider_id));
                    meta.insert("model_id".to_owned(), json!(job.model_id));
                    meta.insert("batch_job_id".to_owned(), json!(job.id));
                    if !thinking.trim().is_empty() {
                        meta.insert("thinking_text".to_owned(), json!(thinking));
                    }
                    meta.insert("input_tokens".to_owned(), json!(usage.input_tokens));
                    meta.insert("output_tokens".to_owned(), json!(usage.output_tokens));
                    if usage.reasoning_tokens > 0 {
                        meta.insert("reasoning_tokens".to_owned(), json!(usage.reasoning_tokens));
                    }
                    let node = self.storage.append_node(
                        job.thread_id.clone(),
                        Some(job.parent_node_id.clone()),
                        NodeRole::Assistant,
                        text,
                        Some(serde_json::Value::Object(meta).to_string()),
                    )?;
                    emit(
                        &self.events_tx,
                        EngineEvent::NodeCommitted { node: node.clone() },
                    );
                    job.status = BatchJobStatus::Completed;
                    job.committed_node_id = Some(node.id);
                }
            }
            batch_jobs::upsert_batch_job(&self.storage, job.clone())?;
            Ok(job)
        })
    }

    /// Lists background shell tasks (newest first), optionally scoped to one thread.
    pub fn list_background_tasks(
        &self,
        thread_id: Option<String>,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<bistre_protocol::BackgroundTaskRecord>>> {
        Box::pin(async move {
            self.bg_tasks
                .list_tasks(thread_id.as_deref(), usize::try_from(limit).unwrap_or(50))
        })
    }

    /// Terminates one running background shell task and its process tree.
    pub fn kill_background_task(&self, task_id: String) -> BoxFuture<'_, BistreResult<bool>> {
        Box::pin(async move { Ok(self.bg_tasks.kill_task(&task_id)) })
    }

    /// Reads one background task's latest metadata and captured output tail/log.
    pub fn get_background_task_output(
        &self,
        task_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<bistre_protocol::BackgroundTaskRecord>>> {
        Box::pin(async move { self.bg_tasks.read_task_output(&task_id) })
    }
}

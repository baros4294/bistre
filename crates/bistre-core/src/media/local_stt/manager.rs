//! Desktop local STT model manager facade, status queries, download tracking, and transcription.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_protocol::lock_or_recover;

use crate::http_clients::{HttpClient, ota_client};

use super::catalog::{
    LocalSttModelSpec, LocalSttRuntimeSpec, catalog_models, current_runtime_spec, default_model_id,
    is_valid_model_id, model_rel_file,
};
use super::download::{
    download_model_with_retry, installed_file_size, remove_model_files_confined, validate_model_url,
};
use super::runtime::{
    download_and_install_runtime, is_managed_runtime_installed, runtime_binary_path,
};
use super::worker::{
    DEFAULT_IDLE_UNLOAD_TIMEOUT, LocalSttWorker, SttRuntime, WhisperServerRuntime,
};
use super::{
    DownloadProgress, LocalSttError, LocalSttStatus, LocalTranscriptionRequest,
    LocalTranscriptionResult, ModelInstallState, ModelStatusEntry,
};

#[derive(Debug, Clone)]
struct ModelRuntimeState {
    progress: Option<DownloadProgress>,
    last_error: Option<String>,
}

#[derive(Debug)]
struct DownloadTracker {
    selected_model_id: String,
    states: HashMap<String, ModelRuntimeState>,
    cancels: HashMap<String, Arc<AtomicBool>>,
}

/// Desktop local STT model manager and lazy-loaded offline transcription facade.
#[derive(Debug)]
pub(crate) struct LocalSttManager {
    data_dir: PathBuf,
    catalog: Vec<LocalSttModelSpec>,
    runtime_spec: Option<LocalSttRuntimeSpec>,
    http_override: Option<HttpClient>,
    tracker: Arc<Mutex<DownloadTracker>>,
    runtime_install_lock: Arc<tokio::sync::Mutex<()>>,
    worker: LocalSttWorker,
}

impl LocalSttManager {
    /// Creates a desktop local STT manager rooted at `data_dir` with default idle-unload timeout.
    pub(crate) fn new(data_dir: PathBuf) -> Self {
        Self::with_components(
            data_dir.clone(),
            catalog_models().to_vec(),
            current_runtime_spec().copied(),
            None,
            Arc::new(WhisperServerRuntime::new(data_dir)),
            DEFAULT_IDLE_UNLOAD_TIMEOUT,
        )
    }

    /// Creates a manager with custom catalog entries, runtime archive spec, HTTP client, runtime, and idle timeout.
    pub(crate) fn with_components(
        data_dir: PathBuf,
        catalog: Vec<LocalSttModelSpec>,
        runtime_spec: Option<LocalSttRuntimeSpec>,
        http_override: Option<HttpClient>,
        runtime: Arc<dyn SttRuntime>,
        idle_timeout: Duration,
    ) -> Self {
        let initial_selected = catalog
            .first()
            .map_or_else(|| default_model_id().to_owned(), |s| s.id.to_owned());
        Self {
            data_dir,
            catalog,
            runtime_spec,
            http_override,
            tracker: Arc::new(Mutex::new(DownloadTracker {
                selected_model_id: initial_selected,
                states: HashMap::new(),
                cancels: HashMap::new(),
            })),
            runtime_install_lock: Arc::new(tokio::sync::Mutex::new(())),
            worker: LocalSttWorker::new(runtime, idle_timeout),
        }
    }

    /// Selects the active local STT model ID used when transcription requests omit `model_id`.
    pub(crate) fn select_model(&self, model_id: &str) -> Result<(), LocalSttError> {
        let spec = self.resolve_spec(model_id)?;
        let mut guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        spec.id.clone_into(&mut guard.selected_model_id);
        Ok(())
    }

    /// Returns the selected model ID if installed on disk, or the first installed curated model.
    pub(crate) fn installed_selected_or_any_model_id(&self) -> Option<String> {
        let selected = lock_or_recover(&self.tracker, "local_stt_tracker")
            .selected_model_id
            .clone();
        if let Ok(spec) = self.resolve_spec(&selected)
            && self.installed_model_path(spec).is_ok()
        {
            return Some(spec.id.to_owned());
        }
        self.catalog
            .iter()
            .find(|spec| self.installed_model_path(spec).is_ok())
            .map(|spec| spec.id.to_owned())
    }

    /// Returns current install state, progress, disk usage, and active worker model ID.
    pub(crate) fn status(&self) -> LocalSttStatus {
        let guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        let selected_model_id = guard.selected_model_id.clone();
        let mut total_disk_bytes = 0_u64;
        let mut models = Vec::with_capacity(self.catalog.len());

        for spec in &self.catalog {
            let installed_bytes = installed_file_size(&self.data_dir, spec);
            total_disk_bytes = total_disk_bytes.saturating_add(installed_bytes);
            let (state, progress, last_error) = if let Some(rt) = guard.states.get(spec.id) {
                let st = rt.progress.as_ref().map_or_else(
                    || {
                        if rt.last_error.is_some() {
                            ModelInstallState::Error
                        } else if installed_bytes > 0 {
                            ModelInstallState::Installed
                        } else {
                            ModelInstallState::NotInstalled
                        }
                    },
                    |p| p.state,
                );
                (st, rt.progress.clone(), rt.last_error.clone())
            } else {
                let st = if installed_bytes > 0 {
                    ModelInstallState::Installed
                } else {
                    ModelInstallState::NotInstalled
                };
                (st, None, None)
            };
            models.push(ModelStatusEntry {
                id: spec.id.to_owned(),
                tier: spec.tier,
                display_label: spec.display_label.to_owned(),
                size_bytes: spec.size_bytes,
                state,
                installed_bytes,
                progress,
                last_error,
            });
        }

        LocalSttStatus {
            selected_model_id,
            active_loaded_model_id: self.worker.active_model_id(),
            runtime_installed: is_managed_runtime_installed(&self.data_dir),
            total_disk_bytes,
            models,
        }
    }

    /// Ensures the `whisper-server` runtime binary and companion shared libraries are installed
    /// under `<data_dir>/models/stt/bin/`, downloading and verifying the official archive if absent.
    #[cfg(test)]
    pub(crate) async fn ensure_runtime_installed(&self) -> Result<PathBuf, LocalSttError> {
        let cancel_flag = AtomicBool::new(false);
        self.ensure_runtime_installed_cancellable(&cancel_flag)
            .await
    }

    async fn ensure_runtime_installed_cancellable(
        &self,
        cancel_flag: &AtomicBool,
    ) -> Result<PathBuf, LocalSttError> {
        if is_managed_runtime_installed(&self.data_dir) {
            return Ok(runtime_binary_path(&self.data_dir));
        }
        let _guard = self.runtime_install_lock.lock().await;
        if is_managed_runtime_installed(&self.data_dir) {
            return Ok(runtime_binary_path(&self.data_dir));
        }
        let Some(spec) = self.runtime_spec else {
            return Err(LocalSttError::UnsupportedPlatform);
        };
        let http = self.http_client()?;
        download_and_install_runtime(&self.data_dir, &http, &spec, cancel_flag).await
    }

    /// Cancels an active download for `model_id`, returning `true` if a download was active.
    pub(crate) fn cancel_download(&self, model_id: &str) -> bool {
        let guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        if let Some(flag) = guard.cancels.get(model_id) {
            flag.store(true, Ordering::SeqCst);
            true
        } else {
            false
        }
    }

    /// Starts an asynchronous background download for `model_id` after validating the model ID
    /// and acquiring its download slot synchronously, returning the immediate `Downloading` status.
    pub(crate) fn spawn_download_model(
        self: &Arc<Self>,
        model_id: &str,
    ) -> Result<LocalSttStatus, LocalSttError> {
        let spec = *self.resolve_spec(model_id)?;
        validate_model_url(spec.download_url)?;
        let cancel_flag = self.begin_download_slot(spec.id)?;
        let http = match self.http_client() {
            Ok(client) => client,
            Err(err) => {
                self.finish_download_slot(spec.id, &Err(err.clone()));
                return Err(err);
            }
        };
        let manager = Arc::clone(self);
        crate::task_spawn::spawn_erased(async move {
            let result = match manager
                .ensure_runtime_installed_cancellable(&cancel_flag)
                .await
            {
                Ok(_) => {
                    let mut forward = |progress: DownloadProgress| {
                        manager.record_progress(&progress);
                    };
                    download_model_with_retry(
                        &manager.data_dir,
                        &http,
                        &spec,
                        &cancel_flag,
                        &mut forward,
                    )
                    .await
                }
                Err(err) => Err(err),
            };
            manager.finish_download_slot(spec.id, &result);
        });
        Ok(self.status())
    }

    /// Downloads `model_id` atomically to `<data_dir>/models/stt/<model_id>/<filename>`,
    /// verifying byte length and SHA-256 before atomic rename.
    #[cfg(test)]
    pub(crate) async fn download_model<F>(
        &self,
        model_id: &str,
        mut on_progress: F,
    ) -> Result<PathBuf, LocalSttError>
    where
        F: FnMut(DownloadProgress),
    {
        let spec = *self.resolve_spec(model_id)?;
        validate_model_url(spec.download_url)?;
        let cancel_flag = self.begin_download_slot(spec.id)?;
        let http = self.http_client()?;

        let result = match self
            .ensure_runtime_installed_cancellable(&cancel_flag)
            .await
        {
            Ok(_) => {
                let mut forward = |progress: DownloadProgress| {
                    self.record_progress(&progress);
                    on_progress(progress);
                };
                download_model_with_retry(&self.data_dir, &http, &spec, &cancel_flag, &mut forward)
                    .await
            }
            Err(err) => Err(err),
        };

        self.finish_download_slot(spec.id, &result);
        result
    }

    /// Removes an installed model (and any stale `.part` file) under `<data_dir>/models/stt/`.
    /// Unloads the worker first if `model_id` is currently loaded.
    pub(crate) async fn remove_model(&self, model_id: &str) -> Result<bool, LocalSttError> {
        let spec = *self.resolve_spec(model_id)?;
        if self.cancel_download(spec.id) {
            tracing::debug!(
                model_id = spec.id,
                "cancelled in-flight download before remove"
            );
        }
        if self.worker.active_model_id().as_deref() == Some(spec.id) {
            self.worker.unload().await;
        }
        let data_dir = self.data_dir.clone();
        let removed = crate::task_spawn::spawn_blocking_erased(move || {
            remove_model_files_confined(&data_dir, &spec)
        })
        .await
        .map_err(|_| LocalSttError::Io("remove_task_aborted".to_owned()))??;

        let mut guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        guard.states.remove(spec.id);
        Ok(removed)
    }

    /// Transcribes a 16 kHz mono PCM16 or WAV segment using the requested or selected model.
    pub(crate) async fn transcribe(
        &self,
        request: LocalTranscriptionRequest,
    ) -> Result<LocalTranscriptionResult, LocalSttError> {
        let model_id = match request.model_id {
            Some(ref id) if !id.trim().is_empty() => id.trim().to_owned(),
            _ => lock_or_recover(&self.tracker, "local_stt_tracker")
                .selected_model_id
                .clone(),
        };
        let spec = *self.resolve_spec(&model_id)?;
        let model_path = self.installed_model_path(&spec)?;
        let text = self
            .worker
            .transcribe(
                spec.id,
                &model_path,
                &request.audio,
                request.language.as_deref(),
            )
            .await?;
        Ok(LocalTranscriptionResult {
            text,
            model_id: spec.id.to_owned(),
        })
    }

    /// Immediately terminates any loaded local STT worker and reclaims OS memory.
    pub(crate) async fn unload(&self) {
        self.worker.unload().await;
    }

    fn resolve_spec(&self, model_id: &str) -> Result<&LocalSttModelSpec, LocalSttError> {
        if !is_valid_model_id(model_id) {
            return Err(LocalSttError::UnknownModel(model_id.to_owned()));
        }
        self.catalog
            .iter()
            .find(|s| s.id == model_id)
            .ok_or_else(|| LocalSttError::UnknownModel(model_id.to_owned()))
    }

    fn installed_model_path(&self, spec: &LocalSttModelSpec) -> Result<PathBuf, LocalSttError> {
        let full = self.data_dir.join(model_rel_file(spec));
        match bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&full) {
            Ok(true) => return Err(LocalSttError::Io("model_symlink_rejected".to_owned())),
            Ok(false) => {}
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                return Err(LocalSttError::ModelNotInstalled(spec.id.to_owned()));
            }
            Err(err) => return Err(LocalSttError::Io(err.to_string())),
        }
        let meta = std::fs::symlink_metadata(&full)
            .map_err(|_| LocalSttError::ModelNotInstalled(spec.id.to_owned()))?;
        if !meta.is_file() || meta.len() == 0 {
            return Err(LocalSttError::ModelNotInstalled(spec.id.to_owned()));
        }
        Ok(full)
    }

    fn http_client(&self) -> Result<HttpClient, LocalSttError> {
        if let Some(ref client) = self.http_override {
            return Ok(client.clone());
        }
        ota_client().map_err(|_| LocalSttError::DownloadFailed("http_client_init".to_owned()))
    }

    fn begin_download_slot(&self, model_id: &str) -> Result<Arc<AtomicBool>, LocalSttError> {
        let mut guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        if guard.cancels.contains_key(model_id) {
            return Err(LocalSttError::DownloadAlreadyInProgress(
                model_id.to_owned(),
            ));
        }
        let flag = Arc::new(AtomicBool::new(false));
        guard.cancels.insert(model_id.to_owned(), Arc::clone(&flag));
        guard.states.insert(
            model_id.to_owned(),
            ModelRuntimeState {
                progress: Some(DownloadProgress {
                    model_id: model_id.to_owned(),
                    downloaded_bytes: 0,
                    total_bytes: 0,
                    percent: 0,
                    state: ModelInstallState::Downloading,
                }),
                last_error: None,
            },
        );
        Ok(flag)
    }

    fn record_progress(&self, progress: &DownloadProgress) {
        let mut guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        guard.states.insert(
            progress.model_id.clone(),
            ModelRuntimeState {
                progress: Some(progress.clone()),
                last_error: None,
            },
        );
    }

    fn finish_download_slot(&self, model_id: &str, result: &Result<PathBuf, LocalSttError>) {
        let mut guard = lock_or_recover(&self.tracker, "local_stt_tracker");
        guard.cancels.remove(model_id);
        match result {
            Ok(_) | Err(LocalSttError::DownloadCancelled(_)) => {
                guard.states.remove(model_id);
            }
            Err(err) => {
                guard.states.insert(
                    model_id.to_owned(),
                    ModelRuntimeState {
                        progress: None,
                        last_error: Some(err.to_string()),
                    },
                );
            }
        }
    }
}

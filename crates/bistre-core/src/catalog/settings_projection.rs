//! Canonical settings projection, mutation persistence, and `/` verb dispatch on `InProcessEngine`.

use bistre_protocol::{
    BistreResult, KV_UI_PREFS_KEY, SettingId, SettingMutation, SettingMutationResult,
    SettingsProjection, UiPrefsRecord, apply_setting_mutation_in_memory, parse_slash_setting,
    project_settings,
};

use crate::{BoxFuture, InProcessEngine};

/// Companion RPC table for [`EngineSettingsClient`] methods dispatched over daemon IPC.
macro_rules! with_settings_rpc_table {
    ($callback:ident) => {
        $callback! {
            Reply Idempotent fn get_settings_projection() -> bistre_protocol::SettingsProjection;
            Reply Mutating fn apply_setting_mutation(mutation: bistre_protocol::SettingMutation) -> bistre_protocol::SettingMutationResult;
            Reply Mutating fn apply_slash_setting(input: String) -> Option<bistre_protocol::SettingMutationResult>;
        }
    };
}
pub(crate) use with_settings_rpc_table;

macro_rules! settings_trait_and_impl {
    ($($t:tt)*) => {
        crate::engine::engine_impl::companion_engine_trait!(EngineSettingsClient; $($t)*);
    };
}
with_settings_rpc_table!(settings_trait_and_impl);

fn load_pair(
    storage: &bistre_storage::StorageHandle,
) -> BistreResult<(bistre_protocol::AppSettings, UiPrefsRecord)> {
    let settings = storage.load_settings()?;
    let raw_ui = storage.get_kv_meta(KV_UI_PREFS_KEY)?;
    let ui_prefs = UiPrefsRecord::from_legacy_json(raw_ui.as_deref());
    Ok((settings, ui_prefs))
}

fn persist_mutation(
    storage: &bistre_storage::StorageHandle,
    data_dir: &std::path::Path,
    mutation: &SettingMutation,
) -> BistreResult<SettingMutationResult> {
    if mutation.id == SettingId::ResetUserSettings {
        let (mut s, mut u) = load_pair(storage)?;
        apply_setting_mutation_in_memory(&mut s, &mut u, mutation)?;
        let reset = crate::catalog::settings_bundle::reset_user_settings(storage, data_dir)?;
        let ui_prefs = UiPrefsRecord::default();
        let ui_prefs_json = ui_prefs.to_json_string();
        storage.set_kv_meta(KV_UI_PREFS_KEY.to_owned(), ui_prefs_json.clone())?;
        let projection = project_settings(&reset, &ui_prefs);
        return Ok(SettingMutationResult {
            settings: reset,
            ui_prefs_json,
            projection,
        });
    }
    let (mut settings, mut ui_prefs) = load_pair(storage)?;
    apply_setting_mutation_in_memory(&mut settings, &mut ui_prefs, mutation)?;
    let saved = storage.save_settings(settings)?;
    let ui_prefs_json = ui_prefs.to_json_string();
    storage.set_kv_meta(KV_UI_PREFS_KEY.to_owned(), ui_prefs_json.clone())?;
    let projection = project_settings(&saved, &ui_prefs);
    Ok(SettingMutationResult {
        settings: saved,
        ui_prefs_json,
        projection,
    })
}

impl InProcessEngine {
    crate::engine::engine_impl::async_methods! {
        self.get_settings_projection() -> SettingsProjection => crate::off_worker::off_worker(&self.storage, |s| {
            let (settings, ui_prefs) = load_pair(s)?;
            Ok(project_settings(&settings, &ui_prefs))
        }).await;
        self.apply_setting_mutation(mutation: SettingMutation) -> SettingMutationResult => {
            let data_dir = self.data_dir.clone();
            let is_reset = mutation.id == SettingId::ResetUserSettings;
            let res = crate::off_worker::off_worker(&self.storage, move |s| persist_mutation(s, &data_dir, &mutation)).await?;
            if is_reset {
                self.revoke_approvals();
            }
            Ok(res)
        };
        self.apply_slash_setting(input: String) -> Option<SettingMutationResult> => match parse_slash_setting(&input) {
            None => Ok(None),
            Some(Err(err)) => Err(err),
            Some(Ok(mutation)) => self.apply_setting_mutation(mutation).await.map(Some),
        };
    }
}

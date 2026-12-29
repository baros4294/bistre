//! Pure, storage-independent schema-driven settings projection, mutation, and slash-verb parser.

pub mod binary;
mod binary_records;
mod custom_theme;
pub mod mutation;
mod mutation_extra;
pub mod project;
mod project_extra;
mod project_general;
mod project_safety;
pub mod schema;
mod schema_de;
mod schema_keys;
#[cfg(test)]
mod schema_tests;

pub use binary::{
    decode_setting_mutation_result, decode_settings_projection, encode_setting_mutation_result,
    encode_settings_projection,
};
pub use custom_theme::CustomThemeOverrides;
pub use mutation::{apply_setting_mutation_in_memory, parse_slash_setting, parse_usd_micros};
pub use project::project_settings;
pub use schema::{
    ACCENT_PRESET_CHOICES, ChoicePresentation, ControlChoice, ControlSpec, KV_UI_PREFS_KEY,
    SETTINGS_PROJECTION_SCHEMA_VERSION, SettingId, SettingMutation, SettingMutationResult,
    SettingPlatform, SettingRow, SettingSection, SettingTabId, SettingValue, SettingsProjection,
    UiPrefsRecord, normalize_theme_id,
};

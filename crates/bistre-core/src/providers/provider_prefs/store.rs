//! Effectful SQLite `kv_meta` loaders and writers for provider preferences and overrides.

use bistre_protocol::{BistreResult, DefaultModelsPrefs, MoneyMicros};
use bistre_storage::StorageHandle;

use super::parse::{
    WireProviderOverrides, WireProviderOverridesRef, overrides_unreadable,
    parse_provider_advanced_json, parse_provider_overrides_json, parse_thread_spend_limit,
};
use super::{ProviderAdvancedPrefs, ProviderRequestOverrides};

/// Loads `provider.adv:<provider_id>` from SQLite `kv_meta`, falling back to safe defaults.
pub(crate) fn load_provider_advanced(
    storage: &StorageHandle,
    provider_id: &str,
) -> ProviderAdvancedPrefs {
    let key = format!("provider.adv:{provider_id}");
    let Ok(Some(raw)) = storage.get_kv_meta(&key) else {
        return ProviderAdvancedPrefs::default();
    };
    parse_provider_advanced_json(&raw)
}

/// Loads the validated custom headers and extra JSON body fields of `provider.overrides:<id>`.
///
/// Fails closed: an unreadable entry or any invalid header or body is an error that
/// stops the request, never a silently dropped header.
pub(crate) fn load_provider_overrides(
    storage: &StorageHandle,
    provider_id: &str,
) -> BistreResult<ProviderRequestOverrides> {
    let key = format!("provider.overrides:{provider_id}");
    let Some(raw) = storage.get_kv_meta(&key)?.filter(|s| !s.trim().is_empty()) else {
        return Ok(ProviderRequestOverrides::default());
    };
    parse_provider_overrides_json(&raw)
}

/// Validates and stores custom headers and body fields for `provider_id`, bound to the
/// provider's current origin. An invalid header or body is refused before anything is saved.
pub(crate) fn save_provider_overrides(
    storage: &StorageHandle,
    provider_id: &str,
    base_url: &str,
    headers_json: &str,
    body_json: &str,
) -> BistreResult<()> {
    crate::custom_headers::parse_custom_headers(headers_json)?;
    crate::custom_headers::parse_custom_body(body_json)?;
    let stored = WireProviderOverridesRef {
        headers_json: headers_json.trim(),
        body_json: body_json.trim(),
        origin: crate::custom_headers::origin_of(base_url),
    };
    let encoded = serde_json::to_string(&stored).map_err(|_| overrides_unreadable())?;
    storage.set_kv_meta(format!("provider.overrides:{provider_id}"), encoded)
}

/// Clears saved custom headers (body fields stay) when a provider's origin changes, so
/// headers meant for one server are never sent to another.
pub(crate) fn drop_headers_if_origin_changed(
    storage: &StorageHandle,
    provider_id: &str,
    new_base_url: &str,
) -> BistreResult<bool> {
    let key = format!("provider.overrides:{provider_id}");
    let Some(raw) = storage.get_kv_meta(&key)? else {
        return Ok(false);
    };
    let Ok(mut stored) = serde_json::from_str::<WireProviderOverrides>(&raw) else {
        return Ok(false);
    };
    let has_headers = !stored.headers_json.trim().is_empty();
    let new_origin = crate::custom_headers::origin_of(new_base_url);
    if !has_headers
        || stored
            .origin
            .as_deref()
            .is_some_and(|o| new_origin.as_deref() == Some(o))
    {
        return Ok(false);
    }
    stored.headers_json.clear();
    stored.origin = new_origin;
    let encoded = serde_json::to_string(&stored).map_err(|_| overrides_unreadable())?;
    storage.set_kv_meta(key, encoded)?;
    Ok(true)
}

/// Loads `settings.default_models` from SQLite `kv_meta`.
pub(crate) fn load_default_models(storage: &StorageHandle) -> DefaultModelsPrefs {
    let Ok(raw) = storage.get_kv_meta("settings.default_models") else {
        return DefaultModelsPrefs::default();
    };
    DefaultModelsPrefs::from_json(raw.as_deref())
}

/// Loads the optional per-chat spend cap (`kv_meta["thread_spend_limit:<thread_id>"]`).
///
/// Fails closed: a storage error or a value that is not a whole, non-negative number of
/// micro-USD is an error that denies the paid request, never "no cap". An empty value means no
/// cap; `0` is a cap of zero.
pub(crate) fn load_thread_spend_limit(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<Option<MoneyMicros>> {
    let key = format!("thread_spend_limit:{thread_id}");
    let raw = storage
        .get_kv_meta(&key)
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))?;
    parse_thread_spend_limit(raw.as_deref())
}

/// Loads optional per-thread assistant reply prefill (`kv_meta["thread_reply_prefill:<thread_id>"]`).
pub(crate) fn load_thread_reply_prefill(
    storage: &StorageHandle,
    thread_id: &str,
) -> Option<String> {
    let key = format!("thread_reply_prefill:{thread_id}");
    match storage.get_kv_meta(&key) {
        Ok(v) => v.filter(|s| !s.trim().is_empty()),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "thread reply prefill lookup failed");
            None
        }
    }
}

//! Explicit Google Gemini `cachedContents` lifecycle management with safe fallback.
//!
//! Creates, reuses, refreshes, and invalidates prefix-pinned `cachedContent` resources for
//! Gemini `generateContent` requests. Any unsupported model, proxy rejection, or transport error
//! records a bounded negative entry and falls back cleanly to standard inline request bodies.

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use bistre_protocol::{ProviderDialect, lock_or_recover};
use serde_json::{Value, json};

use crate::credentials::KeyRing;
use crate::providers::AuthMode;
use crate::replay_policy::blake3_short_hash;

fn gemini_auth_url(url: String, auth: AuthMode, api_key: &str) -> String {
    if matches!(auth, AuthMode::Query) {
        let sep = if url.contains('?') { '&' } else { '?' };
        format!("{url}{sep}key={api_key}")
    } else {
        url
    }
}

fn apply_gemini_auth(
    req: reqwest::RequestBuilder,
    auth: AuthMode,
    api_key: &str,
) -> reqwest::RequestBuilder {
    match auth {
        AuthMode::Native => req.header("x-goog-api-key", api_key),
        AuthMode::Bearer => req.bearer_auth(api_key),
        AuthMode::Query => req,
    }
}

/// Default TTL for explicit Gemini `cachedContents` resources (`15` minutes).
pub const DEFAULT_GEMINI_CACHE_TTL_SECS: u64 = 900;
/// Minimum safety margin before expiry to reuse a cached resource (`60` seconds).
const EXPIRY_MARGIN_MS: i64 = 60_000;
/// Bounded capacity for cached content entries and negative-cache model pairs.
const MAX_CACHE_ENTRIES: usize = 64;

/// Active explicit Gemini `cachedContents/<id>` handle bound to an immutable prefix hash.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GeminiCachedContent {
    pub name: String,
    pub model: String,
    pub prefix_hash: String,
    pub expire_time_ms: i64,
}

impl GeminiCachedContent {
    /// Returns `true` when this cache handle still has at least `EXPIRY_MARGIN_MS` remaining.
    #[must_use]
    pub const fn is_fresh(&self, now_ms: i64) -> bool {
        self.expire_time_ms.saturating_sub(now_ms) > EXPIRY_MARGIN_MS
    }
}

/// Thread-safe, bounded registry of explicit Gemini `cachedContent` handles and negative cache.
#[derive(Debug, Default)]
pub struct GeminiCacheRegistry {
    entries: Mutex<HashMap<(String, String, String), GeminiCachedContent>>,
    unsupported: Mutex<HashSet<(String, String)>>,
}

impl GeminiCacheRegistry {
    /// Deterministic prefix hash binding `(system_prompt, tools)` to a cached resource.
    #[must_use]
    pub fn prefix_hash(system_prompt: &str, tools: &[Value]) -> String {
        let payload = json!({
            "system": system_prompt,
            "tools": tools,
        })
        .to_string();
        blake3_short_hash(&payload)
    }

    /// Returns a fresh cached resource name for `(base_url, model, prefix_hash)` if available.
    #[must_use]
    pub fn get_fresh(
        &self,
        base_url: &str,
        model: &str,
        prefix_hash: &str,
        now_ms: i64,
    ) -> Option<GeminiCachedContent> {
        let key = (
            base_url.trim_end_matches('/').to_owned(),
            clean_model_id(model).to_owned(),
            prefix_hash.to_owned(),
        );
        let mut map = lock_or_recover(&self.entries, "gemini_cache_entries");
        if let Some(entry) = map.get(&key) {
            if entry.is_fresh(now_ms) {
                return Some(entry.clone());
            }
            map.remove(&key);
        }
        None
    }

    /// Stores a newly created or refreshed explicit cache handle (evicting oldest if full).
    pub fn put(&self, base_url: &str, handle: GeminiCachedContent) {
        let key = (
            base_url.trim_end_matches('/').to_owned(),
            clean_model_id(&handle.model).to_owned(),
            handle.prefix_hash.clone(),
        );
        let mut map = lock_or_recover(&self.entries, "gemini_cache_entries");
        if map.len() >= MAX_CACHE_ENTRIES
            && !map.contains_key(&key)
            && let Some(oldest_key) = map
                .iter()
                .min_by_key(|(_, v)| v.expire_time_ms)
                .map(|(k, _)| k.clone())
        {
            map.remove(&oldest_key);
        }
        map.insert(key, handle);
    }

    /// Invalidates a cached handle (e.g. after explicit deletion or server-side expiry).
    pub fn invalidate(&self, base_url: &str, model: &str, prefix_hash: &str) {
        let key = (
            base_url.trim_end_matches('/').to_owned(),
            clean_model_id(model).to_owned(),
            prefix_hash.to_owned(),
        );
        lock_or_recover(&self.entries, "gemini_cache_entries").remove(&key);
    }

    /// Marks `(base_url, model)` as not supporting explicit `cachedContents` so subsequent turns
    /// fall back immediately to standard request bodies.
    pub fn mark_unsupported(&self, base_url: &str, model: &str) {
        let mut set = lock_or_recover(&self.unsupported, "gemini_cache_unsupported");
        if set.len() >= MAX_CACHE_ENTRIES {
            set.clear();
        }
        set.insert((
            base_url.trim_end_matches('/').to_owned(),
            clean_model_id(model).to_owned(),
        ));
    }

    /// Returns `true` when `(base_url, model)` previously rejected explicit `cachedContents`.
    #[must_use]
    pub fn is_unsupported(&self, base_url: &str, model: &str) -> bool {
        let key = (
            base_url.trim_end_matches('/').to_owned(),
            clean_model_id(model).to_owned(),
        );
        lock_or_recover(&self.unsupported, "gemini_cache_unsupported").contains(&key)
    }
}

fn clean_model_id(model: &str) -> &str {
    model.strip_prefix("models/").unwrap_or(model)
}

/// Builds the JSON payload for `POST {base}/v1beta/cachedContents`.
#[must_use]
pub fn build_create_cached_content_body(
    model: &str,
    system_prompt: &str,
    gc_tools: &[Value],
    ttl_secs: u64,
) -> Value {
    let mut obj = serde_json::Map::new();
    obj.insert(
        "model".to_owned(),
        Value::String(format!("models/{}", clean_model_id(model))),
    );
    if !system_prompt.trim().is_empty() {
        obj.insert(
            "systemInstruction".to_owned(),
            json!({ "parts": [{ "text": system_prompt }] }),
        );
    }
    if !gc_tools.is_empty() {
        obj.insert("tools".to_owned(), Value::Array(gc_tools.to_vec()));
    }
    obj.insert("ttl".to_owned(), Value::String(format!("{ttl_secs}s")));
    Value::Object(obj)
}

/// Creates or reuses an explicit Gemini `cachedContents` resource for `(model, system_prompt, gc_tools)`.
///
/// Falls back safely to `None` whenever the endpoint/model does not support explicit caches or
/// returns an error, recording `(base_url, model)` in the negative cache.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep explicit cache lifecycle pure and testable."
)]
pub async fn ensure_cached_content(
    registry: &GeminiCacheRegistry,
    client: &reqwest::Client,
    base_url: &str,
    model: &str,
    auth: AuthMode,
    keys: &KeyRing,
    system_prompt: &str,
    gc_tools: &[Value],
    ttl_secs: u64,
    now_ms: i64,
) -> Option<GeminiCachedContent> {
    let root = ProviderDialect::GoogleGemini.api_root(base_url);
    if registry.is_unsupported(root, model) {
        return None;
    }
    let hash = GeminiCacheRegistry::prefix_hash(system_prompt, gc_tools);
    if let Some(existing) = registry.get_fresh(root, model, &hash, now_ms) {
        return Some(existing);
    }
    let api_key = keys.primary()?;
    let url = gemini_auth_url(format!("{root}/v1beta/cachedContents"), auth, api_key);
    let body = build_create_cached_content_body(model, system_prompt, gc_tools, ttl_secs);
    let req = apply_gemini_auth(client.post(&url).json(&body), auth, api_key);
    let resp = match req.send().await {
        Ok(r) => r,
        Err(err) => {
            tracing::debug!(%err, model, "gemini cachedContent create transport failed; falling back");
            return None;
        }
    };
    if !resp.status().is_success() {
        let status = resp.status().as_u16();
        tracing::debug!(
            status,
            model,
            "gemini cachedContent unsupported or rejected; falling back to inline request"
        );
        if matches!(status, 400 | 404 | 405 | 422 | 501) {
            registry.mark_unsupported(root, model);
        }
        return None;
    }
    let parsed: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::debug!(%err, model, "gemini cachedContent response decode failed");
            return None;
        }
    };
    let name = parsed
        .get("name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_owned();
    let ttl_ms = i64::try_from(ttl_secs.saturating_mul(1_000)).unwrap_or(900_000);
    let handle = GeminiCachedContent {
        name,
        model: clean_model_id(model).to_owned(),
        prefix_hash: hash,
        expire_time_ms: now_ms.saturating_add(ttl_ms),
    };
    registry.put(root, handle.clone());
    Some(handle)
}

/// Refreshes the TTL of an existing Gemini `cachedContents/<id>` resource (`PATCH`).
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep cache refresh pure and testable."
)]
pub async fn refresh_cached_content(
    registry: &GeminiCacheRegistry,
    client: &reqwest::Client,
    base_url: &str,
    auth: AuthMode,
    keys: &KeyRing,
    handle: &GeminiCachedContent,
    ttl_secs: u64,
    now_ms: i64,
) -> Option<GeminiCachedContent> {
    let root = ProviderDialect::GoogleGemini.api_root(base_url);
    let api_key = keys.primary()?;
    let url = gemini_auth_url(
        format!("{root}/v1beta/{}", handle.name.trim_start_matches('/')),
        auth,
        api_key,
    );
    let req = apply_gemini_auth(
        client
            .patch(&url)
            .json(&json!({ "ttl": format!("{ttl_secs}s") })),
        auth,
        api_key,
    );
    let resp = match req.send().await {
        Ok(r) if r.status().is_success() => r,
        _ => {
            registry.invalidate(root, &handle.model, &handle.prefix_hash);
            return None;
        }
    };
    let _status = resp.status();
    let ttl_ms = i64::try_from(ttl_secs.saturating_mul(1_000)).unwrap_or(900_000);
    let updated = GeminiCachedContent {
        expire_time_ms: now_ms.saturating_add(ttl_ms),
        ..handle.clone()
    };
    registry.put(root, updated.clone());
    Some(updated)
}

/// Inserts either `cachedContent` (when active) or inline `tools` + `systemInstruction` into a
/// Gemini `generateContent` request JSON object.
pub(crate) fn apply_gemini_gc_prefix(
    obj: &mut serde_json::Map<String, Value>,
    system_prompt: &str,
    base_tools: &[Value],
    has_tools: bool,
    options: &crate::providers::StreamRequestOptions<'_>,
) {
    let active_cache = (!options.disable_prompt_cache)
        .then_some(options.gemini_cached_content)
        .flatten()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(cache_name) = active_cache {
        obj.insert("cachedContent".to_owned(), json!(cache_name));
        return;
    }
    if has_tools {
        let gc_tools = crate::wire_history_gemini::gemini_generate_content_tools(
            base_tools,
            options.paid_tools.search,
            options.provider_tools,
        );
        if !gc_tools.is_empty() {
            obj.insert("tools".to_owned(), Value::Array(gc_tools));
        }
    }
    if !system_prompt.trim().is_empty() {
        obj.insert(
            "systemInstruction".to_owned(),
            json!({ "parts": [{ "text": system_prompt }] }),
        );
    }
}

/// Deletes an explicit Gemini `cachedContents/<id>` resource and removes it from `registry`.
pub async fn delete_cached_content(
    registry: &GeminiCacheRegistry,
    client: &reqwest::Client,
    base_url: &str,
    auth: AuthMode,
    keys: &KeyRing,
    handle: &GeminiCachedContent,
) -> bool {
    let root = ProviderDialect::GoogleGemini.api_root(base_url);
    registry.invalidate(root, &handle.model, &handle.prefix_hash);
    let Some(api_key) = keys.primary() else {
        return false;
    };
    let url = gemini_auth_url(
        format!("{root}/v1beta/{}", handle.name.trim_start_matches('/')),
        auth,
        api_key,
    );
    let req = apply_gemini_auth(client.delete(&url), auth, api_key);
    match req.send().await {
        Ok(resp) => resp.status().is_success(),
        Err(err) => {
            tracing::debug!(%err, name = %handle.name, "gemini cachedContent delete failed");
            false
        }
    }
}

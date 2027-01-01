//! Fail-closed privacy invariants, HTTPS-by-default provider URL policy, recursive
//! leaf-level `extra_body_fields` merge (`D4-02`), wire request types, and redacted share codes.

use std::sync::Arc;

use bistre_protocol::{BistreResult, ProviderDialect};
use bistre_storage::StorageHandle;
use serde_json::{Map, Value};

use crate::agent_tools::WireTool;
use crate::replay_policy::ReplayContext;
use bistre_platform::http_types::{HeaderMap, Method};

pub use crate::capability_cache::{CachedCapability, active_capabilities, endpoint_hash};
pub use crate::error_policy::{Http400Heal, apply_next_heal_with_extracted};
pub use crate::media::voice::{LiveTarget, live_ws_target};
pub use crate::raw_exchange::{
    clear as clear_raw_exchange, get as get_raw_exchange,
    is_capture_enabled as is_raw_exchange_capture_enabled, record_request_if_allowed,
    set_capture_enabled as set_raw_exchange_capture_enabled,
};
pub use crate::settings_bundle::import_settings_json;
pub use bistre_platform::diag_log::redact_secrets;
pub use bistre_platform::ssrf::{filter_cross_origin_redirect_headers, is_public_ip};

/// Maximum JSON recursion depth when merging user `extra_body_fields` into an outbound request.
const MAX_EXTRA_BODY_MERGE_DEPTH: usize = 16;

/// How the API key travels (Advanced > Authentication).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum AuthMode {
    /// The dialect's own header (`Authorization: Bearer`, `x-api-key`, `x-goog-api-key`).
    #[default]
    Native,
    /// `Authorization: Bearer <key>` whatever the dialect (most gateways).
    Bearer,
    /// A `key` query parameter, added at send time so stored URLs stay credential-free.
    Query,
}

impl AuthMode {
    /// Parses persisted `authHeaderMode` text into a closed [`AuthMode`].
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        match raw.trim() {
            "bearer_only" => Self::Bearer,
            "query_param" => Self::Query,
            _ => Self::Native,
        }
    }
}

/// Outbound request JSON body: pre-serialized UTF-8 bytes on the hot path (zero intermediate
/// `serde_json::Value` DOM), lazily promoted to `Value` only for cold-path mutations
/// (`extra_body_fields` or HTTP 400 heals).
#[derive(Debug, Clone)]
pub(crate) enum WireBody {
    JsonBytes(Vec<u8>),
    JsonValue(Value),
}

impl WireBody {
    pub(crate) fn as_json_bytes(&self) -> Result<std::borrow::Cow<'_, [u8]>, serde_json::Error> {
        match self {
            Self::JsonBytes(bytes) => Ok(std::borrow::Cow::Borrowed(bytes.as_slice())),
            Self::JsonValue(val) => serde_json::to_vec(val).map(std::borrow::Cow::Owned),
        }
    }

    pub(crate) fn into_json_bytes(self) -> Result<Vec<u8>, serde_json::Error> {
        match self {
            Self::JsonBytes(bytes) => Ok(bytes),
            Self::JsonValue(val) => serde_json::to_vec(&val),
        }
    }

    pub(crate) fn to_json_vec(&self) -> Result<Vec<u8>, serde_json::Error> {
        match self {
            Self::JsonBytes(bytes) => Ok(bytes.clone()),
            Self::JsonValue(val) => serde_json::to_vec(val),
        }
    }

    pub(crate) fn as_value_mut(&mut self) -> Option<&mut Value> {
        if let Self::JsonBytes(bytes) = self {
            let Ok(text) = std::str::from_utf8(bytes) else {
                return None;
            };
            let Ok(val) = serde_json::from_str::<Value>(text) else {
                return None;
            };
            *self = Self::JsonValue(val);
        }
        match self {
            Self::JsonValue(val) => Some(val),
            Self::JsonBytes(_) => None,
        }
    }

    pub(crate) fn to_value(&self) -> Value {
        match self {
            Self::JsonValue(val) => val.clone(),
            Self::JsonBytes(bytes) => {
                let Ok(text) = std::str::from_utf8(bytes) else {
                    return Value::Null;
                };
                match serde_json::from_str::<Value>(text) {
                    Ok(val) => val,
                    Err(_) => Value::Null,
                }
            }
        }
    }
}

/// One credential-free outbound request; auth is attached per attempt by `providers::dispatch`.
#[derive(Debug, Clone)]
pub(crate) struct WireRequest {
    pub dialect: ProviderDialect,
    pub method: Method,
    pub url: String,
    pub headers: HeaderMap,
    pub body: Option<WireBody>,
    pub auth: AuthMode,
    /// Explicit per-provider opt-in permitting non-loopback `http://` (default `false`).
    pub allow_insecure_http: bool,
}

#[cfg(test)]
impl WireRequest {
    pub(crate) fn body_value(&self) -> Value {
        self.body.as_ref().map_or(Value::Null, WireBody::to_value)
    }
}

/// Optional per-request extensions: replay policy context, active wire tools, stateful chaining
/// ID, Anthropic cache TTL, server compaction, privacy posture, and custom overrides.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent per-request wire flags forwarded from provider advanced settings."
)]
#[derive(Debug, Clone)]
pub(crate) struct StreamRequestOptions<'a> {
    pub replay_ctx: Option<&'a ReplayContext>,
    pub tools_wire: Option<&'a [WireTool]>,
    pub previous_server_id: Option<&'a str>,
    /// Where the items after the chained reply begin in `history` (only they are sent
    /// when chaining); ignored without `previous_server_id`.
    pub chain_first_new_index: usize,
    /// Whether the provider stores this request, decided once by
    /// [`crate::provider_prefs::stores_on_server`]; requests outside a chat run never do.
    pub store: bool,
    /// Fail-closed `Private requests` flag (`AppSettings.provider_stateless_default`, default `true`).
    pub private_requests: bool,
    /// Explicit per-provider opt-in allowing non-loopback `http://` (default `false`).
    pub allow_insecure_http: bool,
    /// Optional storage handle used to enqueue durable ephemeral remote-upload deletions (`v17`).
    pub storage: Option<&'a Arc<StorageHandle>>,
    pub anthropic_cache_1h: bool,
    pub anthropic_server_compaction: bool,
    /// Advanced > Endpoint path, replacing the dialect's own request path.
    pub endpoint_path: Option<&'a str>,
    pub auth_mode: AuthMode,
    pub disable_legacy_fallback: bool,
    pub reply_prefill: Option<String>,
    pub anthropic_beta_headers: Vec<String>,
    pub extra_headers: Vec<crate::custom_headers::CustomHeader>,
    pub extra_body_fields: Option<Map<String, Value>>,
    /// What the model writes besides text, from the catalog.
    pub media_out: crate::registry::ModalitySet,
    /// What the model reads, from the catalog (`None` when unknown).
    pub reads: Option<crate::registry::ModalitySet>,
    /// The voice of a spoken reply (the user's choice, else the catalog's first voice).
    pub voice: Option<&'a str>,
    /// The media settings the model offers (`media_wire::MediaPick::for_model`).
    pub(crate) media_pick: crate::media_wire::MediaPick,
    /// Sends the provider's own free tools with Bistre's (`request_body::provider_tools`).
    pub provider_tools: bool,
    /// The provider's tools billed per call (`turn_context::paid_tools`).
    pub paid_tools: crate::paid_tools::PaidTools,
    /// A chat request's `request_id`: kept in `raw_exchange` only when `!private_requests`.
    pub raw_request_id: Option<&'a str>,
    /// Transient `computer_use` PNG screenshots attached to this turn only.
    pub transient_images_b64: &'a [String],
    /// Requested provider service tier (`Auto` omits the field).
    pub service_tier: bistre_protocol::ServiceTier,
    /// Opt-in server-side `background: true` long decode (active only when `store == true`).
    pub background_long_decode: bool,
    /// Catalog-reported reasoning support for this model.
    pub model_supports_reasoning: Option<bool>,
    /// Catalog-reported maximum output tokens for this model (used to cap safe Anthropic thinking defaults).
    pub model_max_output: Option<u32>,
    /// Persistent negative capabilities cached for this `(endpoint, model)`.
    pub(crate) cached_caps: Vec<CachedCapability>,
    /// One-off utility call disabling prompt-cache writes.
    pub disable_prompt_cache: bool,
    /// Converts historical tool calls into compact plain text when tools are disabled.
    pub flatten_tool_history: bool,
    /// Optional explicit Gemini `cachedContents/<id>` resource name for `generateContent` reuse.
    pub gemini_cached_content: Option<&'a str>,
    /// Optional wire-level replay recorder capturing raw frames and terminal markers.
    #[cfg(any(test, feature = "replay-harness"))]
    pub replay_recorder: Option<Arc<std::sync::Mutex<bistre_protocol::replay::ReplayRecorder>>>,
}

impl Default for StreamRequestOptions<'_> {
    fn default() -> Self {
        Self {
            replay_ctx: None,
            tools_wire: None,
            previous_server_id: None,
            chain_first_new_index: 0,
            store: false,
            private_requests: true,
            allow_insecure_http: false,
            storage: None,
            anthropic_cache_1h: false,
            anthropic_server_compaction: false,
            endpoint_path: None,
            auth_mode: AuthMode::Native,
            disable_legacy_fallback: false,
            reply_prefill: None,
            anthropic_beta_headers: Vec::new(),
            extra_headers: Vec::new(),
            extra_body_fields: None,
            media_out: crate::registry::ModalitySet::default(),
            reads: None,
            voice: None,
            media_pick: crate::media_wire::MediaPick::default(),
            provider_tools: false,
            paid_tools: crate::paid_tools::PaidTools::default(),
            raw_request_id: None,
            transient_images_b64: &[],
            service_tier: bistre_protocol::ServiceTier::Auto,
            background_long_decode: false,
            model_supports_reasoning: None,
            model_max_output: None,
            cached_caps: Vec::new(),
            disable_prompt_cache: false,
            flatten_tool_history: false,
            gemini_cached_content: None,
            #[cfg(any(test, feature = "replay-harness"))]
            replay_recorder: None,
        }
    }
}

/// Enforces `https://` for every non-loopback provider endpoint by default.
/// Plain `http://` is permitted strictly for loopback (`127.0.0.1`, `::1`, `localhost`) or when
/// the explicit per-provider `allow_insecure_http` flag is enabled.
pub fn require_secure_provider_url(url: &str, allow_insecure_http: bool) -> BistreResult<()> {
    let parsed = bistre_protocol::url_parse::Url::parse(url.trim())
        .map_err(|_| crate::tool_spill::err_invalid("provider_url"))?;
    match parsed.scheme() {
        "https" => Ok(()),
        "http" if bistre_platform::net::is_loopback_url(parsed.as_str()) || allow_insecure_http => {
            Ok(())
        }
        "http" => Err(crate::tool_spill::err_blocked("provider_https_required")),
        _ => Err(crate::tool_spill::err_invalid("provider_url_scheme")),
    }
}

/// Loads `AppSettings.provider_stateless_default` fail-closed (`true` on storage error).
pub(crate) fn load_private_requests_fail_closed(storage: &StorageHandle) -> bool {
    crate::events::ok_or_warn(
        storage.load_settings(),
        "settings unreadable; enforcing private_requests fail-closed",
    )
    .is_none_or(|s| s.provider_stateless_default)
}

fn merge_json_object_recursive(
    target: &mut Map<String, Value>,
    extra: &Map<String, Value>,
    depth: usize,
) {
    if depth >= MAX_EXTRA_BODY_MERGE_DEPTH {
        return;
    }
    for (k, v) in extra {
        if depth == 0 && matches!(k.as_str(), "stream" | "messages" | "input" | "contents") {
            continue;
        }
        match (target.get_mut(k), v) {
            (Some(Value::Object(dst_map)), Value::Object(src_map)) => {
                merge_json_object_recursive(dst_map, src_map, depth + 1);
            }
            _ => {
                target.insert(k.clone(), v.clone());
            }
        }
    }
}

/// Recursively merges user `extra_body_fields` into `body` and then enforces fail-closed leaf-level
/// privacy invariants (`store: false`, `provider.zdr: true`, `provider.data_collection: "deny"`,
/// and stripping `prompt_cache_key`/`session_id`) so overrides can never weaken privacy (`D4-02`).
pub fn merge_extra_body_preserving_privacy(
    body: &mut Value,
    extra: &Map<String, Value>,
    dialect: ProviderDialect,
    url: &str,
    private_requests: bool,
) {
    if let Some(obj) = body.as_object_mut() {
        merge_json_object_recursive(obj, extra, 0);
    }
    enforce_privacy_invariants(body, dialect, url, private_requests);
}

/// Enforces fail-closed leaf-level privacy fields on an outbound request body (`D4-01`, `D4-02`,
/// `D4-04`). Runs after `extra_body_fields` merges and HTTP 400 heals.
pub fn enforce_privacy_invariants(
    body: &mut Value,
    dialect: ProviderDialect,
    url: &str,
    private_requests: bool,
) {
    let Some(obj) = body.as_object_mut() else {
        return;
    };
    if private_requests {
        let supports_store_field = matches!(
            dialect,
            ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi
        ) || (dialect == ProviderDialect::GoogleGemini
            && !obj.contains_key("contents"));
        if supports_store_field {
            obj.insert("store".to_owned(), Value::Bool(false));
            obj.remove("previous_response_id");
            obj.remove("previous_interaction_id");
            obj.remove("background");
        }
        obj.remove("prompt_cache_key");
        obj.remove("session_id");
    }
    if dialect == ProviderDialect::CustomOpenAi && is_canonical_openrouter_url(url) {
        apply_openrouter_privacy_fields(obj, private_requests);
    }
}

/// Applies user `extra_body_fields` recursively and unconditionally enforces leaf-level privacy
/// invariants on the finalized wire JSON body.
pub(crate) fn finalize_wire_body(
    body: &mut Value,
    dialect: ProviderDialect,
    url: &str,
    options: &StreamRequestOptions<'_>,
) {
    if let Some(extra) = &options.extra_body_fields {
        merge_extra_body_preserving_privacy(body, extra, dialect, url, options.private_requests);
    }
    enforce_privacy_invariants(body, dialect, url, options.private_requests);
}

pub(crate) fn is_canonical_openrouter_url(raw: &str) -> bool {
    bistre_protocol::url_parse::Url::parse(raw.trim())
        .is_ok_and(|parsed| bistre_protocol::dialect::is_openrouter_base(parsed.as_str()))
}

fn apply_openrouter_privacy_fields(obj: &mut Map<String, Value>, private_requests: bool) {
    if !obj.get("provider").is_some_and(Value::is_object) {
        obj.insert("provider".to_owned(), Value::Object(Map::new()));
    }
    if let Some(provider) = obj.get_mut("provider").and_then(Value::as_object_mut) {
        provider.insert("data_collection".to_owned(), Value::from("deny"));
        if private_requests {
            provider.insert("zdr".to_owned(), Value::Bool(true));
        }
    }
}

/// Applies `OpenRouter` `provider.data_collection: "deny"` (and `provider.zdr: true` when
/// `private_requests` is enabled) to non-chat media/TTS request bodies (`D4-04`).
pub fn apply_openrouter_media_privacy(body: &mut Value, base_url: &str, private_requests: bool) {
    if is_canonical_openrouter_url(base_url)
        && let Some(obj) = body.as_object_mut()
    {
        apply_openrouter_privacy_fields(obj, private_requests);
    }
}

/// Privacy flags governing media fallback requests and disk caches.
#[derive(Debug, Clone, Copy)]
pub(crate) struct FallbackPolicy {
    pub private_requests: bool,
}

impl FallbackPolicy {
    pub(crate) fn load(storage: &StorageHandle, _fallback_provider_id: Option<&str>) -> Self {
        Self {
            private_requests: load_private_requests_fail_closed(storage),
        }
    }
}

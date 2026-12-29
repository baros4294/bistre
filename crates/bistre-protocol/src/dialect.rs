//! The provider wire dialects and the facts every caller shares about them (Spec 02).

use std::net::IpAddr;

use serde::{Deserialize, Serialize};

/// Strictly Big 3 + Custom OpenAI-Compatible wire dialects (Spec 02).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderDialect {
    #[serde(alias = "openai")]
    OpenAi,
    #[serde(alias = "gemini")]
    GoogleGemini,
    Anthropic,
    #[serde(alias = "custom_openai")]
    CustomOpenAi,
    #[serde(other)]
    Unknown,
}

/// Anthropic `anthropic-version` request header value (the Messages API version).
pub const ANTHROPIC_API_VERSION: &str = "2026-10-21";
/// Anthropic beta flag for the Files API (`anthropic-beta`).
pub const ANTHROPIC_BETA_FILES: &str = "files-api-2025-04-14";
/// Anthropic beta flag for server-side context management (`anthropic-beta`).
pub const ANTHROPIC_BETA_CONTEXT_MANAGEMENT: &str = "context-management-2025-06-27";
/// Google Gemini Interactions API revision header (`Api-Revision`).
pub const GEMINI_API_REVISION: &str = "2026-05-20";

/// The built-in chat-title prompt; a non-empty Default models title prompt replaces it.
pub const DEFAULT_TITLE_PROMPT: &str = "Write a 3 to 6 word title for this conversation. Reply with the title alone, with no quotes and no closing punctuation.";

/// The exact URLs a provider is called at: shown in settings and in a failed connection
/// test, so the user sees what was tried.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedEndpoint {
    pub chat_url: String,
    pub models_url: String,
}

/// Resolves a normalized provider base URL (falling back to the dialect's canonical default).
pub fn resolve_base_url(dialect: ProviderDialect, raw: &str) -> String {
    let trimmed = raw.trim().trim_end_matches('/');
    if !trimmed.is_empty() {
        return trimmed.to_owned();
    }
    dialect.default_base_url().to_owned()
}

/// Resolves the chat and model-list URLs for `raw_base` (empty: the dialect's default).
pub fn resolve_endpoint(dialect: ProviderDialect, raw_base: &str) -> ResolvedEndpoint {
    let base = resolve_base_url(dialect, raw_base);
    let root = dialect.api_root(&base);
    ResolvedEndpoint {
        chat_url: format!("{root}{}", dialect.default_endpoint_path()),
        models_url: format!("{root}{}", dialect.models_path()),
    }
}

/// Returns `true` only for `http(s)` URLs whose parsed host is `localhost` or a loopback IP.
///
/// Never decides by string prefix: `http://localhost.evil.com` and `http://127.0.0.1.nip.io`
/// are remote hosts and stay subject to Wallet Shield and pricing.
pub fn is_loopback_url(url: &str) -> bool {
    let trimmed = url.trim();
    if trimmed.bytes().any(|b| b.is_ascii_control()) {
        return false;
    }
    let Some((scheme, after_scheme)) = trimmed.split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let authority = after_scheme
        .split(['/', '\\', '?', '#'])
        .next()
        .unwrap_or_default();
    if authority.is_empty() {
        return false;
    }
    let host_port = authority.rsplit('@').next().unwrap_or_default();
    let host = if let Some(rest) = host_port.strip_prefix('[') {
        let Some((ipv6, tail)) = rest.split_once(']') else {
            return false;
        };
        if !tail.is_empty() && !tail.starts_with(':') {
            return false;
        }
        ipv6
    } else if let Some((h, port)) = host_port.split_once(':') {
        if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        h
    } else {
        host_port
    };
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

/// `OpenRouter`'s `OpenAI`-compatible API root, the base URL of its starter provider.
pub const OPENROUTER_BASE_URL: &str = "https://openrouter.ai/api/v1";
/// `OpenRouter`'s host; its regional hosts are subdomains (`eu.openrouter.ai`).
const OPENROUTER_HOST: &str = "openrouter.ai";
/// `OpenRouter`'s model list filtered by the account's privacy and provider settings; needs a key.
pub const OPENROUTER_KEYED_MODELS_PATH: &str = "/models/user";

/// Whether `base_url` is `OpenRouter` (HTTPS on its host or a subdomain), the only target that
/// gets `OpenRouter`-only request fields.
pub fn is_openrouter_base(base_url: &str) -> bool {
    let trimmed = base_url.trim();
    if trimmed.bytes().any(|b| b.is_ascii_control()) {
        return false;
    }
    let Some((scheme, after_scheme)) = trimmed.split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let authority = after_scheme
        .split(['/', '\\', '?', '#'])
        .next()
        .unwrap_or_default();
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let host = if let Some((h, port)) = authority.split_once(':') {
        if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        h
    } else {
        authority
    };
    let normalized = host.trim_end_matches('.').to_ascii_lowercase();
    normalized == OPENROUTER_HOST
        || normalized
            .strip_suffix(OPENROUTER_HOST)
            .is_some_and(|sub| sub.len() > 1 && sub.ends_with('.') && !sub.starts_with('.'))
}

impl ProviderDialect {
    /// Every dialect, in the order the app lists them.
    pub const ALL: [Self; 4] = [
        Self::OpenAi,
        Self::GoogleGemini,
        Self::Anthropic,
        Self::CustomOpenAi,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::OpenAi => "openai",
            Self::GoogleGemini => "google_gemini",
            Self::Anthropic => "anthropic",
            Self::CustomOpenAi => "custom_openai",
            Self::Unknown => "unknown",
        }
    }

    /// Strict parse returning `None` for unrecognized provider dialects.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "openai" => Some(Self::OpenAi),
            "google_gemini" | "gemini" => Some(Self::GoogleGemini),
            "anthropic" => Some(Self::Anthropic),
            "custom_openai" => Some(Self::CustomOpenAi),
            _ => None,
        }
    }

    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::CustomOpenAi)
    }

    /// Official default API root URL for built-in dialects.
    pub const fn default_base_url(self) -> &'static str {
        match self {
            Self::OpenAi => "https://api.openai.com/v1",
            Self::GoogleGemini => "https://generativelanguage.googleapis.com",
            Self::Anthropic => "https://api.anthropic.com/v1",
            Self::CustomOpenAi => "http://127.0.0.1:11434/v1",
            Self::Unknown => "",
        }
    }

    /// The main chat endpoint, relative to [`Self::api_root`] (one source for every caller).
    pub const fn default_endpoint_path(self) -> &'static str {
        match self {
            Self::OpenAi => "/responses",
            Self::GoogleGemini => "/v1beta/interactions",
            Self::Anthropic => "/messages",
            Self::CustomOpenAi => "/chat/completions",
            Self::Unknown => "",
        }
    }

    /// The model list endpoint, relative to [`Self::api_root`].
    pub const fn models_path(self) -> &'static str {
        match self {
            Self::GoogleGemini => "/v1beta/models",
            Self::OpenAi | Self::Anthropic | Self::CustomOpenAi => "/models",
            Self::Unknown => "",
        }
    }

    /// The base URL that endpoint paths are appended to: trimmed, without a trailing `/`.
    /// Gemini paths carry their own API version, so a base that already ends in `/v1beta` or
    /// `/v1` (as the old preset did) is reduced to the host root (S4: never `/v1beta/v1beta`).
    pub fn api_root(self, base: &str) -> &str {
        let trimmed = base.trim().trim_end_matches('/');
        if self != Self::GoogleGemini {
            return trimmed;
        }
        trimmed
            .strip_suffix("/v1beta")
            .or_else(|| trimmed.strip_suffix("/v1"))
            .unwrap_or(trimmed)
            .trim_end_matches('/')
    }

    /// Default opaque local icon identifier (zero external references).
    pub const fn default_icon_slug(self) -> &'static str {
        match self {
            Self::OpenAi => "openai",
            Self::GoogleGemini => "gemini",
            Self::Anthropic => "anthropic",
            Self::CustomOpenAi | Self::Unknown => "server",
        }
    }

    /// Big 3 cloud providers always require an API key; custom endpoints may run locally without one.
    pub const fn requires_api_key(self) -> bool {
        !matches!(self, Self::CustomOpenAi)
    }
}

impl TryFrom<&str> for ProviderDialect {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_provider_dialect",
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{ProviderDialect, is_loopback_url, is_openrouter_base, resolve_endpoint};

    #[test]
    fn only_https_on_the_openrouter_host_or_a_subdomain_is_openrouter() {
        for yes in [
            "https://openrouter.ai/api/v1",
            "https://OpenRouter.ai/api/v1/",
            "https://eu.openrouter.ai/api/v1",
            "https://openrouter.ai:443/api/v1",
        ] {
            assert!(is_openrouter_base(yes), "{yes}");
        }
        for no in [
            "http://openrouter.ai/api/v1",
            "https://notopenrouter.ai/api/v1",
            "https://openrouter.ai.evil.example/api/v1",
            "https://evil.example/openrouter.ai",
            "https://openrouter.ai@evil.example/v1",
            "https://user@openrouter.ai/api/v1",
            r"https://remote.invalid\@openrouter.ai/api/v1",
            r"https://remote.invalid\@eu.openrouter.ai/api/v1",
            r"https://remote-marker.invalid\@openrouter.ai/api/v1",
            "https://.openrouter.ai/api/v1",
            "https://openrouter.ai:abc/api/v1",
            "http://127.0.0.1:11434/v1",
            "",
        ] {
            assert!(!is_openrouter_base(no), "{no}");
        }
    }

    #[test]
    fn loopback_host_parser_matches_strict_rfc_hosts() {
        for ok in [
            "http://localhost:11434/v1",
            "http://LOCALHOST",
            "https://127.0.0.1:8080",
            "http://127.9.9.9",
            "http://[::1]:8080/v1",
            "http://user:pw@localhost:1234",
        ] {
            assert!(is_loopback_url(ok), "{ok}");
        }
        for bad in [
            "http://localhost.evil.com/v1",
            "http://127.0.0.1.nip.io",
            "https://localhost@evil.com",
            "http://evil.com/?localhost",
            r"http://169.254.169.254\@127.0.0.1/marker",
            r"http://remote.invalid\@localhost/v1",
            r"http://remote.invalid\@[::1]/v1",
            "http://169.254.169.254/\n@127.0.0.1/marker",
            "ftp://127.0.0.1",
            "file:///localhost",
            "localhost:8080",
            "http://[::1]evil/v1",
            "http://localhost:abc/v1",
            "",
        ] {
            assert!(!is_loopback_url(bad), "{bad}");
        }
        let ep = resolve_endpoint(ProviderDialect::OpenAi, "");
        assert_eq!(ep.chat_url, "https://api.openai.com/v1/responses");
        assert_eq!(ep.models_url, "https://api.openai.com/v1/models");
    }
}

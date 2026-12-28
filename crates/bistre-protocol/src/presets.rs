//! Static catalog of curated provider presets and endpoint credential policy (Spec 02).

use crate::dialect::{OPENROUTER_BASE_URL, ProviderDialect, is_openrouter_base};

/// Curated provider preset exposed across FFI so Flutter holds zero duplicate URL constants.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProviderPresetDescriptor {
    pub name: &'static str,
    pub dialect: ProviderDialect,
    pub default_base_url: &'static str,
    pub requires_api_key: bool,
    pub icon_slug: &'static str,
}

/// Canonical curated provider presets (`OpenAI`, Google Gemini, Anthropic, `OpenRouter`, and Custom).
pub const PROVIDER_PRESETS: [ProviderPresetDescriptor; 5] = [
    ProviderPresetDescriptor {
        name: "OpenAI",
        dialect: ProviderDialect::OpenAi,
        default_base_url: ProviderDialect::OpenAi.default_base_url(),
        requires_api_key: true,
        icon_slug: "openai",
    },
    ProviderPresetDescriptor {
        name: "Google Gemini",
        dialect: ProviderDialect::GoogleGemini,
        default_base_url: ProviderDialect::GoogleGemini.default_base_url(),
        requires_api_key: true,
        icon_slug: "gemini",
    },
    ProviderPresetDescriptor {
        name: "Anthropic",
        dialect: ProviderDialect::Anthropic,
        default_base_url: ProviderDialect::Anthropic.default_base_url(),
        requires_api_key: true,
        icon_slug: "claude",
    },
    ProviderPresetDescriptor {
        name: "OpenRouter",
        dialect: ProviderDialect::CustomOpenAi,
        default_base_url: OPENROUTER_BASE_URL,
        requires_api_key: true,
        icon_slug: "openrouter",
    },
    ProviderPresetDescriptor {
        name: "Custom",
        dialect: ProviderDialect::CustomOpenAi,
        default_base_url: ProviderDialect::CustomOpenAi.default_base_url(),
        requires_api_key: false,
        icon_slug: "server",
    },
];

fn https_host(url: &str) -> Option<String> {
    let trimmed = url.trim();
    let (scheme, rest) = trimmed.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("https") {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit('@').next()?;
    let host = host_port
        .split(':')
        .next()?
        .trim_end_matches('.')
        .to_ascii_lowercase();
    (!host.is_empty()).then_some(host)
}

/// Whether requests to `(dialect, base_url)` require an API key before sending.
///
/// Always `true` for the Big 3 dialects, `OpenRouter` (including regional subdomains), and any
/// keyed preset host in [`PROVIDER_PRESETS`]. Local loopback servers and generic custom endpoints
/// remain keyless.
#[must_use]
pub fn requires_api_key_for_endpoint(dialect: ProviderDialect, base_url: &str) -> bool {
    if dialect.requires_api_key() || is_openrouter_base(base_url) {
        return true;
    }
    let Some(host) = https_host(base_url) else {
        return false;
    };
    PROVIDER_PRESETS.iter().any(|preset| {
        preset.requires_api_key
            && https_host(preset.default_base_url).is_some_and(|preset_host| preset_host == host)
    })
}

#[cfg(test)]
mod tests {
    use super::{PROVIDER_PRESETS, ProviderDialect, requires_api_key_for_endpoint};
    use crate::dialect::is_loopback_url;

    #[test]
    fn curated_presets_cover_big_four_and_custom_only() {
        let names: Vec<&str> = PROVIDER_PRESETS.iter().map(|p| p.name).collect();
        assert_eq!(
            names,
            vec![
                "OpenAI",
                "Google Gemini",
                "Anthropic",
                "OpenRouter",
                "Custom"
            ]
        );
        for preset in PROVIDER_PRESETS {
            assert!(!preset.default_base_url.is_empty(), "{}", preset.name);
            assert!(!preset.icon_slug.is_empty(), "{}", preset.name);
            if is_loopback_url(preset.default_base_url) {
                assert!(!preset.requires_api_key, "{}", preset.name);
            } else {
                assert!(preset.requires_api_key, "{}", preset.name);
            }
        }
    }

    #[test]
    fn requires_api_key_for_endpoint_enforces_big_four_and_allows_keyless_custom() {
        for cloud_url in [
            "https://openrouter.ai/api/v1",
            "https://eu.openrouter.ai/api/v1",
        ] {
            assert!(
                requires_api_key_for_endpoint(ProviderDialect::CustomOpenAi, cloud_url),
                "{cloud_url}"
            );
        }
        for keyless_url in [
            "http://127.0.0.1:11434/v1",
            "http://localhost:8080/v1",
            "https://openrouter.ai.evil.example/v1",
            "https://my-private-gateway.internal/v1",
        ] {
            assert!(
                !requires_api_key_for_endpoint(ProviderDialect::CustomOpenAi, keyless_url),
                "{keyless_url}"
            );
        }
        assert!(requires_api_key_for_endpoint(
            ProviderDialect::OpenAi,
            "http://127.0.0.1:11434/v1"
        ));
    }
}

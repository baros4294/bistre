//! Ordered HTTP 400 heal definitions, declarative metadata, and targeted rule table.

use bistre_protocol::ProviderDialect;
use serde_json::Value;

use super::classify::{has_any, is_effort_value_rejection};
use super::mutate;

/// Ordered HTTP 400 heal steps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Http400Heal {
    ConvertGeminiTurnsToSteps,
    ConvertGeminiStepsToTurns,
    StripOpaqueThoughtSignatures,
    StripContextManagement,
    StripReplyPrefill,
    DowngradeAnthropicTopLevelCacheToBlock,
    StripPromptCacheControl,
    StripGeminiApiRevision,
    StripInclude,
    FallbackInputFileToExtractedText,
    StripAnthropicThinkingDisplay,
    StripAnthropicAdaptiveThinking,
    GeminiThinkingLevelToBudget,
    StripStreamOptions,
    ToggleMaxTokensField,
    StripBuiltinTools,
    StripSamplingParams,
    StripServiceTier,
    DropReasoning,
}

/// Non-degrading compatibility heals safe to try on terse/unrecognized HTTP 400/422 errors
/// without silently stripping reasoning, prompt caching, signatures, or built-in tools.
pub(crate) const SAFE_COMPAT_LADDER: [Http400Heal; 5] = [
    Http400Heal::StripContextManagement,
    Http400Heal::StripAnthropicThinkingDisplay,
    Http400Heal::GeminiThinkingLevelToBudget,
    Http400Heal::StripStreamOptions,
    Http400Heal::ToggleMaxTokensField,
];

/// Declarative per-heal metadata shared by diagnostics, UI notices, and beta-header cleanup.
pub(super) struct HealSpec {
    pub(super) code: &'static str,
    pub(super) user_visible: bool,
    pub(super) beta_prefixes: &'static [&'static str],
}

impl HealSpec {
    const fn quiet(code: &'static str, beta_prefixes: &'static [&'static str]) -> Self {
        Self {
            code,
            user_visible: false,
            beta_prefixes,
        }
    }

    const fn visible(code: &'static str, beta_prefixes: &'static [&'static str]) -> Self {
        Self {
            code,
            user_visible: true,
            beta_prefixes,
        }
    }
}

impl Http400Heal {
    pub(super) const fn spec(self) -> HealSpec {
        match self {
            Self::ConvertGeminiTurnsToSteps => HealSpec::quiet("heal_gemini_step_list", &[]),
            Self::ConvertGeminiStepsToTurns => HealSpec::quiet("heal_gemini_turn_list", &[]),
            Self::StripOpaqueThoughtSignatures => {
                HealSpec::visible("heal_strip_thought_signatures", &[])
            }
            Self::StripContextManagement => {
                HealSpec::quiet("heal_strip_context_management", &["context-management"])
            }
            Self::StripReplyPrefill => HealSpec::visible("heal_strip_reply_prefill", &[]),
            Self::DowngradeAnthropicTopLevelCacheToBlock => {
                HealSpec::quiet("heal_downgrade_anthropic_top_cache", &[])
            }
            Self::StripPromptCacheControl => {
                HealSpec::visible("heal_strip_prompt_cache_control", &[])
            }
            Self::StripGeminiApiRevision => HealSpec::quiet("heal_strip_gemini_api_revision", &[]),
            Self::StripInclude => HealSpec::visible("heal_strip_include", &[]),
            Self::FallbackInputFileToExtractedText => {
                HealSpec::visible("heal_fallback_input_file", &["files-api"])
            }
            Self::StripAnthropicThinkingDisplay => {
                HealSpec::quiet("heal_strip_thinking_display", &[])
            }
            Self::StripAnthropicAdaptiveThinking => {
                HealSpec::visible("heal_strip_adaptive_thinking", &[])
            }
            Self::GeminiThinkingLevelToBudget => {
                HealSpec::quiet("heal_thinking_level_to_budget", &[])
            }
            Self::StripStreamOptions => HealSpec::quiet("heal_strip_stream_options", &[]),
            Self::ToggleMaxTokensField => HealSpec::quiet("heal_toggle_max_tokens_field", &[]),
            Self::StripBuiltinTools => {
                HealSpec::visible("heal_strip_builtin_tools", &["web-fetch", "code-execution"])
            }
            Self::StripSamplingParams => HealSpec::visible("heal_strip_sampling_params", &[]),
            Self::StripServiceTier => HealSpec::visible("heal_strip_service_tier", &[]),
            Self::DropReasoning => HealSpec::visible("heal_drop_reasoning", &[]),
        }
    }

    /// Stable detail code reported with `DiagnosticKey::ProviderRequestHealed`.
    pub(crate) const fn code(self) -> &'static str {
        self.spec().code
    }

    /// True when changing this field affects user-visible behavior or cost (worth an amber
    /// notice in the UI); false for pure wire-format normalizations logged quietly to Turn details.
    #[must_use]
    pub(crate) const fn is_user_visible(self) -> bool {
        self.spec().user_visible
    }

    /// Applies this heal to the JSON body; returns `true` only when the body changed.
    pub(crate) fn apply(self, body: &mut Value) -> bool {
        mutate::apply_body_heal(self, body)
    }
}

struct HealRule {
    heal: Http400Heal,
    dialect: Option<ProviderDialect>,
    any_of: &'static [&'static str],
    all_of: &'static [&'static str],
    none_of: &'static [&'static str],
    block_on_effort_rejection: bool,
}

impl HealRule {
    const fn new(heal: Http400Heal) -> Self {
        Self {
            heal,
            dialect: None,
            any_of: &[],
            all_of: &[],
            none_of: &[],
            block_on_effort_rejection: false,
        }
    }

    const fn dialect(mut self, dialect: ProviderDialect) -> Self {
        self.dialect = Some(dialect);
        self
    }

    const fn any(mut self, markers: &'static [&'static str]) -> Self {
        self.any_of = markers;
        self
    }

    const fn all(mut self, markers: &'static [&'static str]) -> Self {
        self.all_of = markers;
        self
    }

    const fn none(mut self, markers: &'static [&'static str]) -> Self {
        self.none_of = markers;
        self
    }

    const fn block_effort_rejection(mut self) -> Self {
        self.block_on_effort_rejection = true;
        self
    }

    fn matches(&self, dialect: ProviderDialect, lower: &str) -> bool {
        if self.dialect.is_some_and(|d| d != dialect) {
            return false;
        }
        if !self.any_of.is_empty() && !has_any(lower, self.any_of) {
            return false;
        }
        if !self.all_of.iter().all(|needle| lower.contains(needle)) {
            return false;
        }
        if has_any(lower, self.none_of) {
            return false;
        }
        !(self.block_on_effort_rejection && is_effort_value_rejection(lower))
    }
}

const TARGETED_HEAL_RULES: &[HealRule] = &[
    HealRule::new(Http400Heal::ConvertGeminiTurnsToSteps)
        .dialect(ProviderDialect::GoogleGemini)
        .any(&["step_list", "steps-based"])
        .none(&["use turn_list"]),
    HealRule::new(Http400Heal::ConvertGeminiStepsToTurns)
        .dialect(ProviderDialect::GoogleGemini)
        .any(&["turn_list"])
        .none(&["use step_list", "steps-based"]),
    HealRule::new(Http400Heal::StripOpaqueThoughtSignatures).any(&[
        "signature",
        "encrypted_content",
        "thought_signature",
    ]),
    HealRule::new(Http400Heal::StripOpaqueThoughtSignatures)
        .all(&["thinking", "cannot be modified"]),
    HealRule::new(Http400Heal::StripContextManagement)
        .any(&["context_management", "anthropic-beta"]),
    HealRule::new(Http400Heal::StripReplyPrefill).any(&["prefill"]),
    HealRule::new(Http400Heal::DowngradeAnthropicTopLevelCacheToBlock)
        .dialect(ProviderDialect::Anthropic)
        .any(&["cache_control"]),
    HealRule::new(Http400Heal::StripPromptCacheControl).any(&[
        "cache_control",
        "prompt_cache",
        "session_id",
    ]),
    HealRule::new(Http400Heal::StripInclude)
        .any(&["include"])
        .none(&["include_usage"]),
    HealRule::new(Http400Heal::FallbackInputFileToExtractedText).any(&["input_file", "file_data"]),
    HealRule::new(Http400Heal::StripServiceTier).any(&["service_tier", "servicetier", "speed"]),
    HealRule::new(Http400Heal::StripSamplingParams).any(&["temperature", "top_p", "topp"]),
    HealRule::new(Http400Heal::StripAnthropicThinkingDisplay)
        .dialect(ProviderDialect::Anthropic)
        .all(&["display", "thinking"]),
    HealRule::new(Http400Heal::StripAnthropicAdaptiveThinking)
        .dialect(ProviderDialect::Anthropic)
        .any(&["adaptive"]),
    HealRule::new(Http400Heal::StripAnthropicAdaptiveThinking)
        .dialect(ProviderDialect::Anthropic)
        .all(&["budget_tokens", "max_tokens"]),
    HealRule::new(Http400Heal::GeminiThinkingLevelToBudget)
        .dialect(ProviderDialect::GoogleGemini)
        .all(&["thinking_level"])
        .any(&["unknown", "unrecognized", "unsupported", "not supported"]),
    HealRule::new(Http400Heal::StripBuiltinTools).any(&[
        "web_search",
        "url_context",
        "code_execution",
        "code_interpreter",
        "google_search",
    ]),
    HealRule::new(Http400Heal::DropReasoning)
        .any(&["reasoning", "thinking", "output_config", "thinking_config"])
        .block_effort_rejection(),
];

pub(super) fn matching_targeted_heals(
    dialect: ProviderDialect,
    lower: &str,
) -> impl Iterator<Item = Http400Heal> + '_ {
    TARGETED_HEAL_RULES
        .iter()
        .filter(move |rule| rule.matches(dialect, lower))
        .map(|rule| rule.heal)
}

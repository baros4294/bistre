//! Ordered HTTP 400 heal definitions, declarative metadata, and targeted rule table.

use bistre_protocol::ProviderDialect;
use serde_json::Value;

use super::classify::{has_any, is_effort_value_rejection};
use super::mutate;

/// Closed set of applied HTTP 400, header, and fallback heals mapped exhaustively to
/// [`crate::capability_cache::CachedCapability`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HealEvent {
    ConvertGeminiTurnsToSteps,
    ConvertGeminiStepsToTurns,
    StripOpaqueThoughtSignatures,
    StripContextManagement,
    StripAllAnthropicBeta,
    StripFilesApiBeta,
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
    UseMaxCompletionTokens,
    UseMaxTokens,
    StripBuiltinTools,
    StripSamplingParams,
    StripServiceTier,
    DropReasoning,
    DropReasoningOnce,
    FallbackGeminiGenerateContent,
}

impl HealEvent {
    /// Stable diagnostic detail code for logs and UI notices.
    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            Self::ConvertGeminiTurnsToSteps => "heal_gemini_step_list",
            Self::ConvertGeminiStepsToTurns => "heal_gemini_turn_list",
            Self::StripOpaqueThoughtSignatures => "heal_strip_thought_signatures",
            Self::StripContextManagement => "heal_strip_context_management",
            Self::StripAllAnthropicBeta => "heal_strip_anthropic_beta",
            Self::StripFilesApiBeta => "heal_strip_files_api_beta",
            Self::StripReplyPrefill => "heal_strip_reply_prefill",
            Self::DowngradeAnthropicTopLevelCacheToBlock => "heal_downgrade_anthropic_top_cache",
            Self::StripPromptCacheControl => "heal_strip_prompt_cache_control",
            Self::StripGeminiApiRevision => "heal_strip_gemini_api_revision",
            Self::StripInclude => "heal_strip_include",
            Self::FallbackInputFileToExtractedText => "heal_fallback_input_file",
            Self::StripAnthropicThinkingDisplay => "heal_strip_thinking_display",
            Self::StripAnthropicAdaptiveThinking => "heal_strip_adaptive_thinking",
            Self::GeminiThinkingLevelToBudget => "heal_thinking_level_to_budget",
            Self::StripStreamOptions => "heal_strip_stream_options",
            Self::UseMaxCompletionTokens => "heal_use_max_completion_tokens",
            Self::UseMaxTokens => "heal_use_max_tokens",
            Self::StripBuiltinTools => "heal_strip_builtin_tools",
            Self::StripSamplingParams => "heal_strip_sampling_params",
            Self::StripServiceTier => "heal_strip_service_tier",
            Self::DropReasoning => "heal_drop_reasoning",
            Self::DropReasoningOnce => "heal_drop_reasoning_once",
            Self::FallbackGeminiGenerateContent => "fallback_gemini_generate_content",
        }
    }
}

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

/// Declarative per-heal metadata shared by UI notices and beta-header cleanup.
pub(super) struct HealSpec {
    pub(super) user_visible: bool,
    pub(super) beta_prefixes: &'static [&'static str],
}

impl HealSpec {
    const fn quiet(beta_prefixes: &'static [&'static str]) -> Self {
        Self {
            user_visible: false,
            beta_prefixes,
        }
    }

    const fn visible(beta_prefixes: &'static [&'static str]) -> Self {
        Self {
            user_visible: true,
            beta_prefixes,
        }
    }
}

impl Http400Heal {
    pub(super) const fn spec(self) -> HealSpec {
        match self {
            Self::ConvertGeminiTurnsToSteps
            | Self::ConvertGeminiStepsToTurns
            | Self::DowngradeAnthropicTopLevelCacheToBlock
            | Self::StripGeminiApiRevision
            | Self::StripAnthropicThinkingDisplay
            | Self::GeminiThinkingLevelToBudget
            | Self::StripStreamOptions
            | Self::ToggleMaxTokensField => HealSpec::quiet(&[]),
            Self::StripContextManagement => HealSpec::quiet(&["context-management"]),
            Self::StripOpaqueThoughtSignatures
            | Self::StripReplyPrefill
            | Self::StripPromptCacheControl
            | Self::StripInclude
            | Self::StripAnthropicAdaptiveThinking
            | Self::StripSamplingParams
            | Self::StripServiceTier
            | Self::DropReasoning => HealSpec::visible(&[]),
            Self::FallbackInputFileToExtractedText => HealSpec::visible(&["files-api"]),
            Self::StripBuiltinTools => HealSpec::visible(&["web-fetch", "code-execution"]),
        }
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

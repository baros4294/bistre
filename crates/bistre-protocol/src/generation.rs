//! Generation parameters and reasoning effort controls shared across wire dialects.

use serde::{Deserialize, Serialize};

/// Exact integer generation parameters forwarded cleanly to any LLM wire dialect (zero floats).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct GenerationParams {
    /// Fixed-point temperature in thousandths (`0..=2000`, e.g., `700` = `0.7`).
    pub temperature_milli: Option<u32>,
    /// Maximum output tokens (`1..=1_000_000`).
    pub max_output_tokens: Option<u32>,
    /// Fixed-point nucleus sampling top-p in thousandths (`0..=1000`, e.g., `950` = `0.95`).
    pub top_p_milli: Option<u32>,
    /// Thinking effort to request; [`ReasoningEffort::Adaptive`] lets the model decide dynamically,
    /// and [`ReasoningEffort::Off`] omits thinking fields on the wire.
    pub reasoning_effort: ReasoningEffort,
}

/// How hard a reasoning model should think. Parsed once from the stored setting; providers
/// map it to their own wire field (`OpenAI` `reasoning.effort`, Anthropic `output_config.effort`
/// or `thinking.budget_tokens`, Gemini `thinking_level` or `thinkingBudget`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum ReasoningEffort {
    /// Let the provider/model decide thinking depth dynamically (`"adaptive"`, legacy `"default"`).
    #[default]
    Adaptive,
    /// Omit thinking parameters on the wire so always-thinking models never reject with HTTP 400.
    Off,
    Minimal,
    Low,
    Medium,
    High,
    ExtraHigh,
    Max,
    /// User-supplied custom level string (e.g. `"none"`, `"turbo"`) or positive token budget
    /// (e.g. `"16384"`), forwarded without silent clamping.
    Custom(String),
}

impl ReasoningEffort {
    /// Maximum UTF-8 characters kept for a custom thinking effort or budget string.
    const MAX_CUSTOM_CHARS: usize = 64;

    /// Stable setting key (also the OpenAI/Anthropic wire value where one exists).
    #[must_use]
    pub fn as_str(&self) -> &str {
        match self {
            Self::Adaptive => "adaptive",
            Self::Off => "off",
            Self::Minimal => "minimal",
            Self::Low => "low",
            Self::Medium => "medium",
            Self::High => "high",
            Self::ExtraHigh => "xhigh",
            Self::Max => "max",
            Self::Custom(raw) => raw.as_str(),
        }
    }

    /// Positive integer token budget when this is a numeric [`Self::Custom`] value (e.g. `"16384"`).
    #[must_use]
    pub fn budget_tokens(&self) -> Option<u32> {
        let Self::Custom(raw) = self else {
            return None;
        };
        match raw.parse::<u32>() {
            Ok(n) if n > 0 => Some(n),
            _ => None,
        }
    }

    /// Lenient parse of a stored setting value. Legacy `"default"` and `"auto"` map to
    /// [`Self::Adaptive`]; non-empty custom values are preserved verbatim in [`Self::Custom`].
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        let cleaned: String = raw
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(Self::MAX_CUSTOM_CHARS)
            .collect();
        if cleaned.is_empty() {
            return Self::Adaptive;
        }
        let norm = cleaned.to_ascii_lowercase();
        match norm.as_str() {
            "adaptive" | "default" | "auto" => Self::Adaptive,
            "off" => Self::Off,
            "minimal" => Self::Minimal,
            "low" => Self::Low,
            "medium" => Self::Medium,
            "high" => Self::High,
            "xhigh" | "extra" | "extra_high" => Self::ExtraHigh,
            "max" => Self::Max,
            _ => Self::Custom(cleaned),
        }
    }
}

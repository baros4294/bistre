//! The thinking-effort levels listed in a model's catalog entry (informational only; user
//! selections are never clamped or hidden).

use bistre_protocol::ReasoningEffort;

/// Standard slider stops, lowest first. `Adaptive` and `Custom` are outside this bitset.
pub(crate) const EFFORT_LEVELS: [ReasoningEffort; 7] = [
    ReasoningEffort::Off,
    ReasoningEffort::Minimal,
    ReasoningEffort::Low,
    ReasoningEffort::Medium,
    ReasoningEffort::High,
    ReasoningEffort::ExtraHigh,
    ReasoningEffort::Max,
];

/// A compact bitset of [`EFFORT_LEVELS`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct EffortSet(u8);

impl EffortSet {
    /// Every standard level.
    pub(crate) const ALL: Self = Self(0b111_1111);

    pub(crate) const fn bits(self) -> u8 {
        self.0
    }

    pub(crate) const fn from_bits(bits: u8) -> Self {
        Self(bits)
    }

    const fn bit(level: &ReasoningEffort) -> u8 {
        match level {
            ReasoningEffort::Off => 1,
            ReasoningEffort::Minimal => 2,
            ReasoningEffort::Low => 4,
            ReasoningEffort::Medium => 8,
            ReasoningEffort::High => 16,
            ReasoningEffort::ExtraHigh => 32,
            ReasoningEffort::Max => 64,
            ReasoningEffort::Adaptive | ReasoningEffort::Custom(_) => 0,
        }
    }

    /// The standard level a catalog name means (`none`, `off`, `minimal`, `low`, ... `max`).
    #[must_use]
    pub(crate) fn level_of(name: &str) -> Option<ReasoningEffort> {
        let norm = name.trim().to_ascii_lowercase();
        let level = if norm == "none" {
            ReasoningEffort::Off
        } else {
            ReasoningEffort::parse(&norm)
        };
        (Self::bit(&level) != 0).then_some(level)
    }

    pub(crate) fn insert(&mut self, level: &ReasoningEffort) {
        self.0 |= Self::bit(level);
    }

    pub(crate) fn remove(&mut self, level: &ReasoningEffort) {
        self.0 &= !Self::bit(level);
    }

    #[must_use]
    pub(crate) const fn contains(self, level: &ReasoningEffort) -> bool {
        self.0 & Self::bit(level) != 0
    }

    #[must_use]
    pub(crate) const fn is_empty(self) -> bool {
        self.0 == 0
    }

    /// The standard levels in the set, lowest first.
    pub(crate) fn levels(self) -> impl Iterator<Item = ReasoningEffort> {
        EFFORT_LEVELS.into_iter().filter(move |l| self.contains(l))
    }
}

impl FromIterator<ReasoningEffort> for EffortSet {
    fn from_iter<I: IntoIterator<Item = ReasoningEffort>>(levels: I) -> Self {
        let mut set = Self::default();
        for level in levels {
            set.insert(&level);
        }
        set
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ReasoningEffort::{ExtraHigh, Minimal, Off};

    #[test]
    fn catalog_names_map_to_levels() {
        assert_eq!(EffortSet::level_of("none"), Some(Off));
        assert_eq!(EffortSet::level_of("minimal"), Some(Minimal));
        assert_eq!(EffortSet::level_of("xhigh"), Some(ExtraHigh));
        assert_eq!(EffortSet::level_of("adaptive"), None);
        assert_eq!(EffortSet::level_of("turbo"), None);
        assert_eq!(EffortSet::ALL.levels().count(), EFFORT_LEVELS.len());
    }
}

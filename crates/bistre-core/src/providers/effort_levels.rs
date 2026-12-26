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

    pub(crate) fn insert(&mut self, level: &ReasoningEffort) {
        self.0 |= Self::bit(level);
    }

    #[must_use]
    pub(crate) const fn contains(self, level: &ReasoningEffort) -> bool {
        self.0 & Self::bit(level) != 0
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
    use ReasoningEffort::{Adaptive, High, Low, Off};

    #[test]
    fn effort_set_round_trips_bits_in_ascending_order() {
        let set: EffortSet = [High, Off, Adaptive, Low].into_iter().collect();
        let restored = EffortSet::from_bits(set.bits());
        assert_eq!(restored.levels().collect::<Vec<_>>(), vec![Off, Low, High]);
    }
}

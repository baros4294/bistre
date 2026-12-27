//! Compact linear-time Thompson NFA regex matcher for `tool_grep` and `blob_grep` across all platforms.

#[path = "mini_regex_compile.rs"]
mod compile;

const MAX_PATTERN_BYTES: usize = 1024;
const MAX_STATES: usize = 2048;
const MAX_NESTING: usize = 32;
const UNSET: usize = usize::MAX;

fn is_ascii_word(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_'
}

#[derive(Debug, Clone)]
enum ClassItem {
    Single(char),
    Range(char, char),
    Shorthand(char),
}

impl ClassItem {
    fn matches(&self, ch: char, fold_ascii: bool) -> bool {
        match *self {
            Self::Single(c) => ch == c || (fold_ascii && ch.eq_ignore_ascii_case(&c)),
            Self::Range(lo, hi) => {
                (lo..=hi).contains(&ch)
                    || (fold_ascii
                        && ch.is_ascii_alphabetic()
                        && ((lo..=hi).contains(&ch.to_ascii_lowercase())
                            || (lo..=hi).contains(&ch.to_ascii_uppercase())))
            }
            Self::Shorthand(code) => match code {
                'd' => ch.is_ascii_digit(),
                'D' => !ch.is_ascii_digit(),
                'w' => is_ascii_word(ch),
                'W' => !is_ascii_word(ch),
                's' => matches!(ch, ' ' | '\t' | '\n' | '\r' | '\x0B' | '\x0C'),
                'S' => !matches!(ch, ' ' | '\t' | '\n' | '\r' | '\x0B' | '\x0C'),
                _ => false,
            },
        }
    }
}

#[derive(Debug, Clone)]
enum Matcher {
    Any,
    Atom(ClassItem, bool),
    Class {
        negated: bool,
        fold_ascii: bool,
        items: Vec<ClassItem>,
    },
}

impl Matcher {
    fn matches(&self, ch: char) -> bool {
        match self {
            Self::Any => ch != '\n',
            Self::Atom(item, fold_ascii) => item.matches(ch, *fold_ascii),
            Self::Class {
                negated,
                fold_ascii,
                items,
            } => items.iter().any(|item| item.matches(ch, *fold_ascii)) ^ *negated,
        }
    }
}

#[derive(Debug, Clone)]
enum State {
    Match,
    Epsilon(usize),
    Step(Matcher, usize),
    Split(usize, usize),
    AssertStart(usize),
    AssertEnd(usize),
    AssertWordBoundary(usize),
    AssertNotWordBoundary(usize),
}

impl State {
    fn remap(&self, orig_base: usize, new_base: usize) -> Self {
        let map = |sid: usize| {
            if sid == UNSET {
                UNSET
            } else {
                new_base.saturating_add(sid.saturating_sub(orig_base))
            }
        };
        match self {
            Self::Match => Self::Match,
            Self::Epsilon(n) => Self::Epsilon(map(*n)),
            Self::Step(m, n) => Self::Step(m.clone(), map(*n)),
            Self::Split(a, b) => Self::Split(map(*a), map(*b)),
            Self::AssertStart(n) => Self::AssertStart(map(*n)),
            Self::AssertEnd(n) => Self::AssertEnd(map(*n)),
            Self::AssertWordBoundary(n) => Self::AssertWordBoundary(map(*n)),
            Self::AssertNotWordBoundary(n) => Self::AssertNotWordBoundary(map(*n)),
        }
    }
}

#[derive(Clone, Copy)]
struct PosCtx {
    at_start: bool,
    at_end: bool,
    word_boundary: bool,
}

#[derive(Debug, Default)]
struct Sim {
    work: Vec<usize>,
    visited: Vec<u32>,
    epoch: u32,
}

impl Sim {
    fn prepare(&mut self, state_count: usize) {
        if self.visited.len() < state_count {
            self.visited.resize(state_count, 0);
        }
        self.next_epoch();
    }

    fn next_epoch(&mut self) {
        if self.epoch == u32::MAX {
            self.visited.fill(0);
            self.epoch = 1;
        } else {
            self.epoch = self.epoch.saturating_add(1);
        }
    }

    fn add_state(
        &mut self,
        states: &[State],
        initial: usize,
        pos: PosCtx,
        out: &mut Vec<usize>,
    ) -> bool {
        self.work.clear();
        self.work.push(initial);
        while let Some(sid) = self.work.pop() {
            let Some(slot) = self.visited.get_mut(sid) else {
                continue;
            };
            if *slot == self.epoch {
                continue;
            }
            *slot = self.epoch;
            match states.get(sid) {
                Some(State::Match) => return true,
                Some(State::Epsilon(next)) => self.work.push(*next),
                Some(State::Split(a, b)) => {
                    self.work.push(*b);
                    self.work.push(*a);
                }
                Some(State::AssertStart(next)) if pos.at_start => self.work.push(*next),
                Some(State::AssertEnd(next)) if pos.at_end => self.work.push(*next),
                Some(State::AssertWordBoundary(next)) if pos.word_boundary => {
                    self.work.push(*next);
                }
                Some(State::AssertNotWordBoundary(next)) if !pos.word_boundary => {
                    self.work.push(*next);
                }
                Some(State::Step(..)) => out.push(sid),
                _ => {}
            }
        }
        false
    }
}

/// Reusable Thompson NFA simulation buffers for zero-allocation line-by-line matching.
#[derive(Debug, Default)]
pub(crate) struct MiniRegexScratch {
    curr: Vec<usize>,
    next: Vec<usize>,
    sim: Sim,
}

impl MiniRegexScratch {
    /// Creates an empty reusable scratch buffer (grown lazily on first match).
    pub(crate) fn new() -> Self {
        Self::default()
    }
}

/// Pure-Rust linear-time Thompson NFA regex matcher shared by `tool_grep` and `blob_grep`.
#[derive(Debug, Clone)]
pub(crate) struct MiniRegex {
    states: Vec<State>,
    start: usize,
}

impl MiniRegex {
    /// Compiles `pattern` into a bounded Thompson NFA or returns `Err(())` on invalid syntax.
    pub(crate) fn new(pattern: &str) -> Result<Self, ()> {
        if pattern.len() > MAX_PATTERN_BYTES {
            return Err(());
        }
        compile::compile_pattern(pattern)
    }

    /// Returns `true` if `pattern` matches anywhere in `haystack` in `O(N * M)` time.
    #[cfg(test)]
    pub(crate) fn is_match(&self, haystack: &str) -> bool {
        let mut scratch = MiniRegexScratch::new();
        self.is_match_with(haystack, &mut scratch)
    }

    /// Returns `true` if `pattern` matches anywhere in `haystack` in `O(N * M)` time,
    /// reusing `scratch` buffers with zero per-call heap allocations after warmup.
    pub(crate) fn is_match_with(&self, haystack: &str, scratch: &mut MiniRegexScratch) -> bool {
        scratch.curr.clear();
        scratch.next.clear();
        scratch.sim.prepare(self.states.len());
        let first_word = haystack.chars().next().is_some_and(is_ascii_word);
        let start_pos = PosCtx {
            at_start: true,
            at_end: haystack.is_empty(),
            word_boundary: first_word,
        };
        if scratch
            .sim
            .add_state(&self.states, self.start, start_pos, &mut scratch.curr)
        {
            return true;
        }
        for (idx, ch) in haystack.char_indices() {
            let next_idx = idx.saturating_add(ch.len_utf8());
            let prev_word = is_ascii_word(ch);
            let next_word = haystack
                .get(next_idx..)
                .and_then(|rest| rest.chars().next())
                .is_some_and(is_ascii_word);
            let pos = PosCtx {
                at_start: false,
                at_end: next_idx == haystack.len(),
                word_boundary: prev_word != next_word,
            };
            scratch.next.clear();
            scratch.sim.next_epoch();
            for &sid in &scratch.curr {
                if let Some(State::Step(matcher, dst)) = self.states.get(sid)
                    && matcher.matches(ch)
                    && scratch
                        .sim
                        .add_state(&self.states, *dst, pos, &mut scratch.next)
                {
                    return true;
                }
            }
            if scratch
                .sim
                .add_state(&self.states, self.start, pos, &mut scratch.next)
            {
                return true;
            }
            std::mem::swap(&mut scratch.curr, &mut scratch.next);
        }
        false
    }
}

#[cfg(test)]
#[path = "mini_regex_tests.rs"]
mod tests;

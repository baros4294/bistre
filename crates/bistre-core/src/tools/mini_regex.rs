//! Compact linear-time Thompson NFA regex matcher for `blob_grep` on non-desktop targets.

const MAX_PATTERN_BYTES: usize = 256;
const MAX_STATES: usize = 1024;
const MAX_NESTING: usize = 32;
const UNSET: usize = usize::MAX;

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
                'w' => ch.is_ascii_alphanumeric() || ch == '_',
                'W' => !(ch.is_ascii_alphanumeric() || ch == '_'),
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
}

#[derive(Debug, Clone, Copy)]
enum Patch {
    Next(usize),
    SplitB(usize),
}

struct Frag {
    start: usize,
    outs: Vec<Patch>,
}

enum Atom {
    Frag(Frag),
    Flag,
}

struct Compiler {
    chars: Vec<char>,
    pos: usize,
    states: Vec<State>,
}

impl Compiler {
    fn new(pattern: &str) -> Self {
        Self {
            chars: pattern.chars().collect(),
            pos: 0,
            states: Vec::new(),
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn peek_at(&self, offset: usize) -> Option<char> {
        self.pos
            .checked_add(offset)
            .and_then(|idx| self.chars.get(idx).copied())
    }

    fn advance(&mut self) -> Option<char> {
        let ch = self.peek()?;
        self.pos = self.pos.saturating_add(1);
        Some(ch)
    }

    fn push_state(&mut self, state: State) -> Result<usize, ()> {
        if self.states.len() >= MAX_STATES {
            return Err(());
        }
        let id = self.states.len();
        self.states.push(state);
        Ok(id)
    }

    fn single_frag(&mut self, state: State) -> Result<Frag, ()> {
        let sid = self.push_state(state)?;
        Ok(Frag {
            start: sid,
            outs: vec![Patch::Next(sid)],
        })
    }

    fn patch_all(&mut self, patches: &[Patch], target: usize) {
        for &patch in patches {
            match patch {
                Patch::Next(sid) => {
                    if let Some(
                        State::Epsilon(next)
                        | State::Step(_, next)
                        | State::AssertStart(next)
                        | State::AssertEnd(next),
                    ) = self.states.get_mut(sid)
                    {
                        *next = target;
                    }
                }
                Patch::SplitB(sid) => {
                    if let Some(State::Split(_, b)) = self.states.get_mut(sid) {
                        *b = target;
                    }
                }
            }
        }
    }

    fn compile(mut self) -> Result<MiniRegex, ()> {
        let mut fold = false;
        let frag = self.parse_alt(&mut fold, 0)?;
        if self.peek().is_some() {
            return Err(());
        }
        let match_state = self.push_state(State::Match)?;
        self.patch_all(&frag.outs, match_state);
        Ok(MiniRegex {
            states: self.states,
            start: frag.start,
        })
    }

    fn parse_alt(&mut self, fold: &mut bool, depth: usize) -> Result<Frag, ()> {
        let mut left = self.parse_concat(fold, depth)?;
        while self.peek() == Some('|') {
            self.advance();
            let right = self.parse_concat(fold, depth)?;
            let split = self.push_state(State::Split(left.start, right.start))?;
            let mut outs = left.outs;
            outs.extend(right.outs);
            left = Frag { start: split, outs };
        }
        Ok(left)
    }

    fn parse_concat(&mut self, fold: &mut bool, depth: usize) -> Result<Frag, ()> {
        let mut acc: Option<Frag> = None;
        while let Some(ch) = self.peek() {
            if matches!(ch, '|' | ')') {
                break;
            }
            let Atom::Frag(mut frag) = self.parse_atom(fold, depth)? else {
                if matches!(self.peek(), Some('*' | '+' | '?')) {
                    return Err(());
                }
                continue;
            };
            if let Some(q) = self.peek().filter(|c| matches!(c, '*' | '+' | '?')) {
                self.advance();
                if self.peek() == Some('?') {
                    self.advance();
                }
                frag = self.apply_quantifier(frag, q)?;
            }
            acc = Some(match acc {
                Some(prev) => {
                    self.patch_all(&prev.outs, frag.start);
                    Frag {
                        start: prev.start,
                        outs: frag.outs,
                    }
                }
                None => frag,
            });
        }
        match acc {
            Some(frag) => Ok(frag),
            None => self.single_frag(State::Epsilon(UNSET)),
        }
    }

    fn apply_quantifier(&mut self, frag: Frag, q: char) -> Result<Frag, ()> {
        let split = self.push_state(State::Split(frag.start, UNSET))?;
        match q {
            '*' | '+' => {
                self.patch_all(&frag.outs, split);
                Ok(Frag {
                    start: if q == '*' { split } else { frag.start },
                    outs: vec![Patch::SplitB(split)],
                })
            }
            '?' => {
                let mut outs = frag.outs;
                outs.push(Patch::SplitB(split));
                Ok(Frag { start: split, outs })
            }
            _ => Err(()),
        }
    }

    fn parse_atom(&mut self, fold: &mut bool, depth: usize) -> Result<Atom, ()> {
        let ch = self.advance().ok_or(())?;
        match ch {
            '*' | '+' | '?' | ')' | '|' => Err(()),
            '^' => Ok(Atom::Frag(self.single_frag(State::AssertStart(UNSET))?)),
            '$' => Ok(Atom::Frag(self.single_frag(State::AssertEnd(UNSET))?)),
            '.' => self.step_atom(Matcher::Any),
            '(' => self.parse_group(fold, depth),
            '[' => {
                let matcher = self.parse_class(*fold)?;
                self.step_atom(matcher)
            }
            '\\' => {
                let item = decode_escape(self.advance().ok_or(())?)?;
                self.step_atom(Matcher::Atom(item, *fold))
            }
            lit => self.step_atom(Matcher::Atom(ClassItem::Single(lit), *fold)),
        }
    }

    fn step_atom(&mut self, matcher: Matcher) -> Result<Atom, ()> {
        Ok(Atom::Frag(self.single_frag(State::Step(matcher, UNSET))?))
    }

    fn parse_paren_body(&mut self, inner_fold: bool, depth: usize) -> Result<Atom, ()> {
        let mut local_fold = inner_fold;
        let frag = self.parse_alt(&mut local_fold, depth.saturating_add(1))?;
        if self.advance() != Some(')') {
            return Err(());
        }
        Ok(Atom::Frag(frag))
    }

    fn parse_group(&mut self, fold: &mut bool, depth: usize) -> Result<Atom, ()> {
        if depth >= MAX_NESTING {
            return Err(());
        }
        if self.peek() != Some('?') {
            return self.parse_paren_body(*fold, depth);
        }
        self.advance();
        if self.peek() == Some(':') {
            self.advance();
            return self.parse_paren_body(*fold, depth);
        }
        let (mut next_fold, mut negate, mut saw_flag) = (*fold, false, false);
        while let Some(ch) = self.peek() {
            match ch {
                'i' => {
                    self.advance();
                    next_fold = !negate;
                    saw_flag = true;
                }
                '-' if !negate => {
                    self.advance();
                    negate = true;
                    saw_flag = false;
                }
                ')' if saw_flag => {
                    self.advance();
                    *fold = next_fold;
                    return Ok(Atom::Flag);
                }
                ':' if saw_flag => {
                    self.advance();
                    return self.parse_paren_body(next_fold, depth);
                }
                _ => return Err(()),
            }
        }
        Err(())
    }

    fn parse_class(&mut self, fold_ascii: bool) -> Result<Matcher, ()> {
        let negated = self.peek() == Some('^');
        if negated {
            self.advance();
        }
        let mut items = Vec::new();
        if self.peek() == Some(']') {
            self.advance();
            items.push(ClassItem::Single(']'));
        }
        while let Some(ch) = self.peek() {
            if ch == ']' {
                self.advance();
                return Ok(Matcher::Class {
                    negated,
                    fold_ascii,
                    items,
                });
            }
            let left = self.parse_class_item()?;
            if self.peek() == Some('-') && !matches!(self.peek_at(1), None | Some(']')) {
                self.advance();
                let right = self.parse_class_item()?;
                let (ClassItem::Single(lo), ClassItem::Single(hi)) = (left, right) else {
                    return Err(());
                };
                if lo > hi {
                    return Err(());
                }
                items.push(ClassItem::Range(lo, hi));
            } else {
                items.push(left);
            }
        }
        Err(())
    }

    fn parse_class_item(&mut self) -> Result<ClassItem, ()> {
        let ch = self.advance().ok_or(())?;
        if ch == '\\' {
            decode_escape(self.advance().ok_or(())?)
        } else {
            Ok(ClassItem::Single(ch))
        }
    }
}

fn decode_escape(esc: char) -> Result<ClassItem, ()> {
    match esc {
        'd' | 'D' | 'w' | 'W' | 's' | 'S' => Ok(ClassItem::Shorthand(esc)),
        'n' => Ok(ClassItem::Single('\n')),
        'r' => Ok(ClassItem::Single('\r')),
        't' => Ok(ClassItem::Single('\t')),
        c if c.is_ascii_punctuation() => Ok(ClassItem::Single(c)),
        _ => Err(()),
    }
}

struct Sim {
    work: Vec<usize>,
    visited: Vec<u32>,
    epoch: u32,
}

impl Sim {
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
        at_start: bool,
        at_end: bool,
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
                Some(State::AssertStart(next)) if at_start => self.work.push(*next),
                Some(State::AssertEnd(next)) if at_end => self.work.push(*next),
                Some(State::Step(..)) => out.push(sid),
                _ => {}
            }
        }
        false
    }
}

/// Pure-Rust linear-time Thompson NFA regex matcher for `blob_grep`.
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
        Compiler::new(pattern).compile()
    }

    /// Returns `true` if `pattern` matches anywhere in `haystack` in `O(N * M)` time.
    pub(crate) fn is_match(&self, haystack: &str) -> bool {
        let state_count = self.states.len();
        let mut curr = Vec::with_capacity(state_count);
        let mut next = Vec::with_capacity(state_count);
        let mut sim = Sim {
            work: Vec::with_capacity(state_count),
            visited: vec![0_u32; state_count],
            epoch: 1,
        };
        if sim.add_state(
            &self.states,
            self.start,
            true,
            haystack.is_empty(),
            &mut curr,
        ) {
            return true;
        }
        for (idx, ch) in haystack.char_indices() {
            let at_end = idx.saturating_add(ch.len_utf8()) == haystack.len();
            next.clear();
            sim.next_epoch();
            for &sid in &curr {
                if let Some(State::Step(matcher, dst)) = self.states.get(sid)
                    && matcher.matches(ch)
                    && sim.add_state(&self.states, *dst, false, at_end, &mut next)
                {
                    return true;
                }
            }
            if sim.add_state(&self.states, self.start, false, at_end, &mut next) {
                return true;
            }
            std::mem::swap(&mut curr, &mut next);
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::MiniRegex;

    #[test]
    fn matches_core_constructs_and_flags() -> Result<(), ()> {
        assert!(MiniRegex::new("needle")?.is_match("beta needle"));
        assert!(!MiniRegex::new("^needle$")?.is_match("beta needle"));
        assert!(MiniRegex::new("^beta.*needle$")?.is_match("beta 123 needle"));
        assert!(!MiniRegex::new("a.b")?.is_match("a\nb"));
        assert!(MiniRegex::new("err(or)?|warn+")?.is_match("warnnn"));
        assert!(MiniRegex::new("(?:foo|bar)_\\d+\\w*\\s+\\S+")?.is_match("bar_42x  ok"));
        assert!(MiniRegex::new("[^0-9a-z]+")?.is_match("ABC!"));
        assert!(!MiniRegex::new("^[a-z]+$")?.is_match("abc1"));
        assert!(MiniRegex::new("(?i)error:\\s+[a-z]+")?.is_match("ERROR: Timeout"));
        assert!(!MiniRegex::new("(?i)foo(?-i)BAR")?.is_match("FOObar"));
        assert!(MiniRegex::new("(?i:foo)BAR")?.is_match("FOOBAR"));
        assert!(!MiniRegex::new("(?i:foo)BAR")?.is_match("FOObar"));
        assert!(MiniRegex::new("\\[\\d+\\.\\d+\\]")?.is_match("[12.34]"));
        assert!(MiniRegex::new("[-a]+")?.is_match("-a-"));
        assert!(MiniRegex::new("[]a]+")?.is_match("]a"));
        Ok(())
    }

    #[test]
    fn rejects_malformed_syntax_and_excessive_bounds() {
        let bad_patterns = [
            "(", ")", "(abc", "abc)", "[abc", "[]", "[^]", "[z-a]", "[\\d-a]", "*abc", "+abc",
            "?abc", "a**", "(?i)*", "(?=abc)", "(?-)", "abc\\", "\\q", "\\1",
        ];
        for pat in bad_patterns {
            assert!(MiniRegex::new(pat).is_err(), "expected Err for {pat:?}");
        }
        assert!(MiniRegex::new(&"a".repeat(257)).is_err());
        assert!(MiniRegex::new(&format!("{}{}", "(".repeat(35), ")".repeat(35))).is_err());
    }

    #[test]
    fn adversarial_linear_time_pattern_completes_fast() -> Result<(), ()> {
        let pattern = format!("{}{}", "a?".repeat(30), "a".repeat(30));
        let re = MiniRegex::new(&pattern)?;
        assert!(re.is_match(&"a".repeat(30)));
        assert!(!re.is_match(&"a".repeat(29)));
        assert!(MiniRegex::new("(a*)*b")?.is_match(&format!("{}b", "a".repeat(64))));
        assert!(!MiniRegex::new("(a*)*b")?.is_match(&"a".repeat(64)));
        Ok(())
    }

    #[cfg(feature = "desktop-host")]
    #[test]
    fn differential_parity_with_regex_lite() -> Result<(), String> {
        let patterns = [
            "",
            "abc",
            "^abc$",
            "a.b",
            "a*b+c?",
            "a*?b+?c??",
            "foo|bar|",
            "|foo",
            "(ab|cd)+",
            "(?:[a-z0-9_]+)-(\\d+)",
            "[^a-z]+",
            "\\d+\\D\\w+\\W\\s+\\S+",
            "(?i)hello\\s+world",
            "(?i)a|b",
            "((?i)a)b",
            "(?i:[^a])",
            "\\.[a-z-]+$",
            "[-a-z]+",
            "[a-z-]+",
            "[]a]+",
        ];
        let haystacks = [
            "",
            "abc",
            "xabcy",
            "a\nb",
            "axb",
            "bb",
            "abbbbc",
            "foo",
            "bar",
            "abcdab",
            "test_1-42",
            "123!@#",
            "12x_! \tZ",
            "HELLO   wOrLd",
            "A",
            "B",
            "Ab",
            "AB",
            "a",
            ".foo-bar",
            "-z",
            "a-",
            "]a]",
        ];
        for pat in patterns {
            let expected_re = regex_lite::Regex::new(pat)
                .map_err(|err| format!("regex_lite failed on {pat:?}: {err}"))?;
            let actual_re =
                MiniRegex::new(pat).map_err(|()| format!("MiniRegex failed on {pat:?}"))?;
            for text in haystacks {
                assert_eq!(
                    actual_re.is_match(text),
                    expected_re.is_match(text),
                    "mismatch for pattern {pat:?} on haystack {text:?}"
                );
            }
        }
        Ok(())
    }
}

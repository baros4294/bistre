//! Pattern parser and bounded Thompson NFA compiler for `tools/mini_regex.rs`.

use super::{ClassItem, MAX_NESTING, MAX_STATES, Matcher, MiniRegex, State, UNSET};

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

pub(super) fn compile_pattern(pattern: &str) -> Result<MiniRegex, ()> {
    Compiler::new(pattern).compile()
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

    fn concat_frags(&mut self, left: &Frag, right: Frag) -> Frag {
        self.patch_all(&left.outs, right.start);
        Frag {
            start: left.start,
            outs: right.outs,
        }
    }

    fn patch_all(&mut self, patches: &[Patch], target: usize) {
        for &patch in patches {
            match patch {
                Patch::Next(sid) => {
                    if let Some(
                        State::Epsilon(next)
                        | State::Step(_, next)
                        | State::AssertStart(next)
                        | State::AssertEnd(next)
                        | State::AssertWordBoundary(next)
                        | State::AssertNotWordBoundary(next),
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
            let orig_base = self.states.len();
            let Atom::Frag(mut frag) = self.parse_atom(fold, depth)? else {
                if matches!(self.peek(), Some('*' | '+' | '?' | '{')) {
                    return Err(());
                }
                continue;
            };
            let orig_end = self.states.len();
            if let Some(q) = self.peek().filter(|c| matches!(c, '*' | '+' | '?')) {
                self.advance();
                if self.peek() == Some('?') {
                    self.advance();
                }
                frag = self.apply_quantifier(frag, q)?;
            } else if self.peek() == Some('{') {
                let (min, max) = self.parse_repeat()?;
                if self.peek() == Some('?') {
                    self.advance();
                }
                frag = self.apply_repeat(frag, orig_base, orig_end, min, max)?;
            }
            acc = Some(match acc {
                Some(prev) => self.concat_frags(&prev, frag),
                None => frag,
            });
        }
        match acc {
            Some(frag) => Ok(frag),
            None => self.single_frag(State::Epsilon(UNSET)),
        }
    }

    fn parse_uint(&mut self) -> Result<Option<usize>, ()> {
        let mut val: usize = 0;
        let mut saw_digit = false;
        while let Some(ch) = self.peek().filter(char::is_ascii_digit) {
            self.advance();
            saw_digit = true;
            let digit = usize::try_from(u32::from(ch) - u32::from('0')).map_err(|_| ())?;
            val = val
                .checked_mul(10)
                .and_then(|v| v.checked_add(digit))
                .ok_or(())?;
        }
        Ok(saw_digit.then_some(val))
    }

    fn parse_repeat(&mut self) -> Result<(usize, Option<usize>), ()> {
        if self.advance() != Some('{') {
            return Err(());
        }
        let min = self.parse_uint()?.ok_or(())?;
        match self.advance() {
            Some('}') => Ok((min, Some(min))),
            Some(',') => {
                if self.peek() == Some('}') {
                    self.advance();
                    return Ok((min, None));
                }
                let max = self.parse_uint()?.ok_or(())?;
                if self.advance() != Some('}') || min > max {
                    return Err(());
                }
                Ok((min, Some(max)))
            }
            _ => Err(()),
        }
    }

    fn clone_frag(&mut self, orig_base: usize, orig_end: usize, orig: &Frag) -> Result<Frag, ()> {
        let new_base = self.states.len();
        for idx in orig_base..orig_end {
            let cloned = self.states.get(idx).ok_or(())?.remap(orig_base, new_base);
            self.push_state(cloned)?;
        }
        let map = |sid: usize| new_base.saturating_add(sid.saturating_sub(orig_base));
        let outs = orig
            .outs
            .iter()
            .map(|&p| match p {
                Patch::Next(sid) => Patch::Next(map(sid)),
                Patch::SplitB(sid) => Patch::SplitB(map(sid)),
            })
            .collect();
        Ok(Frag {
            start: map(orig.start),
            outs,
        })
    }

    fn apply_repeat(
        &mut self,
        frag: Frag,
        orig_base: usize,
        orig_end: usize,
        min: usize,
        max: Option<usize>,
    ) -> Result<Frag, ()> {
        match (min, max) {
            (0, Some(0)) => {
                self.states.truncate(orig_base);
                self.single_frag(State::Epsilon(UNSET))
            }
            (0, None) => self.apply_quantifier(frag, '*'),
            (1, None) => self.apply_quantifier(frag, '+'),
            (0, Some(1)) => self.apply_quantifier(frag, '?'),
            (1, Some(1)) => Ok(frag),
            (m, None) => {
                let template = Frag {
                    start: frag.start,
                    outs: frag.outs.clone(),
                };
                let mut acc = frag;
                for _ in 1..m.saturating_sub(1) {
                    let copy = self.clone_frag(orig_base, orig_end, &template)?;
                    acc = self.concat_frags(&acc, copy);
                }
                let tail = self.clone_frag(orig_base, orig_end, &template)?;
                let tail_plus = self.apply_quantifier(tail, '+')?;
                Ok(self.concat_frags(&acc, tail_plus))
            }
            (0, Some(n)) => {
                let template = Frag {
                    start: frag.start,
                    outs: frag.outs.clone(),
                };
                let mut acc = self.apply_quantifier(frag, '?')?;
                for _ in 1..n {
                    let copy = self.clone_frag(orig_base, orig_end, &template)?;
                    let opt = self.apply_quantifier(copy, '?')?;
                    acc = self.concat_frags(&acc, opt);
                }
                Ok(acc)
            }
            (m, Some(n)) => {
                let template = Frag {
                    start: frag.start,
                    outs: frag.outs.clone(),
                };
                let mut acc = frag;
                for _ in 1..m {
                    let copy = self.clone_frag(orig_base, orig_end, &template)?;
                    acc = self.concat_frags(&acc, copy);
                }
                for _ in m..n {
                    let copy = self.clone_frag(orig_base, orig_end, &template)?;
                    let opt = self.apply_quantifier(copy, '?')?;
                    acc = self.concat_frags(&acc, opt);
                }
                Ok(acc)
            }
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
            '*' | '+' | '?' | '{' | ')' | '|' => Err(()),
            '^' => Ok(Atom::Frag(self.single_frag(State::AssertStart(UNSET))?)),
            '$' => Ok(Atom::Frag(self.single_frag(State::AssertEnd(UNSET))?)),
            '.' => self.step_atom(Matcher::Any),
            '(' => self.parse_group(fold, depth),
            '[' => {
                let matcher = self.parse_class(*fold)?;
                self.step_atom(matcher)
            }
            '\\' => match self.advance().ok_or(())? {
                'b' => Ok(Atom::Frag(
                    self.single_frag(State::AssertWordBoundary(UNSET))?,
                )),
                'B' => Ok(Atom::Frag(
                    self.single_frag(State::AssertNotWordBoundary(UNSET))?,
                )),
                esc => self.step_atom(Matcher::Atom(decode_escape(esc)?, *fold)),
            },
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

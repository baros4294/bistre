//! Single-pass lexical scanners and Unicode script weight tables for [`super::count_tokens`].

use super::ModelTokenizerFamily;

#[derive(Default)]
pub(super) struct TokenAccumulator {
    ascii_milli: u64,
    non_ascii_milli: u64,
}

impl TokenAccumulator {
    #[inline]
    pub(super) fn add_ascii(&mut self, milli: u64) {
        self.ascii_milli = self.ascii_milli.saturating_add(milli);
    }

    #[inline]
    pub(super) fn add_non_ascii(&mut self, milli: u64) {
        self.non_ascii_milli = self.non_ascii_milli.saturating_add(milli);
    }

    pub(super) fn finish(self, family: ModelTokenizerFamily) -> u64 {
        let (ascii_mult, non_ascii_mult) = family.density_permille();
        let scaled_ascii = self.ascii_milli.saturating_mul(ascii_mult) / 1_000;
        let scaled_non_ascii = self.non_ascii_milli.saturating_mul(non_ascii_mult) / 1_000;
        let total = scaled_ascii.saturating_add(scaled_non_ascii);
        (total.saturating_add(500) / 1_000).max(1)
    }
}

/// Recognizes mixed digit+letter hex runs (UUID segments, hashes, nonces) of length >= 4
/// and weights them deterministically at ~0.56 tokens per hex char (~1.8 chars/token).
#[inline]
pub(super) fn try_scan_hex_run(
    bytes: &[u8],
    start: usize,
    first: u8,
    acc: &mut TokenAccumulator,
) -> Option<usize> {
    let mut has_digit = first.is_ascii_digit();
    let mut has_letter = !has_digit;
    let mut j = start + 1;

    if let Some(tail) = bytes.get(j..) {
        for &next in tail {
            if next.is_ascii_digit() {
                has_digit = true;
                j += 1;
            } else if matches!(next, b'a'..=b'f' | b'A'..=b'F') {
                has_letter = true;
                j += 1;
            } else if next.is_ascii_alphabetic() {
                return None;
            } else {
                break;
            }
        }
    }

    let run = j - start;
    if run >= 4 && has_digit && has_letter {
        acc.add_ascii((run as u64).saturating_mul(560));
        Some(j)
    } else {
        None
    }
}

#[inline]
pub(super) fn scan_latin_word(
    text: &str,
    bytes: &[u8],
    start: usize,
    mut prev_lower: bool,
    diacritics: u64,
    acc: &mut TokenAccumulator,
) -> usize {
    let mut i = start + 1;
    if let Some(tail) = bytes.get(i..) {
        for &next_b in tail {
            if next_b.is_ascii_lowercase() {
                prev_lower = true;
                i += 1;
            } else if next_b.is_ascii_uppercase() {
                if prev_lower {
                    break;
                }
                i += 1;
            } else if next_b < 0x80 {
                break;
            } else {
                let len = (i - start) as u64;
                return scan_latin_word_mixed(text, bytes, i, len, diacritics, acc);
            }
        }
    }
    let len = (i - start) as u64;
    add_latin_word_cost(len, diacritics, acc);
    i
}

pub(super) fn scan_latin_word_non_ascii_start(
    text: &str,
    bytes: &[u8],
    i: usize,
    acc: &mut TokenAccumulator,
) -> usize {
    scan_latin_word_mixed(text, bytes, i, 1, 1, acc)
}

fn scan_latin_word_mixed(
    text: &str,
    bytes: &[u8],
    mut i: usize,
    mut len: u64,
    mut diacritics: u64,
    acc: &mut TokenAccumulator,
) -> usize {
    let mut prev_lower = false;
    while let Some(&next_b) = bytes.get(i) {
        if next_b < 0x80 {
            if next_b.is_ascii_lowercase() {
                prev_lower = true;
                len = len.saturating_add(1);
                i += 1;
            } else if next_b.is_ascii_uppercase() {
                if prev_lower {
                    break;
                }
                len = len.saturating_add(1);
                i += 1;
            } else {
                break;
            }
        } else {
            let Some(ch) = text.get(i..).and_then(|s| s.chars().next()) else {
                break;
            };
            if !is_latin_word_continue(ch) {
                break;
            }
            if !is_combining_diacritic(ch) {
                len = len.saturating_add(1);
            }
            diacritics = diacritics.saturating_add(1);
            prev_lower = false;
            i += ch.len_utf8();
        }
    }
    add_latin_word_cost(len, diacritics, acc);
    i
}

#[inline]
fn add_latin_word_cost(len: u64, diacritics: u64, acc: &mut TokenAccumulator) {
    // Common short words (<= 7 chars) average 1 token; longer words add ~0.19 tokens/char.
    let base = if len <= 7 {
        1_000
    } else {
        1_000_u64.saturating_add(len.saturating_sub(7).saturating_mul(190))
    };
    acc.add_ascii(base);
    if diacritics > 0 {
        acc.add_non_ascii(diacritics.saturating_mul(450));
    }
}

#[inline]
pub(super) fn scan_digits(bytes: &[u8], start: usize, acc: &mut TokenAccumulator) -> usize {
    let mut i = start + 1;
    if let Some(tail) = bytes.get(i..) {
        for &b in tail {
            if !b.is_ascii_digit() {
                break;
            }
            i += 1;
        }
    }
    // BPE tokenizers (cl100k / o200k) chunk numbers into 1..=3 digit groups.
    let chunks = ((i - start) as u64).div_ceil(3);
    acc.add_ascii(chunks.saturating_mul(1_000));
    i
}

#[inline]
pub(super) fn scan_spaces_run(
    bytes: &[u8],
    second_idx: usize,
    acc: &mut TokenAccumulator,
) -> usize {
    let mut i = second_idx + 1;
    if let Some(tail) = bytes.get(i..) {
        for &b in tail {
            if b != b' ' {
                break;
            }
            i += 1;
        }
    }
    // Single inter-word space is absorbed into the following BPE token; indentation runs cost ~1 token per 4 spaces.
    let len = (i - second_idx + 1) as u64;
    acc.add_ascii(len.div_ceil(4).saturating_mul(1_000));
    i
}

pub(super) fn scan_tabs(bytes: &[u8], start: usize, acc: &mut TokenAccumulator) -> usize {
    let mut i = start + 1;
    while bytes.get(i) == Some(&b'\t') {
        i += 1;
    }
    acc.add_ascii(((i - start) as u64).div_ceil(2).saturating_mul(1_000));
    i
}

pub(super) fn scan_newlines(
    bytes: &[u8],
    start: usize,
    first: u8,
    acc: &mut TokenAccumulator,
) -> usize {
    let mut lines = 1_u64;
    let mut i = start + 1;
    if first == b'\r' && bytes.get(i) == Some(&b'\n') {
        i += 1;
    }
    while let Some(&next) = bytes.get(i) {
        if next == b'\r' {
            i += 1;
            if bytes.get(i) == Some(&b'\n') {
                i += 1;
            }
            lines = lines.saturating_add(1);
        } else if next == b'\n' {
            i += 1;
            lines = lines.saturating_add(1);
        } else {
            break;
        }
    }
    let cost = 750_u64.saturating_add(lines.saturating_sub(1).saturating_mul(500));
    acc.add_ascii(cost);
    i
}

#[inline]
pub(super) fn scan_ascii_punct(bytes: &[u8], start: usize, acc: &mut TokenAccumulator) -> usize {
    let mut i = start + 1;
    if let Some(tail) = bytes.get(i..) {
        for &b in tail {
            if b >= 0x80
                || b.is_ascii_alphanumeric()
                || matches!(b, b'_' | b' ' | b'\t' | b'\n' | b'\r')
            {
                break;
            }
            i += 1;
        }
    }
    // Delimiter pairs in code and JSON (such as `{"`, `":"`, `","`, `->`, `::`) often merge in BPE.
    let len = (i - start) as u64;
    let cost = 700_u64.saturating_add(len.saturating_sub(1).saturating_mul(350));
    acc.add_ascii(cost);
    i
}

const fn is_latin_word_continue(ch: char) -> bool {
    ch.is_ascii_alphabetic() || is_latin_extended(ch) || is_combining_diacritic(ch)
}

pub(super) const fn is_latin_extended(ch: char) -> bool {
    let cp = ch as u32;
    matches!(
        cp,
        0x00C0..=0x00D6
            | 0x00D8..=0x00F6
            | 0x00F8..=0x024F
            | 0x1E00..=0x1EFF
    )
}

const fn is_combining_diacritic(ch: char) -> bool {
    matches!(ch as u32, 0x0300..=0x036F)
}

pub(super) const fn non_ascii_char_milli(ch: char) -> u64 {
    let cp = ch as u32;
    match cp {
        // Emoji modifiers, ZWJ, variation selectors, keycap combiner, and CJK fullwidth punctuation.
        0x200D
        | 0x20E3
        | 0xFE00..=0xFE0F
        | 0x1F3FB..=0x1F3FF
        | 0x3000..=0x303F
        | 0xFF00..=0xFFEF => 900,
        // Emoji, dingbats, regional indicators, and supplementary pictographs.
        0x2300..=0x23FF | 0x2600..=0x27BF | 0x1F000..=0x1FAFF => 1_800,
        // Korean Hangul syllables and Jamo.
        0x1100..=0x11FF | 0x3130..=0x318F | 0xAC00..=0xD7AF => 1_200,
        // CJK Unified Ideographs and extensions.
        0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x323AF => 1_050,
        // Japanese Hiragana and Katakana.
        0x3040..=0x30FF | 0x31F0..=0x31FF => 1_000,
        // Devanagari, Indic, Thai, Lao, Tibetan, and Myanmar scripts.
        0x0900..=0x109F => 750,
        // Arabic and Hebrew scripts (including presentation forms).
        0x0590..=0x06FF | 0x0750..=0x077F | 0x08A0..=0x08FF | 0xFB50..=0xFDFF | 0xFE70..=0xFEFF => {
            550
        }
        // Cyrillic script.
        0x0400..=0x052F => 480,
        // Greek, Armenian, Georgian, math symbols, and other non-ASCII scalars.
        _ => 650,
    }
}

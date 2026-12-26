//! Fast, zero-dependency script- and syntax-aware LLM token estimator.
//!
//! Replaces coarse 2-bucket byte heuristics and embedded BPE vocabularies with a
//! deterministic single-pass lexical scanner that weights ASCII prose, camelCase
//! and `snake_case` identifiers, code/JSON punctuation, digit runs/UUIDs,
//! indentation/whitespace runs, Latin-extended/Vietnamese diacritics, CJK scripts,
//! Arabic/Hebrew/Cyrillic/Indic/Thai scripts, and emoji/ZWJ clusters, scaled by
//! model-family tokenization density multipliers.

/// Tokenizer family used to scale estimated token density from a model ID.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ModelTokenizerFamily {
    /// High-compression 200k-vocab BPE family (e.g. o200k).
    OpenAiO200k,
    /// Legacy 100k-vocab BPE family (e.g. cl100k).
    OpenAiCl100k,
    /// Anthropic Claude BPE family.
    AnthropicClaude,
    /// Google Gemini 256k `SentencePiece` family.
    GoogleGemini,
    /// Neutral baseline for unknown, custom, or local model identifiers.
    Default,
}

impl ModelTokenizerFamily {
    /// Classifies a model identifier (with optional `provider/` prefix) into a tokenizer family.
    #[must_use]
    pub fn from_model_id(model_id: Option<&str>) -> Self {
        let Some(raw) = model_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return Self::Default;
        };
        let lower = raw.to_ascii_lowercase();
        let (provider, name) = match lower.rsplit_once('/') {
            Some((p, n)) => (Some(p), n),
            None => (None, lower.as_str()),
        };

        if is_claude_id(provider, name) {
            return Self::AnthropicClaude;
        }
        if is_gemini_id(provider, name) {
            return Self::GoogleGemini;
        }
        if is_o200k_id(name) {
            return Self::OpenAiO200k;
        }
        if is_cl100k_id(name) {
            return Self::OpenAiCl100k;
        }
        Self::Default
    }

    /// Returns `(ascii_permille, non_ascii_permille)` density multipliers relative to baseline 1000.
    #[must_use]
    pub const fn density_permille(self) -> (u64, u64) {
        match self {
            Self::OpenAiO200k => (950, 880),
            Self::OpenAiCl100k => (1_000, 1_050),
            Self::AnthropicClaude => (1_080, 1_140),
            Self::GoogleGemini => (970, 920),
            Self::Default => (1_000, 1_000),
        }
    }
}

fn is_claude_id(provider: Option<&str>, name: &str) -> bool {
    name.starts_with("claude") || provider.is_some_and(|p| p.contains("anthropic"))
}

fn is_gemini_id(provider: Option<&str>, name: &str) -> bool {
    name.starts_with("gemini") || provider.is_some_and(|p| p == "google" || p.ends_with("/google"))
}

fn is_o200k_id(name: &str) -> bool {
    if name.contains("o200k") || name.starts_with("chatgpt") {
        return true;
    }
    if let Some(rest) = name.strip_prefix("gpt-") {
        return rest.starts_with("4o")
            || rest.starts_with("4.1")
            || rest.starts_with("4.5")
            || rest.starts_with('5');
    }
    if let Some(rest) = name.strip_prefix('o')
        && matches!(rest.as_bytes().first(), Some(b'1' | b'3' | b'4'))
    {
        return matches!(rest.as_bytes().get(1), None | Some(b'-' | b'.'));
    }
    false
}

fn is_cl100k_id(name: &str) -> bool {
    name.contains("cl100k")
        || name.starts_with("gpt-")
        || name.starts_with("text-embedding")
        || name.starts_with("davinci")
}

/// Always returns `true` (estimator requires zero vocabulary initialization).
#[must_use]
pub const fn is_initialized() -> bool {
    true
}

/// Estimates LLM token count for `text` using the neutral baseline model family.
#[must_use]
pub fn count_tokens(text: &str) -> u64 {
    count_tokens_for_model(text, None)
}

const BIT_HEX: u8 = 1 << 0;
const BIT_LOWER: u8 = 1 << 1;
const BIT_UPPER: u8 = 1 << 2;
const BIT_DIGIT: u8 = 1 << 3;
const BIT_PUNCT: u8 = 1 << 4;
const BIT_ALPHA: u8 = BIT_LOWER | BIT_UPPER;
const BIT_ALNUM: u8 = BIT_ALPHA | BIT_DIGIT;

const C_Z: u8 = 0;
const C_P: u8 = BIT_PUNCT;
const C_D: u8 = BIT_DIGIT | BIT_HEX;
const C_UH: u8 = BIT_UPPER | BIT_HEX;
const C_U: u8 = BIT_UPPER;
const C_LH: u8 = BIT_LOWER | BIT_HEX;
const C_L: u8 = BIT_LOWER;

#[rustfmt::skip]
const ASCII_CLASS: [u8; 128] = [
    // 0x00..0x0F: \t=0x09, \n=0x0A, \r=0x0D are C_Z; other control chars are C_P.
    C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_Z, C_Z, C_P, C_P, C_Z, C_P, C_P,
    // 0x10..0x1F
    C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P,
    // 0x20..0x2F: space=0x20 is C_Z
    C_Z, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P, C_P,
    // 0x30..0x3F: '0'..='9'
    C_D, C_D, C_D, C_D, C_D, C_D, C_D, C_D, C_D, C_D, C_P, C_P, C_P, C_P, C_P, C_P,
    // 0x40..0x4F: '@', 'A'..='F', 'G'..='O'
    C_P, C_UH, C_UH, C_UH, C_UH, C_UH, C_UH, C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_U,
    // 0x50..0x5F: 'P'..='Z', '[', '\', ']', '^', '_'=0x5F is C_Z
    C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_U, C_P, C_P, C_P, C_P, C_Z,
    // 0x60..0x6F: '`', 'a'..='f', 'g'..='o'
    C_P, C_LH, C_LH, C_LH, C_LH, C_LH, C_LH, C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_L,
    // 0x70..0x7F: 'p'..='z', '{', '|', '}', '~', DEL
    C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_L, C_P, C_P, C_P, C_P, C_P,
];

#[inline]
fn ascii_flags(b: u8) -> u8 {
    ASCII_CLASS.get(usize::from(b)).copied().unwrap_or(0)
}

/// Estimates LLM token count for `text` calibrated for `model_id`.
#[must_use]
pub fn count_tokens_for_model(text: &str, model_id: Option<&str>) -> u64 {
    if text.is_empty() {
        return 0;
    }
    let bytes = text.as_bytes();
    let mut i = 0_usize;
    let mut acc = TokenAccumulator::default();
    while let Some(&b) = bytes.get(i) {
        if b < 0x80 {
            let cls = ascii_flags(b);
            if (cls & BIT_HEX) != 0 && try_scan_hex_run_bytes(bytes, &mut i, &mut acc) {
                continue;
            }
            if (cls & BIT_ALPHA) != 0 {
                scan_latin_word_bytes(text, bytes, &mut i, &mut acc);
            } else if (cls & BIT_DIGIT) != 0 {
                scan_digits_bytes(bytes, &mut i, &mut acc);
            } else if b == b' ' {
                scan_spaces_bytes(bytes, &mut i, &mut acc);
            } else if b == b'\t' {
                scan_tabs_bytes(bytes, &mut i, &mut acc);
            } else if b == b'\n' || b == b'\r' {
                scan_newlines_bytes(bytes, &mut i, &mut acc);
            } else if b == b'_' {
                i += 1;
                acc.add_ascii(100);
            } else {
                scan_ascii_punct_bytes(bytes, &mut i, &mut acc);
            }
        } else if let Some(ch) = text.get(i..).and_then(|s| s.chars().next()) {
            if is_latin_extended(ch) {
                scan_latin_word_unicode(text, bytes, &mut i, &mut acc);
            } else {
                i += ch.len_utf8();
                acc.add_non_ascii(non_ascii_char_milli(ch));
            }
        } else {
            break;
        }
    }
    let family = ModelTokenizerFamily::from_model_id(model_id);
    acc.finish(family)
}

#[derive(Default)]
struct TokenAccumulator {
    ascii_milli: u64,
    non_ascii_milli: u64,
}

impl TokenAccumulator {
    fn add_ascii(&mut self, milli: u64) {
        self.ascii_milli = self.ascii_milli.saturating_add(milli);
    }

    fn add_non_ascii(&mut self, milli: u64) {
        self.non_ascii_milli = self.non_ascii_milli.saturating_add(milli);
    }

    fn finish(self, family: ModelTokenizerFamily) -> u64 {
        let (ascii_mult, non_ascii_mult) = family.density_permille();
        let scaled_ascii = self.ascii_milli.saturating_mul(ascii_mult) / 1_000;
        let scaled_non_ascii = self.non_ascii_milli.saturating_mul(non_ascii_mult) / 1_000;
        let total = scaled_ascii.saturating_add(scaled_non_ascii);
        (total.saturating_add(500) / 1_000).max(1)
    }
}

/// Recognizes mixed digit+letter hex runs (UUID segments, hashes, nonces) of length >= 4
/// and weights them deterministically at ~0.56 tokens per hex char (~1.8 chars/token).
fn try_scan_hex_run_bytes(bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) -> bool {
    let start = *i;
    let mut pos = start;
    let mut seen = 0_u8;

    while let Some(&b) = bytes.get(pos) {
        let cls = ascii_flags(b);
        if (cls & BIT_HEX) != 0 {
            seen |= cls;
            pos += 1;
        } else if (cls & BIT_ALNUM) != 0 {
            return false;
        } else {
            break;
        }
    }

    let len = pos - start;
    if len >= 4 && (seen & BIT_DIGIT) != 0 && (seen & BIT_ALPHA) != 0 {
        *i = pos;
        acc.add_ascii((len as u64).saturating_mul(560));
        return true;
    }
    false
}

fn finish_latin_word(len: u64, diacritics: u64, acc: &mut TokenAccumulator) {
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

fn scan_latin_word_bytes(text: &str, bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    let start = *i;
    let Some(&first) = bytes.get(start) else {
        return;
    };
    let mut pos = start + 1;
    let mut prev_cls = ascii_flags(first);

    while let Some(&next) = bytes.get(pos) {
        if next >= 0x80 {
            let ascii_len = (pos - start) as u64;
            let prev_lower = (prev_cls & BIT_LOWER) != 0;
            *i = pos;
            scan_latin_word_tail_unicode(text, bytes, i, ascii_len, prev_lower, acc);
            return;
        }
        let next_cls = ascii_flags(next);
        if (next_cls & BIT_ALPHA) == 0 {
            break;
        }
        // Split camelCase transitions (lowercase -> uppercase) into separate BPE subwords.
        if (prev_cls & BIT_LOWER) != 0 && (next_cls & BIT_UPPER) != 0 {
            break;
        }
        pos += 1;
        prev_cls = next_cls;
    }

    *i = pos;
    finish_latin_word((pos - start) as u64, 0, acc);
}

fn scan_latin_word_unicode(text: &str, bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    scan_latin_word_tail_unicode(text, bytes, i, 0, false, acc);
}

fn scan_latin_word_tail_unicode(
    text: &str,
    bytes: &[u8],
    i: &mut usize,
    mut len: u64,
    mut prev_was_lower: bool,
    acc: &mut TokenAccumulator,
) {
    let mut diacritics = 0_u64;
    let mut pos = *i;

    while let Some(&b) = bytes.get(pos) {
        if b < 0x80 {
            let cls = ascii_flags(b);
            if (cls & BIT_ALPHA) == 0 || (prev_was_lower && (cls & BIT_UPPER) != 0) {
                break;
            }
            pos += 1;
            len = len.saturating_add(1);
            prev_was_lower = (cls & BIT_LOWER) != 0;
        } else if let Some(ch) = text.get(pos..).and_then(|s| s.chars().next()) {
            if !is_latin_extended(ch) && !is_combining_diacritic(ch) {
                break;
            }
            pos += ch.len_utf8();
            if !is_combining_diacritic(ch) {
                len = len.saturating_add(1);
            }
            diacritics = diacritics.saturating_add(1);
            prev_was_lower = false;
        } else {
            break;
        }
    }

    *i = pos;
    finish_latin_word(len, diacritics, acc);
}

fn scan_digits_bytes(bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    let start = *i;
    let mut pos = start + 1;
    while bytes
        .get(pos)
        .is_some_and(|&b| (ascii_flags(b) & BIT_DIGIT) != 0)
    {
        pos += 1;
    }
    *i = pos;
    // BPE tokenizers (cl100k / o200k) chunk numbers into 1..=3 digit groups.
    let chunks = ((pos - start) as u64).div_ceil(3);
    acc.add_ascii(chunks.saturating_mul(1_000));
}

fn scan_spaces_bytes(bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    let start = *i;
    let mut pos = start + 1;
    while bytes.get(pos) == Some(&b' ') {
        pos += 1;
    }
    *i = pos;
    let len = (pos - start) as u64;
    // Single inter-word space is absorbed into the following BPE token; indentation runs cost ~1 token per 4 spaces.
    if len >= 2 {
        acc.add_ascii(len.div_ceil(4).saturating_mul(1_000));
    }
}

fn scan_tabs_bytes(bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    let start = *i;
    let mut pos = start + 1;
    while bytes.get(pos) == Some(&b'\t') {
        pos += 1;
    }
    *i = pos;
    acc.add_ascii(((pos - start) as u64).div_ceil(2).saturating_mul(1_000));
}

fn scan_newlines_bytes(bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    let mut pos = *i;
    let mut lines = 0_u64;
    while let Some(&b) = bytes.get(pos) {
        if b == b'\r' {
            pos += 1;
            if bytes.get(pos) == Some(&b'\n') {
                pos += 1;
            }
            lines = lines.saturating_add(1);
        } else if b == b'\n' {
            pos += 1;
            lines = lines.saturating_add(1);
        } else {
            break;
        }
    }
    *i = pos;
    let cost = 750_u64.saturating_add(lines.saturating_sub(1).saturating_mul(500));
    acc.add_ascii(cost);
}

fn scan_ascii_punct_bytes(bytes: &[u8], i: &mut usize, acc: &mut TokenAccumulator) {
    let start = *i;
    let mut pos = start + 1;
    while bytes
        .get(pos)
        .is_some_and(|&b| (ascii_flags(b) & BIT_PUNCT) != 0)
    {
        pos += 1;
    }
    *i = pos;
    let len = (pos - start) as u64;
    // Delimiter pairs in code and JSON (such as `{"`, `":"`, `","`, `->`, `::`) often merge in BPE.
    let cost = 700_u64.saturating_add(len.saturating_sub(1).saturating_mul(350));
    acc.add_ascii(cost);
}

const fn is_latin_extended(ch: char) -> bool {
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

const fn non_ascii_char_milli(ch: char) -> u64 {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_and_minimal_inputs_are_deterministic() {
        assert!(is_initialized());
        assert_eq!(count_tokens(""), 0);
        assert_eq!(count_tokens_for_model("", Some("test-chat-model")), 0);
        assert_eq!(count_tokens(" "), 1);
        assert_eq!(count_tokens("a"), 1);
        assert_eq!(count_tokens("hello world"), 2);
    }

    #[test]
    fn english_prose_is_calibrated_to_bpe_range() {
        // Real BPE (cl100k / o200k): 10 tokens.
        let pangram = "The quick brown fox jumps over the lazy dog.";
        let pangram_toks = count_tokens(pangram);
        assert!((9..=12).contains(&pangram_toks), "got {pangram_toks}");

        // Real BPE (cl100k ~28, o200k ~27).
        let prose = "Local-first software keeps user data on the device so conversations remain private, searchable, and available offline without relying on cloud synchronization.";
        let prose_toks = count_tokens(prose);
        assert!((24..=32).contains(&prose_toks), "got {prose_toks}");
    }

    #[test]
    fn rust_js_and_json_tool_schemas_weight_syntax_accurately() {
        // Real BPE (cl100k ~20, o200k ~18).
        let json = r#"{"name":"read_file","arguments":{"path":"src/main.rs","limit":100}}"#;
        let json_toks = count_tokens(json);
        assert!((16..=24).contains(&json_toks), "got {json_toks}");

        // Real BPE (cl100k / o200k ~32-38).
        let rust_fn = "pub fn parse_items(input: &[u8]) -> Result<Vec<usize>, Error> {\n    input.iter().map(|&b| usize::from(b)).collect()\n}";
        let rust_toks = count_tokens(rust_fn);
        assert!((28..=44).contains(&rust_toks), "got {rust_toks}");

        // Real BPE (cl100k / o200k ~18-22).
        let js_code = "export const fetchUserProfile = async (id) => ({ id, ok: true });";
        let js_toks = count_tokens(js_code);
        assert!((16..=24).contains(&js_toks), "got {js_toks}");

        // Realistic JSON tool schema (real BPE ~42-55).
        let schema = r#"{"type":"object","properties":{"path":{"type":"string","description":"Workspace-relative file path"},"offset":{"type":"integer"}},"required":["path"]}"#;
        let schema_toks = count_tokens(schema);
        assert!((36..=58).contains(&schema_toks), "got {schema_toks}");
    }

    #[test]
    fn uuids_and_dense_numbers_cost_more_than_prose_of_same_length() {
        // Real BPE (cl100k / o200k): 19-21 tokens for a 36-char UUID.
        let uuid = "550e8400-e29b-41d4-a716-446655440000";
        let prose = "this sentence has thirty six letters";
        let uuid_toks = count_tokens(uuid);
        let prose_toks = count_tokens(prose);
        assert!((17..=24).contains(&uuid_toks), "got {uuid_toks}");
        assert!(uuid_toks > prose_toks.saturating_mul(2));

        // 18-digit sequence chunks into 6 three-digit BPE tokens.
        let digits = "123456789012345678";
        let digit_toks = count_tokens(digits);
        assert_eq!(digit_toks, 6);

        // Two distinct 32-char hex nonces estimate to the exact same token count.
        let nonce_a = "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6";
        let nonce_b = "abcdef0123456789fedcba9876543210";
        assert_eq!(count_tokens(nonce_a), count_tokens(nonce_b));
        assert!((16..=20).contains(&count_tokens(nonce_a)));
    }

    #[test]
    fn whitespace_and_indentation_runs_are_weighted_distinctly() {
        let compact = "let x = 1;\nlet y = 2;";
        let indented = "        let x = 1;\n        let y = 2;";
        let compact_toks = count_tokens(compact);
        let indented_toks = count_tokens(indented);
        assert!(indented_toks >= compact_toks.saturating_add(4));
        assert!(count_tokens("\t\t\t\t") >= 2);
    }

    #[test]
    fn vietnamese_latin_extended_diacritics_are_calibrated() {
        // Real BPE: o200k ~17, cl100k ~20-22.
        let vi = "Xin chào thế giới, đây là một câu tiếng Việt có dấu.";
        let vi_toks = count_tokens(vi);
        assert!((15..=22).contains(&vi_toks), "got {vi_toks}");

        // Diacritics add token overhead compared to stripped ASCII equivalent.
        let ascii_equiv = "Xin chao the gioi, day la mot cau tieng Viet co dau.";
        assert!(vi_toks > count_tokens(ascii_equiv));
    }

    #[test]
    fn cjk_chinese_japanese_and_korean_scripts_are_calibrated() {
        // 6 Han chars -> ~5-7 tokens in BPE.
        let zh = "你好世界测试";
        let zh_toks = count_tokens(zh);
        assert!((5..=8).contains(&zh_toks), "got {zh_toks}");

        // 14 Japanese chars (mixed kanji/kana) -> ~12-16 tokens.
        let ja = "今日は良い天気ですね、散歩しましょう。";
        let ja_toks = count_tokens(ja);
        assert!((15..=23).contains(&ja_toks), "got {ja_toks}");

        // 11 Korean Hangul chars -> ~11-16 tokens (Hangul splits denser than Han).
        let ko = "안녕하세요반갑습니다요";
        let ko_toks = count_tokens(ko);
        assert!((11..=16).contains(&ko_toks), "got {ko_toks}");
    }

    #[test]
    fn arabic_cyrillic_devanagari_thai_and_hebrew_are_calibrated() {
        // Real BPE for 55-char Arabic sentence: o200k ~18, cl100k ~28.
        let ar = "مرحبا بالعالم، هذا اختبار لتقدير الرموز باللغة العربية.";
        let ar_toks = count_tokens(ar);
        assert!((20..=32).contains(&ar_toks), "got {ar_toks}");

        let ru = "Привет мир, это тест оценки токенов.";
        let ru_toks = count_tokens(ru);
        assert!((12..=22).contains(&ru_toks), "got {ru_toks}");

        let hindi = "नमस्ते दुनिया यह एक परीक्षण है";
        let hindi_toks = count_tokens(hindi);
        assert!((14..=24).contains(&hindi_toks), "got {hindi_toks}");

        let thai = "สวัสดีชาวโลกนี่คือการทดสอบ";
        let thai_toks = count_tokens(thai);
        assert!((16..=26).contains(&thai_toks), "got {thai_toks}");

        let hebrew = "שלום עולם זה מבחן להערכת טוקנים";
        let hebrew_toks = count_tokens(hebrew);
        assert!((12..=22).contains(&hebrew_toks), "got {hebrew_toks}");
    }

    #[test]
    fn emoji_single_modifiers_and_zwj_clusters_are_calibrated() {
        let single = count_tokens("😀");
        assert!((1..=3).contains(&single), "got {single}");

        let skin_tone = count_tokens("👋🏽");
        assert!((2..=4).contains(&skin_tone), "got {skin_tone}");

        let flag = count_tokens("🇻🇳");
        assert!((2..=4).contains(&flag), "got {flag}");

        // Real BPE for 4-person ZWJ family emoji: o200k ~7-8, cl100k ~11.
        let family_zwj = count_tokens("👨‍👩‍👧‍👦");
        assert!((7..=12).contains(&family_zwj), "got {family_zwj}");
        assert!(family_zwj > single.saturating_mul(3));
    }

    #[test]
    fn model_family_multipliers_and_unknown_fallback_work() {
        let o200k_id = ["openai/gpt-", "4o"].concat();
        let cl100k_id = ["openai/gpt-", "3.5-turbo"].concat();
        let claude_id = ["anthropic/claude-", "sonnet"].concat();
        let gemini_id = ["google/gemini-", "2.5-pro"].concat();

        assert_eq!(
            ModelTokenizerFamily::from_model_id(Some(&o200k_id)),
            ModelTokenizerFamily::OpenAiO200k
        );
        assert_eq!(
            ModelTokenizerFamily::from_model_id(Some(&cl100k_id)),
            ModelTokenizerFamily::OpenAiCl100k
        );
        assert_eq!(
            ModelTokenizerFamily::from_model_id(Some(&claude_id)),
            ModelTokenizerFamily::AnthropicClaude
        );
        assert_eq!(
            ModelTokenizerFamily::from_model_id(Some(&gemini_id)),
            ModelTokenizerFamily::GoogleGemini
        );
        assert_eq!(
            ModelTokenizerFamily::from_model_id(Some("test-chat-model")),
            ModelTokenizerFamily::Default
        );
        assert_eq!(
            ModelTokenizerFamily::from_model_id(None),
            ModelTokenizerFamily::Default
        );

        let sample =
            "Local-first software keeps user data on the device. 你好世界测试 مرحبا بالعالم";
        let o200k = count_tokens_for_model(sample, Some(&o200k_id));
        let gemini = count_tokens_for_model(sample, Some(&gemini_id));
        let default = count_tokens_for_model(sample, Some("test-chat-model"));
        let cl100k = count_tokens_for_model(sample, Some(&cl100k_id));
        let claude = count_tokens_for_model(sample, Some(&claude_id));

        assert_eq!(default, count_tokens(sample));
        assert!(o200k < default);
        assert!(gemini < default);
        assert!(cl100k >= default);
        assert!(claude > cl100k);
    }
}

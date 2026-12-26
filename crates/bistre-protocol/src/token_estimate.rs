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

/// Estimates LLM token count for `text` calibrated for `model_id`.
#[must_use]
pub fn count_tokens_for_model(text: &str, model_id: Option<&str>) -> u64 {
    if text.is_empty() {
        return 0;
    }
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut acc = TokenAccumulator::default();
    let mut i = 0_usize;
    while let Some(&b) = bytes.get(i) {
        if b == b' ' {
            i += 1;
            if bytes.get(i) == Some(&b' ') {
                i = scan_spaces_run(bytes, i, &mut acc);
            }
        } else if b.is_ascii_lowercase() {
            if b <= b'f'
                && i.saturating_add(4) <= len
                && let Some(next_i) = try_scan_hex_run(bytes, i, b, &mut acc)
            {
                i = next_i;
            } else {
                i = scan_latin_word(text, bytes, i, true, 0, &mut acc);
            }
        } else if b.is_ascii_uppercase() {
            if b <= b'F'
                && i.saturating_add(4) <= len
                && let Some(next_i) = try_scan_hex_run(bytes, i, b, &mut acc)
            {
                i = next_i;
            } else {
                i = scan_latin_word(text, bytes, i, false, 0, &mut acc);
            }
        } else if b.is_ascii_digit() {
            if i.saturating_add(4) <= len
                && let Some(next_i) = try_scan_hex_run(bytes, i, b, &mut acc)
            {
                i = next_i;
            } else {
                i = scan_digits(bytes, i, &mut acc);
            }
        } else if b < 0x80 {
            if b == b'\n' || b == b'\r' {
                i = scan_newlines(bytes, i, b, &mut acc);
            } else if b == b'_' {
                acc.add_ascii(100);
                i += 1;
            } else if b == b'\t' {
                i = scan_tabs(bytes, i, &mut acc);
            } else {
                i = scan_ascii_punct(bytes, i, &mut acc);
            }
        } else {
            let Some(ch) = text.get(i..).and_then(|s| s.chars().next()) else {
                break;
            };
            i += ch.len_utf8();
            if is_latin_extended(ch) {
                i = scan_latin_word_non_ascii_start(text, bytes, i, &mut acc);
            } else {
                acc.add_non_ascii(non_ascii_char_milli(ch));
            }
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
    #[inline]
    fn add_ascii(&mut self, milli: u64) {
        self.ascii_milli = self.ascii_milli.saturating_add(milli);
    }

    #[inline]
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
#[inline]
fn try_scan_hex_run(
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
fn scan_latin_word(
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

fn scan_latin_word_non_ascii_start(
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
fn scan_digits(bytes: &[u8], start: usize, acc: &mut TokenAccumulator) -> usize {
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
fn scan_spaces_run(bytes: &[u8], second_idx: usize, acc: &mut TokenAccumulator) -> usize {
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

fn scan_tabs(bytes: &[u8], start: usize, acc: &mut TokenAccumulator) -> usize {
    let mut i = start + 1;
    while bytes.get(i) == Some(&b'\t') {
        i += 1;
    }
    acc.add_ascii(((i - start) as u64).div_ceil(2).saturating_mul(1_000));
    i
}

fn scan_newlines(bytes: &[u8], start: usize, first: u8, acc: &mut TokenAccumulator) -> usize {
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
fn scan_ascii_punct(bytes: &[u8], start: usize, acc: &mut TokenAccumulator) -> usize {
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

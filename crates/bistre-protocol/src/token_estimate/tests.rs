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

    let sample = "Local-first software keeps user data on the device. 你好世界测试 مرحبا بالعالم";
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

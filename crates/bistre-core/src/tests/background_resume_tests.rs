//! Unit tests for `engine::background_resume` (split out to keep `background_resume.rs` <= 450 SLOC).

use super::*;

#[test]
fn background_resume_urls_encode_cursor_and_preserve_api_revision() {
    let oai = build_background_resume_request(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        AuthMode::Native,
        "resp_123",
        None,
        Some(42),
        false,
        false,
    );
    let want_oai = "https://api.openai.com/v1/responses/resp_123?stream=true&starting_after=42";
    assert_eq!(oai.map(|r| r.url).as_deref(), Some(want_oai));
    let gem = build_background_resume_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        AuthMode::Native,
        "int_456",
        Some("ev_77+a/b"),
        None,
        false,
        true,
    );
    assert!(gem.is_some());
    if let Some(gem) = gem {
        assert_eq!(
            gem.url,
            "https://generativelanguage.googleapis.com/v1beta/interactions/int_456?stream=true&last_event_id=ev_77%2Ba%2Fb"
        );
        let rev = gem
            .headers
            .get("Api-Revision")
            .and_then(|v| match v.to_str() {
                Ok(s) => Some(s),
                Err(_) => None,
            });
        assert_eq!(rev, crate::request_body::resolved_gemini_api_revision());
    }
}

#[test]
fn merge_snapshot_diff_retains_and_deduplicates_reasoning_blocks() {
    use crate::replay_policy::ReasoningBlock;
    let b1 = ReasoningBlock::OpenAiReasoning {
        id: "rs_1".to_owned(),
        summary: vec![],
        encrypted_content: "enc_1".to_owned(),
    };
    let b2 = ReasoningBlock::OpenAiReasoning {
        id: "rs_2".to_owned(),
        summary: vec![],
        encrypted_content: "enc_2".to_owned(),
    };
    let mut state = StreamState::default();
    state.out.reasoning_blocks.push(b1.clone());
    let mut snap = StreamState::default();
    snap.out.reasoning_blocks = vec![b1.clone(), b2.clone()];
    merge_snapshot_diff(&mut state, snap, &mut |_| {}, &mut |_| {});
    assert_eq!(state.out.reasoning_blocks, vec![b1, b2]);
}

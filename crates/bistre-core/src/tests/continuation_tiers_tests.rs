//! Verification tests for output-ceiling safety, 3-state idle deadlines, multi-tier
//! continuation planning, lossless segment replay, and boundary-safe stream stitching.

use std::collections::HashMap;
use std::time::Duration;

use bistre_protocol::{
    GenerationParams, MoneyMicros, NodeRecord, NodeRole, ProviderDialect, ReasoningEffort,
    UsageMetrics,
};
use serde_json::{Value, json};
use tokio::time::Instant;

use crate::continuation::{IncompleteReason, MAX_AUTO_CONTINUATIONS, stitch_outcome};
use crate::engine::continuation_plan::{
    ContinuationInputs, ContinuationTier, MAX_TIER1D_CLEAN_RETRIES, MAX_UNSIGNED_CARRYOVER_CHARS,
    has_signed_reasoning, plan_continuation, tier1d_carryover_budget_chars,
};
use crate::engine::continuation_segments::{
    expand_continuation_segments_with_skip, materialize_continuation_turns,
    prune_segments_for_commit, record_hop_segment_and_stitch,
};
use crate::engine::stream_stitch::{
    HopLeadingEdgeBuffer, OpenFence, compute_stitch_trim_bytes, open_fence_at_end,
};
use crate::finish::FinishKind;
use crate::long_decode::merge_hop_outcome;
use crate::providers::idle_timeout::{
    IDLE_AWAITING_DEFAULT, IDLE_AWAITING_HIGH_EFFORT, IDLE_IN_THINKING, IDLE_IN_VISIBLE_TEXT,
    IdlePhase, StreamIdleTracker,
};
use crate::providers::{StreamOutcome, StreamRequestOptions};
use crate::replay_policy::{
    ContinuationSegment, ReasoningBlock, ReplayContext, StoredToolCall, TurnOriginMeta,
    blake3_short_hash,
};
use crate::request_body::resolve_anthropic_max_tokens_and_budget;
use crate::wire_history::build_anthropic_messages_with_opts;

fn synthetic_origin(dialect: ProviderDialect, model: &str) -> TurnOriginMeta {
    TurnOriginMeta {
        dialect,
        provider_id: "prov-test".to_owned(),
        model_id: model.to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash(""),
    }
}

#[test]
fn anthropic_thinking_default_max_tokens_and_budget_clamp() {
    let default_params = GenerationParams {
        reasoning_effort: ReasoningEffort::High,
        max_output_tokens: None,
        ..GenerationParams::default()
    };
    assert_eq!(
        resolve_anthropic_max_tokens_and_budget(&default_params, true, None),
        (32_000, None)
    );
    assert_eq!(
        resolve_anthropic_max_tokens_and_budget(&default_params, true, Some(128_000)),
        (64_000, None)
    );
    assert_eq!(
        resolve_anthropic_max_tokens_and_budget(&default_params, true, Some(16_384)),
        (16_384, None)
    );

    let manual_budget = GenerationParams {
        reasoning_effort: ReasoningEffort::parse("20000"),
        max_output_tokens: Some(4_096),
        ..GenerationParams::default()
    };
    let (capped_max, clamped_budget) =
        resolve_anthropic_max_tokens_and_budget(&manual_budget, true, Some(16_384));
    assert_eq!(capped_max, 16_384);
    assert_eq!(clamped_budget, Some(16_383));

    let body = crate::request_body::build_stream_request_full(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "test-reasoning-model",
        "sys",
        &crate::test_support::user_turn("hi"),
        manual_budget,
        false,
        None,
        &HashMap::<String, String>::new(),
        &StreamRequestOptions {
            model_max_output: Some(16_384),
            ..StreamRequestOptions::default()
        },
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(body.get("max_tokens"), Some(&json!(16_384)));
    assert_eq!(
        body.pointer("/thinking/budget_tokens"),
        Some(&json!(16_383))
    );
}

#[tokio::test(start_paused = true)]
async fn idle_tracker_ignores_keepalives_and_supports_interleaved_thinking() {
    let t0 = Instant::now();
    let high = StreamIdleTracker::for_effort(&ReasoningEffort::High, t0);
    let max = StreamIdleTracker::for_effort(&ReasoningEffort::Max, t0);
    let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, t0);

    assert_eq!(high.current_budget(), IDLE_AWAITING_HIGH_EFFORT);
    assert_eq!(max.current_budget(), IDLE_AWAITING_HIGH_EFFORT);
    assert_eq!(tracker.current_budget(), IDLE_AWAITING_DEFAULT);

    // Control frames and keepalives pass `IdlePhase::AwaitingFirstDelta`, which must NOT reset.
    let t1 = t0 + Duration::from_secs(200);
    tracker.on_semantic_phase(IdlePhase::AwaitingFirstDelta, t1);
    assert_eq!(tracker.deadline(), t0 + IDLE_AWAITING_DEFAULT);
    assert!(!tracker.is_expired(t0 + Duration::from_secs(299)));
    assert!(tracker.is_expired(t0 + Duration::from_secs(300)));

    tracker.on_thinking_delta(t1);
    assert_eq!(tracker.deadline(), t1 + IDLE_IN_THINKING);

    let t2 = t1 + Duration::from_secs(40);
    tracker.on_visible_delta(t2);
    assert_eq!(tracker.deadline(), t2 + IDLE_IN_VISIBLE_TEXT);

    let t3 = t2 + Duration::from_secs(20);
    tracker.on_thinking_delta(t3);
    assert_eq!(tracker.phase(), IdlePhase::InThinking);
    assert_eq!(tracker.deadline(), t3 + IDLE_IN_THINKING);
}

#[test]
fn continuation_plan_evaluates_tier0_and_gemini_token_before_tool_gate() {
    let mut acc = StreamOutcome {
        tool_calls: vec![StoredToolCall {
            call_id: "call_1".to_owned(),
            name: "read".to_owned(),
            arguments_json: r#"{"path":"a.rs"}"#.to_owned(),
            thought_signature: None,
        }],
        last_sequence_number: Some(14),
        interrupted: true,
        ..StreamOutcome::default()
    };

    let tier0 = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::OpenAi,
        is_openrouter: false,
        store_enabled: true,
        background_long_decode: true,
        acc: &acc,
        reason: IncompleteReason::StreamInterrupted,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(64_000),
        can_use_server_chain: true,
        server_id: Some("resp_bg_1"),
    });
    assert!(matches!(
        tier0.tier,
        ContinuationTier::Tier0TransportResume {
            ref server_id,
            last_sequence_number: Some(14),
            ..
        } if server_id == "resp_bg_1"
    ));

    // Once Tier 0 is off (or stateless), non-empty tool_calls MUST block Tiers 1A..1D.
    let blocked = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::OpenAi,
        is_openrouter: false,
        store_enabled: true,
        background_long_decode: false,
        acc: &acc,
        reason: IncompleteReason::StreamInterrupted,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(64_000),
        can_use_server_chain: true,
        server_id: Some("resp_bg_1"),
    });
    assert_eq!(blocked.tier, ContinuationTier::Stop);

    // Gemini REQUIRES_CONTINUATION also runs before the plain-user tool gate.
    acc.finish = Some(FinishKind::Continuation);
    acc.continuation_token = Some("ctok_99".to_owned());
    let gem = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::GoogleGemini,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: &acc,
        reason: IncompleteReason::LengthTruncated,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(64_000),
        can_use_server_chain: false,
        server_id: None,
    });
    assert!(matches!(
        gem.tier,
        ContinuationTier::GeminiContinuationToken { ref token, .. } if token == "ctok_99"
    ));
}

#[test]
fn continuation_plan_enforces_tier1a_over_1c_and_blocks_escalation_while_bg_in_progress() {
    let mut acc = StreamOutcome {
        full_text: "Partial proof step 1.".to_owned(),
        interrupted: true,
        ..StreamOutcome::default()
    };
    let t1a = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::OpenAi,
        is_openrouter: false,
        store_enabled: true,
        background_long_decode: false,
        acc: &acc,
        reason: IncompleteReason::StreamInterrupted,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(64_000),
        can_use_server_chain: true,
        server_id: Some("resp_chain_1"),
    });
    assert!(matches!(
        t1a.tier,
        ContinuationTier::Tier1AServerChain { ref previous_id, .. } if previous_id == "resp_chain_1"
    ));

    let t1bc = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::OpenAi,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: &acc,
        reason: IncompleteReason::StreamInterrupted,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(64_000),
        can_use_server_chain: true,
        server_id: Some("resp_chain_1"),
    });
    assert!(matches!(
        t1bc.tier,
        ContinuationTier::Tier1BCStatelessReplay { .. }
    ));

    // Never escalate while background server job is still in_progress.
    acc.background_in_progress = true;
    let bg_wait = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::OpenAi,
        is_openrouter: false,
        store_enabled: true,
        background_long_decode: false,
        acc: &acc,
        reason: IncompleteReason::StreamInterrupted,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(64_000),
        can_use_server_chain: true,
        server_id: Some("resp_chain_1"),
    });
    assert_eq!(bg_wait.tier, ContinuationTier::Stop);

    acc.background_in_progress = false;
    let ctx_over = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::Anthropic,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: &acc,
        reason: IncompleteReason::ContextWindowExceeded,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(100),
        can_use_server_chain: false,
        server_id: None,
    });
    assert_eq!(ctx_over.tier, ContinuationTier::Stop);
}

#[test]
fn continuation_plan_tier1d_threshold_budget_and_byte_identical_user_prefix() {
    assert_eq!(tier1d_carryover_budget_chars(Some(20_000)), 20_000);
    assert_eq!(
        tier1d_carryover_budget_chars(Some(200_000)),
        MAX_UNSIGNED_CARRYOVER_CHARS
    );

    let short_acc = StreamOutcome {
        thinking_text: "Brief plan.".to_owned(),
        interrupted: true,
        ..StreamOutcome::default()
    };
    let clean = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::Anthropic,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: &short_acc,
        reason: IncompleteReason::ThinkingOnlyStop,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(32_000),
        can_use_server_chain: false,
        server_id: None,
    });
    assert_eq!(clean.tier, ContinuationTier::Tier1DCleanRetry);

    let capped = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::Anthropic,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: &short_acc,
        reason: IncompleteReason::ThinkingOnlyStop,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: MAX_TIER1D_CLEAN_RETRIES,
        remaining_context_tokens: Some(32_000),
        can_use_server_chain: false,
        server_id: None,
    });
    assert_eq!(capped.tier, ContinuationTier::Stop);

    let long_acc = StreamOutcome {
        thinking_text: "Reasoning step. ".repeat(150),
        interrupted: true,
        ..StreamOutcome::default()
    };
    let carry = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::Anthropic,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: &long_acc,
        reason: IncompleteReason::ThinkingOnlyStop,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(32_000),
        can_use_server_chain: false,
        server_id: None,
    });
    assert!(matches!(
        carry.tier,
        ContinuationTier::Tier1DUnsignedCarryover {
            attach_to_assistant_reasoning: false,
            ..
        }
    ));

    let mut history = crate::test_support::user_turn("Original user prompt");
    let orig = synthetic_origin(ProviderDialect::Anthropic, "test-reasoning-model");
    let chain = materialize_continuation_turns(&mut history, "t1", &long_acc, &carry, &orig, 1_700);
    assert!(chain.is_none());
    assert_eq!(history.len(), 3);
    assert_eq!(
        history.first().map(|n| n.content.as_str()),
        Some("Original user prompt")
    );
    assert_eq!(history.get(1).map(|n| n.role), Some(NodeRole::Assistant));
    assert_eq!(history.get(2).map(|n| n.role), Some(NodeRole::User));
    let wire_msgs = build_anthropic_messages_with_opts(
        &history,
        None,
        &HashMap::<String, String>::new(),
        None,
        None,
        true,
    );
    assert_eq!(
        wire_msgs.first().and_then(|m| m.get("content")),
        Some(&json!("Original user prompt"))
    );
}

fn build_two_hop_anthropic_segments() -> (TurnOriginMeta, StreamOutcome) {
    let orig = synthetic_origin(ProviderDialect::Anthropic, "test-reasoning-model");
    let hop0 = StreamOutcome {
        full_text: "Part one ".to_owned(),
        reasoning_blocks: vec![ReasoningBlock::AnthropicThinking {
            thinking: "thought 0".to_owned(),
            signature: "sig_hop0".to_owned(),
        }],
        interrupted: true,
        ..StreamOutcome::default()
    };
    let mut acc_slot = None;
    let first = record_hop_segment_and_stitch(&mut acc_slot, hop0, orig.clone(), false, None, 100);
    acc_slot = Some(first);
    let plan1 = plan_continuation(&ContinuationInputs {
        dialect: ProviderDialect::Anthropic,
        is_openrouter: false,
        store_enabled: false,
        background_long_decode: false,
        acc: acc_slot.as_ref().map_or(&StreamOutcome::default(), |v| v),
        reason: IncompleteReason::StreamInterrupted,
        auto_continue_count: 0,
        max_auto_continuations: MAX_AUTO_CONTINUATIONS,
        short_retry_count: 0,
        remaining_context_tokens: Some(32_000),
        can_use_server_chain: false,
        server_id: None,
    });
    let hop1 = StreamOutcome {
        full_text: "Part two.".to_owned(),
        reasoning_blocks: vec![ReasoningBlock::AnthropicThinking {
            thinking: "thought 1".to_owned(),
            signature: "sig_hop1".to_owned(),
        }],
        finish: Some(FinishKind::Stop),
        ..StreamOutcome::default()
    };
    let merged =
        record_hop_segment_and_stitch(&mut acc_slot, hop1, orig.clone(), false, Some(&plan1), 200);
    (orig, merged)
}

#[test]
fn continuation_segments_preserve_per_hop_signatures_and_expand_on_next_turn() {
    let (orig, merged) = build_two_hop_anthropic_segments();
    assert_eq!(merged.continuation_segments.len(), 2);

    let meta = json!({
        "origin": orig,
        "continuation_segments": merged.continuation_segments,
    })
    .to_string();
    let history = vec![
        NodeRecord {
            id: "u1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "Write essay".to_owned(),
            provider_meta_json: None,
            created_at_ms: 1,
        },
        NodeRecord {
            id: "a1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("u1".to_owned()),
            role: NodeRole::Assistant,
            content: merged.full_text,
            provider_meta_json: Some(meta),
            created_at_ms: 200,
        },
        NodeRecord {
            id: "u2".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("a1".to_owned()),
            role: NodeRole::User,
            content: "Follow-up".to_owned(),
            provider_meta_json: None,
            created_at_ms: 300,
        },
    ];
    let (expanded, _) = expand_continuation_segments_with_skip(&history, 0);
    assert_eq!(expanded.len(), 5);
    let ctx = ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-test",
        "test-reasoning-model",
        "sys",
        "",
        Some("t1"),
    );
    let msgs = build_anthropic_messages_with_opts(
        &history,
        None,
        &HashMap::<String, String>::new(),
        Some(&ctx),
        None,
        true,
    );
    assert_eq!(msgs.len(), 5);
    assert_eq!(
        msgs.get(1).and_then(|m| m.pointer("/content/0/signature")),
        Some(&json!("sig_hop0"))
    );
    assert_eq!(
        msgs.get(3).and_then(|m| m.pointer("/content/0/signature")),
        Some(&json!("sig_hop1"))
    );
}

#[test]
fn tier1d_carryover_segments_prune_before_commit_and_empty_signed_thinking_is_signed() {
    let empty_signed = vec![ReasoningBlock::AnthropicThinking {
        thinking: String::new(),
        signature: "cryptographic_sig_empty_thought".to_owned(),
    }];
    assert!(has_signed_reasoning(&empty_signed));

    let mut segs = vec![
        ContinuationSegment {
            raw_text: String::new(),
            reasoning_blocks: Vec::new(),
            origin: None,
            resume_prompt: Some("Huge 32k unsigned note".to_owned()),
            placeholder_assistant: Some("[Thinking interrupted]".to_owned()),
            thinking_text: Some("huge".repeat(100)),
            replay_reasoning_content: true,
            prune_resume_on_commit: true,
            created_at_ms: 10,
        },
        ContinuationSegment {
            raw_text: "Final answer.".to_owned(),
            reasoning_blocks: Vec::new(),
            origin: None,
            resume_prompt: None,
            placeholder_assistant: None,
            thinking_text: None,
            replay_reasoning_content: false,
            prune_resume_on_commit: false,
            created_at_ms: 20,
        },
    ];
    prune_segments_for_commit(&mut segs);
    assert_eq!(segs.len(), 0);
}

#[test]
fn stitch_and_leading_edge_buffer_handle_nested_fences_and_match_byte_for_byte() {
    let nested = "````markdown\n```rust\nfn demo() {}\n```\nstill inside 4-tick fence";
    assert_eq!(
        open_fence_at_end(nested),
        Some(OpenFence {
            marker: '`',
            len: 4
        })
    );
    assert_eq!(
        open_fence_at_end("~~~python\nprint(1)"),
        Some(OpenFence {
            marker: '~',
            len: 3
        })
    );

    let prefix = "```rust\nfn calculate_total(items: &[u64]) -> u64 {\n";
    let incoming =
        "```rust\nfn calculate_total(items: &[u64]) -> u64 {\n    items.iter().sum()\n}\n```";
    let trim = compute_stitch_trim_bytes(prefix, incoming);
    let expected = format!("{prefix}{}", incoming.get(trim..).unwrap_or(""));

    let mut acc = StreamOutcome {
        full_text: prefix.to_owned(),
        ..StreamOutcome::default()
    };
    let hop = StreamOutcome {
        full_text: incoming.to_owned(),
        ..StreamOutcome::default()
    };
    stitch_outcome(&mut acc, hop);
    assert_eq!(acc.full_text, expected);

    // Stream the exact same hop through HopLeadingEdgeBuffer in tiny 3-byte chunks.
    let mut buf = HopLeadingEdgeBuffer::for_continuation(prefix);
    let mut live = prefix.to_owned();
    let mut chars = incoming.chars();
    loop {
        let piece: String = chars.by_ref().take(3).collect();
        if piece.is_empty() {
            break;
        }
        live.push_str(&buf.push(&piece));
    }
    live.push_str(&buf.finish());
    assert_eq!(live, acc.full_text);
}

#[test]
fn stitch_and_gemini_merge_preserve_usage_estimated_tier_flags_and_initial_tokens() {
    let mut acc = StreamOutcome {
        usage: UsageMetrics {
            input_tokens: 1_000,
            output_tokens: 200,
            cache_creation_1h_input_tokens: 500,
            web_searches: 1,
            fast_speed: true,
            estimated_cost_micros: MoneyMicros::from_micros(40),
            usage_estimated: false,
            ..UsageMetrics::default()
        },
        ..StreamOutcome::default()
    };
    let hop = StreamOutcome {
        usage: UsageMetrics {
            input_tokens: 1_400,
            output_tokens: 300,
            cache_creation_1h_input_tokens: 250,
            web_searches: 2,
            code_sessions: 1,
            priority_tier: true,
            estimated_cost_micros: MoneyMicros::from_micros(60),
            usage_estimated: true,
            ..UsageMetrics::default()
        },
        ..StreamOutcome::default()
    };
    let mut gem_acc = acc.clone();
    stitch_outcome(&mut acc, hop.clone());
    merge_hop_outcome(&mut gem_acc, hop);

    for merged in [&acc, &gem_acc] {
        assert_eq!(merged.usage.initial_input_tokens, 1_000);
        assert_eq!(merged.usage.input_tokens, 2_400);
        assert_eq!(merged.usage.cache_creation_1h_input_tokens, 750);
        assert_eq!(merged.usage.web_searches, 3);
        assert_eq!(merged.usage.code_sessions, 1);
        assert!(merged.usage.fast_speed && merged.usage.priority_tier);
        assert!(merged.usage.usage_estimated);
        assert_eq!(
            merged.usage.estimated_cost_micros,
            MoneyMicros::from_micros(100)
        );
    }
}

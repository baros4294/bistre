//! Materialization, commit-time pruning, and turn `N+1` replay expansion of multi-hop
//! continuation segments (`[Assistant(hop0), User(resume0), Assistant(hop1), ...]`).

use std::borrow::Cow;

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::json;

use crate::engine::continuation_plan::{
    ContinuationPlan, ContinuationTier, PLACEHOLDER_ASSISTANT_TEXT, RESUME_PROMPT_INTERRUPTED,
    RESUME_PROMPT_THINKING_SIGNED, has_signed_reasoning,
};
use crate::providers::StreamOutcome;
use crate::replay_policy::{
    ChainPlan, ContinuationSegment, ParsedTurnWireMeta, TurnOriginMeta, parse_turn_wire_meta,
};

fn segment_node_meta(
    seg: &ContinuationSegment,
    fallback_origin: Option<&TurnOriginMeta>,
    extra_meta: Option<&serde_json::Map<String, serde_json::Value>>,
) -> Option<String> {
    let mut map = serde_json::Map::new();
    if let Some(orig) = seg.origin.as_ref().or(fallback_origin)
        && let Ok(v) = serde_json::to_value(orig)
    {
        map.insert("origin".to_owned(), v);
    }
    if !seg.reasoning_blocks.is_empty()
        && let Ok(v) = serde_json::to_value(&seg.reasoning_blocks)
    {
        map.insert("reasoning_blocks".to_owned(), v);
    }
    if let Some(thinking) = seg
        .thinking_text
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    {
        map.insert(
            "thinking_text".to_owned(),
            serde_json::Value::String(thinking.to_owned()),
        );
    }
    if seg.replay_reasoning_content {
        map.insert(
            "replay_reasoning_content".to_owned(),
            serde_json::Value::Bool(true),
        );
    }
    if let Some(extra) = extra_meta {
        for key in ["tool_calls", "attachments"] {
            if let Some(v) = extra.get(key) {
                map.insert(key.to_owned(), v.clone());
            }
        }
    }
    (!map.is_empty()).then(|| serde_json::Value::Object(map).to_string())
}

/// Appends in-memory synthetic recovery turns onto `history` according to `plan`, preserving
/// per-hop cryptographic signatures, real `TurnOriginMeta`, real `created_at_ms`, and the
/// byte-identical user-prefix invariant (never merging into the original `User` message).
///
/// Returns `Some(ChainPlan)` when `plan.tier` is `Tier1AServerChain`.
pub(crate) fn materialize_continuation_turns(
    history: &mut Vec<NodeRecord>,
    thread_id: &str,
    acc: &StreamOutcome,
    plan: &ContinuationPlan,
    fallback_origin: &TurnOriginMeta,
    now_ms: i64,
) -> Option<ChainPlan> {
    match &plan.tier {
        ContinuationTier::Tier1DCleanRetry
        | ContinuationTier::Tier0TransportResume { .. }
        | ContinuationTier::GeminiContinuationToken { .. }
        | ContinuationTier::Stop => None,
        ContinuationTier::Tier1AServerChain {
            previous_id,
            resume_prompt,
        } => {
            append_segments_to_history(
                history,
                thread_id,
                acc,
                resume_prompt,
                fallback_origin,
                now_ms,
            );
            Some(ChainPlan {
                previous_id: previous_id.clone(),
                first_new_index: history.len().saturating_sub(1),
            })
        }
        ContinuationTier::Tier1BCStatelessReplay { resume_prompt } => {
            append_segments_to_history(
                history,
                thread_id,
                acc,
                resume_prompt,
                fallback_origin,
                now_ms,
            );
            None
        }
        ContinuationTier::Tier1DUnsignedCarryover {
            thought_notes,
            attach_to_assistant_reasoning,
        } => {
            append_tier1d_carryover_turns(
                history,
                thread_id,
                acc.origin.as_ref().unwrap_or(fallback_origin),
                thought_notes,
                *attach_to_assistant_reasoning,
                plan.hop_index,
                now_ms,
            );
            None
        }
    }
}

fn append_tier1d_carryover_turns(
    history: &mut Vec<NodeRecord>,
    thread_id: &str,
    origin: &TurnOriginMeta,
    thought_notes: &str,
    attach_to_assistant_reasoning: bool,
    hop_index: u32,
    now_ms: i64,
) {
    let parent_id = history.last().map(|n| n.id.clone());
    let asst_id = format!("continuation-tier1d-asst-{hop_index}");
    if attach_to_assistant_reasoning {
        let meta = json!({
            "origin": origin,
            "thinking_text": thought_notes,
            "replay_reasoning_content": true,
        })
        .to_string();
        history.push(NodeRecord {
            id: asst_id.clone(),
            thread_id: thread_id.to_owned(),
            parent_id,
            role: NodeRole::Assistant,
            content: String::new(),
            provider_meta_json: Some(meta),
            created_at_ms: now_ms,
        });
        history.push(NodeRecord {
            id: format!("continuation-tier1d-user-{hop_index}"),
            thread_id: thread_id.to_owned(),
            parent_id: Some(asst_id),
            role: NodeRole::User,
            content: RESUME_PROMPT_THINKING_SIGNED.to_owned(),
            provider_meta_json: None,
            created_at_ms: now_ms,
        });
        return;
    }
    // Emit placeholder Assistant + separate User turn so role alternation NEVER merges into
    // the original user message (preserving the byte-identical user prefix).
    let meta = json!({ "origin": origin }).to_string();
    history.push(NodeRecord {
        id: asst_id.clone(),
        thread_id: thread_id.to_owned(),
        parent_id,
        role: NodeRole::Assistant,
        content: PLACEHOLDER_ASSISTANT_TEXT.to_owned(),
        provider_meta_json: Some(meta),
        created_at_ms: now_ms,
    });
    let user_prompt = format!(
        "Your previous stream stopped after planning and before emitting the visible answer. Do not re-analyze from scratch; use your prior notes below and write the complete final response now.\n\n[Prior planning notes]\n{thought_notes}"
    );
    history.push(NodeRecord {
        id: format!("continuation-tier1d-user-{hop_index}"),
        thread_id: thread_id.to_owned(),
        parent_id: Some(asst_id),
        role: NodeRole::User,
        content: user_prompt,
        provider_meta_json: None,
        created_at_ms: now_ms,
    });
}

fn append_segments_to_history(
    history: &mut Vec<NodeRecord>,
    thread_id: &str,
    acc: &StreamOutcome,
    final_resume_prompt: &str,
    fallback_origin: &TurnOriginMeta,
    now_ms: i64,
) {
    let segs: Vec<ContinuationSegment> = if acc.continuation_segments.is_empty() {
        vec![ContinuationSegment {
            raw_text: acc.full_text.clone(),
            reasoning_blocks: acc.reasoning_blocks.clone(),
            origin: acc.origin.clone().or_else(|| Some(fallback_origin.clone())),
            resume_prompt: None,
            placeholder_assistant: None,
            thinking_text: (!acc.thinking_text.trim().is_empty())
                .then(|| acc.thinking_text.clone()),
            replay_reasoning_content: false,
            prune_resume_on_commit: false,
            created_at_ms: now_ms,
        }]
    } else {
        acc.continuation_segments.clone()
    };
    let last_idx = segs.len().saturating_sub(1);
    for (seg_i, seg) in segs.iter().enumerate() {
        let parent_id = history.last().map(|n| n.id.clone());
        let asst_id = format!("continuation-seg-{seg_i}-asst");
        let content = if !seg.raw_text.is_empty() {
            seg.raw_text.clone()
        } else if let Some(ph) = seg.placeholder_assistant.as_deref() {
            ph.to_owned()
        } else if has_signed_reasoning(&seg.reasoning_blocks) {
            String::new()
        } else {
            PLACEHOLDER_ASSISTANT_TEXT.to_owned()
        };
        let ts = if seg.created_at_ms > 0 {
            seg.created_at_ms
        } else {
            now_ms
        };
        history.push(NodeRecord {
            id: asst_id.clone(),
            thread_id: thread_id.to_owned(),
            parent_id,
            role: NodeRole::Assistant,
            content,
            provider_meta_json: segment_node_meta(seg, Some(fallback_origin), None),
            created_at_ms: ts,
        });
        let resume = if seg_i == last_idx {
            final_resume_prompt.to_owned()
        } else {
            seg.resume_prompt
                .clone()
                .unwrap_or_else(|| RESUME_PROMPT_INTERRUPTED.to_owned())
        };
        history.push(NodeRecord {
            id: format!("continuation-seg-{seg_i}-user"),
            thread_id: thread_id.to_owned(),
            parent_id: Some(asst_id),
            role: NodeRole::User,
            content: resume,
            provider_meta_json: None,
            created_at_ms: ts,
        });
    }
}

fn hop_has_content(res: &StreamOutcome) -> bool {
    !res.full_text.is_empty()
        || !res.thinking_text.is_empty()
        || !res.reasoning_blocks.is_empty()
        || !res.tool_calls.is_empty()
        || res.provider_response_id.is_some()
}

fn raw_segment_from_outcome(
    res: &StreamOutcome,
    origin: Option<TurnOriginMeta>,
    now_ms: i64,
) -> ContinuationSegment {
    ContinuationSegment {
        raw_text: res.full_text.clone(),
        reasoning_blocks: res.reasoning_blocks.clone(),
        origin,
        resume_prompt: None,
        placeholder_assistant: None,
        thinking_text: (!res.thinking_text.trim().is_empty()).then(|| res.thinking_text.clone()),
        replay_reasoning_content: false,
        prune_resume_on_commit: false,
        created_at_ms: now_ms,
    }
}

fn stamp_plan_on_prev_segment(seg: &mut ContinuationSegment, plan: Option<&ContinuationPlan>) {
    let Some(plan) = plan else {
        return;
    };
    match &plan.tier {
        ContinuationTier::Tier1AServerChain { resume_prompt, .. }
        | ContinuationTier::Tier1BCStatelessReplay { resume_prompt } => {
            seg.resume_prompt = Some(resume_prompt.clone());
        }
        ContinuationTier::Tier1DUnsignedCarryover {
            attach_to_assistant_reasoning,
            ..
        } => {
            seg.prune_resume_on_commit = true;
            seg.replay_reasoning_content = *attach_to_assistant_reasoning;
            if !*attach_to_assistant_reasoning {
                seg.placeholder_assistant = Some(PLACEHOLDER_ASSISTANT_TEXT.to_owned());
            }
            seg.resume_prompt = Some(RESUME_PROMPT_THINKING_SIGNED.to_owned());
        }
        _ => {}
    }
}

/// Records each hop's raw pre-stitched wire segment and bound provenance BEFORE calling
/// `stitch_outcome`, preventing cross-prefix signature concatenation on hops `k >= 2`.
pub(crate) fn record_hop_segment_and_stitch(
    acc_slot: &mut Option<StreamOutcome>,
    mut res: StreamOutcome,
    hop_origin: TurnOriginMeta,
    store_enabled: bool,
    plan: Option<&ContinuationPlan>,
    now_ms: i64,
) -> StreamOutcome {
    let produced = hop_has_content(&res);
    let next_seg = if produced {
        res.origin = Some(hop_origin.clone());
        res.store_enabled = store_enabled;
        Some(raw_segment_from_outcome(&res, Some(hop_origin), now_ms))
    } else {
        None
    };
    match acc_slot.take() {
        Some(mut acc) => {
            if acc.continuation_segments.is_empty() && hop_has_content(&acc) {
                let prev_orig = acc.origin.clone();
                acc.continuation_segments
                    .push(raw_segment_from_outcome(&acc, prev_orig, now_ms));
            }
            if let Some(prev) = acc.continuation_segments.last_mut() {
                stamp_plan_on_prev_segment(prev, plan);
            }
            if let Some(seg) = next_seg {
                acc.continuation_segments.push(seg);
            }
            crate::continuation::stitch_outcome(&mut acc, res);
            acc
        }
        None => {
            if let Some(seg) = next_seg {
                res.continuation_segments.push(seg);
            }
            res
        }
    }
}

/// Prunes unsigned Tier-1D carryover bloat from `segments` before final node commit so 32k
/// plaintext notes are never persisted and re-sent on every subsequent turn.
pub(crate) fn prune_segments_for_commit(segments: &mut Vec<ContinuationSegment>) {
    segments.retain(|seg| {
        !(seg.prune_resume_on_commit
            && seg.raw_text.is_empty()
            && !has_signed_reasoning(&seg.reasoning_blocks))
    });
    for seg in segments.iter_mut() {
        if seg.prune_resume_on_commit {
            seg.resume_prompt = Some(RESUME_PROMPT_THINKING_SIGNED.to_owned());
            seg.thinking_text = None;
            seg.replay_reasoning_content = false;
            seg.prune_resume_on_commit = false;
        }
    }
    if segments.len() <= 1 {
        segments.clear();
    }
}

fn parse_raw_meta_object(raw: Option<&str>) -> Option<serde_json::Map<String, serde_json::Value>> {
    let text = raw?;
    let Ok(val) = serde_json::from_str::<serde_json::Value>(text) else {
        return None;
    };
    val.as_object().cloned()
}

fn expand_single_assistant_segments(
    expanded: &mut Vec<NodeRecord>,
    node: &NodeRecord,
    meta: &ParsedTurnWireMeta,
) {
    let raw_extra = parse_raw_meta_object(node.provider_meta_json.as_deref());
    let last_seg = meta.continuation_segments.len().saturating_sub(1);
    for (seg_i, seg) in meta.continuation_segments.iter().enumerate() {
        let is_last = seg_i == last_seg;
        let asst_id = if is_last {
            node.id.clone()
        } else {
            format!("{}:seg:{seg_i}", node.id)
        };
        let ts = if seg.created_at_ms > 0 {
            seg.created_at_ms
        } else {
            node.created_at_ms
        };
        let content = if !seg.raw_text.is_empty() {
            seg.raw_text.clone()
        } else if let Some(ph) = seg.placeholder_assistant.as_deref() {
            ph.to_owned()
        } else {
            String::new()
        };
        let seg_meta = segment_node_meta(
            seg,
            meta.origin.as_ref(),
            is_last.then_some(raw_extra.as_ref()).flatten(),
        );
        expanded.push(NodeRecord {
            id: asst_id.clone(),
            thread_id: node.thread_id.clone(),
            parent_id: expanded.last().map(|p| p.id.clone()),
            role: NodeRole::Assistant,
            content,
            provider_meta_json: seg_meta,
            created_at_ms: ts,
        });
        if !is_last {
            expanded.push(NodeRecord {
                id: format!("{}:resume:{seg_i}", node.id),
                thread_id: node.thread_id.clone(),
                parent_id: Some(asst_id),
                role: NodeRole::User,
                content: seg
                    .resume_prompt
                    .clone()
                    .unwrap_or_else(|| RESUME_PROMPT_INTERRUPTED.to_owned()),
                provider_meta_json: None,
                created_at_ms: ts,
            });
        }
    }
}

/// Expands committed multi-hop `Assistant` nodes carrying `continuation_segments` (`len >= 2`)
/// into `[Assistant(hop0), User(resume0), Assistant(hop1), ...]` for faithful turn `N+1` replay,
/// adjusting `chain_skip` to the corresponding expanded index. Zero-allocation fast path when
/// no node in `history` carries `continuation_segments`.
#[must_use]
pub(crate) fn expand_continuation_segments_with_skip(
    history: &[NodeRecord],
    chain_skip: usize,
) -> (Cow<'_, [NodeRecord]>, usize) {
    let any_multi = history.iter().any(|n| {
        n.role == NodeRole::Assistant
            && n.provider_meta_json
                .as_deref()
                .is_some_and(|raw| raw.contains("\"continuation_segments\""))
    });
    if !any_multi {
        return (Cow::Borrowed(history), chain_skip);
    }
    let mut expanded = Vec::with_capacity(history.len() + 4);
    let mut mapped_skip = 0_usize;
    for (idx, node) in history.iter().enumerate() {
        if idx == chain_skip {
            mapped_skip = expanded.len();
        }
        if node.role != NodeRole::Assistant {
            expanded.push(node.clone());
            continue;
        }
        let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
        if meta.continuation_segments.len() < 2 {
            expanded.push(node.clone());
            continue;
        }
        expand_single_assistant_segments(&mut expanded, node, &meta);
    }
    if chain_skip >= history.len() {
        mapped_skip = expanded.len();
    }
    (Cow::Owned(expanded), mapped_skip)
}

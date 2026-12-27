//! Thread-level binary snapshot record codecs: steering messages, checkpoints, todos,
//! background tasks, goals, grounding, chat files, thread summaries, and search hits.

use crate::{
    BackgroundTaskRecord, BistreResult, ChatFile, CheckpointMetadata, GroundingSource, MoneyMicros,
    NodeGrounding, SearchHit, SteeringMessage, ThreadGoal, ThreadNodeSummary, TodoItemRecord,
    TodoProofLink,
};

use super::super::history::{decode_node_role, encode_node_role};
use super::super::{BinReader, BinWriter, decode_err};
use super::{
    decode_background_task_status, decode_goal_status, decode_steering_lane,
    decode_todo_proof_kind, decode_todo_status, encode_background_task_status, encode_goal_status,
    encode_steering_lane, encode_todo_proof_kind, encode_todo_status, read_opt_i32, read_opt_i64,
    write_len, write_opt_i32, write_opt_i64,
};

pub(crate) fn write_steering_message(
    w: &mut BinWriter<'_>,
    s: &SteeringMessage,
) -> BistreResult<()> {
    w.write_str(&s.id)?;
    w.write_str(&s.thread_id)?;
    w.write_opt_str(s.run_id.as_deref())?;
    w.write_str(&s.content)?;
    w.write_str(&s.attachments_json)?;
    w.write_str(&s.status)?;
    w.write_u8(encode_steering_lane(s.lane));
    w.write_i64(s.created_at_ms);
    Ok(())
}

pub(crate) fn read_steering_message(r: &mut BinReader<'_>) -> BistreResult<SteeringMessage> {
    Ok(SteeringMessage {
        id: r.read_string()?,
        thread_id: r.read_string()?,
        run_id: r.read_opt_string()?,
        content: r.read_string()?,
        attachments_json: r.read_string()?,
        status: r.read_string()?,
        lane: decode_steering_lane(r.read_u8()?)?,
        created_at_ms: r.read_i64()?,
    })
}

pub(crate) fn write_opt_steering_message(
    w: &mut BinWriter<'_>,
    opt: Option<&SteeringMessage>,
) -> BistreResult<()> {
    let Some(s) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_steering_message(w, s)
}

pub(crate) fn read_opt_steering_message(
    r: &mut BinReader<'_>,
) -> BistreResult<Option<SteeringMessage>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(read_steering_message(r)?)),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_steering_messages(
    w: &mut BinWriter<'_>,
    items: &[SteeringMessage],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for s in items {
        write_steering_message(w, s)?;
    }
    Ok(())
}

pub(crate) fn read_steering_messages(r: &mut BinReader<'_>) -> BistreResult<Vec<SteeringMessage>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(read_steering_message(r)?);
    }
    Ok(out)
}

pub(crate) fn write_checkpoints(
    w: &mut BinWriter<'_>,
    items: &[CheckpointMetadata],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for c in items {
        w.write_str(&c.id)?;
        w.write_str(&c.thread_id)?;
        w.write_opt_str(c.run_id.as_deref())?;
        w.write_opt_str(c.node_id.as_deref())?;
        w.write_str(&c.file_path)?;
        w.write_str(&c.before_blake3)?;
        w.write_str(&c.after_blake3)?;
        w.write_u64(c.pre_image_bytes);
        w.write_i64(c.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_checkpoints(r: &mut BinReader<'_>) -> BistreResult<Vec<CheckpointMetadata>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(512));
    for _ in 0..count {
        out.push(CheckpointMetadata {
            id: r.read_string()?,
            thread_id: r.read_string()?,
            run_id: r.read_opt_string()?,
            node_id: r.read_opt_string()?,
            file_path: r.read_string()?,
            before_blake3: r.read_string()?,
            after_blake3: r.read_string()?,
            pre_image_bytes: r.read_u64()?,
            created_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_todos(w: &mut BinWriter<'_>, items: &[TodoItemRecord]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for t in items {
        w.write_str(&t.id)?;
        w.write_str(&t.thread_id)?;
        w.write_str(&t.title)?;
        w.write_str(&t.details)?;
        w.write_u8(encode_todo_status(t.status));
        w.write_u8(t.priority);
        w.write_i64(t.position);
        w.write_opt_str(t.created_at_node_id.as_deref())?;
        w.write_opt_str(t.completed_at_node_id.as_deref())?;
        write_len(w, t.proof_links.len())?;
        for p in &t.proof_links {
            w.write_u8(encode_todo_proof_kind(p.kind));
            w.write_str(&p.target)?;
            w.write_opt_str(p.label.as_deref())?;
        }
        w.write_i64(t.created_at_ms);
        w.write_i64(t.updated_at_ms);
    }
    Ok(())
}

pub(crate) fn read_todos(r: &mut BinReader<'_>) -> BistreResult<Vec<TodoItemRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(512));
    for _ in 0..count {
        let id = r.read_string()?;
        let thread_id = r.read_string()?;
        let title = r.read_string()?;
        let details = r.read_string()?;
        let status = decode_todo_status(r.read_u8()?)?;
        let priority = r.read_u8()?;
        let position = r.read_i64()?;
        let created_at_node_id = r.read_opt_string()?;
        let completed_at_node_id = r.read_opt_string()?;
        let proof_count = r.read_count()?;
        let mut proof_links = Vec::with_capacity(proof_count.min(32));
        for _ in 0..proof_count {
            proof_links.push(TodoProofLink {
                kind: decode_todo_proof_kind(r.read_u8()?)?,
                target: r.read_string()?,
                label: r.read_opt_string()?,
            });
        }
        out.push(TodoItemRecord {
            id,
            thread_id,
            title,
            details,
            status,
            priority,
            position,
            created_at_node_id,
            completed_at_node_id,
            proof_links,
            created_at_ms: r.read_i64()?,
            updated_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

/// Encodes a single [`BackgroundTaskRecord`] into `w` using the canonical binary wire layout.
pub fn write_background_task(w: &mut BinWriter<'_>, b: &BackgroundTaskRecord) -> BistreResult<()> {
    w.write_str(&b.id)?;
    w.write_str(&b.thread_id)?;
    w.write_opt_str(b.run_id.as_deref())?;
    w.write_str(&b.label)?;
    w.write_str(&b.command)?;
    w.write_u8(encode_background_task_status(b.status));
    w.write_bool(b.is_daemon);
    write_opt_i32(w, b.exit_code);
    w.write_str(&b.output_tail)?;
    w.write_opt_str(b.output_overflow_path.as_deref())?;
    w.write_i64(b.started_at_ms);
    write_opt_i64(w, b.finished_at_ms);
    Ok(())
}

pub(crate) fn read_background_task(r: &mut BinReader<'_>) -> BistreResult<BackgroundTaskRecord> {
    Ok(BackgroundTaskRecord {
        id: r.read_string()?,
        thread_id: r.read_string()?,
        run_id: r.read_opt_string()?,
        label: r.read_string()?,
        command: r.read_string()?,
        status: decode_background_task_status(r.read_u8()?)?,
        is_daemon: r.read_bool()?,
        exit_code: read_opt_i32(r)?,
        output_tail: r.read_string()?,
        output_overflow_path: r.read_opt_string()?,
        started_at_ms: r.read_i64()?,
        finished_at_ms: read_opt_i64(r)?,
    })
}

pub(crate) fn write_opt_background_task(
    w: &mut BinWriter<'_>,
    opt: Option<&BackgroundTaskRecord>,
) -> BistreResult<()> {
    let Some(b) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_background_task(w, b)
}

pub(crate) fn read_opt_background_task(
    r: &mut BinReader<'_>,
) -> BistreResult<Option<BackgroundTaskRecord>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(read_background_task(r)?)),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_background_tasks(
    w: &mut BinWriter<'_>,
    items: &[BackgroundTaskRecord],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for b in items {
        write_background_task(w, b)?;
    }
    Ok(())
}

pub(crate) fn read_background_tasks(
    r: &mut BinReader<'_>,
) -> BistreResult<Vec<BackgroundTaskRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(read_background_task(r)?);
    }
    Ok(out)
}

pub(crate) fn write_opt_goal(w: &mut BinWriter<'_>, opt: Option<&ThreadGoal>) -> BistreResult<()> {
    let Some(g) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    w.write_str(&g.objective)?;
    w.write_bool(g.completed);
    w.write_str(&g.summary)?;
    w.write_str(&g.verification)?;
    w.write_u8(encode_goal_status(g.status));
    w.write_u32(g.check_count);
    w.write_u32(g.max_checks);
    w.write_i64(g.updated_at_ms);
    Ok(())
}

pub(crate) fn read_opt_goal(r: &mut BinReader<'_>) -> BistreResult<Option<ThreadGoal>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(ThreadGoal {
            objective: r.read_string()?,
            completed: r.read_bool()?,
            summary: r.read_string()?,
            verification: r.read_string()?,
            status: decode_goal_status(r.read_u8()?)?,
            check_count: r.read_u32()?,
            max_checks: r.read_u32()?,
            updated_at_ms: r.read_i64()?,
        })),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_grounding(w: &mut BinWriter<'_>, items: &[NodeGrounding]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for g in items {
        w.write_str(&g.node_id)?;
        write_len(w, g.sources.len())?;
        for s in &g.sources {
            w.write_str(&s.url)?;
            w.write_str(&s.title)?;
            w.write_opt_str(s.cited_text.as_deref())?;
        }
    }
    Ok(())
}

pub(crate) fn read_grounding(r: &mut BinReader<'_>) -> BistreResult<Vec<NodeGrounding>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        let node_id = r.read_string()?;
        let src_count = r.read_count()?;
        let mut sources = Vec::with_capacity(src_count.min(64));
        for _ in 0..src_count {
            sources.push(GroundingSource {
                url: r.read_string()?,
                title: r.read_string()?,
                cited_text: r.read_opt_string()?,
            });
        }
        out.push(NodeGrounding { node_id, sources });
    }
    Ok(out)
}

pub(crate) fn write_chat_files(w: &mut BinWriter<'_>, items: &[ChatFile]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for f in items {
        w.write_str(&f.node_id)?;
        w.write_bool(f.from_user);
        w.write_str(&f.name)?;
        w.write_str(&f.mime_type)?;
        w.write_u64(f.size_bytes);
        w.write_str(&f.blob_rel_path)?;
        w.write_i64(f.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_chat_files(r: &mut BinReader<'_>) -> BistreResult<Vec<ChatFile>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(512));
    for _ in 0..count {
        out.push(ChatFile {
            node_id: r.read_string()?,
            from_user: r.read_bool()?,
            name: r.read_string()?,
            mime_type: r.read_string()?,
            size_bytes: r.read_u64()?,
            blob_rel_path: r.read_string()?,
            created_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_thread_node_summary(
    w: &mut BinWriter<'_>,
    s: &ThreadNodeSummary,
) -> BistreResult<()> {
    w.write_str(&s.thread_id)?;
    w.write_u64(s.total_nodes);
    w.write_u64(s.user_turns);
    w.write_u64(s.assistant_turns);
    w.write_u64(s.pinned_count);
    w.write_u64(s.total_input_tokens);
    w.write_u64(s.total_output_tokens);
    w.write_i64(s.settled_cost_micros.as_micros());
    w.write_i64(s.history_rev);
    Ok(())
}

pub(crate) fn read_thread_node_summary(r: &mut BinReader<'_>) -> BistreResult<ThreadNodeSummary> {
    Ok(ThreadNodeSummary {
        thread_id: r.read_string()?,
        total_nodes: r.read_u64()?,
        user_turns: r.read_u64()?,
        assistant_turns: r.read_u64()?,
        pinned_count: r.read_u64()?,
        total_input_tokens: r.read_u64()?,
        total_output_tokens: r.read_u64()?,
        settled_cost_micros: MoneyMicros::from_micros(r.read_i64()?),
        history_rev: r.read_i64()?,
    })
}

pub(crate) fn write_opt_thread_summary(
    w: &mut BinWriter<'_>,
    opt: Option<&ThreadNodeSummary>,
) -> BistreResult<()> {
    let Some(s) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_thread_node_summary(w, s)
}

pub(crate) fn read_opt_thread_summary(
    r: &mut BinReader<'_>,
) -> BistreResult<Option<ThreadNodeSummary>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(read_thread_node_summary(r)?)),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_opt_search_hits(
    w: &mut BinWriter<'_>,
    opt: Option<&[SearchHit]>,
) -> BistreResult<()> {
    let Some(hits) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_len(w, hits.len())?;
    for h in hits {
        w.write_str(&h.node_id)?;
        w.write_str(&h.thread_id)?;
        w.write_str(&h.thread_title)?;
        w.write_str(&h.workspace_id)?;
        w.write_u8(encode_node_role(h.role));
        w.write_str(&h.snippet)?;
        write_len(w, h.highlight_ranges.len())?;
        for r in &h.highlight_ranges {
            w.write_u32(r.start);
            w.write_u32(r.end);
        }
        w.write_i64(h.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_opt_search_hits(r: &mut BinReader<'_>) -> BistreResult<Option<Vec<SearchHit>>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => {
            let count = r.read_count()?;
            let mut out = Vec::with_capacity(count.min(256));
            for _ in 0..count {
                let node_id = r.read_string()?;
                let thread_id = r.read_string()?;
                let thread_title = r.read_string()?;
                let workspace_id = r.read_string()?;
                let role = decode_node_role(r.read_u8()?);
                let snippet = r.read_string()?;
                let range_count = r.read_count()?;
                let mut highlight_ranges = Vec::with_capacity(range_count.min(64));
                for _ in 0..range_count {
                    highlight_ranges.push(crate::SearchHighlightRange {
                        start: r.read_u32()?,
                        end: r.read_u32()?,
                    });
                }
                out.push(SearchHit {
                    node_id,
                    thread_id,
                    thread_title,
                    workspace_id,
                    role,
                    snippet,
                    highlight_ranges,
                    created_at_ms: r.read_i64()?,
                });
            }
            Ok(Some(out))
        }
        _ => Err(decode_err()),
    }
}

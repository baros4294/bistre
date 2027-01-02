//! Thread-level binary snapshot record codecs: steering messages, checkpoints, todos,
//! background tasks, goals, grounding, chat files, thread summaries, and search hits.

use crate::{
    BackgroundTaskRecord, BistreResult, ChatFile, CheckpointMetadata, GroundingSource, MoneyMicros,
    NodeGrounding, SearchHit, SteeringMessage, ThreadGoal, ThreadNodeSummary, TodoItemRecord,
    TodoProofLink,
};

use super::super::history::{decode_node_role, encode_node_role};
use super::super::{BinReader, BinWriter, WireErr, WireResult, frame_len_err};
use super::{
    decode_background_task_status, decode_goal_status, decode_steering_lane,
    decode_todo_proof_kind, decode_todo_status, encode_background_task_status, encode_goal_status,
    encode_steering_lane, encode_todo_proof_kind, encode_todo_status,
};

pub(crate) fn write_steering_message(w: &mut BinWriter<'_>, s: &SteeringMessage) -> WireResult<()> {
    w.str(&s.id)?;
    w.str(&s.thread_id)?;
    w.opt_str(s.run_id.as_deref())?;
    w.str(&s.content)?;
    w.str(&s.attachments_json)?;
    w.str(&s.status)?;
    w.write_u8(encode_steering_lane(s.lane));
    w.write_i64(s.created_at_ms);
    Ok(())
}

pub(crate) fn read_steering_message(r: &mut BinReader<'_>) -> WireResult<SteeringMessage> {
    Ok(SteeringMessage {
        id: r.string()?,
        thread_id: r.string()?,
        run_id: r.opt_string()?,
        content: r.string()?,
        attachments_json: r.string()?,
        status: r.string()?,
        lane: decode_steering_lane(r.u8()?)?,
        created_at_ms: r.i64()?,
    })
}

pub(crate) fn write_opt_steering_message(
    w: &mut BinWriter<'_>,
    opt: Option<&SteeringMessage>,
) -> WireResult<()> {
    let Some(s) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_steering_message(w, s)
}

pub(crate) fn read_opt_steering_message(
    r: &mut BinReader<'_>,
) -> WireResult<Option<SteeringMessage>> {
    match r.u8()? {
        0 => Ok(None),
        1 => read_steering_message(r).map(Some),
        _ => Err(WireErr),
    }
}

pub(crate) fn write_steering_messages(
    w: &mut BinWriter<'_>,
    items: &[SteeringMessage],
) -> WireResult<()> {
    w.slice(items, write_steering_message)
}

pub(crate) fn read_steering_messages(r: &mut BinReader<'_>) -> WireResult<Vec<SteeringMessage>> {
    r.vec_capped(256, read_steering_message)
}

pub(crate) fn write_checkpoints(
    w: &mut BinWriter<'_>,
    items: &[CheckpointMetadata],
) -> WireResult<()> {
    w.slice(items, |w, c| {
        w.str(&c.id)?;
        w.str(&c.thread_id)?;
        w.opt_str(c.run_id.as_deref())?;
        w.opt_str(c.node_id.as_deref())?;
        w.str(&c.file_path)?;
        w.str(&c.before_blake3)?;
        w.str(&c.after_blake3)?;
        w.write_u64(c.pre_image_bytes);
        w.write_i64(c.created_at_ms);
        Ok(())
    })
}

pub(crate) fn read_checkpoints(r: &mut BinReader<'_>) -> WireResult<Vec<CheckpointMetadata>> {
    r.vec_capped(512, |r| {
        Ok(CheckpointMetadata {
            id: r.string()?,
            thread_id: r.string()?,
            run_id: r.opt_string()?,
            node_id: r.opt_string()?,
            file_path: r.string()?,
            before_blake3: r.string()?,
            after_blake3: r.string()?,
            pre_image_bytes: r.u64()?,
            created_at_ms: r.i64()?,
        })
    })
}

fn write_todo_item_wire(w: &mut BinWriter<'_>, t: &TodoItemRecord) -> WireResult<()> {
    w.str(&t.id)?;
    w.str(&t.thread_id)?;
    w.str(&t.title)?;
    w.str(&t.details)?;
    w.write_u8(encode_todo_status(t.status));
    w.write_u8(t.priority);
    w.write_i64(t.position);
    w.opt_str(t.created_at_node_id.as_deref())?;
    w.opt_str(t.completed_at_node_id.as_deref())?;
    w.slice(&t.proof_links, |w, p| {
        w.write_u8(encode_todo_proof_kind(p.kind));
        w.str(&p.target)?;
        w.opt_str(p.label.as_deref())
    })?;
    w.write_i64(t.created_at_ms);
    w.write_i64(t.updated_at_ms);
    Ok(())
}

/// Encodes a single [`TodoItemRecord`] into `w` using the canonical `u8`-tagged wire layout.
pub fn write_todo_item(w: &mut BinWriter<'_>, t: &TodoItemRecord) -> BistreResult<()> {
    write_todo_item_wire(w, t).map_err(|_| frame_len_err())
}

pub(crate) fn write_todos(w: &mut BinWriter<'_>, items: &[TodoItemRecord]) -> WireResult<()> {
    w.slice(items, write_todo_item_wire)
}

pub(crate) fn read_todos(r: &mut BinReader<'_>) -> WireResult<Vec<TodoItemRecord>> {
    r.vec_capped(512, |r| {
        let id = r.string()?;
        let thread_id = r.string()?;
        let title = r.string()?;
        let details = r.string()?;
        let status = decode_todo_status(r.u8()?)?;
        let priority = r.u8()?;
        let position = r.i64()?;
        let created_at_node_id = r.opt_string()?;
        let completed_at_node_id = r.opt_string()?;
        let proof_links = r.vec_capped(32, |r| {
            Ok(TodoProofLink {
                kind: decode_todo_proof_kind(r.u8()?)?,
                target: r.string()?,
                label: r.opt_string()?,
            })
        })?;
        Ok(TodoItemRecord {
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
            created_at_ms: r.i64()?,
            updated_at_ms: r.i64()?,
        })
    })
}

fn write_background_task_wire(w: &mut BinWriter<'_>, b: &BackgroundTaskRecord) -> WireResult<()> {
    w.str(&b.id)?;
    w.str(&b.thread_id)?;
    w.opt_str(b.run_id.as_deref())?;
    w.str(&b.label)?;
    w.str(&b.command)?;
    w.write_u8(encode_background_task_status(b.status));
    w.write_bool(b.is_daemon);
    w.write_opt_i32(b.exit_code);
    w.str(&b.output_tail)?;
    w.opt_str(b.output_overflow_path.as_deref())?;
    w.write_i64(b.started_at_ms);
    w.write_opt_i64(b.finished_at_ms);
    Ok(())
}

/// Encodes a single [`BackgroundTaskRecord`] into `w` using the canonical binary wire layout.
pub fn write_background_task(w: &mut BinWriter<'_>, b: &BackgroundTaskRecord) -> BistreResult<()> {
    write_background_task_wire(w, b).map_err(|_| frame_len_err())
}

pub(crate) fn read_background_task(r: &mut BinReader<'_>) -> WireResult<BackgroundTaskRecord> {
    Ok(BackgroundTaskRecord {
        id: r.string()?,
        thread_id: r.string()?,
        run_id: r.opt_string()?,
        label: r.string()?,
        command: r.string()?,
        status: decode_background_task_status(r.u8()?)?,
        is_daemon: r.bool()?,
        exit_code: r.opt_i32()?,
        output_tail: r.string()?,
        output_overflow_path: r.opt_string()?,
        started_at_ms: r.i64()?,
        finished_at_ms: r.opt_i64()?,
    })
}

pub(crate) fn write_opt_background_task(
    w: &mut BinWriter<'_>,
    opt: Option<&BackgroundTaskRecord>,
) -> WireResult<()> {
    let Some(b) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_background_task_wire(w, b)
}

pub(crate) fn read_opt_background_task(
    r: &mut BinReader<'_>,
) -> WireResult<Option<BackgroundTaskRecord>> {
    match r.u8()? {
        0 => Ok(None),
        1 => read_background_task(r).map(Some),
        _ => Err(WireErr),
    }
}

pub(crate) fn write_background_tasks(
    w: &mut BinWriter<'_>,
    items: &[BackgroundTaskRecord],
) -> WireResult<()> {
    w.slice(items, write_background_task_wire)
}

pub(crate) fn read_background_tasks(
    r: &mut BinReader<'_>,
) -> WireResult<Vec<BackgroundTaskRecord>> {
    r.vec_capped(256, read_background_task)
}

pub(crate) fn write_opt_goal(w: &mut BinWriter<'_>, opt: Option<&ThreadGoal>) -> WireResult<()> {
    let Some(g) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    w.str(&g.objective)?;
    w.write_bool(g.completed);
    w.str(&g.summary)?;
    w.str(&g.verification)?;
    w.write_u8(encode_goal_status(g.status));
    w.write_u32(g.check_count);
    w.write_u32(g.max_checks);
    w.write_i64(g.updated_at_ms);
    Ok(())
}

pub(crate) fn read_opt_goal(r: &mut BinReader<'_>) -> WireResult<Option<ThreadGoal>> {
    match r.u8()? {
        0 => Ok(None),
        1 => Ok(Some(ThreadGoal {
            objective: r.string()?,
            completed: r.bool()?,
            summary: r.string()?,
            verification: r.string()?,
            status: decode_goal_status(r.u8()?)?,
            check_count: r.u32()?,
            max_checks: r.u32()?,
            updated_at_ms: r.i64()?,
        })),
        _ => Err(WireErr),
    }
}

pub(crate) fn write_grounding(w: &mut BinWriter<'_>, items: &[NodeGrounding]) -> WireResult<()> {
    w.slice(items, |w, g| {
        w.str(&g.node_id)?;
        w.slice(&g.sources, |w, s| {
            w.str(&s.url)?;
            w.str(&s.title)?;
            w.opt_str(s.cited_text.as_deref())
        })
    })
}

pub(crate) fn read_grounding(r: &mut BinReader<'_>) -> WireResult<Vec<NodeGrounding>> {
    r.vec_capped(256, |r| {
        let node_id = r.string()?;
        let sources = r.vec_capped(64, |r| {
            Ok(GroundingSource {
                url: r.string()?,
                title: r.string()?,
                cited_text: r.opt_string()?,
            })
        })?;
        Ok(NodeGrounding { node_id, sources })
    })
}

pub(crate) fn write_chat_files(w: &mut BinWriter<'_>, items: &[ChatFile]) -> WireResult<()> {
    w.slice(items, |w, f| {
        w.str(&f.node_id)?;
        w.write_bool(f.from_user);
        w.str(&f.name)?;
        w.str(&f.mime_type)?;
        w.write_u64(f.size_bytes);
        w.str(&f.blob_rel_path)?;
        w.write_i64(f.created_at_ms);
        Ok(())
    })
}

pub(crate) fn read_chat_files(r: &mut BinReader<'_>) -> WireResult<Vec<ChatFile>> {
    r.vec_capped(512, |r| {
        Ok(ChatFile {
            node_id: r.string()?,
            from_user: r.bool()?,
            name: r.string()?,
            mime_type: r.string()?,
            size_bytes: r.u64()?,
            blob_rel_path: r.string()?,
            created_at_ms: r.i64()?,
        })
    })
}

pub(crate) fn write_thread_node_summary(
    w: &mut BinWriter<'_>,
    s: &ThreadNodeSummary,
) -> WireResult<()> {
    w.str(&s.thread_id)?;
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

pub(crate) fn read_thread_node_summary(r: &mut BinReader<'_>) -> WireResult<ThreadNodeSummary> {
    Ok(ThreadNodeSummary {
        thread_id: r.string()?,
        total_nodes: r.u64()?,
        user_turns: r.u64()?,
        assistant_turns: r.u64()?,
        pinned_count: r.u64()?,
        total_input_tokens: r.u64()?,
        total_output_tokens: r.u64()?,
        settled_cost_micros: MoneyMicros::from_micros(r.i64()?),
        history_rev: r.i64()?,
    })
}

pub(crate) fn write_opt_thread_summary(
    w: &mut BinWriter<'_>,
    opt: Option<&ThreadNodeSummary>,
) -> WireResult<()> {
    let Some(s) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_thread_node_summary(w, s)
}

pub(crate) fn read_opt_thread_summary(
    r: &mut BinReader<'_>,
) -> WireResult<Option<ThreadNodeSummary>> {
    match r.u8()? {
        0 => Ok(None),
        1 => read_thread_node_summary(r).map(Some),
        _ => Err(WireErr),
    }
}

fn write_search_hits_wire(w: &mut BinWriter<'_>, hits: &[SearchHit]) -> WireResult<()> {
    w.slice(hits, |w, h| {
        w.str(&h.node_id)?;
        w.str(&h.thread_id)?;
        w.str(&h.thread_title)?;
        w.str(&h.workspace_id)?;
        w.write_u8(encode_node_role(h.role));
        w.str(&h.snippet)?;
        w.slice(&h.highlight_ranges, |w, r| {
            w.write_u32(r.start);
            w.write_u32(r.end);
            Ok(())
        })?;
        w.write_i64(h.created_at_ms);
        Ok(())
    })
}

/// Encodes a slice of [`SearchHit`] records into `w` using the canonical `u8`-tagged wire layout.
pub fn write_search_hits(w: &mut BinWriter<'_>, hits: &[SearchHit]) -> BistreResult<()> {
    write_search_hits_wire(w, hits).map_err(|_| frame_len_err())
}

pub(crate) fn write_opt_search_hits(
    w: &mut BinWriter<'_>,
    opt: Option<&[SearchHit]>,
) -> WireResult<()> {
    let Some(hits) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_search_hits_wire(w, hits)
}

pub(crate) fn read_opt_search_hits(r: &mut BinReader<'_>) -> WireResult<Option<Vec<SearchHit>>> {
    match r.u8()? {
        0 => Ok(None),
        1 => r
            .vec_capped(256, |r| {
                let node_id = r.string()?;
                let thread_id = r.string()?;
                let thread_title = r.string()?;
                let workspace_id = r.string()?;
                let role = decode_node_role(r.u8()?);
                let snippet = r.string()?;
                let highlight_ranges = r.vec_capped(64, |r| {
                    Ok(crate::SearchHighlightRange {
                        start: r.u32()?,
                        end: r.u32()?,
                    })
                })?;
                Ok(SearchHit {
                    node_id,
                    thread_id,
                    thread_title,
                    workspace_id,
                    role,
                    snippet,
                    highlight_ranges,
                    created_at_ms: r.i64()?,
                })
            })
            .map(Some),
        _ => Err(WireErr),
    }
}

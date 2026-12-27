//! Compact little-endian binary wire encoder for hot non-delta [`EngineEvent`] variants
//! pushed across the FFI event stream (`EventFrame` `kind = 4`).
//!
//! Frame layout:
//! - `u8` wire version (`1`)
//! - `u8` opcode (`1..=9`)
//! - `opt_u64` `event_seq`
//! - `opt_u64` `daemon_epoch`
//! - opcode-specific body

use bistre_protocol::{
    BinWriter, BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRecord,
    project_node_meta_single_pass, write_background_task,
};

pub(crate) const HOT_EVENT_WIRE_VERSION: u8 = 1;

pub(crate) const OP_RUN_STARTED: u8 = 1;
pub(crate) const OP_RUN_FINISHED: u8 = 2;
pub(crate) const OP_NODE_COMMITTED: u8 = 3;
pub(crate) const OP_TOOL_EXECUTION_UPDATED: u8 = 4;
pub(crate) const OP_DIAGNOSTIC_RAISED: u8 = 5;
pub(crate) const OP_DRAFT_SAVED: u8 = 6;
pub(crate) const OP_STEERING_QUEUE_CHANGED: u8 = 7;
pub(crate) const OP_CONTEXT_STATE_INVALIDATED: u8 = 8;
pub(crate) const OP_EVENT_STREAM_RESTORED: u8 = 9;
pub(crate) const OP_BACKGROUND_TASK_UPDATED: u8 = 10;

fn write_header(
    w: &mut BinWriter<'_>,
    opcode: u8,
    event_seq: Option<u64>,
    daemon_epoch: Option<u64>,
) {
    w.write_u8(HOT_EVENT_WIRE_VERSION);
    w.write_u8(opcode);
    w.write_opt_u64(event_seq);
    w.write_opt_u64(daemon_epoch);
}

fn write_count(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let count = u32::try_from(len)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "event_bin_len"))?;
    w.write_u32(count);
    Ok(())
}

fn write_projected_node(w: &mut BinWriter<'_>, node: &NodeRecord) -> BistreResult<()> {
    let projected = project_node_meta_single_pass(node.provider_meta_json.as_deref());
    w.write_str(&node.id)?;
    w.write_str(&node.thread_id)?;
    w.write_opt_str(node.parent_id.as_deref())?;
    w.write_str(node.role.as_str())?;
    w.write_str(&node.content)?;
    w.write_opt_str(projected.slim_meta_json.as_deref())?;
    w.write_i64(node.created_at_ms);
    write_count(w, projected.attachments.len())?;
    for a in &projected.attachments {
        w.write_str(&a.name)?;
        w.write_str(&a.mime_type)?;
        w.write_u64(a.size_bytes);
        w.write_str(&a.blob_rel_path)?;
    }
    write_count(w, projected.context_chips.len())?;
    for c in &projected.context_chips {
        w.write_str(c.kind.as_str())?;
        w.write_str(&c.target)?;
        w.write_str(&c.label)?;
        w.write_bool(c.truncated);
    }
    w.write_bool(projected.interrupted);
    w.write_bool(projected.truncated);
    Ok(())
}

/// Encodes one of the 9 hot non-delta [`EngineEvent`] variants into compact little-endian
/// binary bytes. Returns `None` for cold/rare variants that remain on JSON `EventFrame::json`.
pub(crate) fn try_encode_hot_event_bin(
    event: &EngineEvent,
    event_seq: Option<u64>,
    daemon_epoch: Option<u64>,
) -> Option<BistreResult<Vec<u8>>> {
    let mut out = Vec::with_capacity(128);
    let mut w = BinWriter::new(&mut out);
    let res = match event {
        EngineEvent::RunStarted { thread_id, node_id } => {
            write_header(&mut w, OP_RUN_STARTED, event_seq, daemon_epoch);
            w.write_str(thread_id).and_then(|()| w.write_str(node_id))
        }
        EngineEvent::RunFinished {
            thread_id,
            node_id,
            cancelled,
            failed,
        } => {
            write_header(&mut w, OP_RUN_FINISHED, event_seq, daemon_epoch);
            w.write_str(thread_id)
                .and_then(|()| w.write_str(node_id))
                .map(|()| {
                    let flags = u8::from(*cancelled) | (u8::from(*failed) << 1);
                    w.write_u8(flags);
                })
        }
        EngineEvent::NodeCommitted { node } => {
            write_header(&mut w, OP_NODE_COMMITTED, event_seq, daemon_epoch);
            write_projected_node(&mut w, node)
        }
        EngineEvent::ToolExecutionUpdated {
            thread_id,
            run_id,
            call_id,
            tool_name,
            arguments_json,
            risk_tier,
            status,
            summary,
            output_text,
            diff_text,
            checkpoint_id,
            duration_ms,
        } => {
            write_header(&mut w, OP_TOOL_EXECUTION_UPDATED, event_seq, daemon_epoch);
            (|| -> BistreResult<()> {
                w.write_str(thread_id)?;
                w.write_str(run_id)?;
                w.write_str(call_id)?;
                w.write_str(tool_name)?;
                w.write_str(arguments_json)?;
                w.write_u8(risk_tier.as_u8());
                w.write_str(status)?;
                w.write_str(summary)?;
                w.write_str(output_text)?;
                w.write_opt_str(diff_text.as_deref())?;
                w.write_opt_str(checkpoint_id.as_deref())?;
                w.write_i64(*duration_ms);
                Ok(())
            })()
        }
        EngineEvent::DiagnosticRaised { key, detail_code } => {
            write_header(&mut w, OP_DIAGNOSTIC_RAISED, event_seq, daemon_epoch);
            w.write_str(key.as_key())
                .and_then(|()| w.write_opt_str(detail_code.as_deref()))
        }
        EngineEvent::DraftSaved {
            thread_id,
            updated_at_ms,
        } => {
            write_header(&mut w, OP_DRAFT_SAVED, event_seq, daemon_epoch);
            w.write_str(thread_id).map(|()| w.write_i64(*updated_at_ms))
        }
        EngineEvent::SteeringQueueChanged {
            thread_id,
            pending_count,
        } => {
            write_header(&mut w, OP_STEERING_QUEUE_CHANGED, event_seq, daemon_epoch);
            w.write_str(thread_id).map(|()| w.write_u32(*pending_count))
        }
        EngineEvent::ContextStateInvalidated { thread_id, domain } => {
            write_header(
                &mut w,
                OP_CONTEXT_STATE_INVALIDATED,
                event_seq,
                daemon_epoch,
            );
            w.write_opt_str(thread_id.as_deref())
                .and_then(|()| w.write_str(domain))
        }
        EngineEvent::EventStreamRestored => {
            write_header(&mut w, OP_EVENT_STREAM_RESTORED, event_seq, daemon_epoch);
            Ok(())
        }
        EngineEvent::BackgroundTaskUpdated { task } => {
            write_header(&mut w, OP_BACKGROUND_TASK_UPDATED, event_seq, daemon_epoch);
            write_background_task(&mut w, task)
        }
        _ => return None,
    };
    Some(res.map(|()| out))
}

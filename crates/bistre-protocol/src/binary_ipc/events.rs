//! Compact binary codec for [`DaemonEventFrame`] and hot [`EngineEvent`] variants.
//!
//! Hot streaming events (`DeltaBatch`, `ThinkingDelta`, `NodeCommitted`, `RunStarted`,
//! `RunFinished`, `ToolExecutionUpdated`, `DiagnosticRaised`, `DraftSaved`,
//! `SteeringQueueChanged`, `ContextStateInvalidated`, `EventStreamRestored`, and heartbeats)
//! encode directly as binary frames with zero JSON formatting or escaping. Cold/rare variants
//! reuse a compact JSON payload frame (`FrameKind::EventJsonFallback`), keeping binary size tiny.

use crate::{
    BistreError, BistreResult, DaemonEventFrame, DiagnosticKey, EngineEvent, StreamChunk,
    ToolRiskTier,
};

use super::history::{read_node_record, write_node_record};
use super::{BinReader, BinWriter, BinaryIpcFrame, FrameKind, decode_err, parse_diagnostic_key};

/// Forward-compatible unknown event opcode range (`0x10..=0x7F`).
const UNKNOWN_EVENT_OPCODE_MIN: u8 = 0x10;
const UNKNOWN_EVENT_OPCODE_MAX: u8 = 0x7F;

fn write_event_header_fields(
    w: &mut BinWriter<'_>,
    kind: FrameKind,
    protocol_version: u32,
    daemon_epoch: u64,
    cursor: u64,
) {
    w.write_u8(kind as u8);
    w.write_u32(protocol_version);
    w.write_u64(daemon_epoch);
    w.write_u64(cursor);
}

fn write_event_header(w: &mut BinWriter<'_>, kind: FrameKind, frame: &DaemonEventFrame) {
    write_event_header_fields(
        w,
        kind,
        frame.protocol_version,
        frame.daemon_epoch,
        frame.cursor,
    );
}

fn encode_hot_event(
    w: &mut BinWriter<'_>,
    frame: &DaemonEventFrame,
    event: &EngineEvent,
) -> BistreResult<()> {
    match event {
        EngineEvent::DeltaBatch { thread_id, chunks } => {
            write_event_header(w, FrameKind::EventDeltaBatch, frame);
            w.write_str(thread_id)?;
            let count = u32::try_from(chunks.len()).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len")
            })?;
            w.write_u32(count);
            for chunk in chunks {
                w.write_str(&chunk.node_id)?;
                w.write_str(&chunk.text_delta)?;
            }
            Ok(())
        }
        EngineEvent::ThinkingDelta {
            thread_id,
            node_id,
            delta,
        } => {
            write_event_header(w, FrameKind::EventThinkingDelta, frame);
            w.write_str(thread_id)?;
            w.write_str(node_id)?;
            w.write_str(delta)
        }
        EngineEvent::NodeCommitted { node } => {
            write_event_header(w, FrameKind::EventNodeCommitted, frame);
            write_node_record(w, node)
        }
        EngineEvent::RunStarted { thread_id, node_id } => {
            write_event_header(w, FrameKind::EventRunStarted, frame);
            w.write_str(thread_id)?;
            w.write_str(node_id)
        }
        EngineEvent::RunFinished {
            thread_id,
            node_id,
            cancelled,
            failed,
        } => {
            write_event_header(w, FrameKind::EventRunFinished, frame);
            w.write_str(thread_id)?;
            w.write_str(node_id)?;
            let flags = u8::from(*cancelled) | (u8::from(*failed) << 1);
            w.write_u8(flags);
            Ok(())
        }
        EngineEvent::EventStreamRestored => {
            write_event_header(w, FrameKind::EventStreamRestored, frame);
            Ok(())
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
            write_event_header(w, FrameKind::EventToolExecutionUpdated, frame);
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
        }
        EngineEvent::DiagnosticRaised { key, detail_code } => {
            write_event_header(w, FrameKind::EventDiagnosticRaised, frame);
            w.write_str(key.as_key())?;
            w.write_opt_str(detail_code.as_deref())
        }
        EngineEvent::DraftSaved {
            thread_id,
            updated_at_ms,
        } => {
            write_event_header(w, FrameKind::EventDraftSaved, frame);
            w.write_str(thread_id)?;
            w.write_i64(*updated_at_ms);
            Ok(())
        }
        EngineEvent::SteeringQueueChanged {
            thread_id,
            pending_count,
        } => {
            write_event_header(w, FrameKind::EventSteeringQueueChanged, frame);
            w.write_str(thread_id)?;
            w.write_u32(*pending_count);
            Ok(())
        }
        EngineEvent::ContextStateInvalidated { thread_id, domain } => {
            write_event_header(w, FrameKind::EventContextStateInvalidated, frame);
            w.write_opt_str(thread_id.as_deref())?;
            w.write_str(domain)
        }
        other => {
            write_event_header(w, FrameKind::EventJsonFallback, frame);
            let json = serde_json::to_vec(other).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode")
            })?;
            w.write_bytes(&json)
        }
    }
}

fn decode_delta_batch(r: &mut BinReader<'_>) -> BistreResult<EngineEvent> {
    let thread_id = r.read_string()?;
    let count = r.read_count()?;
    let mut chunks = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        let node_id = r.read_string()?;
        let text_delta = r.read_string()?;
        chunks.push(StreamChunk {
            node_id,
            text_delta,
        });
    }
    Ok(EngineEvent::DeltaBatch { thread_id, chunks })
}

fn decode_tool_execution_updated(r: &mut BinReader<'_>) -> BistreResult<EngineEvent> {
    let thread_id = r.read_string()?;
    let run_id = r.read_string()?;
    let call_id = r.read_string()?;
    let tool_name = r.read_string()?;
    let arguments_json = r.read_string()?;
    let risk_tier = ToolRiskTier::try_from(r.read_u8()?)?;
    let status = r.read_string()?;
    let summary = r.read_string()?;
    let output_text = r.read_string()?;
    let diff_text = r.read_opt_string()?;
    let checkpoint_id = r.read_opt_string()?;
    let duration_ms = r.read_i64()?;
    Ok(EngineEvent::ToolExecutionUpdated {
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
    })
}

fn decode_event_body(kind: FrameKind, r: &mut BinReader<'_>) -> BistreResult<Option<EngineEvent>> {
    let event = match kind {
        FrameKind::EventHeartbeat => return Ok(None),
        FrameKind::EventDeltaBatch => decode_delta_batch(r)?,
        FrameKind::EventThinkingDelta => EngineEvent::ThinkingDelta {
            thread_id: r.read_string()?,
            node_id: r.read_string()?,
            delta: r.read_string()?,
        },
        FrameKind::EventNodeCommitted => EngineEvent::NodeCommitted {
            node: read_node_record(r)?,
        },
        FrameKind::EventRunStarted => EngineEvent::RunStarted {
            thread_id: r.read_string()?,
            node_id: r.read_string()?,
        },
        FrameKind::EventRunFinished => {
            let thread_id = r.read_string()?;
            let node_id = r.read_string()?;
            let flags = r.read_u8()?;
            if (flags & !0b11) != 0 {
                return Err(decode_err());
            }
            EngineEvent::RunFinished {
                thread_id,
                node_id,
                cancelled: (flags & 0b01) != 0,
                failed: (flags & 0b10) != 0,
            }
        }
        FrameKind::EventStreamRestored => EngineEvent::EventStreamRestored,
        FrameKind::EventToolExecutionUpdated => decode_tool_execution_updated(r)?,
        FrameKind::EventDiagnosticRaised => EngineEvent::DiagnosticRaised {
            key: parse_diagnostic_key(r.read_str()?),
            detail_code: r.read_opt_string()?,
        },
        FrameKind::EventDraftSaved => EngineEvent::DraftSaved {
            thread_id: r.read_string()?,
            updated_at_ms: r.read_i64()?,
        },
        FrameKind::EventSteeringQueueChanged => EngineEvent::SteeringQueueChanged {
            thread_id: r.read_string()?,
            pending_count: r.read_u32()?,
        },
        FrameKind::EventContextStateInvalidated => EngineEvent::ContextStateInvalidated {
            thread_id: r.read_opt_string()?,
            domain: r.read_string()?,
        },
        FrameKind::EventJsonFallback => {
            let text = r.read_str()?;
            serde_json::from_str::<EngineEvent>(text).map_err(|_| decode_err())?
        }
        FrameKind::RpcRequest | FrameKind::RpcRequestBin | FrameKind::RpcResponse => {
            return Err(decode_err());
        }
    };
    Ok(Some(event))
}

impl BinaryIpcFrame for DaemonEventFrame {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        let mut w = BinWriter::new(out);
        match &self.event {
            None => {
                write_event_header(&mut w, FrameKind::EventHeartbeat, self);
                Ok(())
            }
            Some(event) => encode_hot_event(&mut w, self, event),
        }
    }

    fn decode_binary(bytes: &[u8]) -> BistreResult<Self> {
        let mut r = BinReader::new(bytes);
        let raw_kind = r.read_u8()?;
        let protocol_version = r.read_u32()?;
        let daemon_epoch = r.read_u64()?;
        let cursor = r.read_u64()?;
        let Some(kind) = FrameKind::from_byte(raw_kind) else {
            if (UNKNOWN_EVENT_OPCODE_MIN..=UNKNOWN_EVENT_OPCODE_MAX).contains(&raw_kind) {
                return Ok(Self {
                    protocol_version,
                    daemon_epoch,
                    cursor,
                    event: Some(EngineEvent::Unknown),
                });
            }
            return Err(decode_err());
        };
        let event = decode_event_body(kind, &mut r)?;
        r.finish()?;
        Ok(Self {
            protocol_version,
            daemon_epoch,
            cursor,
            event,
        })
    }
}

/// Encode-only event frame carrying a pre-serialized raw JSON [`EngineEvent`] payload.
///
/// Replayed [`crate::CursorEventRecord`] rows use this frame to write
/// `FrameKind::EventJsonFallback` directly over binary IPC without deserializing
/// [`EngineEvent`] in `bistre-daemon`.
#[derive(Debug, Clone, Copy)]
pub struct RawDaemonEventFrame<'a> {
    pub protocol_version: u32,
    pub daemon_epoch: u64,
    pub cursor: u64,
    pub event: Option<&'a serde_json::value::RawValue>,
}

impl BinaryIpcFrame for RawDaemonEventFrame<'_> {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        let mut w = BinWriter::new(out);
        match self.event {
            None => {
                write_event_header_fields(
                    &mut w,
                    FrameKind::EventHeartbeat,
                    self.protocol_version,
                    self.daemon_epoch,
                    self.cursor,
                );
                Ok(())
            }
            Some(raw) => {
                write_event_header_fields(
                    &mut w,
                    FrameKind::EventJsonFallback,
                    self.protocol_version,
                    self.daemon_epoch,
                    self.cursor,
                );
                w.write_bytes(raw.get().as_bytes())
            }
        }
    }

    fn decode_binary(_bytes: &[u8]) -> BistreResult<Self> {
        Err(decode_err())
    }
}

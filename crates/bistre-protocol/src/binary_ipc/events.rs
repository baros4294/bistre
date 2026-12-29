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
use super::{
    BinReader, BinWriter, BinaryIpcFrame, FrameKind, WireErr, WireResult, decode_err,
    frame_len_err, parse_diagnostic_key,
};

/// Forward-compatible unknown event opcode range (`0x10..=0x7F`).
const UNKNOWN_EVENT_OPCODE_MIN: u8 = 0x10;
const UNKNOWN_EVENT_OPCODE_MAX: u8 = 0x7F;
/// Fixed header size: 1-byte opcode + `u32` `protocol_version` + `u64` `daemon_epoch` + `u64` `cursor`.
const EVENT_HEADER_BYTES: usize = 21;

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
    let res: WireResult<()> = match event {
        EngineEvent::DeltaBatch { thread_id, chunks } => {
            let payload_bytes: usize = chunks
                .iter()
                .map(|c| {
                    8_usize
                        .saturating_add(c.node_id.len())
                        .saturating_add(c.text_delta.len())
                })
                .sum();
            w.reserve(
                EVENT_HEADER_BYTES
                    .saturating_add(8)
                    .saturating_add(thread_id.len())
                    .saturating_add(payload_bytes),
            );
            write_event_header(w, FrameKind::EventDeltaBatch, frame);
            w.str(thread_id)
                .and_then(|()| w.len(chunks.len()))
                .and_then(|()| {
                    for chunk in chunks {
                        w.str(&chunk.node_id)?;
                        w.str(&chunk.text_delta)?;
                    }
                    Ok(())
                })
        }
        EngineEvent::ThinkingDelta {
            thread_id,
            node_id,
            delta,
        } => {
            w.reserve(
                EVENT_HEADER_BYTES
                    .saturating_add(12)
                    .saturating_add(thread_id.len())
                    .saturating_add(node_id.len())
                    .saturating_add(delta.len()),
            );
            write_event_header(w, FrameKind::EventThinkingDelta, frame);
            w.str(thread_id)
                .and_then(|()| w.str(node_id))
                .and_then(|()| w.str(delta))
        }
        EngineEvent::NodeCommitted { node } => {
            write_event_header(w, FrameKind::EventNodeCommitted, frame);
            write_node_record(w, node)
        }
        EngineEvent::RunStarted { thread_id, node_id } => {
            w.reserve(
                EVENT_HEADER_BYTES
                    .saturating_add(8)
                    .saturating_add(thread_id.len())
                    .saturating_add(node_id.len()),
            );
            write_event_header(w, FrameKind::EventRunStarted, frame);
            w.str(thread_id).and_then(|()| w.str(node_id))
        }
        EngineEvent::RunFinished {
            thread_id,
            node_id,
            cancelled,
            failed,
        } => {
            w.reserve(
                EVENT_HEADER_BYTES
                    .saturating_add(9)
                    .saturating_add(thread_id.len())
                    .saturating_add(node_id.len()),
            );
            write_event_header(w, FrameKind::EventRunFinished, frame);
            w.str(thread_id).and_then(|()| w.str(node_id)).map(|()| {
                let flags = u8::from(*cancelled) | (u8::from(*failed) << 1);
                w.write_u8(flags);
            })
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
            w.reserve(
                EVENT_HEADER_BYTES
                    .saturating_add(50)
                    .saturating_add(thread_id.len())
                    .saturating_add(run_id.len())
                    .saturating_add(call_id.len())
                    .saturating_add(tool_name.len())
                    .saturating_add(arguments_json.len())
                    .saturating_add(status.len())
                    .saturating_add(summary.len())
                    .saturating_add(output_text.len())
                    .saturating_add(diff_text.as_deref().map_or(0, str::len))
                    .saturating_add(checkpoint_id.as_deref().map_or(0, str::len)),
            );
            write_event_header(w, FrameKind::EventToolExecutionUpdated, frame);
            (|| -> WireResult<()> {
                w.str(thread_id)?;
                w.str(run_id)?;
                w.str(call_id)?;
                w.str(tool_name)?;
                w.str(arguments_json)?;
                w.write_u8(risk_tier.as_u8());
                w.str(status)?;
                w.str(summary)?;
                w.str(output_text)?;
                w.opt_str(diff_text.as_deref())?;
                w.opt_str(checkpoint_id.as_deref())?;
                w.write_i64(*duration_ms);
                Ok(())
            })()
        }
        EngineEvent::DiagnosticRaised { key, detail_code } => {
            write_event_header(w, FrameKind::EventDiagnosticRaised, frame);
            w.str(key.as_key())
                .and_then(|()| w.opt_str(detail_code.as_deref()))
        }
        EngineEvent::DraftSaved {
            thread_id,
            updated_at_ms,
        } => {
            write_event_header(w, FrameKind::EventDraftSaved, frame);
            w.str(thread_id).map(|()| w.write_i64(*updated_at_ms))
        }
        EngineEvent::SteeringQueueChanged {
            thread_id,
            pending_count,
        } => {
            write_event_header(w, FrameKind::EventSteeringQueueChanged, frame);
            w.str(thread_id).map(|()| w.write_u32(*pending_count))
        }
        EngineEvent::ContextStateInvalidated { thread_id, domain } => {
            write_event_header(w, FrameKind::EventContextStateInvalidated, frame);
            w.opt_str(thread_id.as_deref()).and_then(|()| w.str(domain))
        }
        other => {
            write_event_header(w, FrameKind::EventJsonFallback, frame);
            let mut encode_failed = false;
            let res = w.write_len_prefixed(|w| {
                serde_json::to_writer(w.as_mut_vec(), other).map_err(|_| {
                    encode_failed = true;
                    WireErr
                })
            });
            return res.map_err(|_| {
                if encode_failed {
                    BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode")
                } else {
                    frame_len_err()
                }
            });
        }
    };
    res.map_err(|_| frame_len_err())
}

fn decode_delta_batch(r: &mut BinReader<'_>) -> WireResult<EngineEvent> {
    let thread_id = r.string()?;
    let count = r.count()?;
    let mut chunks = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        let node_id = r.string()?;
        let text_delta = r.string()?;
        chunks.push(StreamChunk {
            node_id,
            text_delta,
        });
    }
    Ok(EngineEvent::DeltaBatch { thread_id, chunks })
}

fn decode_tool_execution_updated(r: &mut BinReader<'_>) -> WireResult<EngineEvent> {
    let thread_id = r.string()?;
    let run_id = r.string()?;
    let call_id = r.string()?;
    let tool_name = r.string()?;
    let arguments_json = r.string()?;
    let risk_tier = ToolRiskTier::try_from(r.u8()?).map_err(|_| WireErr)?;
    let status = r.string()?;
    let summary = r.string()?;
    let output_text = r.string()?;
    let diff_text = r.opt_string()?;
    let checkpoint_id = r.opt_string()?;
    let duration_ms = r.i64()?;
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

fn decode_event_body(kind: FrameKind, r: &mut BinReader<'_>) -> WireResult<Option<EngineEvent>> {
    let event = match kind {
        FrameKind::EventHeartbeat => return Ok(None),
        FrameKind::EventDeltaBatch => decode_delta_batch(r)?,
        FrameKind::EventThinkingDelta => EngineEvent::ThinkingDelta {
            thread_id: r.string()?,
            node_id: r.string()?,
            delta: r.string()?,
        },
        FrameKind::EventNodeCommitted => EngineEvent::NodeCommitted {
            node: read_node_record(r)?,
        },
        FrameKind::EventRunStarted => EngineEvent::RunStarted {
            thread_id: r.string()?,
            node_id: r.string()?,
        },
        FrameKind::EventRunFinished => {
            let thread_id = r.string()?;
            let node_id = r.string()?;
            let flags = r.u8()?;
            if (flags & !0b11) != 0 {
                return Err(WireErr);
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
            key: parse_diagnostic_key(r.str()?),
            detail_code: r.opt_string()?,
        },
        FrameKind::EventDraftSaved => EngineEvent::DraftSaved {
            thread_id: r.string()?,
            updated_at_ms: r.i64()?,
        },
        FrameKind::EventSteeringQueueChanged => EngineEvent::SteeringQueueChanged {
            thread_id: r.string()?,
            pending_count: r.u32()?,
        },
        FrameKind::EventContextStateInvalidated => EngineEvent::ContextStateInvalidated {
            thread_id: r.opt_string()?,
            domain: r.string()?,
        },
        FrameKind::EventJsonFallback => {
            let text = r.str()?;
            serde_json::from_str::<EngineEvent>(text).map_err(|_| WireErr)?
        }
        FrameKind::RpcRequest | FrameKind::RpcRequestBin | FrameKind::RpcResponse => {
            return Err(WireErr);
        }
    };
    Ok(Some(event))
}

fn decode_daemon_event_frame_wire(bytes: &[u8]) -> WireResult<DaemonEventFrame> {
    let mut r = BinReader::new(bytes);
    let raw_kind = r.u8()?;
    let protocol_version = r.u32()?;
    let daemon_epoch = r.u64()?;
    let cursor = r.u64()?;
    let Some(kind) = FrameKind::from_byte(raw_kind) else {
        if (UNKNOWN_EVENT_OPCODE_MIN..=UNKNOWN_EVENT_OPCODE_MAX).contains(&raw_kind) {
            return Ok(DaemonEventFrame {
                protocol_version,
                daemon_epoch,
                cursor,
                event: Some(EngineEvent::Unknown),
            });
        }
        return Err(WireErr);
    };
    let event = decode_event_body(kind, &mut r)?;
    r.finish_ok()?;
    Ok(DaemonEventFrame {
        protocol_version,
        daemon_epoch,
        cursor,
        event,
    })
}

impl BinaryIpcFrame for DaemonEventFrame {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        let mut w = BinWriter::new(out);
        match &self.event {
            None => {
                w.reserve(EVENT_HEADER_BYTES);
                write_event_header(&mut w, FrameKind::EventHeartbeat, self);
                Ok(())
            }
            Some(event) => encode_hot_event(&mut w, self, event),
        }
    }

    fn decode_binary(bytes: &[u8]) -> BistreResult<Self> {
        decode_daemon_event_frame_wire(bytes).map_err(|_| decode_err())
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
                w.reserve(EVENT_HEADER_BYTES);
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
                let bytes = raw.get().as_bytes();
                w.reserve(
                    EVENT_HEADER_BYTES
                        .saturating_add(4)
                        .saturating_add(bytes.len()),
                );
                write_event_header_fields(
                    &mut w,
                    FrameKind::EventJsonFallback,
                    self.protocol_version,
                    self.daemon_epoch,
                    self.cursor,
                );
                w.bytes(bytes).map_err(|_| frame_len_err())
            }
        }
    }

    fn decode_binary(_bytes: &[u8]) -> BistreResult<Self> {
        Err(decode_err())
    }
}

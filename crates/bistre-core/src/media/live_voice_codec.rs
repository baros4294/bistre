//! Outbound Live Voice JSON wire encoders, incremental PCM streaming state, and frame I/O
//! shared by POSIX TLS and `WinHTTP` `WebSocket` drivers (`D3-2`).

use std::borrow::Cow;

use base64::Engine as _;
use bistre_protocol::{BistreResult, EngineEvent, ProviderDialect};
use serde::{Deserialize, Serialize, ser::SerializeMap as _};
use tokio::{io::AsyncWrite, sync::broadcast};

use super::live_voice::emit_live_state;
use super::live_voice_wire::handle_live_server_json;
use super::live_voice_ws::{LiveOutbound, WsReaderMsg, write_ws_frame};
use super::pcm_audio::{DEFAULT_PCM_SAMPLE_RATE_HZ, resample_pcm16_16k_to_24k};
use super::stt_billing::LiveVoiceBilling;
use crate::events::emit;
use crate::voice::{voice_or_default, wrap_pcm16_as_wav};

/// Incremental streaming flush size: 200 ms of 24 kHz 16-bit mono PCM (even-aligned).
pub(crate) const STREAM_CHUNK_PCM_BYTES: usize = 9_600;
/// Hard safety cap on unflushed pending PCM bytes per inbound frame.
const MAX_PENDING_PCM_BYTES: usize = 256 * 1024;
/// Static `OpenAI` Realtime GA barge-in cancel payload.
const OPENAI_RESPONSE_CANCEL_JSON: &str = r#"{"type":"response.cancel"}"#;

struct EmptyObject;

impl Serialize for EmptyObject {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_map(Some(0))?.end()
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GeminiLiveEvent<'a> {
    #[serde(borrow)]
    pub(super) error: Option<GeminiLiveError<'a>>,
    pub(super) usage_metadata: Option<GeminiUsageMetadata>,
    #[serde(borrow)]
    pub(super) server_content: Option<GeminiServerContent<'a>>,
}

#[derive(Deserialize)]
pub(super) struct GeminiLiveError<'a> {
    #[serde(borrow)]
    pub(super) message: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GeminiUsageMetadata {
    pub(super) prompt_token_count: Option<u64>,
    pub(super) candidates_token_count: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GeminiServerContent<'a> {
    pub(super) interrupted: Option<bool>,
    pub(super) turn_complete: Option<bool>,
    #[serde(borrow)]
    pub(super) input_transcription: Option<GeminiTranscription<'a>>,
    #[serde(borrow)]
    pub(super) output_transcription: Option<GeminiTranscription<'a>>,
    #[serde(borrow)]
    pub(super) model_turn: Option<GeminiModelTurn<'a>>,
}

#[derive(Deserialize)]
pub(super) struct GeminiTranscription<'a> {
    #[serde(borrow)]
    pub(super) text: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
pub(super) struct GeminiModelTurn<'a> {
    #[serde(borrow)]
    pub(super) parts: Option<Vec<GeminiPart<'a>>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GeminiPart<'a> {
    #[serde(borrow)]
    pub(super) text: Option<Cow<'a, str>>,
    #[serde(borrow)]
    pub(super) inline_data: Option<GeminiInlineData<'a>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GeminiInlineData<'a> {
    #[serde(borrow)]
    pub(super) mime_type: Option<Cow<'a, str>>,
    #[serde(borrow)]
    pub(super) data: Option<Cow<'a, str>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiPrebuiltVoiceConfig<'a> {
    voice_name: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiVoiceConfig<'a> {
    prebuilt_voice_config: GeminiPrebuiltVoiceConfig<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiSpeechConfig<'a> {
    voice_config: GeminiVoiceConfig<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiGenerationConfig<'a> {
    response_modalities: [&'static str; 1],
    speech_config: GeminiSpeechConfig<'a>,
}

#[derive(Serialize)]
struct GeminiTextPart<'a> {
    text: &'a str,
}

#[derive(Serialize)]
struct GeminiSystemInstruction<'a> {
    parts: [GeminiTextPart<'a>; 1],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiSetupPayload<'a> {
    model: &'a str,
    generation_config: GeminiGenerationConfig<'a>,
    input_audio_transcription: EmptyObject,
    output_audio_transcription: EmptyObject,
    #[serde(skip_serializing_if = "Option::is_none")]
    system_instruction: Option<GeminiSystemInstruction<'a>>,
}

#[derive(Serialize)]
struct GeminiSetupEnvelope<'a> {
    setup: GeminiSetupPayload<'a>,
}

#[derive(Serialize)]
struct OpenAiAudioFormat {
    #[serde(rename = "type")]
    kind: &'static str,
    rate: u32,
}

#[derive(Serialize)]
struct OpenAiAudioInput {
    format: OpenAiAudioFormat,
}

#[derive(Serialize)]
struct OpenAiAudioOutput<'a> {
    format: OpenAiAudioFormat,
    voice: &'a str,
}

#[derive(Serialize)]
struct OpenAiAudioConfig<'a> {
    input: OpenAiAudioInput,
    output: OpenAiAudioOutput<'a>,
}

#[derive(Serialize)]
struct OpenAiRealtimeSession<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    instructions: &'a str,
    output_modalities: [&'static str; 1],
    audio: OpenAiAudioConfig<'a>,
}

#[derive(Serialize)]
struct OpenAiSessionUpdate<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    session: OpenAiRealtimeSession<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiMediaChunk<'a> {
    mime_type: &'static str,
    data: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiRealtimeInput<'a> {
    media_chunks: [GeminiMediaChunk<'a>; 1],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiRealtimeInputEnvelope<'a> {
    realtime_input: GeminiRealtimeInput<'a>,
}

#[derive(Serialize)]
struct OpenAiAudioAppend<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    audio: &'a str,
}

/// Builds the initial session setup frame (`BidiGenerateContent` or `OpenAI` Realtime GA).
pub(crate) fn build_live_setup_frame(
    dialect: ProviderDialect,
    model: &str,
    voice: &str,
    system_prompt: &str,
) -> BistreResult<String> {
    let voice_name = voice_or_default(dialect, voice);
    let encoded = if dialect == ProviderDialect::GoogleGemini {
        let clean_model = if model.starts_with("models/") {
            model.to_owned()
        } else {
            format!("models/{model}")
        };
        let system_instruction =
            (!system_prompt.trim().is_empty()).then_some(GeminiSystemInstruction {
                parts: [GeminiTextPart {
                    text: system_prompt,
                }],
            });
        let envelope = GeminiSetupEnvelope {
            setup: GeminiSetupPayload {
                model: &clean_model,
                generation_config: GeminiGenerationConfig {
                    response_modalities: ["AUDIO"],
                    speech_config: GeminiSpeechConfig {
                        voice_config: GeminiVoiceConfig {
                            prebuilt_voice_config: GeminiPrebuiltVoiceConfig { voice_name },
                        },
                    },
                },
                input_audio_transcription: EmptyObject,
                output_audio_transcription: EmptyObject,
                system_instruction,
            },
        };
        serde_json::to_string(&envelope)
    } else {
        let envelope = OpenAiSessionUpdate {
            kind: "session.update",
            session: OpenAiRealtimeSession {
                kind: "realtime",
                instructions: system_prompt,
                output_modalities: ["audio"],
                audio: OpenAiAudioConfig {
                    input: OpenAiAudioInput {
                        format: OpenAiAudioFormat {
                            kind: "audio/pcm",
                            rate: DEFAULT_PCM_SAMPLE_RATE_HZ,
                        },
                    },
                    output: OpenAiAudioOutput {
                        format: OpenAiAudioFormat {
                            kind: "audio/pcm",
                            rate: DEFAULT_PCM_SAMPLE_RATE_HZ,
                        },
                        voice: voice_name,
                    },
                },
            },
        };
        serde_json::to_string(&envelope)
    };
    encoded.map_err(|_| crate::tool_spill::err_internal("live_setup_encode"))
}

/// Encodes an outbound 16 kHz PCM16 mic chunk for `dialect` (resampling to 24 kHz for `OpenAI`).
pub(crate) fn build_live_audio_payload(
    dialect: ProviderDialect,
    pcm16_16k_base64: &str,
) -> BistreResult<(String, usize)> {
    let trimmed = pcm16_16k_base64.trim();
    let raw_16k = base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .map_err(|_| crate::tool_spill::err_invalid("live_pcm_b64"))?;
    let payload = if dialect == ProviderDialect::GoogleGemini {
        serde_json::to_string(&GeminiRealtimeInputEnvelope {
            realtime_input: GeminiRealtimeInput {
                media_chunks: [GeminiMediaChunk {
                    mime_type: "audio/pcm;rate=16000",
                    data: trimmed,
                }],
            },
        })
    } else {
        let resampled = resample_pcm16_16k_to_24k(&raw_16k);
        let b64_24k = base64::engine::general_purpose::STANDARD.encode(resampled);
        serde_json::to_string(&OpenAiAudioAppend {
            kind: "input_audio_buffer.append",
            audio: &b64_24k,
        })
    }
    .map_err(|_| crate::tool_spill::err_internal("live_audio_encode"))?;
    Ok((payload, raw_16k.len()))
}

pub(crate) async fn send_live_outbound<W: AsyncWrite + Unpin>(
    writer: &mut W,
    dialect: ProviderDialect,
    msg: LiveOutbound,
    billing: Option<&mut LiveVoiceBilling>,
) -> BistreResult<bool> {
    match msg {
        LiveOutbound::PcmChunk(b64) => {
            let (payload, raw_len) = build_live_audio_payload(dialect, &b64)?;
            if let Some(b) = billing {
                b.record_input_pcm(raw_len);
            }
            write_ws_frame(writer, 0x1, payload.as_bytes()).await?;
            Ok(true)
        }
        LiveOutbound::Close => {
            if let Err(err) = write_ws_frame(writer, 0x8, &[]).await {
                tracing::debug!(error = ?err, "live voice close frame failed");
            }
            Ok(false)
        }
    }
}

/// Incremental streaming audio & barge-in state for one live voice connection.
#[derive(Debug)]
pub(crate) struct LiveStreamState {
    pcm_buf: Vec<u8>,
    sample_rate_hz: u32,
    speaking: bool,
    pub(crate) pending_cancel_response: bool,
    pub(crate) fatal_error: Option<String>,
}

impl Default for LiveStreamState {
    fn default() -> Self {
        Self {
            pcm_buf: Vec::new(),
            sample_rate_hz: DEFAULT_PCM_SAMPLE_RATE_HZ,
            speaking: false,
            pending_cancel_response: false,
            fatal_error: None,
        }
    }
}

impl LiveStreamState {
    fn emit_wav_slice(
        &mut self,
        session_id: &str,
        pcm_slice: &[u8],
        events_tx: &broadcast::Sender<EngineEvent>,
    ) {
        if pcm_slice.len() < 2 {
            return;
        }
        if !self.speaking {
            self.speaking = true;
            emit_live_state(events_tx, session_id, "speaking", None);
        }
        let wav = wrap_pcm16_as_wav(pcm_slice, self.sample_rate_hz);
        emit(
            events_tx,
            EngineEvent::LiveVoiceAudio {
                session_id: session_id.to_owned(),
                wav_base64: base64::engine::general_purpose::STANDARD.encode(wav),
            },
        );
    }

    pub(crate) fn push_audio(
        &mut self,
        session_id: &str,
        pcm: &[u8],
        sample_rate_hz: u32,
        events_tx: &broadcast::Sender<EngineEvent>,
        billing: Option<&mut LiveVoiceBilling>,
    ) {
        if let Some(b) = billing {
            b.record_output_pcm(pcm.len());
        }
        if sample_rate_hz != self.sample_rate_hz && self.pcm_buf.len() >= 2 {
            let even = self.pcm_buf.len() & !1;
            let flush: Vec<u8> = self.pcm_buf.drain(..even).collect();
            self.emit_wav_slice(session_id, &flush, events_tx);
        }
        self.sample_rate_hz = sample_rate_hz;
        let room = MAX_PENDING_PCM_BYTES.saturating_sub(self.pcm_buf.len());
        let take = pcm.len().min(room);
        if let Some(slice) = pcm.get(..take) {
            self.pcm_buf.extend_from_slice(slice);
        }
        while self.pcm_buf.len() >= STREAM_CHUNK_PCM_BYTES {
            let chunk: Vec<u8> = self.pcm_buf.drain(..STREAM_CHUNK_PCM_BYTES).collect();
            self.emit_wav_slice(session_id, &chunk, events_tx);
        }
    }

    pub(crate) fn flush_turn_done(
        &mut self,
        session_id: &str,
        events_tx: &broadcast::Sender<EngineEvent>,
    ) {
        let even = self.pcm_buf.len() & !1;
        if even >= 2 {
            let tail: Vec<u8> = self.pcm_buf.drain(..even).collect();
            self.emit_wav_slice(session_id, &tail, events_tx);
        }
        self.pcm_buf.clear();
        if self.speaking {
            self.speaking = false;
            emit_live_state(events_tx, session_id, "listening", None);
        }
    }

    pub(crate) fn on_barge_in(
        &mut self,
        session_id: &str,
        cancel_remote_response: bool,
        events_tx: &broadcast::Sender<EngineEvent>,
    ) {
        let was_active = self.speaking || !self.pcm_buf.is_empty();
        self.pcm_buf.clear();
        self.speaking = false;
        if was_active {
            if cancel_remote_response {
                self.pending_cancel_response = true;
            }
            emit_live_state(events_tx, session_id, "interrupted", None);
        }
    }

    #[cfg(test)]
    pub(crate) const fn pending_pcm_len(&self) -> usize {
        self.pcm_buf.len()
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit inbound frame parameters avoid wrapping a borrowed WebSocket writer."
)]
pub(crate) async fn process_inbound_ws_msg<W: AsyncWrite + Unpin>(
    inbound: Option<WsReaderMsg>,
    writer: &mut W,
    session_id: &str,
    dialect: ProviderDialect,
    state: &mut LiveStreamState,
    events_tx: &broadcast::Sender<EngineEvent>,
    billing: Option<&mut LiveVoiceBilling>,
) -> Option<BistreResult<()>> {
    match inbound {
        Some(Ok(Some((opcode, payload)))) => match opcode {
            0x1 | 0x2 => {
                if let Ok(text) = std::str::from_utf8(&payload) {
                    handle_live_server_json(session_id, dialect, text, state, events_tx, billing);
                    if state.pending_cancel_response {
                        state.pending_cancel_response = false;
                        if let Err(err) =
                            write_ws_frame(writer, 0x1, OPENAI_RESPONSE_CANCEL_JSON.as_bytes())
                                .await
                        {
                            return Some(Err(err));
                        }
                    }
                    if let Some(err_detail) = state.fatal_error.take() {
                        return Some(Err(crate::tool_spill::err_provider(err_detail)));
                    }
                }
                None
            }
            0x8 => Some(Ok(())),
            0x9 => write_ws_frame(writer, 0xA, &payload).await.err().map(Err),
            _ => None,
        },
        Some(Ok(None)) | None => Some(Ok(())),
        Some(Err(err)) => Some(Err(err)),
    }
}

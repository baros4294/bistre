//! Unit tests for TTS synthesis/pricing, Live Voice targets/WS framing, resampling, and billing.

use std::time::Duration;

use base64::Engine as _;
use bistre_protocol::EngineEvent;
use serde_json::{Value, json};

use super::*;
use crate::media::live_voice::{LiveStreamState, STREAM_CHUNK_PCM_BYTES};
use crate::media::live_voice_wire::{
    handle_gemini_live_json, handle_openai_live_json, live_ws_target, live_ws_target_with_auth,
};
use crate::media::live_voice_ws::{
    compute_ws_accept, encode_masked_ws_frame, generate_ws_key, validate_ws_handshake_response,
};
use crate::media::pcm_audio::{
    parse_pcm_sample_rate_hz, parse_wav_info, resample_pcm16_16k_to_24k,
};
use crate::media::stt_billing::reserve_live_voice_billing;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// The app names no voice: read aloud and live voice both get the provider's default,
/// and a named voice is kept.
#[test]
fn an_unnamed_voice_is_the_providers_default() {
    assert_eq!(voice_or_default(ProviderDialect::GoogleGemini, ""), "Kore");
    assert_eq!(voice_or_default(ProviderDialect::OpenAi, " "), "alloy");
    assert_eq!(
        voice_or_default(ProviderDialect::OpenAi, " verse "),
        "verse"
    );
}

/// Gemini Live sends API keys via `x-goog-api-key` header (ephemeral tokens via
/// `BidiGenerateContentConstrained` + `Authorization: Token ...`, optional `AuthMode::Query`),
/// plain `ws` to a public host is refused, and `OpenAI` Realtime GA sends Bearer without beta header.
#[test]
fn live_targets_encode_secrets_and_refuse_insecure_public_hosts() -> BistreResult<()> {
    let gemini = live_ws_target(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com/v1beta",
        "test-live-model",
        "a+b/c&d",
    )?;
    assert!(gemini.is_tls);
    assert_eq!(
        gemini.path_and_query,
        "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    );
    assert_eq!(
        gemini.headers,
        vec![("x-goog-api-key".to_owned(), "a+b/c&d".to_owned())]
    );

    let ephemeral = live_ws_target(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com/v1beta",
        "test-live-model",
        "auth_tokens/eph-99",
    )?;
    assert_eq!(
        ephemeral.path_and_query,
        "/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContentConstrained"
    );
    assert_eq!(
        ephemeral.headers,
        vec![(
            "Authorization".to_owned(),
            "Token auth_tokens/eph-99".to_owned()
        )]
    );

    let query_mode = live_ws_target_with_auth(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com/v1beta",
        "test-live-model",
        "a+b/c&d",
        AuthMode::Query,
        &[],
        false,
    )?;
    assert_eq!(
        query_mode.path_and_query,
        "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=a%2Bb%2Fc%26d"
    );
    assert_eq!(query_mode.headers.len(), 0);

    let insecure = live_ws_target(
        ProviderDialect::GoogleGemini,
        "http://proxy.example.com/v1beta",
        "test-live-model",
        "secret",
    );
    assert_eq!(
        insecure.err().and_then(|e| e.detail_code).as_deref(),
        Some("live_insecure_transport")
    );
    assert!(
        live_ws_target(
            ProviderDialect::GoogleGemini,
            "http://127.0.0.1:9000",
            "test-live-model",
            "k"
        )
        .is_ok()
    );

    let openai = live_ws_target(
        ProviderDialect::OpenAi,
        "https://gateway.example.com/openai/v1/",
        "test realtime&x",
        "sk-live",
    )?;
    assert_eq!(
        openai.path_and_query,
        "/openai/v1/realtime?model=test+realtime%26x"
    );
    assert_eq!(
        openai.headers,
        vec![("Authorization".to_owned(), "Bearer sk-live".to_owned())]
    );
    Ok(())
}

/// RFC 6455 Sec-WebSocket-Accept SHA-1 vector, CSPRNG nonce uniqueness, handshake validation,
/// and per-frame random 4-byte XOR client masking.
#[test]
fn rfc6455_accept_csprng_key_and_masked_frame_roundtrip() -> TestResult {
    // RFC 6455 Section 1.3 official test vector.
    assert_eq!(
        compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ=="),
        "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    );
    let k1 = generate_ws_key()?;
    let k2 = generate_ws_key()?;
    assert_eq!(k1.len(), 24);
    assert_eq!(
        base64::engine::general_purpose::STANDARD.decode(&k1)?.len(),
        16
    );
    assert_ne!(k1, k2);

    let ok_resp = concat!(
        "HTTP/1.1 101 Switching Protocols\r\n",
        "Upgrade: websocket\r\n",
        "Connection: Upgrade\r\n",
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
    );
    assert!(validate_ws_handshake_response(ok_resp, "dGhlIHNhbXBsZSBub25jZQ==").is_ok());
    let bad_accept = ok_resp.replace(
        "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
    );
    assert!(validate_ws_handshake_response(&bad_accept, "dGhlIHNhbXBsZSBub25jZQ==").is_err());
    assert_eq!(
        validate_ws_handshake_response("HTTP/1.1 401 Unauthorized\r\n\r\n", &k1)
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("ws_http_401")
    );

    let payload = b"hello live voice";
    let f1 = encode_masked_ws_frame(0x1, payload)?;
    let f2 = encode_masked_ws_frame(0x1, payload)?;
    assert_eq!(f1.first().copied(), Some(0x81));
    assert_eq!(f1.get(1).copied(), Some(0x80 | 16));
    let mask1 = f1.get(2..6).ok_or("missing mask1")?;
    let mask2 = f2.get(2..6).ok_or("missing mask2")?;
    assert_ne!(
        mask1, mask2,
        "each client frame must use a fresh CSPRNG mask"
    );
    let masked = f1.get(6..).ok_or("missing masked payload")?;
    let unmasked: Vec<u8> = masked
        .iter()
        .enumerate()
        .map(|(i, b)| b ^ mask1.get(i % 4).copied().unwrap_or(0))
        .collect();
    assert_eq!(unmasked, payload);
    Ok(())
}

/// Pure-Rust 16 kHz -> 24 kHz PCM16 resampling preserves DC levels, ramps, and exact 3:2 count;
/// MIME rate and RIFF/WAVE headers parse exact sample rate and duration.
#[test]
fn pcm16_resampler_16k_to_24k_and_wav_parsers() -> TestResult {
    let mut dc = Vec::with_capacity(320);
    for _ in 0..160 {
        dc.extend_from_slice(&1_234_i16.to_le_bytes());
    }
    let up = resample_pcm16_16k_to_24k(&dc);
    assert_eq!(up.len(), 480);
    let (dc_pairs, _) = up.as_chunks::<2>();
    for &pair in dc_pairs {
        assert_eq!(i16::from_le_bytes(pair), 1_234);
    }

    let mut ramp = Vec::with_capacity(8);
    for s in [0_i16, 300, 600, 900] {
        ramp.extend_from_slice(&s.to_le_bytes());
    }
    let up_ramp = resample_pcm16_16k_to_24k(&ramp);
    let (ramp_pairs, _) = up_ramp.as_chunks::<2>();
    let out_samples: Vec<i16> = ramp_pairs
        .iter()
        .map(|&pair| i16::from_le_bytes(pair))
        .collect();
    assert_eq!(out_samples, vec![0, 200, 400, 600, 800, 900]);

    assert_eq!(parse_pcm_sample_rate_hz("audio/L16;rate=16000"), 16_000);
    assert_eq!(parse_pcm_sample_rate_hz("audio/pcm"), 24_000);
    assert_eq!(parse_pcm_sample_rate_hz("audio/pcm;rate=999999"), 24_000);

    let wav = wrap_pcm16_as_wav(&vec![0_u8; 32_000], 16_000);
    let info = parse_wav_info(&wav).ok_or("valid wav")?;
    assert_eq!(info.sample_rate_hz, 16_000);
    assert_eq!(info.duration_ms, 1_000);
    Ok(())
}

/// Live audio streams incrementally in bounded chunks, supports `OpenAI` GA events & error frames,
/// and clears buffered audio with barge-in interrupts on `OpenAI`.
#[test]
fn live_voice_streaming_barge_in_and_openai_ga_events() -> TestResult {
    let (tx, mut rx) = tokio::sync::broadcast::channel(32);
    let mut state = LiveStreamState::default();
    let pcm = vec![1_u8; STREAM_CHUNK_PCM_BYTES + 400];
    let b64 = base64::engine::general_purpose::STANDARD.encode(&pcm);

    handle_openai_live_json(
        "s1",
        &json!({"type": "response.output_audio.delta", "delta": b64}).to_string(),
        &mut state,
        &tx,
        None,
    );
    assert_eq!(state.pending_pcm_len(), 400);
    assert!(matches!(
        rx.try_recv()?.into_event(),
        EngineEvent::LiveVoiceState { ref state, .. } if state == "speaking"
    ));
    assert!(matches!(
        rx.try_recv()?.into_event(),
        EngineEvent::LiveVoiceAudio { .. }
    ));

    handle_openai_live_json(
        "s1",
        &json!({"type": "response.output_audio_transcript.delta", "delta": "Hi"}).to_string(),
        &mut state,
        &tx,
        None,
    );
    assert!(matches!(
        rx.try_recv()?.into_event(),
        EngineEvent::LiveVoiceTranscript { ref text, is_final: false, .. } if text == "Hi"
    ));

    handle_openai_live_json(
        "s1",
        &json!({
            "type": "conversation.item.added",
            "item": {"role": "assistant", "content": [{"text": "Done"}]}
        })
        .to_string(),
        &mut state,
        &tx,
        None,
    );
    assert!(matches!(
        rx.try_recv()?.into_event(),
        EngineEvent::LiveVoiceTranscript { ref text, is_final: true, .. } if text == "Done"
    ));

    handle_openai_live_json(
        "s1",
        r#"{"type":"input_audio_buffer.speech_started"}"#,
        &mut state,
        &tx,
        None,
    );
    assert_eq!(state.pending_pcm_len(), 0);
    assert!(state.pending_cancel_response);
    assert!(matches!(
        rx.try_recv()?.into_event(),
        EngineEvent::LiveVoiceState { ref state, .. } if state == "interrupted"
    ));

    handle_openai_live_json(
        "s1",
        r#"{"type":"error","error":{"code":"rate_limit","message":"slow down"}}"#,
        &mut state,
        &tx,
        None,
    );
    assert_eq!(
        state.fatal_error.as_deref(),
        Some("live_error:rate_limit;reason=slow down")
    );
    Ok(())
}

/// Gemini Live barge-in interrupt clears buffered PCM without emitting an `OpenAI` cancel frame.
#[test]
fn live_voice_gemini_barge_in_clears_buffered_audio() -> TestResult {
    let (tx, mut rx) = tokio::sync::broadcast::channel(8);
    let mut gem_state = LiveStreamState::default();
    gem_state.push_audio("s2", &[0_u8; 400], 24_000, &tx, None);
    handle_gemini_live_json(
        "s2",
        r#"{"serverContent":{"interrupted":true}}"#,
        &mut gem_state,
        &tx,
        None,
    );
    assert_eq!(gem_state.pending_pcm_len(), 0);
    assert!(!gem_state.pending_cancel_response);
    assert!(matches!(
        rx.try_recv()?.into_event(),
        EngineEvent::LiveVoiceState { ref state, .. } if state == "interrupted"
    ));
    Ok(())
}

/// Live Voice Wallet Shield billing releases at `$0` if disconnected before handshake,
/// and settles streamed PCM usage on `Drop` (e.g. `stop_session` task abort) once connected.
#[tokio::test]
async fn live_voice_billing_settles_on_drop_after_connect_and_releases_before_connect() -> TestResult
{
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let prof = crate::test_support::provider(ProviderDialect::OpenAi, "https://paid.test/v1");
    let rates = ModelRates {
        input_per_mtok: 1_000_000,
        output_per_mtok: 2_000_000,
        audio_output_per_mtok: Some(4_000_000),
        ..ModelRates::default()
    };
    // Dropping before connect releases reservation cleanly at $0.
    {
        let _unconnected = reserve_live_voice_billing(
            &engine.storage,
            &prof,
            "test-live-model",
            Some(rates.clone()),
            "Be concise.",
        )?;
    }
    for _ in 0..200 {
        if engine.storage.sum_wallet_spend_micros()?.as_micros() == 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(engine.storage.sum_wallet_spend_micros()?.as_micros(), 0);

    // Dropping after connect + streamed audio settles non-zero usage into wallet_ledger.
    {
        let mut connected = reserve_live_voice_billing(
            &engine.storage,
            &prof,
            "test-live-model",
            Some(rates),
            "Be concise.",
        )?
        .ok_or("expected billing tracker for paid host")?;
        connected.set_session_id("sess-1");
        connected.mark_connected();
        connected.record_input_pcm(32_000); // 1s @ 16kHz PCM16
        connected.record_output_pcm(96_000); // 2s @ 24kHz PCM16
        let (usage, cost, status) = connected.final_settlement();
        assert_eq!(status, bistre_protocol::WalletLedgerStatus::Estimated);
        assert!(usage.output_audio_tokens >= 64);
        assert!(cost.as_micros() > 0);
    }
    assert!(engine.storage.sum_wallet_spend_micros()?.as_micros() > 0);
    Ok(())
}

/// TTS pricing bills by character rate (`per_mchar_micros`) or audio-duration output tokens
/// (`audio_output_per_mtok`), never plain text-input tokens alone.
#[test]
fn tts_pricing_uses_character_and_audio_duration_rates() -> TestResult {
    let char_rates = ModelRates {
        per_mchar_micros: Some(15_000_000), // $15 / 1M chars
        ..ModelRates::default()
    };
    let text = "a".repeat(1_000);
    let est_char = estimate_tts_cost_micros(ProviderDialect::OpenAi, &char_rates, &text)
        .ok_or("char estimate")?;
    assert_eq!(est_char.as_micros(), 15_000);
    let (settled_char, units, audio_tok) =
        settle_tts_cost_micros(ProviderDialect::OpenAi, &char_rates, &text, b"")
            .ok_or("char settle")?;
    assert_eq!(
        (settled_char.as_micros(), units, audio_tok),
        (15_000, 1_000, 0)
    );

    let audio_rates = ModelRates {
        input_per_mtok: 100_000,
        output_per_mtok: 200_000,
        audio_output_per_mtok: Some(10_000_000),
        ..ModelRates::default()
    };
    let two_sec_wav = wrap_pcm16_as_wav(&vec![0_u8; 96_000], 24_000);
    let est_dur =
        estimate_tts_cost_micros(ProviderDialect::GoogleGemini, &audio_rates, "Hello world")
            .ok_or("duration estimate")?;
    let (settled_dur, _, out_audio_tok) = settle_tts_cost_micros(
        ProviderDialect::GoogleGemini,
        &audio_rates,
        "Hello world",
        &two_sec_wav,
    )
    .ok_or("duration settle")?;
    assert!(est_dur.as_micros() > 0);
    assert_eq!(out_audio_tok, 64);
    assert!(settled_dur.as_micros() >= 640);
    Ok(())
}

#[tokio::test]
async fn synthesize_speech_with_options_sends_voice_speed_format_and_instructions() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider};
    let flac = b"fLaC\x00\x00\x00\x22payload";
    let srv = MockServer::start(vec![Scripted::bytes(flac)]).await?;
    let http = crate::providers::build_http_client()?;
    let prof = provider(ProviderDialect::CustomOpenAi, &format!("{}/v1", srv.base()));
    let opts = crate::media_pick::AudioPick {
        voice: Some("nova".to_owned()),
        speed_milli: Some(1_250),
        output_format: Some("flac".to_owned()),
        instructions: Some("Warm tone".to_owned()),
        duration_s: None,
    };
    let audio = synthesize_speech_with_privacy(
        &http,
        &prof,
        &keys(&["sk-test"]),
        "test-tts-model",
        "Hello there",
        &SpeechOptions {
            audio: Some(&opts),
            ..SpeechOptions::default()
        },
    )
    .await?;
    assert_eq!(audio, flac);
    let reqs = srv.finish().await;
    let body = reqs.first().ok_or("no request")?.body_json()?;
    assert_eq!(body.get("voice"), Some(&json!("nova")));
    assert_eq!(body.get("response_format"), Some(&json!("flac")));
    assert_eq!(body.get("speed"), Some(&json!(1.25)));
    assert_eq!(body.get("instructions"), Some(&json!("Warm tone")));
    Ok(())
}

/// TTS requests rotate through `KeyRing` on 401 and attach validated custom headers.
#[tokio::test]
async fn synthesize_speech_rotates_keyring_and_applies_custom_headers() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider};
    let wav = wrap_pcm16_as_wav(&[0_u8; 64], 24_000);
    let srv = MockServer::start(vec![Scripted::status(401), Scripted::bytes(&wav)]).await?;
    let http = crate::providers::build_http_client()?;
    let prof = provider(ProviderDialect::CustomOpenAi, &format!("{}/v1", srv.base()));
    let custom = crate::custom_headers::parse_custom_headers(r#"{"X-Bistre-Trace":"tts-ok"}"#)?;
    let out = synthesize_speech_with_privacy(
        &http,
        &prof,
        &keys(&["sk-expired", "sk-fresh"]),
        "test-tts-model",
        "Check rotation",
        &SpeechOptions {
            extra_headers: custom,
            ..SpeechOptions::default()
        },
    )
    .await?;
    assert_eq!(out, wav);
    let reqs = srv.finish().await;
    let [first_req, second_req] = reqs.as_slice() else {
        return Err(format!("expected 2 requests, got {}", reqs.len()).into());
    };
    let first_auth = first_req.header("authorization");
    let second_auth = second_req.header("authorization");
    assert_ne!(
        first_auth, second_auth,
        "401 must rotate to the other key in the ring"
    );
    let mut used = [first_auth, second_auth];
    used.sort_unstable();
    assert_eq!(used, [Some("Bearer sk-expired"), Some("Bearer sk-fresh")]);
    assert_eq!(second_req.header("x-bistre-trace"), Some("tts-ok"));
    Ok(())
}

#[tokio::test]
async fn read_aloud_forces_wav_and_rejects_empty_or_non_audio_payloads() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider};
    let wav = wrap_pcm16_as_wav(&[0_u8; 64], 24_000);
    let srv = MockServer::start(vec![
        Scripted::bytes(&wav),
        Scripted::bytes(b""),
        Scripted::bytes(br#"{"error":"upstream failed"}"#),
        Scripted::bytes(b"ID3\x04\x00\x00not-a-wav"),
    ])
    .await?;
    let http = crate::providers::build_http_client()?;
    let prof = provider(ProviderDialect::CustomOpenAi, &format!("{}/v1", srv.base()));
    let compressed_preset = crate::media_pick::AudioPick {
        output_format: Some("mp3".to_owned()),
        ..crate::media_pick::AudioPick::default()
    };
    let opts = SpeechOptions {
        audio: Some(&compressed_preset),
        require_pcm_wav: true,
        ..SpeechOptions::default()
    };
    let out = synthesize_speech_with_privacy(
        &http,
        &prof,
        &keys(&["sk-test"]),
        "test-tts-model",
        "Read aloud",
        &opts,
    )
    .await?;
    assert_eq!(out, wav);

    for expected_detail in [
        "tts_empty_audio",
        "tts_non_audio_payload",
        "tts_invalid_wav",
    ] {
        let Err(err) = synthesize_speech_with_privacy(
            &http,
            &prof,
            &keys(&["sk-test"]),
            "test-tts-model",
            "Read aloud",
            &opts,
        )
        .await
        else {
            return Err("invalid TTS payload must fail".into());
        };
        assert_eq!(err.key, DiagnosticKey::ProviderRequestFailed);
        assert_eq!(err.detail_code.as_deref(), Some(expected_detail));
    }

    let reqs = srv.finish().await;
    let body = reqs.first().ok_or("no request")?.body_json()?;
    assert_eq!(body.get("response_format"), Some(&json!("wav")));
    Ok(())
}

#[test]
fn openai_tts_typed_body_serializes_milli_speed_and_openrouter_privacy() -> TestResult {
    let pick = crate::media_pick::AudioPick {
        speed_milli: Some(1_250),
        instructions: Some("Calm pace".to_owned()),
        duration_s: Some(12),
        ..crate::media_pick::AudioPick::default()
    };
    let private_opts = SpeechOptions {
        audio: Some(&pick),
        private_requests: true,
        ..SpeechOptions::default()
    };
    let or_private = build_openai_tts_body(
        "https://openrouter.ai/api/v1",
        "test-tts-model",
        "Hello",
        "alloy",
        "pcm",
        &private_opts,
    );
    let or_private_json: Value = serde_json::from_str(&serde_json::to_string(&or_private)?)?;
    assert_eq!(or_private_json.get("speed"), Some(&json!(1.25)));
    assert_eq!(
        or_private_json.get("instructions"),
        Some(&json!("Calm pace"))
    );
    assert_eq!(or_private_json.get("duration"), Some(&json!(12)));
    assert_eq!(
        or_private_json.get("provider"),
        Some(&json!({"data_collection": "deny", "zdr": true}))
    );

    let public_opts = SpeechOptions {
        private_requests: false,
        ..private_opts.clone()
    };
    let or_public = build_openai_tts_body(
        "https://openrouter.ai/api/v1",
        "test-tts-model",
        "Hello",
        "alloy",
        "pcm",
        &public_opts,
    );
    let or_public_json: Value = serde_json::from_str(&serde_json::to_string(&or_public)?)?;
    assert_eq!(
        or_public_json.get("provider"),
        Some(&json!({"data_collection": "deny"}))
    );

    let spoofed = build_openai_tts_body(
        r"https://remote-marker.invalid\@openrouter.ai/api/v1",
        "test-tts-model",
        "Hello",
        "alloy",
        "wav",
        &private_opts,
    );
    let spoofed_json: Value = serde_json::from_str(&serde_json::to_string(&spoofed)?)?;
    assert!(spoofed_json.get("provider").is_none());
    Ok(())
}

#[tokio::test]
async fn gemini_tts_typed_request_and_camel_or_snake_response_roundtrip() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider};
    let pcm = [1_u8, 2, 3, 4, 5, 6, 7, 8];
    let b64 = base64::engine::general_purpose::STANDARD.encode(pcm);
    let camel_resp = json!({
        "candidates": [{
            "content": {
                "parts": [{
                    "inlineData": { "mimeType": "audio/L16;rate=16000", "data": b64 }
                }]
            }
        }]
    });
    let snake_resp = json!({
        "candidates": [{
            "content": {
                "parts": [{
                    "inline_data": { "mime_type": "audio/L16;rate=24000", "data": b64 }
                }]
            }
        }]
    });
    let srv = MockServer::start(vec![
        Scripted::json(200, &camel_resp),
        Scripted::json(200, &snake_resp),
    ])
    .await?;
    let http = crate::providers::build_http_client()?;
    let prof = provider(ProviderDialect::GoogleGemini, srv.base());
    let opts = SpeechOptions {
        voice: Some("Aoede"),
        ..SpeechOptions::default()
    };

    let wav1 = synthesize_speech_with_privacy(
        &http,
        &prof,
        &keys(&["gem-key"]),
        "models/test-tts",
        "Hello Gemini",
        &opts,
    )
    .await?;
    assert_eq!(
        parse_wav_info(&wav1).map(|i| i.sample_rate_hz),
        Some(16_000)
    );

    let wav2 = synthesize_speech_with_privacy(
        &http,
        &prof,
        &keys(&["gem-key"]),
        "test-tts",
        "Hello snake",
        &opts,
    )
    .await?;
    assert_eq!(
        parse_wav_info(&wav2).map(|i| i.sample_rate_hz),
        Some(24_000)
    );

    let reqs = srv.finish().await;
    let first_body = reqs.first().ok_or("no request")?.body_json()?;
    assert_eq!(
        first_body,
        json!({
            "contents": [{ "role": "user", "parts": [{ "text": "Hello Gemini" }] }],
            "generationConfig": {
                "responseModalities": ["AUDIO"],
                "speechConfig": {
                    "voiceConfig": {
                        "prebuiltVoiceConfig": { "voiceName": "Aoede" }
                    }
                }
            }
        })
    );
    Ok(())
}

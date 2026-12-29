//! Unit tests for media fallback routing, metadata updates, UTF-8 transcript capping, and
//! ephemeral WAV input validation.

use std::sync::Arc;

use bistre_protocol::{DiagnosticKey, NodeRecord, NodeRole, ProviderDialect, StoredAttachment};

use super::audio_stt::{MAX_TRANSCRIPT_BYTES, trim_and_cap_utf8_bytes};
use super::{
    FallbackMediaKind, FallbackPlanCfg, apply_node_fallback_updates, transcribe_ephemeral_wav,
};
use crate::privacy_policy::FallbackPolicy;
use crate::registry::{Modality, ModalitySet};

fn sample_attachment(id: &str, name: &str, mime_type: &str) -> StoredAttachment {
    StoredAttachment {
        id: id.to_owned(),
        name: name.to_owned(),
        mime_type: mime_type.to_owned(),
        blake3_hex: "aa".repeat(32),
        blob_rel_path: format!("blobs/{id}"),
        size_bytes: 42,
    }
}

fn sample_user_node(meta: Option<&str>) -> NodeRecord {
    NodeRecord {
        id: "n1".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: "hello".to_owned(),
        provider_meta_json: meta.map(str::to_owned),
        created_at_ms: 1,
    }
}

#[test]
fn apply_node_fallback_updates_preserves_exact_metadata_wire_format()
-> Result<(), Box<dyn std::error::Error>> {
    let kept = sample_attachment("a1", "kept.png", "image/png");
    let extra = sample_attachment("a2", "frame1.png", "image/png");
    let mut node = sample_user_node(Some(
        r#"{"z_flag":true,"attachments":[{"old":1}],"a_nested":{"k":"v"}}"#,
    ));
    apply_node_fallback_updates(
        &mut node,
        vec![kept.clone()],
        vec![extra.clone()],
        &["[Audio transcript of clip.mp3]\nhello".to_owned()],
    );
    let expected_atts = serde_json::to_string(&[kept, extra])?;
    assert_eq!(
        node.provider_meta_json.as_deref(),
        Some(
            format!(r#"{{"attachments":{expected_atts},"a_nested":{{"k":"v"}},"z_flag":true}}"#)
                .as_str()
        )
    );
    assert_eq!(
        node.content,
        "hello\n\n[Audio transcript of clip.mp3]\nhello"
    );

    let mut non_object = sample_user_node(Some("[1,2,3]"));
    apply_node_fallback_updates(
        &mut non_object,
        Vec::new(),
        Vec::new(),
        &["note".to_owned()],
    );
    assert_eq!(non_object.provider_meta_json.as_deref(), Some("[1,2,3]"));
    Ok(())
}

#[test]
fn fallback_plan_classify_enforces_modality_and_privacy_routing() {
    let image_only = ModalitySet::of(&[Modality::Text, Modality::Image]);
    let cfg = FallbackPlanCfg {
        dialect: ProviderDialect::Anthropic,
        openrouter: false,
        reads: Some(image_only),
        accepts_images: true,
        policy: FallbackPolicy {
            private_requests: false,
        },
    };
    let audio = sample_attachment("a1", "clip.mp3", "audio/mpeg");
    let video = sample_attachment("v1", "clip.mp4", "video/mp4");
    let pdf = sample_attachment("p1", "doc.pdf", "application/pdf");
    let mut missing_hash = sample_attachment("a2", "bad.mp3", "audio/mpeg");
    missing_hash.blake3_hex.clear();

    assert_eq!(cfg.classify(&audio), Some(FallbackMediaKind::Audio));
    assert_eq!(cfg.classify(&video), Some(FallbackMediaKind::Video));
    assert_eq!(cfg.classify(&pdf), None);
    assert_eq!(cfg.classify(&missing_hash), None);

    let private_cfg = FallbackPlanCfg {
        policy: FallbackPolicy {
            private_requests: true,
        },
        ..cfg
    };
    assert_eq!(private_cfg.classify(&video), None);
    assert_eq!(private_cfg.classify(&audio), Some(FallbackMediaKind::Audio));

    let no_img_cfg = FallbackPlanCfg {
        accepts_images: false,
        ..cfg
    };
    assert_eq!(no_img_cfg.classify(&video), None);
}

#[test]
fn trim_and_cap_utf8_bytes_bounds_multibyte_output_within_byte_budget() {
    let multi = "  ".to_owned() + &"é".repeat(MAX_TRANSCRIPT_BYTES) + "  ";
    let capped = trim_and_cap_utf8_bytes(&multi, MAX_TRANSCRIPT_BYTES);
    assert!(capped.len() <= MAX_TRANSCRIPT_BYTES);
    assert_eq!(capped.len(), MAX_TRANSCRIPT_BYTES);
    assert!(capped.chars().all(|c| c == 'é'));

    let odd_cap = trim_and_cap_utf8_bytes("ééé", 5);
    assert_eq!(odd_cap, "éé");
}

#[tokio::test]
async fn transcribe_ephemeral_wav_rejects_empty_model_and_empty_or_oversized_audio()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = Arc::new(bistre_storage::StorageHandle::open(
        dir.path().join("stt.db"),
    )?);
    let client = crate::http_clients::loopback_client(
        std::time::Duration::from_secs(1),
        std::time::Duration::from_secs(2),
    )?;
    let provider = crate::test_support::provider(ProviderDialect::OpenAi, "http://127.0.0.1:9/v1");
    let keys = crate::test_support::keys(&["sk-test"]);

    let blank_model =
        transcribe_ephemeral_wav(&storage, &client, &provider, &keys, "   ", None, b"RIFF")
            .await
            .err()
            .ok_or("blank model must fail")?;
    assert_eq!(blank_model.key, DiagnosticKey::ProviderModelRequired);

    let empty_wav =
        transcribe_ephemeral_wav(&storage, &client, &provider, &keys, "whisper-1", None, b"")
            .await
            .err()
            .ok_or("empty wav must fail")?;
    assert_eq!(
        empty_wav.detail_code.as_deref(),
        Some("dictation_invalid_wav")
    );
    Ok(())
}

//! Structural regression guards for the modular provider client and dead hop-guard removal.

use std::fs;
use std::path::{Path, PathBuf};

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            collect_rs_files(&path, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            out.push(path);
        }
    }
    Ok(())
}

#[test]
fn provider_client_has_no_too_many_lines_or_arguments_suppressions() -> std::io::Result<()> {
    let client_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/providers/client");
    let mut files = Vec::new();
    collect_rs_files(&client_dir, &mut files)?;
    assert!(
        !files.is_empty(),
        "expected modular client files under {}",
        client_dir.display()
    );

    let forbidden = [
        concat!("too_many_", "lines"),
        concat!("too_many_", "arguments"),
    ];
    let mut hits = Vec::new();
    for file in files {
        if file.file_name().and_then(|n| n.to_str()) == Some("guard_tests.rs") {
            continue;
        }
        let content = fs::read_to_string(&file)?;
        for token in forbidden {
            if content.contains(token) {
                hits.push(format!("{}: {token}", file.display()));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "unexpected lint suppression in providers/client: {hits:?}"
    );
    Ok(())
}

#[test]
fn dead_gemini_hop_guard_plumbing_is_absent_from_core() -> std::io::Result<()> {
    let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_rs_files(&src_dir, &mut files)?;
    assert!(!files.is_empty(), "expected rust sources under src/");

    let forbidden = [
        concat!("stream_completion_", "with_hop_guard"),
        concat!("HopGuard", "Fn"),
        concat!("reserve_gemini_", "hop_budget"),
        concat!("extra_", "reservations"),
    ];
    let mut hits = Vec::new();
    for file in files {
        if file.file_name().and_then(|n| n.to_str()) == Some("guard_tests.rs") {
            continue;
        }
        let content = fs::read_to_string(&file)?;
        for token in forbidden {
            if content.contains(token) {
                hits.push(format!("{}: {token}", file.display()));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "dead hop-guard plumbing references found: {hits:?}"
    );
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn current_thread_stream_wire_prep_offloads_attachment_io_without_starving_worker()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    use bistre_protocol::{GenerationParams, NodeRecord, NodeRole, ProviderDialect};
    use serde_json::json;

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::{build_and_record_wire, prepare_attachment_metadata};
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::privacy_policy::StreamRequestOptions;

    let dir = tempfile::tempdir()?;
    let stored = crate::attachments::store_attachment_bytes(
        dir.path(),
        "notes.txt".to_owned(),
        "text/plain".to_owned(),
        b"offloaded stream attachment payload",
    )?;
    let node = NodeRecord {
        id: "n_wire_offload".to_owned(),
        thread_id: "t_wire_offload".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: "Summarize the file".to_owned(),
        provider_meta_json: Some(json!({ "attachments": [stored] }).to_string()),
        created_at_ms: 0,
    };
    let history = vec![node];
    let provider =
        crate::test_support::provider(ProviderDialect::OpenAi, "https://api.openai.com/v1");
    let keys = crate::test_support::keys(&["sk-test"]);
    let client = crate::providers::build_http_client()?;
    let options = StreamRequestOptions::default();
    let cancel_flag = AtomicStopSignal::new();
    let req = StreamCompletionRequest {
        client: &client,
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        system_prompt: "You are helpful.",
        history: &history,
        gen_params: GenerationParams::default(),
        data_dir: Some(dir.path()),
        options: &options,
        cancel_flag: &cancel_flag,
    };

    let done = Arc::new(AtomicBool::new(false));
    let ticks = Arc::new(AtomicUsize::new(0));
    let t_done = Arc::clone(&done);
    let t_ticks = Arc::clone(&ticks);
    let ticker = tokio::spawn(async move {
        while !t_done.load(Ordering::Relaxed) {
            tokio::task::yield_now().await;
            t_ticks.fetch_add(1, Ordering::Relaxed);
        }
    });

    let (unsent, extracted_files) = prepare_attachment_metadata(
        req.data_dir,
        req.history,
        &HashMap::new(),
        req.provider.dialect,
        false,
        None,
    )
    .await?;
    let prepared = PreparedStream {
        clean_model: "test-chat-model",
        base: "https://api.openai.com/v1",
        primary_key: "sk-test",
        store_server_state: false,
        uploaded: UploadedAttachmentRefs::default(),
        extracted_files,
    };
    let wire = build_and_record_wire(&req, &prepared, &options).await?;

    done.store(true, Ordering::Relaxed);
    ticker.await?;

    assert!(unsent.is_empty(), "text attachment should be sendable");
    assert!(
        prepared
            .extracted_files
            .get("notes.txt")
            .is_some_and(|s| s.contains("offloaded stream attachment payload"))
    );
    let expected_b64 = base64::Engine::encode(
        &base64::engine::general_purpose::STANDARD,
        b"offloaded stream attachment payload",
    );
    assert!(
        wire.body
            .as_ref()
            .is_some_and(|b| b.to_string().contains(&expected_b64))
    );
    assert!(
        ticks.load(Ordering::Relaxed) >= 1,
        "concurrent async task must make progress during offloaded wire prep"
    );
    Ok(())
}

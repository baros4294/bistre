//! Projects: chats move out of a deleted project, and a chat in a project works in its folder
//! and sends its instructions.

use bistre_protocol::{ProjectRecord, ThreadMode};

use crate::egress_tests::{chat_reply, local_chat};
use crate::test_support::MockServer;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Deleting a project keeps its chats (outside any project); the default workspace and a
/// blank name are refused.
#[tokio::test]
async fn deleting_a_project_keeps_its_chats() -> TestResult {
    let server = MockServer::start(Vec::new()).await?;
    let chat = local_chat(&server).await?;
    let project = chat
        .engine
        .save_project(ProjectRecord {
            name: "  Novel  ".to_owned(),
            ..ProjectRecord::default()
        })
        .await?;
    assert_eq!(project.name, "Novel");
    chat.engine
        .move_thread_to_project(chat.thread_id.clone(), Some(project.id.clone()))
        .await?;
    let moved = chat.engine.storage.get_thread(&chat.thread_id)?;
    assert_eq!(moved.map(|t| t.workspace_id), Some(project.id.clone()));
    chat.engine.delete_project(project.id.clone()).await?;
    assert_eq!(
        chat.engine.list_projects().await?,
        Vec::<ProjectRecord>::new()
    );
    let kept = chat
        .engine
        .storage
        .get_thread(&chat.thread_id)?
        .ok_or("the chat is gone")?;
    assert_eq!(kept.workspace_id, bistre_storage::DEFAULT_WORKSPACE_ID);
    assert!(
        chat.engine
            .delete_project(bistre_storage::DEFAULT_WORKSPACE_ID.to_owned())
            .await
            .is_err()
    );
    assert!(
        chat.engine
            .save_project(ProjectRecord {
                name: " ".to_owned(),
                ..ProjectRecord::default()
            })
            .await
            .is_err()
    );
    Ok(())
}

/// A chat in a project sends the project's instructions and its tools work in the project's
/// folder, not the app's open folder.
#[tokio::test]
async fn a_chat_in_a_project_sends_its_instructions_and_uses_its_folder() -> TestResult {
    let server = MockServer::start(vec![chat_reply("ok")]).await?;
    let chat = local_chat(&server).await?;
    let open = tempfile::tempdir()?;
    let folder = tempfile::tempdir()?;
    chat.engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            open.path().display().to_string(),
        )
        .await?;
    let project = chat
        .engine
        .save_project(ProjectRecord {
            name: "Docs".to_owned(),
            folder_path: folder.path().display().to_string(),
            instructions: "Answer in British English.".to_owned(),
            ..ProjectRecord::default()
        })
        .await?;
    chat.engine
        .move_thread_to_project(chat.thread_id.clone(), Some(project.id))
        .await?;
    let catalog = crate::agent_tools::resolve_active_tool_catalog(
        &chat.engine.storage,
        Some(&chat.thread_id),
        ThreadMode::Act,
    )?;
    assert_eq!(catalog.workspace_root.as_deref(), Some(folder.path()));
    let outside = crate::agent_tools::resolve_active_tool_catalog(
        &chat.engine.storage,
        None,
        ThreadMode::Act,
    )?;
    assert_eq!(outside.workspace_root.as_deref(), Some(open.path()));

    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hi".to_owned())
        .await?;
    crate::egress_tests::diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    // The body is JSON, so the line break reads as `\n` there.
    let body = String::from_utf8_lossy(&seen.first().ok_or("no request")?.body).into_owned();
    assert!(
        body.contains(r"[Project instructions]\nAnswer in British English."),
        "{body}"
    );

    // The context gauge counts the same block on its own row.
    let leaf = chat
        .engine
        .list_nodes(chat.thread_id.clone())
        .await?
        .last()
        .map(|n| n.id.clone())
        .ok_or("no reply")?;
    let breakdown = crate::context_breakdown::branch_context_breakdown(
        &chat.engine.storage,
        None,
        &chat.thread_id,
        &leaf,
        "",
        &|_| None,
    )?;
    assert_eq!(
        breakdown.tokens_of(crate::context_breakdown::ContextCategoryKind::ProjectInstructions),
        crate::compaction::estimate_tokens_for_model(
            "[Project instructions]\nAnswer in British English.",
            None
        )
    );
    Ok(())
}

/// Batch move updates all threads atomically and revokes remembered approvals once; batch pin and
/// batch delete update/remove every target thread via the engine RPC boundary.
#[tokio::test]
async fn batch_thread_operations_move_pin_delete_and_revoke_approvals() -> TestResult {
    let server = MockServer::start(Vec::new()).await?;
    let chat = local_chat(&server).await?;
    let second = chat
        .engine
        .create_thread(None, "Second".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let project = chat
        .engine
        .save_project(ProjectRecord {
            name: "Batch Project".to_owned(),
            ..ProjectRecord::default()
        })
        .await?;

    let args = serde_json::json!({"path": "README.md"});
    bistre_protocol::lock_or_recover(&chat.engine.thread_auto_approvals, "approval_memory").grant(
        &chat.thread_id,
        "read_file",
        &args,
        bistre_protocol::ToolRiskTier::Tier0ReadOnly,
        None,
    );
    assert!(
        bistre_protocol::lock_or_recover(&chat.engine.thread_auto_approvals, "approval_memory")
            .is_granted(&chat.thread_id, "read_file", &args, None)
    );

    let moved = chat
        .engine
        .move_threads_to_project_batch(
            vec![chat.thread_id.clone(), second.id.clone()],
            Some(project.id.clone()),
        )
        .await?;
    assert_eq!(moved, 2);
    assert!(
        !bistre_protocol::lock_or_recover(&chat.engine.thread_auto_approvals, "approval_memory")
            .is_granted(&chat.thread_id, "read_file", &args, None)
    );

    let pinned = chat
        .engine
        .set_threads_pinned_batch(vec![chat.thread_id.clone(), second.id.clone()], true)
        .await?;
    assert_eq!(pinned, 2);
    assert_eq!(
        chat.engine
            .storage
            .get_thread(&second.id)?
            .map(|t| t.is_pinned),
        Some(true)
    );

    let deleted = chat
        .engine
        .delete_threads_batch(vec![chat.thread_id.clone(), second.id.clone()])
        .await?;
    assert_eq!(deleted, 2);
    assert!(chat.engine.storage.get_thread(&chat.thread_id)?.is_none());
    assert!(chat.engine.storage.get_thread(&second.id)?.is_none());
    Ok(())
}

/// Deleting a missing thread fails with `StorageNotFound` and skips forensic purges;
/// deleting an existing thread removes its spilled `tool_blobs/` artifacts.
#[tokio::test]
async fn delete_thread_and_batch_enforce_existence_and_forensic_purge() -> TestResult {
    let server = MockServer::start(Vec::new()).await?;
    let chat = local_chat(&server).await?;
    let blobs_dir = chat.engine.data_dir.join("tool_blobs");
    std::fs::create_dir_all(&blobs_dir)?;

    let missing_id = "missing-thread-id";
    let ghost_blob = blobs_dir.join(format!(
        "{}ghost.txt",
        crate::tool_spill::thread_blob_prefix(missing_id)
    ));
    std::io::Write::write_all(&mut std::fs::File::create(&ghost_blob)?, b"keep-zero")?;

    let Err(missing_err) = chat.engine.delete_thread(missing_id.to_owned()).await else {
        return Err("deleting a missing thread must return StorageNotFound".into());
    };
    assert_eq!(
        missing_err.key,
        bistre_protocol::DiagnosticKey::StorageNotFound
    );
    assert!(
        std::fs::metadata(&ghost_blob).is_ok(),
        "zero deleted rows must not purge disk artifacts"
    );

    let batch_zero = chat
        .engine
        .delete_threads_batch(vec![missing_id.to_owned()])
        .await?;
    assert_eq!(batch_zero, 0);
    assert!(
        std::fs::metadata(&ghost_blob).is_ok(),
        "batch delete of missing threads must not purge disk artifacts"
    );

    let real_blob = blobs_dir.join(format!(
        "{}real.txt",
        crate::tool_spill::thread_blob_prefix(&chat.thread_id)
    ));
    std::io::Write::write_all(&mut std::fs::File::create(&real_blob)?, b"purge-one")?;
    chat.engine.delete_thread(chat.thread_id.clone()).await?;
    assert!(chat.engine.storage.get_thread(&chat.thread_id)?.is_none());
    assert!(
        matches!(
            std::fs::metadata(&real_blob),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ),
        "deleting an existing thread must purge its tool_blobs artifact"
    );

    let second = chat
        .engine
        .create_thread(None, "Second batch".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let second_blob = blobs_dir.join(format!(
        "{}batch.txt",
        crate::tool_spill::thread_blob_prefix(&second.id)
    ));
    std::io::Write::write_all(&mut std::fs::File::create(&second_blob)?, b"purge-batch")?;
    let deleted = chat
        .engine
        .delete_threads_batch(vec![second.id.clone()])
        .await?;
    assert_eq!(deleted, 1);
    assert!(chat.engine.storage.get_thread(&second.id)?.is_none());
    assert!(
        matches!(
            std::fs::metadata(&second_blob),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ),
        "batch delete of existing thread must purge its tool_blobs artifact"
    );
    Ok(())
}

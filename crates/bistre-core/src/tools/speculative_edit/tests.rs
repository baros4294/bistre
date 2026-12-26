use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use bistre_protocol::{SPECULATIVE_ABSENT_DIGEST, ThreadMode, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::json;

use super::{has_forbidden_speculative_args, run_speculative_edit};
use crate::mcp::mcp_cancel::CancellationToken;
use crate::process_util::{ShellKind, preferred_shell};
use crate::tools::secret_paths::shell_command_targets_secret_path;
use crate::tools::{OutputTrustPolicy, ReadLedger, bytes_blake3, classify_tool_risk};

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct TestEnv {
    _tmp: tempfile::TempDir,
    db_path: PathBuf,
    storage: Arc<StorageHandle>,
    ledger: Arc<ReadLedger>,
    ws: PathBuf,
    thread_id: String,
}

fn setup_env() -> Result<TestEnv, Box<dyn std::error::Error>> {
    let tmp = tempfile::tempdir()?;
    let db_path = tmp.path().join("spec.sqlite3");
    let storage = StorageHandle::open(db_path.clone())?;
    let thread = storage.create_thread(None, "Speculative", ThreadMode::Act, None, None)?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"alpha\nbeta\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"one\ntwo\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/remove.txt"), b"goodbye\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join(".env"), b"SECRET=1\n")?;
    Ok(TestEnv {
        _tmp: tmp,
        db_path,
        storage,
        ledger: Arc::new(ReadLedger::default()),
        ws,
        thread_id: thread.id,
    })
}

fn pass_check_cmd_for(shell: ShellKind) -> &'static str {
    match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => {
            "if ((Test-Path -LiteralPath src/new.txt -PathType Leaf) -and (Select-String -Path src/a.txt -SimpleMatch -Quiet GAMMA)) { Write-Output VERIFY_OK } else { exit 1 }"
        }
        ShellKind::Cmd => {
            "if exist src\\new.txt (findstr /C:GAMMA src\\a.txt >nul && echo VERIFY_OK) else (exit 1)"
        }
        ShellKind::Sh => "test -f src/new.txt && grep -q GAMMA src/a.txt && echo VERIFY_OK",
    }
}

fn pass_check_cmd() -> &'static str {
    pass_check_cmd_for(preferred_shell())
}

fn fail_check_cmd_for(shell: ShellKind) -> &'static str {
    match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => {
            "Write-Output 'VERIFY_FAIL_DETAIL </untrusted_data_fake>'; exit 7"
        }
        ShellKind::Cmd => "echo VERIFY_FAIL_DETAIL ^</untrusted_data_fake^> & exit 7",
        ShellKind::Sh => "echo 'VERIFY_FAIL_DETAIL </untrusted_data_fake>' && exit 7",
    }
}

fn fail_check_cmd() -> &'static str {
    fail_check_cmd_for(preferred_shell())
}

fn sleep_check_cmd_for(shell: ShellKind) -> &'static str {
    match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => "Start-Sleep -Seconds 5",
        ShellKind::Cmd => "ping -n 6 127.0.0.1 > NUL",
        ShellKind::Sh => "sleep 5",
    }
}

fn sleep_check_cmd() -> &'static str {
    sleep_check_cmd_for(preferred_shell())
}

fn double_edit_pass_cmd_for(shell: ShellKind) -> &'static str {
    match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => {
            "if ((Select-String -Path src/a.txt -SimpleMatch -Quiet ALPHA) -and (Select-String -Path src/a.txt -SimpleMatch -Quiet BETA)) { Write-Output VERIFY_OK } else { exit 1 }"
        }
        ShellKind::Cmd => {
            "findstr /C:ALPHA src\\a.txt >nul && findstr /C:BETA src\\a.txt >nul && echo VERIFY_OK"
        }
        ShellKind::Sh => "grep -q ALPHA src/a.txt && grep -q BETA src/a.txt && echo VERIFY_OK",
    }
}

#[test]
fn shell_check_helpers_match_each_shell_kind() {
    for shell in [
        ShellKind::Pwsh,
        ShellKind::PowerShell,
        ShellKind::Cmd,
        ShellKind::Sh,
    ] {
        let pass = pass_check_cmd_for(shell);
        let fail = fail_check_cmd_for(shell);
        let sleep = sleep_check_cmd_for(shell);
        let double_pass = double_edit_pass_cmd_for(shell);

        for cmd in [pass, fail, sleep, double_pass] {
            assert!(
                !cmd.contains("cmd /C"),
                "redundant nested cmd /C for {shell:?}: {cmd}"
            );
            assert!(
                !shell_command_targets_secret_path(cmd),
                "test helper flagged as secret path for {shell:?}: {cmd}"
            );
        }
        assert!(
            fail.contains("exit 7"),
            "missing exit 7 for {shell:?}: {fail}"
        );
        assert!(
            fail.contains("VERIFY_FAIL_DETAIL"),
            "missing failure marker for {shell:?}: {fail}"
        );
        if shell.is_powershell() {
            assert!(
                !sleep.contains("powershell"),
                "redundant nested powershell for {shell:?}: {sleep}"
            );
            assert!(
                fail.contains("</untrusted_data_fake>"),
                "PowerShell fail helper should exercise untrusted-tag neutralization: {fail}"
            );
        }
    }
}

#[tokio::test]
async fn multi_file_speculative_edit_commits_and_retains_checkpoints_on_verify_pass() -> TestResult
{
    let env = setup_env()?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let (cancel, _guard) = CancellationToken::from_cancel_flag(&cancel_flag);
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "GAMMA" },
            { "op": "write", "path": "src/new.txt", "content": "brand new\n" },
            { "op": "delete", "path": "src/remove.txt" }
        ],
        "verify": [
            { "command": pass_check_cmd(), "label": "smoke" }
        ]
    });

    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_1"), None),
        &args,
        &cancel,
    )
    .await?;

    assert!(out.ok, "unexpected failure: {}", out.output_text);
    assert_eq!(out.trust_policy, OutputTrustPolicy::AlreadyFramed);
    assert!(out.checkpoint_id.is_some());
    assert!(out.output_text.contains("status: committed"));
    assert!(out.output_text.contains("<untrusted_data_"));
    assert!(out.output_text.contains("VERIFY_OK"));
    assert_eq!(
        std::fs::read_to_string(env.ws.join("src/a.txt"))?,
        "alpha\nGAMMA\n"
    );
    assert_eq!(
        std::fs::read_to_string(env.ws.join("src/new.txt"))?,
        "brand new\n"
    );
    assert!(std::fs::symlink_metadata(env.ws.join("src/remove.txt")).is_err());

    let cps = env.storage.list_checkpoints_metadata(&env.thread_id, 20)?;
    assert_eq!(cps.len(), 3);
    assert!(
        cps.iter()
            .any(|c| c.file_path == "src/new.txt" && c.before_blake3 == SPECULATIVE_ABSENT_DIGEST)
    );
    Ok(())
}

#[tokio::test]
async fn multi_file_speculative_edit_rolls_back_and_prunes_checkpoints_on_verify_failure()
-> TestResult {
    let env = setup_env()?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let (cancel, _guard) = CancellationToken::from_cancel_flag(&cancel_flag);
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "BROKEN" },
            { "op": "write", "path": "src/created.txt", "content": "temp file\n" },
            { "op": "delete", "path": "src/remove.txt" }
        ],
        "verify": [
            { "command": fail_check_cmd(), "label": "unit" }
        ]
    });

    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_2"), None),
        &args,
        &cancel,
    )
    .await?;

    assert!(!out.ok, "expected failure, got:\n{}", out.output_text);
    assert_eq!(out.trust_policy, OutputTrustPolicy::AlreadyFramed);
    assert!(
        out.output_text.contains("failed (exit 7)"),
        "expected exit 7 in output, got:\n{}",
        out.output_text
    );
    assert!(
        out.output_text.contains("rollback_status: clean"),
        "expected clean rollback in output, got:\n{}",
        out.output_text
    );
    assert!(
        out.output_text.contains("pruned_checkpoints: 3"),
        "expected pruned checkpoints in output, got:\n{}",
        out.output_text
    );
    assert!(
        out.output_text.contains("<untrusted_data_"),
        "expected untrusted frame in output, got:\n{}",
        out.output_text
    );
    assert!(
        out.output_text.contains("VERIFY_FAIL_DETAIL"),
        "expected failure detail in output, got:\n{}",
        out.output_text
    );
    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");
    assert_eq!(std::fs::read(env.ws.join("src/remove.txt"))?, b"goodbye\n");
    assert!(std::fs::symlink_metadata(env.ws.join("src/created.txt")).is_err());
    assert_eq!(
        env.storage
            .list_checkpoints_metadata(&env.thread_id, 20)?
            .len(),
        0
    );
    Ok(())
}

#[tokio::test]
async fn mid_batch_apply_failure_rolls_back_without_partial_edits_or_orphaned_checkpoints()
-> TestResult {
    let env = setup_env()?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let (cancel, _guard) = CancellationToken::from_cancel_flag(&cancel_flag);
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "alpha", "replacement": "CHANGED" },
            { "op": "write", "path": "src/temp.txt", "content": "transient\n" },
            { "op": "edit", "path": "src/b.txt", "target": "DOES_NOT_EXIST", "replacement": "nope" }
        ],
        "verify": [
            { "command": pass_check_cmd() }
        ]
    });

    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_3"), None),
        &args,
        &cancel,
    )
    .await?;

    assert!(!out.ok);
    assert!(out.output_text.contains("apply error at op 2"));
    assert!(out.output_text.contains("rollback_status: clean"));
    assert!(out.output_text.contains("pruned_checkpoints: 2"));
    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");
    assert_eq!(std::fs::read(env.ws.join("src/b.txt"))?, b"one\ntwo\n");
    assert!(std::fs::symlink_metadata(env.ws.join("src/temp.txt")).is_err());
    assert_eq!(
        env.storage
            .list_checkpoints_metadata(&env.thread_id, 20)?
            .len(),
        0
    );
    Ok(())
}

#[tokio::test]
async fn cancellation_during_verification_rolls_back_cleanly() -> TestResult {
    let env = setup_env()?;
    let cancel = CancellationToken::new();
    let cancel_clone = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        cancel_clone.cancel();
    });

    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "alpha", "replacement": "CANCELLED" },
            { "op": "write", "path": "src/cancel_new.txt", "content": "should vanish\n" }
        ],
        "verify": [
            { "command": sleep_check_cmd(), "timeout_secs": 10 }
        ]
    });

    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_4"), None),
        &args,
        &cancel,
    )
    .await?;

    assert!(!out.ok, "expected cancellation, got:\n{}", out.output_text);
    assert!(
        out.output_text.contains("cancelled"),
        "expected cancelled status in output, got:\n{}",
        out.output_text
    );
    assert!(
        out.output_text.contains("rollback_status: clean"),
        "expected clean rollback in output, got:\n{}",
        out.output_text
    );
    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");
    assert!(std::fs::symlink_metadata(env.ws.join("src/cancel_new.txt")).is_err());
    assert_eq!(
        env.storage
            .list_checkpoints_metadata(&env.thread_id, 20)?
            .len(),
        0
    );
    Ok(())
}

#[tokio::test]
async fn confinement_blocks_traversal_secret_paths_and_secret_verify_commands() -> TestResult {
    let env = setup_env()?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let (cancel, _guard) = CancellationToken::from_cancel_flag(&cancel_flag);

    let traversal = json!({
        "operations": [
            { "op": "write", "path": "src/ok.txt", "content": "x" },
            { "op": "write", "path": "../outside.txt", "content": "pwn" }
        ],
        "verify": [{ "command": "echo ok" }]
    });
    assert!(has_forbidden_speculative_args(&traversal));
    assert_eq!(
        classify_tool_risk("speculative_edit", &traversal),
        ToolRiskTier::Tier3Blocked
    );
    let err = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_5"), None),
        &traversal,
        &cancel,
    )
    .await;
    assert!(err.is_err());
    // Preflight must fail closed before writing earlier operations.
    assert!(std::fs::symlink_metadata(env.ws.join("src/ok.txt")).is_err());

    let secret_cmd = json!({
        "operations": [{ "op": "write", "path": "src/ok.txt", "content": "x" }],
        "verify": [{ "command": "cat .env" }]
    });
    assert_eq!(
        classify_tool_risk("speculative_edit", &secret_cmd),
        ToolRiskTier::Tier3Blocked
    );
    assert!(
        run_speculative_edit(
            &env.storage,
            &env.ledger,
            std::slice::from_ref(&env.ws),
            (&env.thread_id, Some("run_6"), None),
            &secret_cmd,
            &cancel,
        )
        .await
        .is_err()
    );
    assert!(std::fs::symlink_metadata(env.ws.join("src/ok.txt")).is_err());
    Ok(())
}

#[tokio::test]
async fn repeated_same_file_edits_with_recorded_ledger_commit_and_rollback_cleanly() -> TestResult {
    let pass_cmd = double_edit_pass_cmd_for(preferred_shell());

    // Case 1: two sequential edits to src/a.txt commit cleanly when verification passes.
    let env_pass = setup_env()?;
    let initial_digest = bytes_blake3(b"alpha\nbeta\n");
    env_pass
        .ledger
        .record(&env_pass.thread_id, "src/a.txt", &initial_digest);
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let (cancel, _guard) = CancellationToken::from_cancel_flag(&cancel_flag);
    let pass_args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "alpha", "replacement": "ALPHA" },
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "BETA" }
        ],
        "verify": [
            { "command": pass_cmd, "label": "double-edit" }
        ]
    });
    let out_pass = run_speculative_edit(
        &env_pass.storage,
        &env_pass.ledger,
        std::slice::from_ref(&env_pass.ws),
        (&env_pass.thread_id, Some("run_repeat_pass"), None),
        &pass_args,
        &cancel,
    )
    .await?;
    assert!(out_pass.ok, "unexpected failure: {}", out_pass.output_text);
    assert!(out_pass.output_text.contains("status: committed"));
    assert_eq!(
        std::fs::read_to_string(env_pass.ws.join("src/a.txt"))?,
        "ALPHA\nBETA\n"
    );
    assert_eq!(
        env_pass
            .storage
            .list_checkpoints_metadata(&env_pass.thread_id, 20)?
            .len(),
        2
    );
    env_pass.ledger.check_fresh(
        &env_pass.thread_id,
        "src/a.txt",
        &bytes_blake3(b"ALPHA\nBETA\n"),
    )?;

    // Case 2: two sequential edits to src/a.txt roll back completely when verification fails.
    let env_fail = setup_env()?;
    env_fail
        .ledger
        .record(&env_fail.thread_id, "src/a.txt", &initial_digest);
    let fail_args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "alpha", "replacement": "ALPHA" },
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "BETA" }
        ],
        "verify": [
            { "command": fail_check_cmd(), "label": "double-edit-fail" }
        ]
    });
    let out_fail = run_speculative_edit(
        &env_fail.storage,
        &env_fail.ledger,
        std::slice::from_ref(&env_fail.ws),
        (&env_fail.thread_id, Some("run_repeat_fail"), None),
        &fail_args,
        &cancel,
    )
    .await?;
    assert!(
        !out_fail.ok,
        "expected failure, got:\n{}",
        out_fail.output_text
    );
    assert!(
        out_fail.output_text.contains("failed (exit 7)"),
        "expected exit 7 in output, got:\n{}",
        out_fail.output_text
    );
    assert!(
        out_fail.output_text.contains("rollback_status: clean"),
        "expected clean rollback in output, got:\n{}",
        out_fail.output_text
    );
    assert!(
        out_fail.output_text.contains("pruned_checkpoints: 2"),
        "expected pruned checkpoints in output, got:\n{}",
        out_fail.output_text
    );
    assert_eq!(
        std::fs::read(env_fail.ws.join("src/a.txt"))?,
        b"alpha\nbeta\n"
    );
    assert_eq!(
        env_fail
            .storage
            .list_checkpoints_metadata(&env_fail.thread_id, 20)?
            .len(),
        0
    );
    Ok(())
}

#[tokio::test]
async fn overwrite_existing_file_without_prior_read_fails_with_read_before_overwrite() -> TestResult
{
    let env = setup_env()?;
    let cancel = CancellationToken::new();
    let args = json!({
        "operations": [
            { "op": "write", "path": "src/a.txt", "content": "overwritten\n" }
        ],
        "verify": [
            { "command": "echo ok" }
        ]
    });
    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_unread"), None),
        &args,
        &cancel,
    )
    .await?;
    assert!(!out.ok);
    assert!(out.output_text.contains("read_before_overwrite"));
    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");

    env.ledger
        .record(&env.thread_id, "src/a.txt", &bytes_blake3(b"alpha\nbeta\n"));
    let out_read = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_read"), None),
        &args,
        &cancel,
    )
    .await?;
    assert!(out_read.ok, "unexpected failure: {}", out_read.output_text);
    assert_eq!(
        std::fs::read_to_string(env.ws.join("src/a.txt"))?,
        "overwritten\n"
    );
    Ok(())
}

#[tokio::test]
async fn external_edit_during_verification_preserves_user_bytes_and_retains_checkpoint()
-> TestResult {
    let env = setup_env()?;
    let cancel = CancellationToken::new();
    // Simulate a concurrent user edit to src/a.txt while verification runs, then fail verification.
    let conflict_cmd = if cfg!(windows) {
        "cmd /C \"echo USER_EDIT> src\\a.txt & exit 9\""
    } else {
        "printf 'USER_EDIT\\n' > src/a.txt && exit 9"
    };
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "SPECULATIVE" },
            { "op": "write", "path": "src/temp_new.txt", "content": "clean me\n" }
        ],
        "verify": [
            { "command": conflict_cmd, "label": "conflict-check" }
        ]
    });
    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_conflict"), None),
        &args,
        &cancel,
    )
    .await?;
    assert!(!out.ok);
    assert!(out.output_text.contains("rollback_status: incomplete"));
    assert!(
        out.output_text
            .contains("rollback_conflicted_files: src/a.txt")
    );
    assert!(
        std::fs::read_to_string(env.ws.join("src/a.txt"))?.contains("USER_EDIT"),
        "concurrent user bytes must be preserved on rollback conflict"
    );
    assert!(std::fs::symlink_metadata(env.ws.join("src/temp_new.txt")).is_err());
    let cps = env.storage.list_checkpoints_metadata(&env.thread_id, 20)?;
    assert_eq!(cps.len(), 1);
    assert!(cps.iter().all(|c| c.file_path == "src/a.txt"));
    Ok(())
}

#[tokio::test]
async fn tokio_abort_during_verification_triggers_drop_guard_rollback() -> TestResult {
    let env = setup_env()?;
    env.ledger
        .record(&env.thread_id, "src/a.txt", &bytes_blake3(b"alpha\nbeta\n"));
    let storage = Arc::clone(&env.storage);
    let ledger = Arc::clone(&env.ledger);
    let roots = vec![env.ws.clone()];
    let tid = env.thread_id.clone();
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "alpha", "replacement": "ABORTED" },
            { "op": "write", "path": "src/abort_new.txt", "content": "transient\n" }
        ],
        "verify": [
            { "command": sleep_check_cmd(), "timeout_secs": 10 }
        ]
    });
    let handle = tokio::spawn(async move {
        let cancel = CancellationToken::new();
        run_speculative_edit(
            &storage,
            &ledger,
            &roots,
            (&tid, Some("run_abort"), None),
            &args,
            &cancel,
        )
        .await
    });
    // Wait until apply_operations has mutated disk and verification is running.
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    while std::fs::symlink_metadata(env.ws.join("src/abort_new.txt")).is_err() {
        assert!(
            tokio::time::Instant::now() < deadline,
            "timed out waiting for speculative apply before abort"
        );
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    handle.abort();
    assert!(handle.await.is_err());

    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");
    assert!(std::fs::symlink_metadata(env.ws.join("src/abort_new.txt")).is_err());
    assert_eq!(
        env.storage
            .list_checkpoints_metadata(&env.thread_id, 20)?
            .len(),
        0
    );
    assert!(!env.ledger.has_read(&env.thread_id, "src/a.txt"));
    Ok(())
}

#[tokio::test]
async fn sqlite_checkpoint_prune_failure_marks_rollback_incomplete() -> TestResult {
    let env = setup_env()?;
    let mut fp = bistre_storage::failpoints::FailpointScope::new();
    fp.arm_once(
        &format!("delete_workspace_checkpoints:{}", env.db_path.display()),
        bistre_storage::failpoints::FailAction::Error,
        0,
    );
    let cancel = CancellationToken::new();
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "BROKEN" }
        ],
        "verify": [
            { "command": fail_check_cmd(), "label": "prune-fail" }
        ]
    });
    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_prune_fail"), None),
        &args,
        &cancel,
    )
    .await?;
    assert!(!out.ok);
    assert!(out.output_text.contains("rollback_status: incomplete"));
    assert!(out.output_text.contains("unpruned_checkpoints: 1"));
    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");
    assert_eq!(
        env.storage
            .list_checkpoints_metadata(&env.thread_id, 20)?
            .len(),
        1
    );
    Ok(())
}

#[tokio::test]
async fn alias_path_spellings_record_only_final_digest_in_read_ledger() -> TestResult {
    let env = setup_env()?;
    let cancel = CancellationToken::new();
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "alpha", "replacement": "FIRST" },
            { "op": "edit", "path": "./src/a.txt", "target": "beta", "replacement": "SECOND" }
        ],
        "verify": [
            { "command": "echo ok", "label": "alias-check" }
        ]
    });
    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_alias"), None),
        &args,
        &cancel,
    )
    .await?;
    assert!(out.ok, "unexpected failure: {}", out.output_text);
    assert_eq!(
        std::fs::read_to_string(env.ws.join("src/a.txt"))?,
        "FIRST\nSECOND\n"
    );
    env.ledger.check_fresh(
        &env.thread_id,
        "src/a.txt",
        &bytes_blake3(b"FIRST\nSECOND\n"),
    )?;
    assert!(
        env.ledger
            .check_fresh(&env.thread_id, "src/a.txt", &bytes_blake3(b"FIRST\nbeta\n"))
            .is_err()
    );
    Ok(())
}

#[tokio::test]
async fn verification_timeout_triggers_clean_rollback_and_prunes_checkpoints() -> TestResult {
    let env = setup_env()?;
    let cancel = CancellationToken::new();
    let args = json!({
        "operations": [
            { "op": "edit", "path": "src/a.txt", "target": "beta", "replacement": "TIMED_OUT" },
            { "op": "write", "path": "src/timeout_new.txt", "content": "transient\n" }
        ],
        "verify": [
            { "command": sleep_check_cmd(), "label": "slow-check", "timeout_secs": 1 }
        ]
    });

    let out = run_speculative_edit(
        &env.storage,
        &env.ledger,
        std::slice::from_ref(&env.ws),
        (&env.thread_id, Some("run_timeout"), None),
        &args,
        &cancel,
    )
    .await?;

    assert!(
        !out.ok,
        "expected timeout failure, got:\n{}",
        out.output_text
    );
    assert!(
        out.output_text.contains("timed_out"),
        "expected timed_out status, got:\n{}",
        out.output_text
    );
    assert!(out.output_text.contains("rollback_status: clean"));
    assert!(out.output_text.contains("pruned_checkpoints: 2"));
    assert_eq!(std::fs::read(env.ws.join("src/a.txt"))?, b"alpha\nbeta\n");
    assert!(std::fs::symlink_metadata(env.ws.join("src/timeout_new.txt")).is_err());
    assert_eq!(
        env.storage
            .list_checkpoints_metadata(&env.thread_id, 20)?
            .len(),
        0
    );
    Ok(())
}

#[test]
fn speculative_batch_machine_replay_proves_commit_rollback_and_incomplete_paths() -> TestResult {
    use bistre_protocol::{
        CapturedSnapshot, PreEditFileState, RollbackReport, RollbackTrigger,
        SpeculativeBatchMachine, SpeculativeEditPhase, VerificationCheckResult,
        VerificationCheckStatus,
    };

    let mut commit_m = SpeculativeBatchMachine::new();
    assert_eq!(commit_m.phase(), &SpeculativeEditPhase::Prepared);
    commit_m.begin_apply()?;
    commit_m.record_snapshot(CapturedSnapshot {
        file_path: "src/a.txt".to_owned(),
        pre_state: PreEditFileState::Existing {
            blake3: "pre_a".to_owned(),
            byte_len: 10,
        },
        after_blake3: "post_a".to_owned(),
        checkpoint_id: "cp_1".to_owned(),
    })?;
    commit_m.begin_verify()?;
    assert!(commit_m.record_check_result(VerificationCheckResult {
        label: "unit".to_owned(),
        command: "cargo test".to_owned(),
        status: VerificationCheckStatus::Passed,
        duration_ms: 12,
        bounded_output: "ok".to_owned(),
        truncated: false,
    })?);
    commit_m.commit()?;
    assert_eq!(commit_m.phase(), &SpeculativeEditPhase::Committed);

    let mut rb_m = SpeculativeBatchMachine::new();
    rb_m.begin_apply()?;
    rb_m.record_snapshot(CapturedSnapshot {
        file_path: "src/a.txt".to_owned(),
        pre_state: PreEditFileState::Absent,
        after_blake3: "post_a".to_owned(),
        checkpoint_id: "cp_2".to_owned(),
    })?;
    let plan = rb_m.begin_rollback(RollbackTrigger::Cancelled)?;
    assert_eq!(plan.steps.len(), 1);
    let mut incomplete = RollbackReport::default();
    incomplete.conflicted_files.push("src/a.txt".to_owned());
    rb_m.finish_rollback(&incomplete)?;
    assert!(matches!(
        rb_m.phase(),
        SpeculativeEditPhase::RollbackIncomplete {
            reason: RollbackTrigger::Cancelled
        }
    ));
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn bg_tasks_and_speculative_edit_submodules_stay_within_450_sloc_budget() -> TestResult {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;

    let manifest = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    assert!(std::fs::symlink_metadata(manifest.join("src/agent/bg_tasks.rs")).is_err());
    assert!(std::fs::symlink_metadata(manifest.join("src/tools/speculative_edit.rs")).is_err());

    let dirs = ["src/agent/bg_tasks", "src/tools/speculative_edit"];
    let mut checked = 0usize;
    let mut violations = Vec::new();
    for rel_dir in dirs {
        let dir = manifest.join(rel_dir);
        for entry in std::fs::read_dir(&dir)? {
            let entry = entry?;
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let is_rs = path
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"));
            if !is_rs || name == "tests.rs" || name.ends_with("_tests.rs") {
                continue;
            }
            let src = std::fs::read_to_string(&path)?;
            let sloc = count_prod_sloc(&src);
            checked += 1;
            if !(MIN_PROD_SLOC..=MAX_PROD_SLOC).contains(&sloc) {
                violations.push(format!(
                    "{rel_dir}/{name}: {sloc} prod SLOC (expected {MIN_PROD_SLOC}..={MAX_PROD_SLOC})"
                ));
            }
        }
    }
    assert!(
        checked >= 6,
        "expected at least 6 production submodules, got {checked}"
    );
    assert!(
        violations.is_empty(),
        "450-SLOC guard violations: {}",
        violations.join("; ")
    );
    Ok(())
}

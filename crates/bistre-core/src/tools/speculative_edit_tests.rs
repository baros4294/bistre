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
    storage: Arc<StorageHandle>,
    ledger: Arc<ReadLedger>,
    ws: PathBuf,
    thread_id: String,
}

fn setup_env() -> Result<TestEnv, Box<dyn std::error::Error>> {
    let tmp = tempfile::tempdir()?;
    let storage = StorageHandle::open(tmp.path().join("spec.sqlite3"))?;
    let thread = storage.create_thread(None, "Speculative", ThreadMode::Act, None, None)?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"alpha\nbeta\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"one\ntwo\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/remove.txt"), b"goodbye\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join(".env"), b"SECRET=1\n")?;
    Ok(TestEnv {
        _tmp: tmp,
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

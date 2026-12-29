use super::*;

fn sample_snap(path: &str, pre: PreEditFileState, after: &str, cp_id: &str) -> CapturedSnapshot {
    CapturedSnapshot {
        file_path: path.to_owned(),
        pre_state: pre,
        after_blake3: after.to_owned(),
        checkpoint_id: cp_id.to_owned(),
    }
}

fn sample_check(cmd: &str, status: VerificationCheckStatus) -> VerificationCheckResult {
    VerificationCheckResult {
        label: cmd.to_owned(),
        command: cmd.to_owned(),
        status,
        duration_ms: 42,
        bounded_output: "ok".to_owned(),
        truncated: false,
    }
}

#[test]
fn validate_request_rejects_empty_ops_empty_verify_and_blank_fields() {
    let empty_ops = SpeculativeEditRequest {
        operations: vec![],
        verify: vec![VerificationCommand {
            command: "cargo test".to_owned(),
            label: None,
            timeout_secs: None,
        }],
    };
    assert!(validate_speculative_request(&empty_ops).is_err());

    let empty_verify = SpeculativeEditRequest {
        operations: vec![SpeculativeFileOp::Write {
            path: "a.rs".to_owned(),
            content: "fn main() {}".to_owned(),
        }],
        verify: vec![],
    };
    assert!(validate_speculative_request(&empty_verify).is_err());

    let empty_target = SpeculativeEditRequest {
        operations: vec![SpeculativeFileOp::Edit {
            path: "a.rs".to_owned(),
            target: String::new(),
            replacement: "x".to_owned(),
            replace_all: false,
        }],
        verify: vec![VerificationCommand {
            command: "cargo check".to_owned(),
            label: None,
            timeout_secs: None,
        }],
    };
    assert!(validate_speculative_request(&empty_target).is_err());

    let blank_cmd = SpeculativeEditRequest {
        operations: vec![SpeculativeFileOp::Delete {
            path: "a.rs".to_owned(),
        }],
        verify: vec![VerificationCommand {
            command: "   ".to_owned(),
            label: None,
            timeout_secs: None,
        }],
    };
    assert!(validate_speculative_request(&blank_cmd).is_err());
}

#[test]
fn rollback_plan_handles_modified_deleted_created_and_repeated_edits()
-> Result<(), Box<dyn std::error::Error>> {
    let mut m = SpeculativeBatchMachine::new();
    m.begin_apply()?;
    m.record_snapshot(sample_snap(
        "src/lib.rs",
        PreEditFileState::Existing {
            blake3: "orig_lib".to_owned(),
            byte_len: 100,
        },
        "mod_lib_1",
        "cp_1",
    ))?;
    m.record_snapshot(sample_snap(
        "src/new.rs",
        PreEditFileState::Absent,
        "new_hash_1",
        "cp_2",
    ))?;
    m.record_snapshot(sample_snap(
        "src/old.rs",
        PreEditFileState::Existing {
            blake3: "orig_old".to_owned(),
            byte_len: 50,
        },
        SPECULATIVE_ABSENT_DIGEST,
        "cp_3",
    ))?;
    // Second mutation to the newly created file must still roll back as DeleteCreatedFile
    // and prune both checkpoints cp_2 and cp_4.
    m.record_snapshot(sample_snap(
        "src/new.rs",
        PreEditFileState::Existing {
            blake3: "new_hash_1".to_owned(),
            byte_len: 20,
        },
        "new_hash_2",
        "cp_4",
    ))?;

    let plan = m.begin_rollback(RollbackTrigger::Cancelled)?;
    let [s0, s1, s2] = plan.steps.as_slice() else {
        return Err(format!("expected 3 rollback steps, got {}", plan.steps.len()).into());
    };
    assert_eq!(s0.file_path, "src/old.rs");
    assert_eq!(s0.action, RollbackAction::RestoreContent);
    assert_eq!(s0.expected_pre_blake3, "orig_old");
    assert_eq!(s0.expected_after_blake3, SPECULATIVE_ABSENT_DIGEST);
    assert_eq!(s1.file_path, "src/new.rs");
    assert_eq!(s1.action, RollbackAction::DeleteCreatedFile);
    assert_eq!(s1.expected_pre_blake3, SPECULATIVE_ABSENT_DIGEST);
    assert_eq!(s1.expected_after_blake3, "new_hash_2");
    assert_eq!(s1.checkpoint_ids, vec!["cp_2", "cp_4"]);
    assert_eq!(s2.file_path, "src/lib.rs");
    assert_eq!(s2.action, RollbackAction::RestoreContent);
    assert_eq!(s2.expected_after_blake3, "mod_lib_1");
    assert_eq!(
        plan.all_checkpoint_ids(),
        vec!["cp_3", "cp_2", "cp_4", "cp_1"]
    );
    Ok(())
}

#[test]
fn state_machine_enforces_valid_transitions_and_commit_invariants()
-> Result<(), Box<dyn std::error::Error>> {
    let mut m = SpeculativeBatchMachine::new();
    // Cannot record snapshot or verify before begin_apply.
    assert!(m.begin_verify().is_err());
    assert!(m.commit().is_err());

    m.begin_apply()?;
    m.record_snapshot(sample_snap("a.txt", PreEditFileState::Absent, "h1", "cp_a"))?;
    m.begin_verify()?;
    // Cannot commit with zero checks recorded.
    assert!(m.commit().is_err());

    let passed =
        m.record_check_result(sample_check("cargo test", VerificationCheckStatus::Passed))?;
    assert!(passed);
    m.commit()?;
    assert_eq!(m.phase(), &SpeculativeEditPhase::Committed);

    let outcome = m.into_outcome(None);
    assert_eq!(outcome.committed_files, vec!["a.txt"]);
    assert_eq!(outcome.checkpoint_ids, vec!["cp_a"]);
    assert!(format_speculative_summary(&outcome).contains("committed"));
    Ok(())
}

#[test]
fn state_machine_blocks_commit_after_failed_check_and_tracks_rollback_status()
-> Result<(), Box<dyn std::error::Error>> {
    let mut m = SpeculativeBatchMachine::new();
    m.begin_apply()?;
    m.record_snapshot(sample_snap("a.txt", PreEditFileState::Absent, "h1", "cp_a"))?;
    m.begin_verify()?;
    let failed_status = VerificationCheckStatus::Failed { exit_code: 101 };
    let passed = m.record_check_result(sample_check("cargo test", failed_status.clone()))?;
    assert!(!passed);
    assert!(m.commit().is_err());

    let _plan = m.begin_rollback(RollbackTrigger::VerificationFailed {
        check_index: 0,
        command: "cargo test".to_owned(),
        status: failed_status,
    })?;
    let report = RollbackReport {
        restored_files: vec![],
        deleted_files: vec!["a.txt".to_owned()],
        conflicted_files: vec![],
        failed_files: vec![],
        pruned_checkpoint_ids: vec!["cp_a".to_owned()],
        unpruned_checkpoint_ids: vec![],
    };
    m.finish_rollback(&report)?;
    assert!(matches!(m.phase(), SpeculativeEditPhase::RolledBack { .. }));
    let confirm = format_rollback_confirmation(&report);
    assert!(confirm.contains("rollback_status: clean"));
    assert!(confirm.contains("deleted_created_files: a.txt"));
    assert!(confirm.contains("pruned_checkpoints: 1"));

    let conflicted = RollbackReport {
        conflicted_files: vec!["a.txt".to_owned()],
        ..RollbackReport::default()
    };
    assert!(!conflicted.is_clean());
    assert!(format_rollback_confirmation(&conflicted).contains("rollback_conflicted_files: a.txt"));

    let unpruned = RollbackReport {
        unpruned_checkpoint_ids: vec!["cp_a".to_owned()],
        ..RollbackReport::default()
    };
    assert!(!unpruned.is_clean());
    assert!(format_rollback_confirmation(&unpruned).contains("unpruned_checkpoints: 1"));
    Ok(())
}

#[test]
fn verification_classification_and_utf8_output_bounding_are_exact() {
    assert_eq!(
        classify_verification_outcome(Some(0), false, false, None),
        VerificationCheckStatus::Passed
    );
    assert_eq!(
        classify_verification_outcome(Some(2), false, false, None),
        VerificationCheckStatus::Failed { exit_code: 2 }
    );
    assert_eq!(
        classify_verification_outcome(None, true, false, None),
        VerificationCheckStatus::TimedOut
    );
    assert_eq!(
        classify_verification_outcome(Some(0), true, true, None),
        VerificationCheckStatus::Cancelled
    );
    assert_eq!(
        classify_verification_outcome(None, false, false, Some("spawn_failed")),
        VerificationCheckStatus::SpawnError {
            detail: "spawn_failed".to_owned()
        }
    );

    let (short, was_trunc) = bound_verification_output("hello", 64);
    assert_eq!(short, "hello");
    assert!(!was_trunc);

    let big = format!("{}éééé{}", "A".repeat(80), "Z".repeat(80));
    let (clipped, was_trunc) = bound_verification_output(&big, 80);
    assert!(was_trunc);
    assert!(clipped.len() <= 80);
    assert!(clipped.contains("[...output truncated...]"));
    assert!(clipped.starts_with("AAAA"));
    assert!(clipped.ends_with("ZZZZ"));
}

#[test]
fn tagged_wire_rejects_unknown_variants_and_handles_edge_cases()
-> Result<(), Box<dyn std::error::Error>> {
    // Unknown tagged enum variants must fail closed rather than coercing.
    assert!(serde_json::from_str::<SpeculativeFileOp>(r#"{"op":"chmod","path":"a.rs"}"#).is_err());
    assert!(serde_json::from_str::<PreEditFileState>(r#"{"state":"symlink"}"#).is_err());
    assert!(serde_json::from_str::<VerificationCheckStatus>(r#"{"kind":"skipped"}"#).is_err());
    assert!(serde_json::from_str::<RollbackTrigger>(r#"{"trigger":"unknown_reason"}"#).is_err());
    assert!(serde_json::from_str::<SpeculativeEditPhase>(r#"{"phase":"mystery"}"#).is_err());

    // Out-of-order JSON keys (tag field not first) must still deserialize accurately.
    let op: SpeculativeFileOp =
        serde_json::from_str(r#"{"path":"src/lib.rs","content":"fn a(){}","op":"write"}"#)?;
    assert_eq!(op.path(), "src/lib.rs");

    let status: VerificationCheckStatus =
        serde_json::from_str(r#"{"exit_code":42,"kind":"failed"}"#)?;
    assert_eq!(status, VerificationCheckStatus::Failed { exit_code: 42 });

    // Timeout clamping bounds: 0 clamps to 1, huge clamps to MAX_VERIFY_TIMEOUT_SECS.
    let zero_cmd = VerificationCommand {
        label: Some("fast".to_owned()),
        command: "true".to_owned(),
        timeout_secs: Some(0),
    };
    assert_eq!(zero_cmd.effective_timeout_secs(), 1);
    let huge_cmd = VerificationCommand {
        label: Some("slow".to_owned()),
        command: "sleep".to_owned(),
        timeout_secs: Some(u64::MAX),
    };
    assert_eq!(huge_cmd.effective_timeout_secs(), MAX_VERIFY_TIMEOUT_SECS);

    // Multi-byte UTF-8 boundary truncation with very small caps must never split a codepoint.
    let multi = "🦀日本語テスト🎉🚀✨";
    for cap in [0_usize, 1, 2, 3, 4, 10, 24, 32] {
        let (out, truncated) = bound_verification_output(multi, cap);
        assert!(truncated);
        assert!(out.len() <= cap);
        assert!(core::str::from_utf8(out.as_bytes()).is_ok());
    }
    Ok(())
}

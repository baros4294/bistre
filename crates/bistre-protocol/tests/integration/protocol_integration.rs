//! Integration tests for `bistre-protocol` wire DTOs, money math, dialect resolution, and utilities.

use std::path::Path;

use bistre_protocol::{
    BackgroundTaskStatus, BistreError, ContextMentionKind, DiagnosticKey, EngineEvent, GoalStatus,
    MoneyMicros, NodeRole, ProviderDialect, RewindFileAction, RewindMode, RpcMutabilityKind,
    RunStatus, RunStepKind, ServiceTier, SettingId, SpendPurpose, SteeringLane,
    StorageFileCategory, SubagentControlAction, SubagentInspectMode, SubagentTranscriptIndexRow,
    ThreadMode, ToolApprovalDecision, ToolRiskTier, TrustPreset, UnattendedPolicy, VaultState,
    atomic_write_bytes, build_search_snippet, classify_rpc_method, is_loopback_url,
    normalize_path_lexical, project_node_meta_single_pass, relativize_under_data_dir,
    resolve_base_url, resolve_endpoint, resolve_under_data_dir, run_machine::RunKind,
};
use serde::de::DeserializeOwned;
use serde_json::json;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn money_micros_diagnostic_keys_serialize_deterministically() -> TestResult {
    let a = MoneyMicros::from_micros(1_250_000);
    let b = MoneyMicros::from_micros(750_000);
    assert_eq!(a.saturating_add(b).as_micros(), 2_000_000);
    assert_eq!(
        MoneyMicros::from_micros(i64::MAX).saturating_add(MoneyMicros::from_micros(10)),
        MoneyMicros::from_micros(i64::MAX)
    );

    let serialized_money = serde_json::to_string(&a)?;
    assert_eq!(serialized_money, "1250000");
    assert_eq!(serde_json::from_str::<MoneyMicros>(&serialized_money)?, a);

    let diag_json = serde_json::to_string(&DiagnosticKey::WalletCeilingExceeded)?;
    assert_eq!(diag_json, "\"diag.wallet.ceiling_exceeded\"");
    let err = BistreError::with_detail(DiagnosticKey::InvalidInput, "bad_field");
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("bad_field"));
    Ok(())
}

#[test]
fn dialect_endpoint_loopback_resolution_handle_all_dialects() {
    for dialect in ProviderDialect::ALL {
        let base = resolve_base_url(dialect, "");
        assert_ne!(base, "");
        let resolved = resolve_endpoint(dialect, &base);
        if dialect == ProviderDialect::CustomOpenAi {
            assert!(resolved.chat_url.starts_with("http://"));
            assert!(resolved.models_url.starts_with("http://"));
        } else {
            assert!(resolved.chat_url.starts_with("https://"));
            assert!(resolved.models_url.starts_with("https://"));
        }
    }
    assert!(is_loopback_url("http://127.0.0.1:11434/v1"));
    assert!(is_loopback_url("http://localhost:8080/v1"));
    assert!(is_loopback_url("http://[::1]:11434/v1"));
    assert!(!is_loopback_url("https://api.openai.com/v1"));
}

#[test]
fn atomic_io_path_normalization_data_dir_relativization_work() -> TestResult {
    let dir = tempdir()?;
    let target = dir.path().join("state.json");
    atomic_write_bytes(&target, br#"{"ok":true}"#)?;
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&target, 64)?,
        br#"{"ok":true}"#
    );

    let norm = normalize_path_lexical(Path::new("/a/b/../c/./d.txt"));
    assert_eq!(norm, Path::new("/a/c/d.txt"));

    let target_str = target.to_str().ok_or("target path is not UTF-8")?;
    let rel = relativize_under_data_dir(dir.path(), target_str);
    assert!(rel.starts_with(bistre_protocol::DATA_DIR_PATH_PREFIX));
    let resolved = resolve_under_data_dir(dir.path(), &rel);
    assert_eq!(Path::new(&resolved), target.as_path());
    Ok(())
}

#[test]
fn rpc_classification_meta_projection_search_snippets_enforce() {
    let (_wait, mutability) = classify_rpc_method("list_threads");
    assert_eq!(mutability, RpcMutabilityKind::Idempotent);

    let raw_meta = json!({
        "model": "test-chat-model",
        "provider_id": "openai",
        "tool_calls": [{"id": "c1", "name": "read_file"}],
        "input_tokens": 120,
        "output_tokens": 45
    })
    .to_string();
    let projected = project_node_meta_single_pass(Some(&raw_meta));
    assert!(!projected.interrupted);
    assert!(!projected.truncated);
    assert!(projected.slim_meta_json.is_some());

    let snippet = build_search_snippet(
        "prefix İstanbul $\\Delta t = 16\\text{ms}$ price $10 target suffix",
        &["target"],
    );
    assert!(snippet.text.contains("\u{0394} t = 16ms"));
    assert!(snippet.text.contains("$10"));
    assert!(!snippet.text.contains('['));
    assert_eq!(snippet.highlight_ranges.len(), 1);
    let r = snippet.highlight_ranges.first().copied();
    assert!(r.is_some_and(|range| range.end > range.start));
}

fn collect_rs_files(dir: &Path, out: &mut Vec<std::path::PathBuf>) -> std::io::Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if entry.file_type()?.is_dir() {
            collect_rs_files(&path, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            out.push(path);
        }
    }
    Ok(())
}

fn strip_attr_comments(body: &str) -> String {
    let mut out = String::new();
    let mut in_attr = false;
    for line in body.lines() {
        let code = line.split("//").next().unwrap_or("");
        for ch in code.chars() {
            if ch == '#' {
                in_attr = true;
            } else if in_attr && ch == ']' {
                in_attr = false;
            } else if !in_attr {
                out.push(ch);
            }
        }
    }
    out
}

fn scan_unit_deserialize_enums(src_dir: &Path) -> Result<Vec<(String, bool)>, std::io::Error> {
    let mut files = Vec::new();
    collect_rs_files(src_dir, &mut files)?;
    files.sort();
    let mut found = Vec::new();
    for path in files {
        let text = bistre_protocol::read_bounded_to_string(&path, 4 * 1024 * 1024)?;
        let lines: Vec<&str> = text.lines().collect();
        for (idx, line) in lines.iter().enumerate() {
            let trimmed = line.trim();
            let Some(rest) = trimmed.strip_prefix("pub enum ") else {
                continue;
            };
            let name = rest
                .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                .next()
                .unwrap_or("")
                .to_owned();
            let mut has_deserialize = false;
            let mut back = idx;
            while back > 0 {
                back -= 1;
                let prev = lines.get(back).copied().unwrap_or("").trim();
                if prev.starts_with("#[") || prev.starts_with("///") || prev.is_empty() {
                    if prev.contains("Deserialize") {
                        has_deserialize = true;
                    }
                } else {
                    break;
                }
            }
            if !has_deserialize {
                continue;
            }
            let mut depth = 0_i32;
            let mut body = String::new();
            for body_line in lines.iter().skip(idx) {
                for ch in body_line.chars() {
                    if ch == '{' {
                        depth += 1;
                    } else if ch == '}' {
                        depth -= 1;
                    }
                }
                if body_line != line {
                    body.push_str(body_line);
                    body.push('\n');
                }
                if depth == 0 && body_line.contains('}') {
                    break;
                }
            }
            let inner = body.trim_end().trim_end_matches('}');
            let stripped = strip_attr_comments(inner);
            if !stripped.contains('(') && !stripped.contains('{') {
                found.push((name, inner.contains("#[serde(other)]")));
            }
        }
    }
    found.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(found)
}

fn decode_unknown<T: DeserializeOwned>() -> Result<T, serde_json::Error> {
    serde_json::from_str("\"future_additive_variant_v99\"")
}

#[test]
fn unit_enums_declare_serde_other() -> TestResult {
    let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let enums = scan_unit_deserialize_enums(&src_dir)?;
    let missing: Vec<&str> = enums
        .iter()
        .filter(|(_, has_other)| !has_other)
        .map(|(name, _)| name.as_str())
        .collect();
    assert_eq!(
        missing,
        Vec::<&str>::new(),
        "every unit-only Deserialize pub enum must declare #[serde(other)]"
    );

    let names: Vec<&str> = enums.iter().map(|(name, _)| name.as_str()).collect();
    let expected = vec![
        "BackgroundTaskStatus",
        "ContextMentionKind",
        "DiagnosticKey",
        "GoalStatus",
        "HybridSourceKind",
        "LocalSttInstallState",
        "LocalSttModelTier",
        "MemoryScopeKind",
        "NodeKind",
        "NodeRole",
        "PlanScope",
        "ProviderDialect",
        "RewindFileAction",
        "RewindMode",
        "RollbackAction",
        "RunKind",
        "RunStatus",
        "RunStepKind",
        "ServiceTier",
        "SettingId",
        "SpendPurpose",
        "SteeringLane",
        "StorageFileCategory",
        "SubagentControlAction",
        "SubagentInspectMode",
        "ThreadMode",
        "TodoProofKind",
        "TodoStatus",
        "ToolApprovalDecision",
        "ToolOutcomeSignal",
        "ToolRiskTier",
        "TrustPreset",
        "UnattendedPolicy",
        "VaultState",
    ];
    assert_eq!(names, expected);
    Ok(())
}

#[test]
fn default_enums_decode_unknown_safely() -> TestResult {
    assert_eq!(decode_unknown::<TrustPreset>()?, TrustPreset::Strict);
    assert_eq!(
        decode_unknown::<UnattendedPolicy>()?,
        UnattendedPolicy::PauseAndNotify
    );
    assert_eq!(decode_unknown::<ServiceTier>()?, ServiceTier::Auto);
    assert_eq!(
        decode_unknown::<ToolApprovalDecision>()?,
        ToolApprovalDecision::Deny
    );
    assert_eq!(decode_unknown::<GoalStatus>()?, GoalStatus::Active);
    assert_eq!(
        decode_unknown::<BackgroundTaskStatus>()?,
        BackgroundTaskStatus::Failed
    );
    assert_eq!(decode_unknown::<ThreadMode>()?, ThreadMode::Act);
    assert_eq!(decode_unknown::<VaultState>()?, VaultState::Locked);
    assert_eq!(decode_unknown::<SteeringLane>()?, SteeringLane::FollowUp);
    assert_eq!(
        decode_unknown::<StorageFileCategory>()?,
        StorageFileCategory::Other
    );
    assert_eq!(decode_unknown::<RunStatus>()?, RunStatus::Failed);
    assert_eq!(
        decode_unknown::<ToolRiskTier>()?,
        ToolRiskTier::Tier3Blocked
    );
    assert_eq!(decode_unknown::<SpendPurpose>()?, SpendPurpose::Chat);
    assert_eq!(
        decode_unknown::<SubagentInspectMode>()?,
        SubagentInspectMode::Index
    );
    assert_eq!(
        decode_unknown::<bistre_protocol::LocalSttModelTier>()?,
        bistre_protocol::LocalSttModelTier::Balanced
    );
    assert_eq!(
        decode_unknown::<bistre_protocol::LocalSttInstallState>()?,
        bistre_protocol::LocalSttInstallState::NotInstalled
    );

    assert_eq!(
        serde_json::from_str::<TrustPreset>("\"unknown_preset\"")?,
        TrustPreset::Strict
    );
    assert_eq!(
        serde_json::from_str::<ThreadMode>("\"chat\"")?,
        ThreadMode::Act
    );
    assert!(serde_json::from_str::<TrustPreset>("42").is_err());
    Ok(())
}

#[test]
fn unknown_variant_enums_decode_fallback() -> TestResult {
    assert_eq!(decode_unknown::<DiagnosticKey>()?, DiagnosticKey::Unknown);
    assert_eq!(
        decode_unknown::<ContextMentionKind>()?,
        ContextMentionKind::Unknown
    );
    assert_eq!(
        decode_unknown::<ProviderDialect>()?,
        ProviderDialect::Unknown
    );
    assert_eq!(decode_unknown::<NodeRole>()?, NodeRole::Unknown);
    assert_eq!(decode_unknown::<RunStepKind>()?, RunStepKind::Unknown);
    assert_eq!(decode_unknown::<RewindMode>()?, RewindMode::Unknown);
    assert_eq!(
        decode_unknown::<RewindFileAction>()?,
        RewindFileAction::Unknown
    );
    assert_eq!(
        decode_unknown::<bistre_protocol::RollbackAction>()?,
        bistre_protocol::RollbackAction::Unknown
    );
    assert_eq!(decode_unknown::<RunKind>()?, RunKind::Unknown);
    assert_eq!(
        decode_unknown::<SubagentControlAction>()?,
        SubagentControlAction::Unknown
    );
    assert_eq!(
        serde_json::from_str::<EngineEvent>(r#"{"kind":"future_event_v99"}"#)?,
        EngineEvent::Unknown
    );
    assert!(serde_json::from_str::<ProviderDialect>("123").is_err());
    assert!(serde_json::from_str::<NodeRole>("true").is_err());
    Ok(())
}

#[test]
fn settings_ui_enums_decode_unknown_safely() -> TestResult {
    assert_eq!(decode_unknown::<SettingId>()?, SettingId::Unknown);
    Ok(())
}

#[test]
fn nested_events_decode_unknown_enums() -> TestResult {
    let goal: EngineEvent = serde_json::from_str(
        r#"{"kind":"goal_updated","thread_id":"t1","objective":"obj","status":"future_status","completed":false,"summary":"s","verification":"v","check_count":0,"max_checks":2}"#,
    )?;
    assert!(matches!(
        goal,
        EngineEvent::GoalUpdated {
            status: GoalStatus::Active,
            ..
        }
    ));

    let bg: EngineEvent = serde_json::from_str(
        r#"{"kind":"background_task_updated","task":{"id":"b1","thread_id":"t1","run_id":null,"label":"l","command":"c","status":"future_bg","is_daemon":false,"exit_code":null,"output_tail":"","output_overflow_path":null,"started_at_ms":1,"finished_at_ms":null}}"#,
    )?;
    assert!(matches!(
        bg,
        EngineEvent::BackgroundTaskUpdated { task } if task.status == BackgroundTaskStatus::Failed
    ));

    let approval: EngineEvent = serde_json::from_str(
        r#"{"kind":"tool_approval_requested","thread_id":"t1","run_id":"r1","call_id":"c1","tool_name":"shell","arguments_json":"{}","risk_tier":"future_tier"}"#,
    )?;
    assert!(matches!(
        approval,
        EngineEvent::ToolApprovalRequested {
            risk_tier: ToolRiskTier::Tier3Blocked,
            ..
        }
    ));

    let run: EngineEvent = serde_json::from_str(
        r#"{"kind":"run_state_changed","run":{"id":"r1","thread_id":"t1","parent_run_id":null,"root_node_id":null,"mode":"future_mode","status":"future_run_status","step_index":0,"max_steps":4,"unattended_policy":"future_policy","worktree_path":null,"retry_after_ms":null,"last_heartbeat_ms":1,"partial_text_buffer":"","partial_thinking_buffer":"","cost_micros":0,"error_key":null,"created_at_ms":1,"updated_at_ms":1}}"#,
    )?;
    assert!(matches!(
        run,
        EngineEvent::RunStateChanged { run }
            if run.mode == ThreadMode::Act
                && run.status == RunStatus::Failed
                && run.unattended_policy == UnattendedPolicy::PauseAndNotify
    ));

    let node: EngineEvent = serde_json::from_str(
        r#"{"kind":"node_committed","node":{"id":"n1","thread_id":"t1","parent_id":null,"role":"future_role","content":"hi","provider_meta_json":null,"created_at_ms":1}}"#,
    )?;
    assert!(matches!(
        node,
        EngineEvent::NodeCommitted { node } if node.role == NodeRole::Unknown
    ));

    let sub: EngineEvent = serde_json::from_str(
        r#"{"kind":"subagent_transcript_updated","thread_id":"t1","parent_run_id":"r1","sub_run_id":"sr1","role":"future_role","content":"ok","step_index":1}"#,
    )?;
    assert!(matches!(
        sub,
        EngineEvent::SubagentTranscriptUpdated {
            role: NodeRole::Unknown,
            ..
        }
    ));
    Ok(())
}

#[test]
fn custom_deserialize_protocol_types_round_trip() -> TestResult {
    use bistre_protocol::replay_types::ReasoningBlock;
    use bistre_protocol::settings_ui::{CustomThemeOverrides, SettingValue, UiPrefsRecord};
    use bistre_protocol::{NodeId, NodePayload, PlanScope, RewindTarget, SystemPowerEvent};

    fn assert_rt<T>(value: &T) -> TestResult
    where
        T: serde::Serialize + DeserializeOwned + PartialEq + std::fmt::Debug,
    {
        let json = serde_json::to_string(value)?;
        let decoded: T = serde_json::from_str(&json)?;
        assert_eq!(&decoded, value, "round-trip mismatch for {json}");
        Ok(())
    }

    let nid = NodeId::parse(&"ab".repeat(32))?;
    for payload in [
        NodePayload::Message {
            role: NodeRole::Assistant,
            content: "hi".to_owned(),
            provider_meta_json: Some("{}".to_owned()),
            sub_run_id: Some("sr1".to_owned()),
            legacy_node_id: None,
        },
        NodePayload::Plan {
            scope: PlanScope::Goal,
            title: "Ship".to_owned(),
            status: "active".to_owned(),
            body_json: "{}".to_owned(),
        },
        NodePayload::Diff {
            file_path: "src/lib.rs".to_owned(),
            before_blake3: "aaa".to_owned(),
            after_blake3: "bbb".to_owned(),
            pre_image_hex: "00".to_owned(),
            run_id: Some("r1".to_owned()),
            legacy_checkpoint_id: None,
        },
        NodePayload::ToolCall {
            run_id: "r1".to_owned(),
            step_index: 1,
            tool_name: "read".to_owned(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            idempotency_key: "k1".to_owned(),
            status: "completed".to_owned(),
            input_json: "{}".to_owned(),
            output_json: "{}".to_owned(),
            duration_ms: 42,
            completed_at_ms: Some(100),
            legacy_step_id: None,
        },
        NodePayload::Artifact {
            artifact_kind: "image".to_owned(),
            filename: "out.png".to_owned(),
            mime_type: "image/png".to_owned(),
            byte_len: 128,
            sha256: "deadbeef".to_owned(),
            storage_rel_path: "blobs/out.png".to_owned(),
            extracted_text: String::new(),
            legacy_attachment_id: None,
        },
        NodePayload::SessionMeta {
            key: "k".to_owned(),
            value: "v".to_owned(),
        },
        NodePayload::BranchFold {
            summary: "summary".to_owned(),
            folded_branch_head: nid,
            folded_count: 3,
        },
    ] {
        assert_rt(&payload)?;
    }

    for block in [
        ReasoningBlock::AnthropicThinking {
            thinking: "t".to_owned(),
            signature: "sig".to_owned(),
        },
        ReasoningBlock::AnthropicRedactedThinking {
            data: "opaque".to_owned(),
        },
        ReasoningBlock::AnthropicCompaction {
            content: "compacted".to_owned(),
        },
        ReasoningBlock::OpenAiReasoning {
            id: "r1".to_owned(),
            summary: vec![bistre_protocol::replay_types::RawJsonValue::from_raw_str(
                r#"{"text":"s"}"#,
            )?],
            encrypted_content: "enc".to_owned(),
        },
        ReasoningBlock::GeminiThought {
            text: "g".to_owned(),
            signature: Some("gsig".to_owned()),
        },
        ReasoningBlock::PlainReasoning {
            text: "plain".to_owned(),
        },
        ReasoningBlock::GeminiTextSignature {
            signature: "tsig".to_owned(),
        },
        ReasoningBlock::GeminiPictureSignatures {
            signatures: vec!["p1".to_owned()],
        },
        ReasoningBlock::OpenRouterDetails {
            details: vec![bistre_protocol::replay_types::RawJsonValue::from_raw_str(
                r#"{"type":"reasoning.text"}"#,
            )?],
        },
    ] {
        assert_rt(&block)?;
    }

    for sv in [
        SettingValue::Bool(true),
        SettingValue::Int(-7),
        SettingValue::Text("night".to_owned()),
        SettingValue::OptInt(Some(42)),
        SettingValue::OptInt(None),
        SettingValue::Action,
    ] {
        assert_rt(&sv)?;
    }

    let mut prefs = UiPrefsRecord {
        chat_density: "compact".to_owned(),
        custom_theme: Some(CustomThemeOverrides {
            bg_canvas: Some("#1A2B3C".to_owned()),
            auto_contrast: false,
            ..CustomThemeOverrides::default()
        }),
        ..UiPrefsRecord::default()
    };
    prefs.extra.insert(
        "quickEntryShortcut".to_owned(),
        serde_json::json!("Ctrl+Space"),
    );
    assert_rt(&prefs)?;

    for target in [
        RewindTarget::Turn {
            node_id: "n1".to_owned(),
        },
        RewindTarget::Checkpoint {
            checkpoint_id: "cp1".to_owned(),
        },
    ] {
        assert_rt(&target)?;
    }

    for ev in [
        SystemPowerEvent::WillSuspend,
        SystemPowerEvent::DidResume,
        SystemPowerEvent::NetworkLost,
        SystemPowerEvent::NetworkRestored,
        SystemPowerEvent::OsTimeoutImminent,
        SystemPowerEvent::PowerSourceChanged { on_ac: true },
        SystemPowerEvent::AppResumed,
    ] {
        assert_rt(&ev)?;
    }

    Ok(())
}

#[test]
fn subagent_transcript_index_row_target_summary_round_trip() -> TestResult {
    let with_target = SubagentTranscriptIndexRow {
        step: 1,
        event_type: "tool_call".to_owned(),
        tool_name: Some("read".to_owned()),
        status: "completed".to_owned(),
        char_len: 120,
        error_flag: false,
        target_summary: Some("crates/bistre-storage/src/wal.rs".to_owned()),
    };
    let encoded = serde_json::to_string(&with_target)?;
    let decoded: SubagentTranscriptIndexRow = serde_json::from_str(&encoded)?;
    assert_eq!(decoded, with_target);

    let omitted: SubagentTranscriptIndexRow = serde_json::from_str(
        r#"{"step":2,"event_type":"tool_call","tool_name":"edit","status":"completed","char_len":260,"error_flag":false}"#,
    )?;
    assert_eq!(omitted.target_summary, None);

    let explicit_null: SubagentTranscriptIndexRow = serde_json::from_str(
        r#"{"step":3,"event_type":"tool_call","tool_name":null,"status":"ok","char_len":10,"error_flag":false,"target_summary":null}"#,
    )?;
    assert_eq!(explicit_null.target_summary, None);
    Ok(())
}

#[test]
fn strict_protocol_enum_parsers_roundtrip_reject_invalid_values() -> TestResult {
    use bistre_protocol::{
        ContextMentionKind, GoalStatus, NodeKind, ServiceTier, StorageFileCategory,
        SubagentControlAction, SubagentInspectMode, TodoStatus, ToolApprovalDecision,
    };

    for preset in [
        TrustPreset::Off,
        TrustPreset::Strict,
        TrustPreset::GuidedCraft,
        TrustPreset::UnchainedSandbox,
    ] {
        assert_eq!(TrustPreset::try_parse(preset.as_str()), Some(preset));
        assert_eq!(TrustPreset::try_from(preset.as_str())?, preset);
    }
    assert_eq!(TrustPreset::try_parse("unknown_preset"), None);
    assert!(TrustPreset::try_from("unknown_preset").is_err());

    for policy in [
        UnattendedPolicy::PauseAndNotify,
        UnattendedPolicy::DenyTier2AndContinue,
        UnattendedPolicy::SandboxWorktreeAuto,
    ] {
        assert_eq!(UnattendedPolicy::try_parse(policy.as_str()), Some(policy));
        assert_eq!(UnattendedPolicy::try_from(policy.as_str())?, policy);
    }
    assert_eq!(UnattendedPolicy::try_parse("yolo"), None);
    assert!(UnattendedPolicy::try_from("yolo").is_err());

    for tier in [
        ServiceTier::Auto,
        ServiceTier::Standard,
        ServiceTier::Flex,
        ServiceTier::Priority,
        ServiceTier::Fast,
    ] {
        assert_eq!(ServiceTier::try_parse(tier.as_str()), Some(tier));
        assert_eq!(ServiceTier::try_from(tier.as_str())?, tier);
    }
    assert_eq!(ServiceTier::try_parse("turbo_max"), None);
    assert!(ServiceTier::try_from("turbo_max").is_err());

    for cat in [
        StorageFileCategory::Database,
        StorageFileCategory::Attachments,
        StorageFileCategory::Media,
        StorageFileCategory::Updates,
        StorageFileCategory::Cache,
        StorageFileCategory::Other,
    ] {
        assert_eq!(StorageFileCategory::try_parse(cat.as_str()), Some(cat));
        assert_eq!(StorageFileCategory::try_from(cat.as_str())?, cat);
    }
    assert_eq!(StorageFileCategory::try_parse("bogus"), None);
    assert!(StorageFileCategory::try_from("bogus").is_err());

    for risk in [
        ToolRiskTier::Tier0ReadOnly,
        ToolRiskTier::Tier1ReversibleEdit,
        ToolRiskTier::Tier2ExternalSideEffect,
        ToolRiskTier::Tier3Blocked,
    ] {
        let byte = risk.as_u8();
        assert_eq!(ToolRiskTier::try_from_u8(byte), Some(risk));
        assert_eq!(ToolRiskTier::try_from(byte)?, risk);
    }
    assert_eq!(ToolRiskTier::try_from_u8(4), None);
    assert!(ToolRiskTier::try_from(99_u8).is_err());

    for dialect in ProviderDialect::ALL {
        assert_eq!(ProviderDialect::try_parse(dialect.as_str()), Some(dialect));
        assert_eq!(ProviderDialect::try_from(dialect.as_str())?, dialect);
    }
    assert_eq!(ProviderDialect::try_parse("unknown_vendor"), None);
    assert!(ProviderDialect::try_from("unknown_vendor").is_err());

    for (raw, expected) in [
        ("approve_once", ToolApprovalDecision::ApproveOnce),
        ("approve_for_thread", ToolApprovalDecision::ApproveForThread),
        ("stop", ToolApprovalDecision::Stop),
        ("deny", ToolApprovalDecision::Deny),
    ] {
        assert_eq!(ToolApprovalDecision::try_parse(raw), Some(expected));
        assert_eq!(ToolApprovalDecision::try_from(raw)?, expected);
    }
    assert_eq!(ToolApprovalDecision::try_parse("maybe"), None);
    assert!(ToolApprovalDecision::try_from("maybe").is_err());

    for status in [
        GoalStatus::Active,
        GoalStatus::WaitingTasks,
        GoalStatus::Checking,
        GoalStatus::Completed,
        GoalStatus::Stopped,
    ] {
        assert_eq!(GoalStatus::try_parse(status.as_str()), Some(status));
        assert_eq!(GoalStatus::try_from(status.as_str())?, status);
    }
    assert_eq!(GoalStatus::try_parse("stalled"), None);
    assert!(GoalStatus::try_from("stalled").is_err());

    for kind in [
        ContextMentionKind::File,
        ContextMentionKind::Diff,
        ContextMentionKind::Memory,
        ContextMentionKind::Thread,
        ContextMentionKind::Mcp,
    ] {
        assert_eq!(ContextMentionKind::try_parse(kind.as_str()), Some(kind));
        assert_eq!(ContextMentionKind::try_from(kind.as_str())?, kind);
    }
    assert_eq!(ContextMentionKind::try_parse("unknown_kind"), None);
    assert!(ContextMentionKind::try_from("unknown_kind").is_err());

    for status in [
        TodoStatus::Pending,
        TodoStatus::InProgress,
        TodoStatus::Completed,
        TodoStatus::Cancelled,
    ] {
        assert_eq!(TodoStatus::try_parse(status.as_str()), Some(status));
        assert_eq!(TodoStatus::try_from(status.as_str())?, status);
    }
    assert_eq!(TodoStatus::try_parse("deferred"), None);
    assert!(TodoStatus::try_from("deferred").is_err());

    for kind in [
        NodeKind::Message,
        NodeKind::Plan,
        NodeKind::Diff,
        NodeKind::ToolCall,
        NodeKind::Artifact,
        NodeKind::SessionMeta,
        NodeKind::BranchFold,
    ] {
        assert_eq!(NodeKind::try_parse(kind.as_str()), Some(kind));
        assert_eq!(NodeKind::try_from(kind.as_str())?, kind);
    }
    assert_eq!(NodeKind::try_parse("corrupt_kind"), None);
    assert!(NodeKind::try_from("corrupt_kind").is_err());

    for action in [
        SubagentControlAction::Stop,
        SubagentControlAction::Continue,
        SubagentControlAction::Steer,
        SubagentControlAction::Inspect,
    ] {
        assert_eq!(SubagentControlAction::try_from(action.as_str())?, action);
    }
    assert!(SubagentControlAction::try_from("explode").is_err());

    assert_eq!(
        SubagentInspectMode::try_from("slice")?,
        SubagentInspectMode::Slice
    );
    assert_eq!(
        SubagentInspectMode::try_from("index")?,
        SubagentInspectMode::Index
    );
    assert!(SubagentInspectMode::try_from("dump_all").is_err());

    Ok(())
}

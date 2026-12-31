//! Tests for binary RPC payload passthrough and encoding in `state::rpc_bin`.

use bistre_protocol::{
    BinaryRpcPayload, DiagnosticKey, NodeRecord, NodeRole, ThreadMode, ThreadSummary,
    TreeOutlineNode, decode_projected_nodes, decode_thread_summaries, decode_tree_outline,
    encode_projected_nodes, encode_thread_summaries, encode_tree_outline,
};

use super::rpc_bin::{extract_rpc_bin_payload, is_rpc_bin_method, rpc_bin_method_names};

#[test]
fn rpc_bin_method_table_is_strictly_sorted_for_binary_search() {
    let names: Vec<&str> = rpc_bin_method_names().collect();
    assert_ne!(names.len(), 0);
    for pair in names.windows(2) {
        if let [prev, next] = pair {
            assert!(
                prev < next,
                "RPC_BIN_METHODS must be strictly sorted: {prev:?} >= {next:?}"
            );
        }
    }
    for name in &names {
        assert!(is_rpc_bin_method(name), "lookup failed for {name}");
    }
}

#[test]
fn passes_through_matching_projection_bytes_fails_closed_otherwise() {
    let render_bytes = vec![1_u8, 2, 3, 4];
    let unfold_bytes = vec![4_u8, 3, 2, 1];
    let settings_bytes = vec![5_u8, 6, 7];
    let mutation_bytes = vec![8_u8, 9];

    assert_eq!(
        extract_rpc_bin_payload(
            "get_thread_render_projection",
            Some(BinaryRpcPayload::RenderProjectionBytes(
                render_bytes.clone(),
            )),
        ),
        Ok(render_bytes)
    );
    assert_eq!(
        extract_rpc_bin_payload(
            "unfold_branch",
            Some(BinaryRpcPayload::UnfoldBranchBytes(unfold_bytes.clone())),
        ),
        Ok(unfold_bytes)
    );
    assert!(is_rpc_bin_method("unfold_branch"));
    assert!(
        extract_rpc_bin_payload(
            "unfold_branch",
            Some(BinaryRpcPayload::RenderProjectionBytes(vec![1])),
        )
        .is_err()
    );
    assert_eq!(
        extract_rpc_bin_payload(
            "get_settings_projection",
            Some(BinaryRpcPayload::SettingsProjectionBytes(
                settings_bytes.clone(),
            )),
        ),
        Ok(settings_bytes)
    );
    assert_eq!(
        extract_rpc_bin_payload(
            "apply_setting_mutation",
            Some(BinaryRpcPayload::SettingMutationResultBytes(
                mutation_bytes.clone(),
            )),
        ),
        Ok(mutation_bytes)
    );
    let boot_bytes = vec![1, 2, 3, 4];
    let thread_snap_bytes = vec![1, 5, 6, 7];
    assert_eq!(
        extract_rpc_bin_payload(
            "boot_snapshot",
            Some(BinaryRpcPayload::BootSnapshotBytes(boot_bytes.clone())),
        ),
        Ok(boot_bytes)
    );
    assert_eq!(
        extract_rpc_bin_payload(
            "load_thread_snapshot",
            Some(BinaryRpcPayload::ThreadSnapshotBytes(
                thread_snap_bytes.clone(),
            )),
        ),
        Ok(thread_snap_bytes)
    );
    assert!(is_rpc_bin_method("boot_snapshot"));
    assert!(is_rpc_bin_method("load_thread_snapshot"));
    assert!(
        extract_rpc_bin_payload(
            "boot_snapshot",
            Some(BinaryRpcPayload::ThreadSnapshotBytes(vec![1])),
        )
        .is_err()
    );
    assert!(
        extract_rpc_bin_payload(
            "load_thread_snapshot",
            Some(BinaryRpcPayload::BootSnapshotBytes(vec![1])),
        )
        .is_err()
    );

    let mismatch = extract_rpc_bin_payload(
        "get_thread_render_projection",
        Some(BinaryRpcPayload::SettingsProjectionBytes(vec![1])),
    );
    assert_eq!(
        mismatch
            .as_ref()
            .err()
            .map(|e| (e.key, e.detail_code.as_deref())),
        Some((
            DiagnosticKey::InternalError,
            Some("rpc_bin_payload_mismatch"),
        ))
    );

    let missing = extract_rpc_bin_payload("get_settings_projection", None);
    assert_eq!(
        missing
            .as_ref()
            .err()
            .map(|e| (e.key, e.detail_code.as_deref())),
        Some((
            DiagnosticKey::InternalError,
            Some("rpc_bin_payload_mismatch"),
        ))
    );

    let unknown = extract_rpc_bin_payload("unknown_method", None);
    assert_eq!(
        unknown
            .as_ref()
            .err()
            .map(|e| (e.key, e.detail_code.as_deref())),
        Some((DiagnosticKey::InvalidInput, Some("rpc_bin_method")))
    );
}

#[test]
fn passes_through_history_payload_bytes_rejects_mismatches()
-> Result<(), Box<dyn std::error::Error>> {
    let threads = vec![ThreadSummary {
        id: "t1".into(),
        workspace_id: "w1".into(),
        title: "Chat".into(),
        mode: ThreadMode::Act,
        topic: "general".into(),
        assistant_id: "default_assistant".into(),
        is_pinned: false,
        active_head_node_id: Some("n1".into()),
        provider_id_override: None,
        model_id_override: None,
        system_prompt_override: None,
        temperature_milli: None,
        max_output_tokens: None,
        top_p_milli: None,
        created_at_ms: 10,
        updated_at_ms: 20,
    }];
    let mut threads_wire = Vec::new();
    encode_thread_summaries(&threads, &mut threads_wire)?;
    let t_bytes = extract_rpc_bin_payload(
        "list_threads",
        Some(BinaryRpcPayload::ThreadsBytes(threads_wire.clone())),
    )?;
    assert_eq!(t_bytes, threads_wire);
    assert_eq!(decode_thread_summaries(&t_bytes)?, threads);

    let outline = vec![TreeOutlineNode {
        id: "n1".into(),
        parent_id: None,
        role: NodeRole::User,
        preview: "hello".into(),
        created_at_ms: 10,
    }];
    let mut outline_wire = Vec::new();
    encode_tree_outline(&outline, &mut outline_wire)?;
    let o_bytes = extract_rpc_bin_payload(
        "list_tree_outline",
        Some(BinaryRpcPayload::TreeOutlineBytes(outline_wire.clone())),
    )?;
    assert_eq!(o_bytes, outline_wire);
    assert_eq!(decode_tree_outline(&o_bytes)?, outline);

    let node = NodeRecord {
        id: "n1".into(),
        thread_id: "t1".into(),
        parent_id: None,
        role: NodeRole::Assistant,
        content: "reply".into(),
        provider_meta_json: Some(r#"{"truncated":true,"origin":"hidden"}"#.into()),
        created_at_ms: 30,
    };
    let mut nodes_wire = Vec::new();
    encode_projected_nodes(&[node], &mut nodes_wire)?;
    for method in [
        "list_nodes",
        "list_nodes_window",
        "list_nodes_window_around",
        "list_pinned_nodes",
    ] {
        let n_bytes = extract_rpc_bin_payload(
            method,
            Some(BinaryRpcPayload::ProjectedNodesBytes(nodes_wire.clone())),
        )?;
        assert_eq!(n_bytes, nodes_wire);
        let decoded = decode_projected_nodes(&n_bytes)?;
        let first = decoded.first().ok_or("missing projected node")?;
        assert!(first.truncated);
        assert_eq!(
            first.provider_meta_json.as_deref(),
            Some(r#"{"truncated":true}"#)
        );
    }

    let bad_nodes = extract_rpc_bin_payload(
        "list_nodes",
        Some(BinaryRpcPayload::ThreadsBytes(Vec::new())),
    );
    assert_eq!(
        bad_nodes
            .as_ref()
            .err()
            .map(|e| (e.key, e.detail_code.as_deref())),
        Some((
            DiagnosticKey::InternalError,
            Some("rpc_bin_payload_mismatch"),
        ))
    );

    assert!(is_rpc_bin_method("list_agent_runs"));
    assert!(is_rpc_bin_method("resolve_indeterminate_run"));
    let empty_runs = bistre_protocol::encode_projected_agent_runs(&[])?;
    assert_eq!(
        extract_rpc_bin_payload(
            "list_agent_runs",
            Some(BinaryRpcPayload::AgentRunsBytes(empty_runs.clone())),
        ),
        Ok(empty_runs)
    );
    let run_bytes = vec![1_u8, 2, 3];
    assert_eq!(
        extract_rpc_bin_payload(
            "resolve_indeterminate_run",
            Some(BinaryRpcPayload::AgentRunBytes(run_bytes.clone())),
        ),
        Ok(run_bytes)
    );
    assert!(
        extract_rpc_bin_payload(
            "resolve_indeterminate_run",
            Some(BinaryRpcPayload::AgentRunsBytes(Vec::new())),
        )
        .is_err()
    );
    Ok(())
}

#[test]
fn local_stt_methods_pass_through_rpc_bytes_and_reject_mismatches() {
    let payload = vec![1_u8, 2, 3, 4];
    for method in [
        "local_stt_cancel_download",
        "local_stt_download_model",
        "local_stt_remove_model",
        "local_stt_select_model",
        "local_stt_status",
        "local_stt_unload",
    ] {
        assert!(is_rpc_bin_method(method), "missing {method}");
        assert_eq!(
            extract_rpc_bin_payload(method, Some(BinaryRpcPayload::RpcBytes(payload.clone()))),
            Ok(payload.clone())
        );
        assert!(
            extract_rpc_bin_payload(method, Some(BinaryRpcPayload::HealthBytes(vec![1]))).is_err()
        );
        assert!(extract_rpc_bin_payload(method, None).is_err());
    }
}

#[cfg(feature = "in-process-engine")]
#[test]
fn rpc_bin_methods_match_core_binary_rpc_handlers_exactly() {
    use std::collections::BTreeSet;

    // Dedicated C-ABI FFI symbols (`bistre_synthesize_speech`, `bistre_get_checkpoint_blob`)
    // that bypass `rpc_bin` while still using binary payload frames inside `bistre-core`.
    const DEDICATED_FFI_BINARY_SYMBOLS: &[&str] = &["get_checkpoint_blob", "synthesize_speech"];

    let ffi_methods: BTreeSet<&str> = rpc_bin_method_names().collect();
    let dedicated: BTreeSet<&str> = DEDICATED_FFI_BINARY_SYMBOLS.iter().copied().collect();
    let core_methods: BTreeSet<&str> = bistre_core::all_binary_rpc_handler_names().collect();

    let unknown_dedicated: Vec<&str> = dedicated.difference(&core_methods).copied().collect();
    assert!(
        unknown_dedicated.is_empty(),
        "dedicated FFI exclusion list contains unknown core handler(s): {unknown_dedicated:?}"
    );

    let overlap_dedicated: Vec<&str> = ffi_methods.intersection(&dedicated).copied().collect();
    assert!(
        overlap_dedicated.is_empty(),
        "dedicated FFI symbols must not also appear in RPC_BIN_METHODS: {overlap_dedicated:?}"
    );

    let expected_ffi: BTreeSet<&str> = core_methods.difference(&dedicated).copied().collect();
    let missing_from_ffi: Vec<&str> = expected_ffi.difference(&ffi_methods).copied().collect();
    let extra_in_ffi: Vec<&str> = ffi_methods.difference(&expected_ffi).copied().collect();
    assert!(
        missing_from_ffi.is_empty() && extra_in_ffi.is_empty(),
        "RPC_BIN_METHODS drifted from bistre-core binary RPC tables: missing_from_ffi={missing_from_ffi:?}, extra_in_ffi={extra_in_ffi:?}"
    );
}

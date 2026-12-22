//! Unit tests for the native spec-parity guard gate (`guard/gates/spec_parity.rs`).

use std::fs;
use std::path::{Path, PathBuf};

use crate::guard::fs_util::atomic_write_bytes;
use crate::guard::gates::spec_parity::check_spec_parity;

fn repo_root_from_manifest() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn make_tmp_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = repo_root_from_manifest()
        .join("target/bistre_guard_spec_parity_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Scratch directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn rm_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup for scratch dir.
    }
}

fn seed_matching_fixture(root: &Path) -> Result<(), String> {
    seed_matching_sources(root)?;
    seed_matching_specs(root)
}

fn seed_matching_sources(root: &Path) -> Result<(), String> {
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/providers/idle_timeout.rs"),
        concat!(
            "pub(crate) const IDLE_AWAITING_DEFAULT: Duration = Duration::from_secs(300);\n",
            "pub(crate) const IDLE_AWAITING_HIGH_EFFORT: Duration = Duration::from_secs(600);\n",
            "pub(crate) const IDLE_IN_THINKING: Duration = Duration::from_secs(240);\n",
            "pub(crate) const IDLE_IN_VISIBLE_TEXT: Duration = Duration::from_secs(120);\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/catalog/registry.rs"),
        b"pub(crate) const PRICE_CACHE_FORMAT: u32 = 10;\n",
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/context/turn_context.rs"),
        b"pub(crate) const UNLIMITED_RUN_STEPS: u32 = 0;\n",
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/agent/agent_tools.rs"),
        b"pub(crate) const MAX_DIRECT_MCP_TOOLS: usize = 6;\n",
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/agent/bg_tasks.rs"),
        concat!(
            "pub(crate) const DEFAULT_SHELL_WAIT_MS: u64 = 60_000;\n",
            "pub(crate) const MAX_SHELL_WAIT_MS: u64 = 120_000;\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/tools/dispatch.rs"),
        concat!(
            "fn classify_tool_risk(tool_name: &str, args: &Value) -> ToolRiskTier {\n",
            "    match tool_name {\n",
            "        \"read\" | \"attachment_read\" | \"blob_grep\" => {\n",
            "            ToolRiskTier::Tier0ReadOnly\n",
            "        }\n",
            "        \"subagent_control\" => match args.get(\"action\").and_then(Value::as_str) {\n",
            "            Some(\"inspect\") | None => ToolRiskTier::Tier0ReadOnly,\n",
            "            _ => ToolRiskTier::Tier1ReversibleEdit,\n",
            "        },\n",
            "        \"agent_memory\" => {\n",
            "            if matches!(args.get(\"action\").and_then(Value::as_str), Some(\"list\" | \"search\")) {\n",
            "                ToolRiskTier::Tier0ReadOnly\n",
            "            } else {\n",
            "                ToolRiskTier::Tier1ReversibleEdit\n",
            "            }\n",
            "        }\n",
            "        _ => ToolRiskTier::Tier2ExternalSideEffect,\n",
            "    }\n",
            "}\n",
            "fn grep_impl() { let _: regex::Regex; let _ = WalkBuilder::new(\".\"); }\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/android/app/src/main/AndroidManifest.xml"),
        concat!(
            "<manifest><application>\n",
            "<service android:name=\".BistreAgentService\" android:exported=\"false\" ",
            "android:foregroundServiceType=\"dataSync|microphone|mediaPlayback|shortService\" />\n",
            "</application></manifest>\n",
        )
        .as_bytes(),
    )?;
    Ok(())
}

fn seed_matching_specs(root: &Path) -> Result<(), String> {
    atomic_write_bytes(
        &root.join("docs/specs/00-architecture.md"),
        b"| MCP (`mcp_schema` deferral past 6 direct tools) | Implemented | `agent_tools.rs` |\n",
    )?;
    atomic_write_bytes(
        &root.join("docs/specs/02-providers-wire-and-self-healing.md"),
        b"- `IDLE_AWAITING_DEFAULT` (300 s), `IDLE_AWAITING_HIGH_EFFORT` (600 s), `IDLE_IN_THINKING` (240 s), `IDLE_IN_VISIBLE_TEXT` (120 s).\n",
    )?;
    atomic_write_bytes(
        &root.join("docs/specs/03-aio-registry-and-slots.md"),
        b"- Cached with `PRICE_CACHE_FORMAT` (10).\n",
    )?;
    atomic_write_bytes(
        &root.join("docs/specs/04-agent-harness-tools-and-mcp.md"),
        concat!(
            "- `grep`: `regex::Regex` + `ignore::WalkBuilder`.\n",
            "- `read`, `attachment_read`, `blob_grep`, `agent_memory` (`list`/`search` Tier-0), `subagent_control` (`inspect` Tier-0).\n",
            "- Defers past `MAX_DIRECT_MCP_TOOLS` (6) and past 6 direct tools.\n",
            "- Default `UNLIMITED_RUN_STEPS` (0).\n",
            "- `BistreAgentService` `dataSync|microphone|mediaPlayback|shortService` FGS.\n",
            "- `wait_ms` default `DEFAULT_SHELL_WAIT_MS` (60 s), max `MAX_SHELL_WAIT_MS` (120 s).\n",
        )
        .as_bytes(),
    )?;
    Ok(())
}

#[test]
fn spec_parity_passes_on_live_repo_and_matching_fixture() -> Result<(), String> {
    let mut live_findings = Vec::new();
    check_spec_parity(&repo_root_from_manifest(), &mut live_findings);
    assert!(
        live_findings.is_empty(),
        "live repo should have zero spec-parity findings, got: {live_findings:?}"
    );

    let tmp = make_tmp_dir("matching")?;
    seed_matching_fixture(&tmp)?;
    let mut fixture_findings = Vec::new();
    check_spec_parity(&tmp, &mut fixture_findings);
    assert!(
        fixture_findings.is_empty(),
        "matching fixture should pass, got: {fixture_findings:?}"
    );
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn spec_parity_flags_mutated_runtime_constants() -> Result<(), String> {
    let tmp = make_tmp_dir("mutated_consts")?;
    seed_matching_fixture(&tmp)?;

    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/providers/idle_timeout.rs"),
        concat!(
            "pub(crate) const IDLE_AWAITING_DEFAULT: Duration = Duration::from_secs(300);\n",
            "pub(crate) const IDLE_AWAITING_HIGH_EFFORT: Duration = Duration::from_secs(600);\n",
            "pub(crate) const IDLE_IN_THINKING: Duration = Duration::from_secs(240);\n",
            "pub(crate) const IDLE_IN_VISIBLE_TEXT: Duration = Duration::from_secs(90);\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/catalog/registry.rs"),
        b"pub(crate) const PRICE_CACHE_FORMAT: u32 = 11;\n",
    )?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/agent/agent_tools.rs"),
        b"pub(crate) const MAX_DIRECT_MCP_TOOLS: usize = 8;\n",
    )?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/agent/bg_tasks.rs"),
        concat!(
            "pub(crate) const DEFAULT_SHELL_WAIT_MS: u64 = 45_000;\n",
            "pub(crate) const MAX_SHELL_WAIT_MS: u64 = 180_000;\n",
        )
        .as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_parity(&tmp, &mut findings);

    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("IDLE_IN_VISIBLE_TEXT"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("PRICE_CACHE_FORMAT"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "docs/specs/00-architecture.md")
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("MAX_DIRECT_MCP_TOOLS"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("DEFAULT_SHELL_WAIT_MS"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("MAX_SHELL_WAIT_MS"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn spec_parity_flags_mutated_tier0_tools_manifest_and_removed_idents() -> Result<(), String> {
    let tmp = make_tmp_dir("mutated_tiers_manifest")?;
    seed_matching_fixture(&tmp)?;

    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/tools/dispatch.rs"),
        concat!(
            "fn classify_tool_risk(tool_name: &str, args: &Value) -> ToolRiskTier {\n",
            "    match tool_name {\n",
            "        \"read\" | \"attachment_read\" | \"blob_grep\" | \"new_tier0_tool\" => {\n",
            "            ToolRiskTier::Tier0ReadOnly\n",
            "        }\n",
            "        \"subagent_control\" => match args.get(\"action\").and_then(Value::as_str) {\n",
            "            Some(\"inspect\" | \"peek\") | None => ToolRiskTier::Tier0ReadOnly,\n",
            "            _ => ToolRiskTier::Tier1ReversibleEdit,\n",
            "        },\n",
            "        \"agent_memory\" => {\n",
            "            if matches!(args.get(\"action\").and_then(Value::as_str), Some(\"list\" | \"recall\")) {\n",
            "                ToolRiskTier::Tier0ReadOnly\n",
            "            } else {\n",
            "                ToolRiskTier::Tier1ReversibleEdit\n",
            "            }\n",
            "        }\n",
            "        _ => ToolRiskTier::Tier2ExternalSideEffect,\n",
            "    }\n",
            "}\n",
            "fn grep_impl() { let _: regex::Regex; let _ = WalkBuilder::new(\".\"); }\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/android/app/src/main/AndroidManifest.xml"),
        concat!(
            "<manifest><application>\n",
            "<service android:name=\".BistreAgentService\" android:exported=\"false\" ",
            "android:foregroundServiceType=\"dataSync|shortService\" />\n",
            "</application></manifest>\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("docs/specs/04-agent-harness-tools-and-mcp.md"),
        concat!(
            "- `grep`: `grep-searcher` + `regex::Regex` + `ignore::WalkBuilder`.\n",
            "- `read`, `attachment_read`, `blob_grep`, `agent_memory` (`list`/`search` Tier-0), `subagent_control` (`inspect` Tier-0).\n",
            "- Defers past `MAX_DIRECT_MCP_TOOLS` (6) and past 6 direct tools.\n",
            "- `UNLIMITED_RUN_STEPS` (0) replaced `MAX_RUN_STEPS` (24).\n",
            "- `BistreAgentService` `specialUse` FGS.\n",
            "- `wait_ms` default `DEFAULT_SHELL_WAIT_MS` (60 s), max `MAX_SHELL_WAIT_MS` (120 s).\n",
        )
        .as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_parity(&tmp, &mut findings);

    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("new_tier0_tool"))
    );
    assert!(findings.iter().any(|f| f.message.contains("peek")));
    assert!(findings.iter().any(|f| f.message.contains("recall")));
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("dataSync|shortService"))
    );
    assert!(findings.iter().any(|f| f.message.contains("specialUse")));
    assert!(findings.iter().any(|f| f.message.contains("MAX_RUN_STEPS")));
    assert!(findings.iter().any(|f| f.message.contains("grep-searcher")));

    rm_dir(&tmp);
    Ok(())
}

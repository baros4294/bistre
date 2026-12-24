//! Deterministic monotonicity `proptest` suites for `settings_import_guard`:
//! trust-preset, wallet-cap, privacy-stateless, OTA-feed invariance, high-risk bundle confirmation,
//! and MCP credential export scrubbing.

use std::collections::BTreeMap;

use bistre_protocol::{
    AppSettings, CronJobRecord, MoneyMicros, ProjectRecord, ThreadMode, TrustPreset,
    UnattendedPolicy,
};
use bistre_storage::StorageHandle;
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};
use serde_json::{Map, Value, json};
use tempfile::tempdir;

use super::{
    bundle_requires_confirmation, loosens_app_safety, mcp_servers_changed, memories_changed,
    projects_changed, schedules_changed, scrub_exported_mcp_server,
    tool_permissions_changed_or_loosened, trust_looseness, unattended_looseness,
    web_search_changed,
};
use crate::catalog::settings_bundle::SettingsBundleV2;
use crate::mcp::McpServerConfig;

fn arb_trust_preset() -> impl Strategy<Value = TrustPreset> {
    prop_oneof![
        Just(TrustPreset::Off),
        Just(TrustPreset::Strict),
        Just(TrustPreset::GuidedCraft),
        Just(TrustPreset::UnchainedSandbox),
    ]
}

fn arb_wallet_cap() -> impl Strategy<Value = Option<i64>> {
    prop_oneof![Just(None), (0_i64..=100_000_000).prop_map(Some)]
}

fn arb_unattended_policy() -> impl Strategy<Value = UnattendedPolicy> {
    prop_oneof![
        Just(UnattendedPolicy::DenyTier2AndContinue),
        Just(UnattendedPolicy::PauseAndNotify),
        Just(UnattendedPolicy::SandboxWorktreeAuto),
    ]
}

fn settings_with(
    preset: TrustPreset,
    cap: Option<i64>,
    stateless: bool,
    ota_url: String,
    unattended_policy: UnattendedPolicy,
    termux_bridge_enabled: bool,
) -> AppSettings {
    AppSettings {
        trust_preset: preset,
        wallet_daily_ceiling_micros: cap.map(MoneyMicros),
        provider_stateless_default: stateless,
        ota_feed_url: ota_url,
        unattended_policy,
        termux_bridge_enabled,
        ..AppSettings::default()
    }
}

proptest! {
    #![proptest_config(Config {
        rng_seed: RngSeed::Fixed(0x5E77_1A6D),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn loosens_app_safety_is_reflexive_and_strictly_monotonic_across_all_axes(
        cur_preset in arb_trust_preset(),
        inc_preset in arb_trust_preset(),
        cur_cap in arb_wallet_cap(),
        inc_cap in arb_wallet_cap(),
        cur_priv in any::<bool>(),
        inc_priv in any::<bool>(),
        cur_ota in "https://[a-z]{3,10}\\.example\\.invalid/[a-z0-9]{1,8}",
        ota_changed in any::<bool>(),
        cur_unattended in arb_unattended_policy(),
        inc_unattended in arb_unattended_policy(),
        cur_termux in any::<bool>(),
        inc_termux in any::<bool>(),
    ) {
        let inc_ota = if ota_changed {
            format!("{cur_ota}/alt")
        } else {
            format!("  {cur_ota}  ")
        };
        let cur = settings_with(
            cur_preset,
            cur_cap,
            cur_priv,
            cur_ota.clone(),
            cur_unattended,
            cur_termux,
        );
        let same = settings_with(
            cur_preset,
            cur_cap,
            cur_priv,
            format!(" {cur_ota} "),
            cur_unattended,
            cur_termux,
        );
        prop_assert!(!loosens_app_safety(&cur, &same));

        let inc = settings_with(
            inc_preset,
            inc_cap,
            inc_priv,
            inc_ota,
            inc_unattended,
            inc_termux,
        );
        let expected_trust = trust_looseness(inc_preset) > trust_looseness(cur_preset);
        let expected_cap = match (cur_cap, inc_cap) {
            (Some(_), None) => true,
            (Some(c), Some(n)) => n > c,
            (None, _) => false,
        };
        let expected_priv = cur_priv && !inc_priv;
        let expected_unattended =
            unattended_looseness(inc_unattended) > unattended_looseness(cur_unattended);
        let expected_termux = !cur_termux && inc_termux;
        let expected = expected_trust
            || expected_cap
            || expected_priv
            || ota_changed
            || expected_unattended
            || expected_termux;
        prop_assert_eq!(loosens_app_safety(&cur, &inc), expected);
    }

    #[test]
    fn high_risk_ui_prefs_keys_and_computer_use_always_require_confirmation(
        key_kind in 0_u8..=9,
        suffix in "[a-z0-9_]{1,12}",
    ) {
        let dir = tempdir().map_err(|e| TestCaseError::fail(e.to_string()))?;
        let storage = StorageHandle::open_test_ephemeral(dir.path().join("guard.sqlite"))
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let current = storage
            .load_settings()
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;

        let risk_key = match key_kind {
            0 => format!("provider.overrides:{suffix}"),
            1 => format!("provider.adv:{suffix}"),
            2 => format!("mcp.{suffix}"),
            3 => "ota_feed_url".to_owned(),
            4 => "agent.tool_permissions".to_owned(),
            5 => "shell_allowlist".to_owned(),
            6 => "trust_preset".to_owned(),
            7 => "unattended_policy".to_owned(),
            8 => "termux_bridge_enabled".to_owned(),
            _ => "computerUseEnabled".to_owned(),
        };
        let mut prefs = Map::new();
        prefs.insert(risk_key, Value::Bool(true));

        let bundle = SettingsBundleV2 {
            version: 2,
            settings: current.clone(),
            ui_prefs: Some(Value::Object(prefs)),
            ..SettingsBundleV2::default()
        };
        prop_assert!(bundle_requires_confirmation(&storage, &current, &bundle));

        let benign_bundle = SettingsBundleV2 {
            version: 2,
            settings: current.clone(),
            ui_prefs: Some(json!({ "fontScale": 1.0, "computerUseEnabled": false })),
            ..SettingsBundleV2::default()
        };
        prop_assert!(!bundle_requires_confirmation(&storage, &current, &benign_bundle));
    }

    #[test]
    fn scrub_exported_mcp_server_always_removes_credentials_from_url_args_and_env(
        user in "[a-z]{3,10}",
        secret in "[A-Za-z0-9]{12,24}",
        env_kind in 0_u8..=4,
    ) {
        let sensitive_env = match env_kind {
            0 => "MY_API_KEY",
            1 => "AUTH_TOKEN",
            2 => "DB_PASSWORD",
            3 => "LD_PRELOAD",
            _ => "SIGNING_SECRET",
        };
        let mut env = BTreeMap::new();
        env.insert(sensitive_env.to_owned(), secret.clone());
        env.insert("SAFE_MODE".to_owned(), "1".to_owned());

        let srv = McpServerConfig {
            id: "mcp-test".to_owned(),
            name: "Test".to_owned(),
            enabled: true,
            transport: "http".to_owned(),
            command: String::new(),
            args: vec![
                "--api-key".to_owned(),
                secret.clone(),
                format!("--token={secret}"),
                format!("Authorization: Bearer {secret}"),
                "--safe-flag".to_owned(),
            ],
            url: format!("https://{user}:{secret}@mcp.example.invalid/rpc?api_key={secret}&mode=ro"),
            env,
            env_secret_keys: Vec::new(),
            auth_mode: String::new(),
        };
        let scrubbed = scrub_exported_mcp_server(srv);
        prop_assert!(!scrubbed.url.contains(&secret));
        prop_assert!(scrubbed.url.contains("mode=ro"));
        prop_assert!(!scrubbed.args.iter().any(|a| a.contains(&secret)));
        prop_assert!(scrubbed.args.iter().any(|a| a == "--safe-flag"));
        prop_assert!(!scrubbed.env.contains_key(sensitive_env));
        prop_assert_eq!(scrubbed.env.get("SAFE_MODE").map(String::as_str), Some("1"));
    }
}

#[test]
fn projects_changed_detects_field_edits() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("projects_guard.sqlite"))?;
    let base = storage.save_project(ProjectRecord {
        id: "proj_1".to_owned(),
        name: "Alpha".to_owned(),
        folder_path: "/tmp/alpha".to_owned(),
        instructions: "Keep replies concise.".to_owned(),
        created_at_ms: 1,
    })?;

    assert!(!projects_changed(&storage, &[]));
    assert!(!projects_changed(&storage, std::slice::from_ref(&base)));

    let mut name_changed = base.clone();
    name_changed.name = "Beta".to_owned();
    assert!(projects_changed(&storage, &[name_changed]));

    let mut instructions_changed = base.clone();
    instructions_changed.instructions = "Use bullet points.".to_owned();
    assert!(projects_changed(&storage, &[instructions_changed]));

    let mut new_project = base;
    new_project.id = "proj_2".to_owned();
    assert!(projects_changed(&storage, &[new_project]));
    Ok(())
}

#[test]
fn memories_changed_detects_field_edits() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("memories_guard.sqlite"))?;
    let base = storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "tone".to_owned(),
        "Plain prose".to_owned(),
        None,
        true,
    )?;

    assert!(!memories_changed(&storage, &[]));
    assert!(!memories_changed(&storage, std::slice::from_ref(&base)));

    let mut key_changed = base.clone();
    key_changed.key = "style".to_owned();
    assert!(memories_changed(&storage, &[key_changed]));

    let mut content_changed = base.clone();
    content_changed.content = "Formal prose".to_owned();
    assert!(memories_changed(&storage, &[content_changed]));

    let mut scope_changed = base.clone();
    scope_changed.scope = "workspace".to_owned();
    assert!(memories_changed(&storage, &[scope_changed]));

    let mut new_memory = base;
    new_memory.id = "mem_unknown".to_owned();
    assert!(memories_changed(&storage, &[new_memory]));
    Ok(())
}

#[test]
fn mcp_servers_changed_detects_edits() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mcp_guard.sqlite"))?;
    let base = McpServerConfig {
        id: "srv_1".to_owned(),
        name: "Local".to_owned(),
        enabled: true,
        transport: "stdio".to_owned(),
        command: "bistre-mcp".to_owned(),
        args: vec!["--safe".to_owned()],
        url: "https://mcp.example.invalid/rpc".to_owned(),
        env: BTreeMap::from([("MODE".to_owned(), "ro".to_owned())]),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    };
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(std::slice::from_ref(&base))?,
    )?;

    assert!(!mcp_servers_changed(&storage, &[]));
    assert!(!mcp_servers_changed(&storage, std::slice::from_ref(&base)));

    let mut enabled_changed = base.clone();
    enabled_changed.enabled = false;
    assert!(mcp_servers_changed(&storage, &[enabled_changed]));

    let mut transport_changed = base.clone();
    transport_changed.transport = "http".to_owned();
    assert!(mcp_servers_changed(&storage, &[transport_changed]));

    let mut command_changed = base.clone();
    command_changed.command = "other-mcp".to_owned();
    assert!(mcp_servers_changed(&storage, &[command_changed]));

    let mut args_changed = base.clone();
    args_changed.args = vec!["--rw".to_owned()];
    assert!(mcp_servers_changed(&storage, &[args_changed]));

    let mut url_changed = base.clone();
    url_changed.url = "https://alt.example.invalid/rpc".to_owned();
    assert!(mcp_servers_changed(&storage, &[url_changed]));

    let mut env_changed = base.clone();
    env_changed.env.insert("MODE".to_owned(), "rw".to_owned());
    assert!(mcp_servers_changed(&storage, &[env_changed]));

    let mut new_server = base;
    new_server.id = "srv_2".to_owned();
    assert!(mcp_servers_changed(&storage, &[new_server]));
    Ok(())
}

#[test]
fn schedules_changed_detects_field_edits() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("schedules_guard.sqlite"))?;
    let enabled_job = storage.upsert_cron_job(CronJobRecord {
        id: "job_enabled".to_owned(),
        name: "Hourly".to_owned(),
        workspace_id: "ws_1".to_owned(),
        assistant_id: "asst_1".to_owned(),
        schedule_expr: "0 * * * *".to_owned(),
        prompt: "Check status".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: 0,
        last_run_id: None,
        last_status: String::new(),
    })?;
    let disabled_job = storage.upsert_cron_job(CronJobRecord {
        id: "job_disabled".to_owned(),
        enabled: false,
        ..enabled_job.clone()
    })?;

    assert!(!schedules_changed(&storage, &[]));
    assert!(!schedules_changed(
        &storage,
        std::slice::from_ref(&enabled_job)
    ));

    let mut disabled_incoming = enabled_job.clone();
    disabled_incoming.enabled = false;
    disabled_incoming.prompt = "Changed while disabled".to_owned();
    assert!(!schedules_changed(&storage, &[disabled_incoming]));

    let mut new_disabled = enabled_job.clone();
    new_disabled.id = "job_new_disabled".to_owned();
    new_disabled.enabled = false;
    assert!(!schedules_changed(&storage, &[new_disabled]));

    let mut re_enabled = disabled_job;
    re_enabled.enabled = true;
    assert!(schedules_changed(&storage, &[re_enabled]));

    let mut expr_changed = enabled_job.clone();
    expr_changed.schedule_expr = "*/15 * * * *".to_owned();
    assert!(schedules_changed(&storage, &[expr_changed]));

    let mut prompt_changed = enabled_job.clone();
    prompt_changed.prompt = "Run audit".to_owned();
    assert!(schedules_changed(&storage, &[prompt_changed]));

    let mut workspace_changed = enabled_job.clone();
    workspace_changed.workspace_id = "ws_2".to_owned();
    assert!(schedules_changed(&storage, &[workspace_changed]));

    let mut new_enabled = enabled_job;
    new_enabled.id = "job_new_enabled".to_owned();
    assert!(schedules_changed(&storage, &[new_enabled]));
    Ok(())
}

#[test]
fn tool_permissions_changed_detects_edits() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("tool_perms_guard.sqlite"))?;
    let base = json!({ "read": "allow", "write": "ask" });
    let changed = json!({ "read": "allow", "write": "allow" });

    assert!(!tool_permissions_changed_or_loosened(&storage, None));
    assert!(tool_permissions_changed_or_loosened(&storage, Some(&base)));

    storage.set_kv_meta("agent.tool_permissions".to_owned(), base.to_string())?;
    assert!(!tool_permissions_changed_or_loosened(&storage, Some(&base)));
    assert!(tool_permissions_changed_or_loosened(
        &storage,
        Some(&changed)
    ));
    Ok(())
}

#[test]
fn web_search_changed_detects_edits() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("web_search_guard.sqlite"))?;

    assert!(!web_search_changed(&storage, None));
    assert!(web_search_changed(&storage, Some("duckduckgo")));

    storage.set_kv_meta("agent.web_search".to_owned(), " duckduckgo ".to_owned())?;
    assert!(!web_search_changed(&storage, Some("duckduckgo")));
    assert!(!web_search_changed(&storage, Some("  duckduckgo  ")));
    assert!(web_search_changed(&storage, Some("brave")));
    Ok(())
}

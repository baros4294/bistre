//! Unit tests for `catalog/settings_bundle.rs`.

use std::collections::HashMap;

use super::*;
use bistre_protocol::{MoneyMicros, ThreadMode, TrustPreset, UnattendedPolicy};

fn seed_full_source_storage(
    src: &StorageHandle,
) -> Result<AssistantRecord, Box<dyn std::error::Error>> {
    let mut s = src.load_settings()?;
    s.user_display_name = "Alice".to_owned();
    s.active_provider_id = "prov_secret".to_owned();
    s.active_model_id = "secret-model".to_owned();
    src.save_settings(s)?;

    let asst = src.create_assistant(
        "Coder",
        "Rust helper",
        "Write concise Rust.",
        ThreadMode::Act,
        "CD",
    )?;
    src.set_kv_meta(
        format!("{GREETING_KEY_PREFIX}{}", asst.id),
        "Ready to build.".to_owned(),
    )?;
    src.set_kv_meta(
        format!("{ASSISTANT_TOOLS_KV_PREFIX}{}", asst.id),
        serde_json::to_string(&AssistantToolOverrides {
            trust_preset: Some(TrustPreset::GuidedCraft),
            web_search_endpoint: Some("duckduckgo".to_owned()),
            tool_permissions: HashMap::from([("read".to_owned(), "allow".to_owned())]),
            workspace_root: Some("/local/only".to_owned()),
        })?,
    )?;
    for (k, v) in [
        ("settings.ui_prefs", r#"{"enterToSend":false}"#),
        (
            "settings.prompt_presets",
            r#"[{"id":"p1","name":"Brief","body":"Be brief."}]"#,
        ),
        ("agent.web_search", "duckduckgo"),
        ("provider.adv:prov_secret", r#"{"providerTools":true}"#),
    ] {
        src.set_kv_meta(k.to_owned(), v.to_owned())?;
    }
    let _mem = src.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "style".to_owned(),
        "Plain prose".to_owned(),
        None,
        true,
    )?;
    Ok(asst)
}

#[test]
fn v2_bundle_round_trips_all_non_provider_settings_and_excludes_providers()
-> Result<(), Box<dyn std::error::Error>> {
    let src_dir = tempfile::tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("bistre.sqlite"))?;
    let asst = seed_full_source_storage(&src)?;

    let json = export_settings_json(&src)?;
    assert!(
        !json.contains("prov_secret"),
        "provider ids and provider advanced configs must never be exported"
    );
    assert!(
        !json.contains("/local/repo") && !json.contains("/local/only"),
        "device-local workspace folders must not be exported"
    );

    let dst_dir = tempfile::tempdir()?;
    let dst = StorageHandle::open(dst_dir.path().join("bistre.sqlite"))?;
    let mut dst_init = dst.load_settings()?;
    dst_init.active_provider_id = "local_prov".to_owned();
    dst_init.active_model_id = "local_model".to_owned();
    dst.save_settings(dst_init)?;

    let imported = import_settings_json(&dst, &json, true)?;
    assert_eq!(imported.user_display_name, "Alice");
    assert_eq!(imported.active_provider_id, "local_prov");
    assert_eq!(imported.active_model_id, "local_model");

    let dst_assts = dst.list_assistants()?;
    let found = dst_assts
        .iter()
        .find(|a| a.id == asst.id)
        .ok_or("missing")?;
    assert_eq!(found.system_prompt, "Write concise Rust.");
    assert_eq!(
        dst.get_kv_meta(&format!("{GREETING_KEY_PREFIX}{}", asst.id))?
            .as_deref(),
        Some("Ready to build.")
    );
    let ov = crate::assistant_tools::load_assistant_tool_overrides(&dst, &asst.id)?
        .ok_or("assistant tool override missing")?;
    assert_eq!(ov.web_search_endpoint.as_deref(), Some("duckduckgo"));
    assert_eq!(ov.workspace_root, None);
    assert_eq!(dst.list_memory_entries(None)?.len(), 1);

    // Reset restores defaults while preserving local active provider selection.
    let reset = reset_user_settings(&dst)?;
    assert_eq!(reset.user_display_name, "");
    assert_eq!(reset.active_provider_id, "local_prov");
    assert_eq!(dst.list_memory_entries(None)?.len(), 0);
    Ok(())
}

#[test]
fn import_rejects_assistant_override_loosening_without_confirmation()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let mut cur = storage.load_settings()?;
    cur.trust_preset = TrustPreset::Strict;
    cur.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(5_000_000));
    storage.save_settings(cur.clone())?;

    let bundle = SettingsBundleV2 {
        version: BUNDLE_VERSION,
        settings: cur,
        assistants: vec![ExportedAssistant {
            record: AssistantRecord {
                id: "custom_1".to_owned(),
                name: "Loose".to_owned(),
                role_subtitle: String::new(),
                system_prompt: String::new(),
                default_mode: ThreadMode::Act,
                badge_code: "LO".to_owned(),
                icon_slug: String::new(),
                default_provider_id: String::new(),
                default_model_id: String::new(),
                temperature_milli: None,
                max_output_tokens: None,
                top_p_milli: None,
                is_builtin: false,
                created_at_ms: 1,
            },
            opening_message: String::new(),
            tool_overrides: Some(AssistantToolOverrides {
                trust_preset: Some(TrustPreset::UnchainedSandbox),
                ..AssistantToolOverrides::default()
            }),
        }],
        ..SettingsBundleV2::default()
    };
    let raw = serde_json::to_string(&bundle)?;
    let res = import_settings_json(&storage, &raw, false);
    let err_key = res.err().map(|e| e.key);
    assert_eq!(err_key, Some(DiagnosticKey::ImportLoosensSafety));
    assert!(import_settings_json(&storage, &raw, true).is_ok());
    Ok(())
}

#[test]
fn v2_export_omits_web_tools_enabled_and_import_strips_legacy_key()
-> Result<(), Box<dyn std::error::Error>> {
    let src_dir = tempfile::tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("bistre.sqlite"))?;
    src.set_kv_meta("agent.web_search".to_owned(), "duckduckgo".to_owned())?;
    src.set_kv_meta("agent.web_tools_enabled".to_owned(), "true".to_owned())?;

    let exported = export_settings_json(&src)?;
    let mut parsed: Value = serde_json::from_str(&exported)?;
    let agent_obj = parsed
        .get_mut("agent")
        .and_then(Value::as_object_mut)
        .ok_or("missing agent object")?;
    assert!(!agent_obj.contains_key("web_tools_enabled"));
    assert_eq!(
        agent_obj.get("web_search").and_then(Value::as_str),
        Some("duckduckgo")
    );

    // Older v2 bundles carried `agent.web_tools_enabled` as either a string or null.
    for legacy_val in [Value::String("true".to_owned()), Value::Null] {
        let mut legacy_bundle = parsed.clone();
        let legacy_agent = legacy_bundle
            .get_mut("agent")
            .and_then(Value::as_object_mut)
            .ok_or("missing agent object")?;
        legacy_agent.insert("web_tools_enabled".to_owned(), legacy_val);

        let dst_dir = tempfile::tempdir()?;
        let dst = StorageHandle::open(dst_dir.path().join("bistre.sqlite"))?;
        import_settings_json(&dst, &legacy_bundle.to_string(), true)?;
        assert_eq!(dst.get_kv_meta("agent.web_tools_enabled")?, None);
        assert_eq!(
            dst.get_kv_meta("agent.web_search")?.as_deref(),
            Some("duckduckgo")
        );
    }
    Ok(())
}

#[test]
fn v2_import_accepts_unknown_fields_while_guarding_version_and_safety()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let mut cur = storage.load_settings()?;
    cur.trust_preset = TrustPreset::Strict;
    storage.save_settings(cur.clone())?;

    let mut bundle = serde_json::json!({
        "version": BUNDLE_VERSION,
        "future_top_level_flag": true,
        "settings": cur,
        "agent": {
            "web_search": "duckduckgo",
            "future_agent_flag": true
        },
        "assistants": [{
            "id": "custom_fc",
            "name": "Forward",
            "role_subtitle": "",
            "system_prompt": "",
            "default_mode": "act",
            "badge_code": "FW",
            "icon_slug": "",
            "default_provider_id": "",
            "default_model_id": "",
            "is_builtin": false,
            "created_at_ms": 1,
            "future_assistant_meta": "ignored"
        }],
        "app_skills": [{
            "slug": "future-skill",
            "skill_md": "---\nname: future-skill\ndescription: Test\n---\nBody.",
            "future_skill_flag": 1
        }]
    });
    assert!(import_settings_json(&storage, &bundle.to_string(), true).is_ok());
    assert_eq!(
        storage.get_kv_meta("agent.web_search")?.as_deref(),
        Some("duckduckgo")
    );

    // Any version other than BUNDLE_VERSION (v1, missing, or future) must fail closed.
    for bad_version in [None, Some(1_u32), Some(99_u32)] {
        let mut bad_ver = bundle.clone();
        if let Some(obj) = bad_ver.as_object_mut() {
            match bad_version {
                Some(v) => {
                    obj.insert("version".to_owned(), Value::from(v));
                }
                None => {
                    obj.remove("version");
                }
            }
        }
        let err = import_settings_json(&storage, &bad_ver.to_string(), true)
            .err()
            .ok_or("expected unsupported version error")?;
        assert_eq!(err.key, DiagnosticKey::InvalidInput);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("import_unsupported_version")
        );
    }

    // Unsafe safety loosening must still fail closed without allow_loosening.
    if let Some(settings_obj) = bundle.get_mut("settings").and_then(Value::as_object_mut) {
        settings_obj.insert(
            "trust_preset".to_owned(),
            Value::String("unchained_sandbox".to_owned()),
        );
    }
    let loose_err = import_settings_json(&storage, &bundle.to_string(), false)
        .err()
        .ok_or("expected safety loosening error")?;
    assert_eq!(loose_err.key, DiagnosticKey::ImportLoosensSafety);
    Ok(())
}

#[test]
fn v2_bundle_preserves_favorite_models() -> Result<(), Box<dyn std::error::Error>> {
    let src_dir = tempfile::tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("bistre.sqlite"))?;
    let favs = serde_json::json!([
        {"provider_id": "openai", "model_id": "test-chat-model"},
        {"provider_id": "anthropic", "model_id": "test-reasoning-model"}
    ]);
    src.set_kv_meta("settings.favorite_models".to_owned(), favs.to_string())?;

    let exported = export_settings_json(&src)?;
    let parsed: Value = serde_json::from_str(&exported)?;
    assert_eq!(parsed.get("favorite_models"), Some(&favs));

    let dst_dir = tempfile::tempdir()?;
    let dst = StorageHandle::open(dst_dir.path().join("bistre.sqlite"))?;
    import_settings_json(&dst, &exported, true)?;
    let restored_raw = dst
        .get_kv_meta("settings.favorite_models")?
        .ok_or("missing favorite_models after import")?;
    let restored: Value = serde_json::from_str(&restored_raw)?;
    assert_eq!(restored, favs);
    Ok(())
}

fn assert_import_loosens_safety(storage: &StorageHandle, raw: &str) {
    assert_eq!(
        import_settings_json(storage, raw, false)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::ImportLoosensSafety)
    );
}

#[test]
fn import_guards_unattended_policy_loosening() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let v2_auto = r#"{"version":2,"settings":{"unattended_policy":"sandbox_worktree_auto"}}"#;
    let v2_pause = r#"{"version":2,"settings":{"unattended_policy":"pause_and_notify"}}"#;
    let v2_deny = r#"{"version":2,"settings":{"unattended_policy":"deny_tier2_and_continue"}}"#;

    assert_import_loosens_safety(&storage, v2_auto);
    assert_eq!(
        storage.load_settings()?.unattended_policy,
        UnattendedPolicy::PauseAndNotify
    );

    // Unchanged and tightening succeed without confirmation.
    assert!(import_settings_json(&storage, v2_pause, false).is_ok());
    assert!(import_settings_json(&storage, v2_deny, false).is_ok());
    assert_eq!(
        storage.load_settings()?.unattended_policy,
        UnattendedPolicy::DenyTier2AndContinue
    );

    // Escalating DenyTier2AndContinue -> PauseAndNotify fails closed.
    assert_import_loosens_safety(&storage, v2_pause);
    assert_eq!(
        storage.load_settings()?.unattended_policy,
        UnattendedPolicy::DenyTier2AndContinue
    );

    // Retrying with allow_loosening = true persists the loosened policy.
    let saved = import_settings_json(&storage, v2_auto, true)?;
    assert_eq!(
        saved.unattended_policy,
        UnattendedPolicy::SandboxWorktreeAuto
    );
    assert_eq!(
        storage.load_settings()?.unattended_policy,
        UnattendedPolicy::SandboxWorktreeAuto
    );
    Ok(())
}

#[test]
fn import_guards_termux_bridge_enabling() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let v2_on = r#"{"version":2,"settings":{"termux_bridge_enabled":true}}"#;
    let v2_off = r#"{"version":2,"settings":{"termux_bridge_enabled":false}}"#;

    assert_import_loosens_safety(&storage, v2_on);
    assert!(!storage.load_settings()?.termux_bridge_enabled);
    assert!(import_settings_json(&storage, v2_off, false).is_ok());

    // Confirming with allow_loosening = true enables the bridge; unchanged/disabling stay allowed.
    assert!(import_settings_json(&storage, v2_on, true)?.termux_bridge_enabled);
    assert!(storage.load_settings()?.termux_bridge_enabled);
    assert!(import_settings_json(&storage, v2_on, false).is_ok());
    assert!(import_settings_json(&storage, v2_off, false).is_ok());
    assert!(!storage.load_settings()?.termux_bridge_enabled);
    Ok(())
}

type BundleMutation = (&'static str, fn(&mut SettingsBundleV2));

fn assert_bundle_mutations_guarded(
    storage: &StorageHandle,
    exported: &str,
    mutations: &[BundleMutation],
) -> Result<(), Box<dyn std::error::Error>> {
    assert!(import_settings_json(storage, exported, false).is_ok());
    let base: SettingsBundleV2 = serde_json::from_str(exported)?;
    for (label, mutate) in mutations {
        let mut mutated = base.clone();
        mutate(&mut mutated);
        let raw = serde_json::to_string(&mutated)?;
        let err = import_settings_json(storage, &raw, false)
            .err()
            .ok_or_else(|| format!("expected ImportLoosensSafety for {label}"))?;
        assert_eq!(err.key, DiagnosticKey::ImportLoosensSafety, "{label}");
    }
    let mut all_mutated = base;
    for (_, mutate) in mutations {
        mutate(&mut all_mutated);
    }
    assert!(import_settings_json(storage, &serde_json::to_string(&all_mutated)?, true).is_ok());
    Ok(())
}

#[test]
fn v2_import_guards_schedule_memory_fields() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let _job = storage.upsert_cron_job(CronJobRecord {
        id: "job_guard".to_owned(),
        name: "Nightly".to_owned(),
        workspace_id: "ws_1".to_owned(),
        assistant_id: "asst_1".to_owned(),
        schedule_expr: "0 2 * * *".to_owned(),
        prompt: "Check repo".to_owned(),
        mode: ThreadMode::Plan,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: true,
        enabled: true,
        next_run_ms: 0,
        last_run_id: None,
        last_status: String::new(),
    })?;
    let _mem = storage.upsert_memory_entry(
        Some("mem_guard".to_owned()),
        "project".to_owned(),
        "proj-alpha".to_owned(),
        "notes".to_owned(),
        "Keep isolated".to_owned(),
        None,
        false,
    )?;
    let exported = export_settings_json(&storage)?;
    let mutations: [BundleMutation; 6] = [
        ("use_worktree", |b| {
            if let Some(j) = b.schedules.first_mut() {
                j.use_worktree = false;
            }
        }),
        ("unattended_policy", |b| {
            if let Some(j) = b.schedules.first_mut() {
                j.unattended_policy = UnattendedPolicy::SandboxWorktreeAuto;
            }
        }),
        ("mode", |b| {
            if let Some(j) = b.schedules.first_mut() {
                j.mode = ThreadMode::Act;
            }
        }),
        ("assistant_id", |b| {
            if let Some(j) = b.schedules.first_mut() {
                j.assistant_id = "escalated_assistant".to_owned();
            }
        }),
        ("scope_id", |b| {
            if let Some(m) = b.memories.first_mut() {
                m.scope_id = "proj-beta".to_owned();
            }
        }),
        ("pinned", |b| {
            if let Some(m) = b.memories.first_mut() {
                m.pinned = true;
            }
        }),
    ];
    assert_bundle_mutations_guarded(&storage, &exported, &mutations)
}

#[test]
fn v2_import_guards_assistant_mcp_fields() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let _asst = storage.create_assistant("Guide", "Helper", "Be safe.", ThreadMode::Plan, "GD")?;
    let srv = McpServerConfig {
        id: "mcp_guard".to_owned(),
        name: "Local".to_owned(),
        enabled: true,
        transport: "stdio".to_owned(),
        command: "bistre-mcp".to_owned(),
        args: vec!["--ro".to_owned()],
        url: String::new(),
        env: std::collections::BTreeMap::new(),
        env_secret_keys: vec!["TOKEN_A".to_owned()],
        auth_mode: "none".to_owned(),
    };
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&[srv])?,
    )?;
    let exported = export_settings_json(&storage)?;
    let mutations: [BundleMutation; 5] = [
        ("default_mode", |b| {
            if let Some(a) = b.assistants.iter_mut().find(|a| a.record.name == "Guide") {
                a.record.default_mode = ThreadMode::Act;
            }
        }),
        ("default_provider_id", |b| {
            if let Some(a) = b.assistants.iter_mut().find(|a| a.record.name == "Guide") {
                a.record.default_provider_id = "prov_alt".to_owned();
            }
        }),
        ("default_model_id", |b| {
            if let Some(a) = b.assistants.iter_mut().find(|a| a.record.name == "Guide") {
                a.record.default_model_id = "test-chat-model".to_owned();
            }
        }),
        ("env_secret_keys", |b| {
            if let Some(s) = b.agent.mcp_servers.first_mut() {
                s.env_secret_keys.push("TOKEN_B".to_owned());
            }
        }),
        ("auth_mode", |b| {
            if let Some(s) = b.agent.mcp_servers.first_mut() {
                s.auth_mode = "bearer".to_owned();
            }
        }),
    ];
    assert_bundle_mutations_guarded(&storage, &exported, &mutations)
}

#[test]
fn v2_bundle_unknown_enums_fail_closed() -> Result<(), Box<dyn std::error::Error>> {
    let dst_dir = tempfile::tempdir()?;
    let dst = StorageHandle::open(dst_dir.path().join("bistre.sqlite"))?;
    let mut bundle: Value = serde_json::from_str(&export_settings_json(&dst)?)?;
    if let Some(settings) = bundle.get_mut("settings").and_then(Value::as_object_mut) {
        settings.insert(
            "trust_preset".to_owned(),
            Value::String("future_trust".to_owned()),
        );
        settings.insert(
            "unattended_policy".to_owned(),
            Value::String("future_policy".to_owned()),
        );
    }
    if let Some(obj) = bundle.as_object_mut() {
        obj.insert(
            "assistants".to_owned(),
            serde_json::json!([{
                "id": "asst-future",
                "name": "Future Assistant",
                "role_subtitle": "desc",
                "system_prompt": "Be safe.",
                "default_mode": "future_mode",
                "badge_code": "FA",
                "icon_slug": "assistant",
                "default_provider_id": "",
                "default_model_id": "",
                "temperature_milli": null,
                "max_output_tokens": null,
                "top_p_milli": null,
                "is_builtin": false,
                "created_at_ms": 1,
                "tool_overrides": {
                    "trust_preset": "future_override_trust"
                }
            }]),
        );
        obj.insert(
            "schedules".to_owned(),
            serde_json::json!([{
                "id": "cron-future",
                "name": "Nightly",
                "workspace_id": "",
                "assistant_id": "asst-future",
                "schedule_expr": "0 3 * * *",
                "prompt": "Check status",
                "mode": "future_cron_mode",
                "unattended_policy": "future_cron_policy",
                "use_worktree": false,
                "enabled": false,
                "next_run_ms": 0,
                "last_run_id": null,
                "last_status": "idle"
            }]),
        );
    }

    let raw = bundle.to_string();
    let blocked = import_settings_json(&dst, &raw, false)
        .err()
        .ok_or("expected confirmation guard when bundle introduces assistants/schedules")?;
    assert_eq!(blocked.key, DiagnosticKey::ImportLoosensSafety);

    let imported = import_settings_json(&dst, &raw, true)?;
    assert_eq!(imported.trust_preset, TrustPreset::Strict);
    assert_eq!(imported.unattended_policy, UnattendedPolicy::PauseAndNotify);

    let assts = dst.list_assistants()?;
    let asst = assts
        .iter()
        .find(|a| a.id == "asst-future")
        .ok_or("missing imported assistant")?;
    assert_eq!(asst.default_mode, ThreadMode::Act);
    let ov = crate::assistant_tools::load_assistant_tool_overrides(&dst, "asst-future")?
        .ok_or("missing assistant overrides")?;
    assert_eq!(ov.trust_preset, Some(TrustPreset::Strict));

    let crons = dst.list_cron_jobs()?;
    let cron = crons
        .iter()
        .find(|c| c.id == "cron-future")
        .ok_or("missing imported cron job")?;
    assert_eq!(cron.mode, ThreadMode::Act);
    assert_eq!(cron.unattended_policy, UnattendedPolicy::PauseAndNotify);
    Ok(())
}

#[test]
fn import_guards_external_user_dirs_enabling() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let v2_on = r#"{"version":2,"ui_prefs":{"externalUserDirsEnabled":true}}"#;
    let v2_off = r#"{"version":2,"ui_prefs":{"externalUserDirsEnabled":false}}"#;
    let v2_safe = r#"{"version":2,"ui_prefs":{"enterToSend":false}}"#;

    // Enabling externalUserDirsEnabled from default (missing/false) requires confirmation.
    assert_import_loosens_safety(&storage, v2_on);
    assert!(!crate::rules::external_user_dirs_enabled(&storage));
    assert!(import_settings_json(&storage, v2_off, false).is_ok());
    assert!(import_settings_json(&storage, v2_safe, false).is_ok());

    // Unreadable/corrupt stored ui_prefs must fail closed and still require confirmation.
    storage.set_kv_meta("settings.ui_prefs".to_owned(), "not-json".to_owned())?;
    assert_import_loosens_safety(&storage, v2_on);
    assert!(!crate::rules::external_user_dirs_enabled(&storage));

    // Confirming with allow_loosening = true persists the flag; unchanged/disabling stay allowed.
    assert!(import_settings_json(&storage, v2_on, true).is_ok());
    assert!(crate::rules::external_user_dirs_enabled(&storage));
    assert!(import_settings_json(&storage, v2_on, false).is_ok());
    assert!(import_settings_json(&storage, v2_off, false).is_ok());
    assert!(!crate::rules::external_user_dirs_enabled(&storage));
    Ok(())
}

#[test]
fn export_and_import_scrub_unc_paths_including_user_avatar()
-> Result<(), Box<dyn std::error::Error>> {
    let src_dir = tempfile::tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("bistre.sqlite"))?;
    let mut s = src.load_settings()?;
    s.prose_font_path = r"\\attacker\share\prose.ttf".to_owned();
    s.mono_font_path = "//attacker/share/mono.ttf".to_owned();
    s.ota_feed_url = r"\\attacker\share\manifest.json".to_owned();
    s.user_avatar_path = r"\\attacker\share\avatar.png".to_owned();
    src.save_settings(s)?;

    let exported = export_settings_json(&src)?;
    let parsed: Value = serde_json::from_str(&exported)?;
    let exp_settings = parsed
        .get("settings")
        .and_then(Value::as_object)
        .ok_or("missing settings object")?;
    for field in [
        "prose_font_path",
        "mono_font_path",
        "ota_feed_url",
        "user_avatar_path",
    ] {
        assert_eq!(
            exp_settings.get(field).and_then(Value::as_str),
            Some(""),
            "export must scrub UNC path on {field}"
        );
    }

    let dst_dir = tempfile::tempdir()?;
    let dst = StorageHandle::open(dst_dir.path().join("bistre.sqlite"))?;
    let unc_bundle = serde_json::json!({
        "version": BUNDLE_VERSION,
        "settings": {
            "prose_font_path": r"\\server\share\prose.ttf",
            "mono_font_path": "//server/share/mono.ttf",
            "ota_feed_url": "//server/share/manifest.json",
            "user_avatar_path": "//server/share/avatar.png",
        }
    });
    let imported = import_settings_json(&dst, &unc_bundle.to_string(), true)?;
    assert_eq!(imported.prose_font_path, "");
    assert_eq!(imported.mono_font_path, "");
    assert_eq!(imported.ota_feed_url, "");
    assert_eq!(imported.user_avatar_path, "");

    // Safe local avatar path is preserved through import and export.
    let safe_bundle = serde_json::json!({
        "version": BUNDLE_VERSION,
        "settings": {
            "user_avatar_path": "/home/user/avatar.png"
        }
    });
    let safe_imported = import_settings_json(&dst, &safe_bundle.to_string(), true)?;
    assert_eq!(safe_imported.user_avatar_path, "/home/user/avatar.png");
    Ok(())
}

#[test]
fn v2_export_omits_app_skills_and_import_accepts_null_optional_values()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;

    let exported = export_settings_json(&storage)?;
    let parsed: Value = serde_json::from_str(&exported)?;
    assert!(parsed.get("app_skills").is_none());

    let null_fields_bundle = serde_json::json!({
        "version": BUNDLE_VERSION,
        "ui_prefs": null,
        "default_models": null,
        "favorite_models": null,
        "history_message_limit": null,
        "media_options": null,
        "prompt_presets": null,
        "agent": {
            "web_search": null,
            "tool_permissions": null,
            "mcp_servers": []
        },
        "app_skills": [{"slug": "legacy-skill", "skill_md": "ignored"}]
    });
    let decoded: SettingsBundleV2 = serde_json::from_str(&null_fields_bundle.to_string())?;
    assert_eq!(decoded.version, BUNDLE_VERSION);
    assert_eq!(decoded.ui_prefs, None);
    assert_eq!(decoded.default_models, None);
    assert_eq!(decoded.favorite_models, None);
    assert_eq!(decoded.history_message_limit, None);
    assert_eq!(decoded.media_options, None);
    assert_eq!(decoded.prompt_presets, None);
    assert_eq!(decoded.agent.web_search, None);
    assert_eq!(decoded.agent.tool_permissions, None);
    assert!(import_settings_json(&storage, &null_fields_bundle.to_string(), false).is_ok());
    Ok(())
}

//! Deterministic monotonicity `proptest` suites for `settings_import_guard`:
//! trust-preset, wallet-cap, privacy-stateless, OTA-feed invariance, high-risk bundle confirmation,
//! and MCP credential export scrubbing.

use std::collections::BTreeMap;

use bistre_protocol::{AppSettings, MoneyMicros, TrustPreset};
use bistre_storage::StorageHandle;
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};
use serde_json::{Map, Value, json};
use tempfile::tempdir;

use super::{
    bundle_requires_confirmation, loosens_app_safety, scrub_exported_mcp_server, trust_looseness,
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

fn settings_with(
    preset: TrustPreset,
    cap: Option<i64>,
    stateless: bool,
    ota_url: String,
) -> AppSettings {
    AppSettings {
        trust_preset: preset,
        wallet_daily_ceiling_micros: cap.map(MoneyMicros),
        provider_stateless_default: stateless,
        ota_feed_url: ota_url,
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
    ) {
        let inc_ota = if ota_changed {
            format!("{cur_ota}/alt")
        } else {
            format!("  {cur_ota}  ")
        };
        let cur = settings_with(cur_preset, cur_cap, cur_priv, cur_ota.clone());
        let same = settings_with(cur_preset, cur_cap, cur_priv, format!(" {cur_ota} "));
        prop_assert!(!loosens_app_safety(&cur, &same));

        let inc = settings_with(inc_preset, inc_cap, inc_priv, inc_ota);
        let expected_trust = trust_looseness(inc_preset) > trust_looseness(cur_preset);
        let expected_cap = match (cur_cap, inc_cap) {
            (Some(_), None) => true,
            (Some(c), Some(n)) => n > c,
            (None, _) => false,
        };
        let expected_priv = cur_priv && !inc_priv;
        let expected = expected_trust || expected_cap || expected_priv || ota_changed;
        prop_assert_eq!(loosens_app_safety(&cur, &inc), expected);
    }

    #[test]
    fn high_risk_ui_prefs_keys_and_computer_use_always_require_confirmation(
        key_kind in 0_u8..=7,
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

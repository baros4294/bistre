//! Unit tests for `StorageHandle::import_settings_bundle_atomic` and shared repository helpers.

use bistre_protocol::{
    AppSettings, AssistantRecord, CronJobRecord, DiagnosticKey, MemoryEntryRecord, MoneyMicros,
    ProjectRecord, ThreadMode, UnattendedPolicy,
};
use tempfile::tempdir;

use crate::{DEFAULT_WORKSPACE_ID, SettingsBundleTxInput, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn empty_bundle(settings: AppSettings) -> SettingsBundleTxInput {
    SettingsBundleTxInput {
        settings,
        kv_sets: Vec::new(),
        kv_deletes: Vec::new(),
        assistants: Vec::new(),
        projects: Vec::new(),
        memories: Vec::new(),
        cron_jobs: Vec::new(),
    }
}

fn sample_assistant(id: &str, name: &str, badge: &str, icon: &str) -> AssistantRecord {
    AssistantRecord {
        id: id.to_owned(),
        name: name.to_owned(),
        role_subtitle: "  Helper  ".to_owned(),
        system_prompt: "  Be concise  ".to_owned(),
        default_mode: ThreadMode::Act,
        badge_code: badge.to_owned(),
        icon_slug: icon.to_owned(),
        default_provider_id: "  provider-a  ".to_owned(),
        default_model_id: "  test-chat-model  ".to_owned(),
        temperature_milli: Some(700),
        max_output_tokens: Some(2048),
        top_p_milli: Some(900),
        is_builtin: false,
        created_at_ms: 1_700_000_000_000,
    }
}

fn sample_cron_job(id: &str, name: &str) -> CronJobRecord {
    CronJobRecord {
        id: id.to_owned(),
        name: name.to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: "default_assistant".to_owned(),
        schedule_expr: "0 * * * *".to_owned(),
        prompt: "Check status".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: 1_700_000_100_000,
        last_run_id: None,
        last_status: "idle".to_owned(),
    }
}

#[test]
fn import_settings_bundle_clamps_settings_and_applies_kv_mutations() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("bistre.sqlite"))?;
    storage.set_kv_meta("remove.me".to_owned(), "old".to_owned())?;
    storage.set_kv_meta("keep.me".to_owned(), "before".to_owned())?;

    let raw = AppSettings {
        font_size_px: 99,
        line_height_bps: 1000,
        reading_width_px: 4000,
        wallet_daily_ceiling_micros: Some(MoneyMicros::from_micros(-50)),
        ..AppSettings::default()
    };

    let mut bundle = empty_bundle(raw.clone());
    bundle.kv_deletes.push("remove.me".to_owned());
    bundle
        .kv_sets
        .push(("keep.me".to_owned(), "after".to_owned()));
    bundle
        .kv_sets
        .push(("added.key".to_owned(), "value".to_owned()));

    let imported = storage.import_settings_bundle_atomic(bundle)?;
    let via_save = storage.save_settings(raw)?;

    assert_eq!(imported.font_size_px, 28);
    assert_eq!(imported.line_height_bps, 13_000);
    assert_eq!(imported.reading_width_px, 1120);
    assert_eq!(
        imported.wallet_daily_ceiling_micros,
        Some(MoneyMicros::ZERO)
    );
    assert_eq!(imported, via_save);
    assert_eq!(storage.get_kv_meta("remove.me")?, None);
    assert_eq!(storage.get_kv_meta("keep.me")?, Some("after".to_owned()));
    assert_eq!(storage.get_kv_meta("added.key")?, Some("value".to_owned()));
    Ok(())
}

#[test]
fn import_settings_bundle_normalizes_assistant_badges_and_icons_like_upsert() -> TestResult {
    let dir = tempdir()?;
    let storage_import = StorageHandle::open_test_ephemeral(dir.path().join("import.sqlite"))?;
    let storage_direct = StorageHandle::open_test_ephemeral(dir.path().join("direct.sqlite"))?;

    let mut fallback_asst =
        sample_assistant("asst-fallback", "Nova", "   ", "  emoji: \u{1F98A}  ");
    fallback_asst.created_at_ms = 0;
    let inputs = vec![
        sample_assistant("  asst-slug  ", "  Quill  ", "  abcd  ", "  Sparkles  "),
        fallback_asst,
    ];

    let mut bundle = empty_bundle(AppSettings::default());
    bundle.assistants.clone_from(&inputs);
    storage_import.import_settings_bundle_atomic(bundle)?;

    let mut direct_results = Vec::new();
    for item in inputs {
        direct_results.push(storage_direct.write(move |conn| {
            crate::catalog_repo::upsert_assistant_on(conn, &item, crate::now_unix_ms())
        })?);
    }

    let imported_list = storage_import.list_assistants()?;
    for expected in direct_results {
        let actual = imported_list
            .iter()
            .find(|a| a.id == expected.id)
            .ok_or("imported assistant missing")?;
        assert_eq!(actual.name, expected.name);
        assert_eq!(actual.badge_code, expected.badge_code);
        assert_eq!(actual.icon_slug, expected.icon_slug);
        assert_eq!(actual.role_subtitle, expected.role_subtitle);
        assert_eq!(actual.default_provider_id, expected.default_provider_id);
    }

    let first = imported_list
        .iter()
        .find(|a| a.id == "asst-slug")
        .ok_or("asst-slug missing")?;
    let second = imported_list
        .iter()
        .find(|a| a.id == "asst-fallback")
        .ok_or("asst-fallback missing")?;
    assert_eq!(first.badge_code, "ABC");
    assert_eq!(first.icon_slug, "sparkles");
    assert_eq!(first.created_at_ms, 1_700_000_000_000);
    assert_eq!(second.badge_code, "NO");
    assert_eq!(second.icon_slug, "emoji:\u{1F98A}");
    assert!(second.created_at_ms > 0);
    Ok(())
}

#[test]
fn import_settings_bundle_projects_clear_root_path_and_skip_invalid_rows() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("bistre.sqlite"))?;
    let local_folder = dir
        .path()
        .join("workspace_a")
        .to_string_lossy()
        .into_owned();

    let saved = storage.save_project(ProjectRecord {
        id: "proj-existing".to_owned(),
        name: "Local Project".to_owned(),
        folder_path: local_folder.clone(),
        instructions: "local".to_owned(),
        created_at_ms: 1_700_000_000_000,
    })?;
    assert_eq!(saved.folder_path, local_folder);

    let mut bundle = empty_bundle(AppSettings::default());
    bundle.projects = vec![
        ProjectRecord {
            id: "  proj-existing  ".to_owned(),
            name: "  Updated Project  ".to_owned(),
            folder_path: "/foreign/machine/path".to_owned(),
            instructions: "updated".to_owned(),
            created_at_ms: 0,
        },
        ProjectRecord {
            id: "  proj-new  ".to_owned(),
            name: "  New Project  ".to_owned(),
            folder_path: "/another/foreign/path".to_owned(),
            instructions: "fresh".to_owned(),
            created_at_ms: 0,
        },
        ProjectRecord {
            id: "proj-skipped".to_owned(),
            name: "   ".to_owned(),
            folder_path: "/ignored".to_owned(),
            instructions: String::new(),
            created_at_ms: 100,
        },
        ProjectRecord {
            id: DEFAULT_WORKSPACE_ID.to_owned(),
            name: "Should Skip Default".to_owned(),
            folder_path: "/ignored".to_owned(),
            instructions: String::new(),
            created_at_ms: 100,
        },
    ];

    storage.import_settings_bundle_atomic(bundle)?;

    let projects = storage.list_projects()?;
    assert_eq!(projects.len(), 2);

    let existing = storage
        .get_project("proj-existing")?
        .ok_or("proj-existing missing")?;
    assert_eq!(existing.name, "Updated Project");
    assert_eq!(existing.folder_path, "");
    assert_eq!(existing.instructions, "updated");

    let created = storage.get_project("proj-new")?.ok_or("proj-new missing")?;
    assert_eq!(created.name, "New Project");
    assert_eq!(created.folder_path, "");
    assert!(created.created_at_ms > 0);
    Ok(())
}

#[test]
fn import_settings_bundle_memories_preserve_source_thread_on_conflict() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("bistre.sqlite"))?;
    let thread = storage.create_thread(None, "Origin Thread", ThreadMode::Act, None, None)?;

    storage.upsert_memory_entry(
        Some("mem-existing".to_owned()),
        "global".to_owned(),
        String::new(),
        "theme".to_owned(),
        "before".to_owned(),
        Some(thread.id.clone()),
        false,
    )?;

    let mut bundle = empty_bundle(AppSettings::default());
    bundle.memories = vec![
        MemoryEntryRecord {
            id: "  mem-existing  ".to_owned(),
            scope: "  global  ".to_owned(),
            scope_id: "   ".to_owned(),
            key: "  theme  ".to_owned(),
            content: "imported".to_owned(),
            source_thread_id: Some("foreign-thread".to_owned()),
            pinned: true,
            updated_at_ms: 1,
        },
        MemoryEntryRecord {
            id: "  mem-new  ".to_owned(),
            scope: "  global  ".to_owned(),
            scope_id: "  ws-1  ".to_owned(),
            key: "  lang  ".to_owned(),
            content: "rust".to_owned(),
            source_thread_id: Some("foreign-thread-2".to_owned()),
            pinned: false,
            updated_at_ms: 1,
        },
        MemoryEntryRecord {
            id: "mem-skip".to_owned(),
            scope: "global".to_owned(),
            scope_id: String::new(),
            key: "   ".to_owned(),
            content: "ignored".to_owned(),
            source_thread_id: None,
            pinned: false,
            updated_at_ms: 1,
        },
    ];

    storage.import_settings_bundle_atomic(bundle)?;

    let entries = storage.list_memory_entries(None)?;
    assert_eq!(entries.len(), 2);

    let existing = entries
        .iter()
        .find(|m| m.id == "mem-existing")
        .ok_or("mem-existing missing")?;
    assert_eq!(existing.content, "imported");
    assert_eq!(
        existing.source_thread_id.as_deref(),
        Some(thread.id.as_str())
    );
    assert!(existing.pinned);

    let inserted = entries
        .iter()
        .find(|m| m.id == "mem-new")
        .ok_or("mem-new missing")?;
    assert_eq!(inserted.scope, "global");
    assert_eq!(inserted.scope_id, "ws-1");
    assert_eq!(inserted.key, "lang");
    assert_eq!(inserted.source_thread_id, None);

    let updated = storage.upsert_memory_entry(
        Some("mem-existing".to_owned()),
        "global".to_owned(),
        String::new(),
        "theme".to_owned(),
        "direct-overwrite".to_owned(),
        None,
        false,
    )?;
    assert_eq!(updated.source_thread_id, None);
    Ok(())
}

#[test]
fn import_settings_bundle_cron_jobs_trim_and_skip_empty_names() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("bistre.sqlite"))?;

    let mut bundle = empty_bundle(AppSettings::default());
    let mut auto_id_job = sample_cron_job("   ", "  Auto Id Job  ");
    auto_id_job.use_worktree = true;
    auto_id_job.enabled = false;
    bundle.cron_jobs = vec![
        sample_cron_job("  job-1  ", "  Hourly Check  "),
        auto_id_job,
        sample_cron_job("job-skip", "   "),
    ];

    storage.import_settings_bundle_atomic(bundle)?;

    let jobs = storage.list_cron_jobs()?;
    assert_eq!(jobs.len(), 2);
    let named = jobs
        .iter()
        .find(|j| j.id == "job-1")
        .ok_or("job-1 missing")?;
    assert_eq!(named.name, "Hourly Check");
    assert!(!named.use_worktree);
    assert!(named.enabled);
    let generated = jobs
        .iter()
        .find(|j| j.name == "Auto Id Job")
        .ok_or("Auto Id Job missing")?;
    assert_ne!(generated.id, "");
    assert!(generated.use_worktree);
    assert!(!generated.enabled);
    Ok(())
}

#[test]
fn import_settings_bundle_rolls_back_entire_transaction_on_invalid_assistant_icon() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("bistre.sqlite"))?;

    let baseline = AppSettings {
        font_size_px: 16,
        ..AppSettings::default()
    };
    storage.save_settings(baseline.clone())?;
    storage.set_kv_meta("sentinel.key".to_owned(), "original".to_owned())?;

    let mut next_settings = baseline;
    next_settings.font_size_px = 22;

    let mut bundle = empty_bundle(next_settings);
    bundle
        .kv_sets
        .push(("sentinel.key".to_owned(), "mutated".to_owned()));
    bundle.assistants = vec![
        sample_assistant("asst-ok", "Valid", "OK", "sparkles"),
        sample_assistant("asst-bad", "Broken", "NO", "emoji:   "),
    ];
    bundle.projects.push(ProjectRecord {
        id: "proj-rollback".to_owned(),
        name: "Should Roll Back".to_owned(),
        folder_path: String::new(),
        instructions: String::new(),
        created_at_ms: 100,
    });
    bundle.cron_jobs.push(sample_cron_job("job-rb", "Rollback"));

    let Err(err) = storage.import_settings_bundle_atomic(bundle) else {
        return Err("expected invalid_assistant_icon error".into());
    };

    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("invalid_assistant_icon"));
    assert_eq!(storage.load_settings()?.font_size_px, 16);
    assert_eq!(
        storage.get_kv_meta("sentinel.key")?,
        Some("original".to_owned())
    );
    assert!(
        storage
            .list_assistants()?
            .iter()
            .all(|a| a.id != "asst-ok" && a.id != "asst-bad")
    );
    assert_eq!(storage.list_projects()?.len(), 0);
    assert_eq!(storage.list_cron_jobs()?.len(), 0);
    Ok(())
}

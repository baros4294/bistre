//! Unit tests for `guard::gates::spec_sync` verifying Spec 00 and Spec 01
//! synchronization against live Rust AST facts.

use std::fs;
use std::path::{Path, PathBuf};

use crate::guard::fs_util::atomic_write_bytes;
use crate::guard::gates::spec_sync::check_spec_sync;

fn make_tmp_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/bistre_guard_spec_sync_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn rm_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup for test scratch dir.
    }
}

const FIXTURE_CORE_LIB: &str = concat!(
    "pub(crate) mod agent;\n",
    "pub mod mcp;\n",
    "pub(crate) mod sync;\n",
    "#[cfg(test)]\n",
    "mod tests;\n",
);

const FIXTURE_FFI_API: &str = concat!(
    "#[frb(sync)]\n",
    "pub fn alpha_json() -> String { String::new() }\n",
    "#[frb(sync)]\n",
    "pub fn beta_json() -> String { String::new() }\n",
    "#[frb]\n",
    "pub async fn async_call() {}\n",
);

const FIXTURE_STORAGE_LIB: &str = "const KV_APP_SETTINGS_KEY: &str = \"app_settings_v1\";\n";

const FIXTURE_DURABILITY: &str = concat!(
    "pub fn configure_sqlite_connection(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {\n",
    "    set_pragma(conn, \"busy_timeout\", 5000_i64)?;\n",
    "    set_pragma(conn, \"foreign_keys\", \"ON\")?;\n",
    "    match role {\n",
    "        ConnectionRole::ReadWrite => {\n",
    "            set_pragma(conn, \"journal_mode\", \"WAL\")?;\n",
    "            set_pragma(conn, \"recursive_triggers\", \"ON\")?;\n",
    "            set_pragma(conn, \"cache_size\", -8000_i64)?;\n",
    "        }\n",
    "        ConnectionRole::ReadOnly => {\n",
    "            set_pragma(conn, \"query_only\", \"ON\")?;\n",
    "            set_pragma(conn, \"cache_size\", -2000_i64)?;\n",
    "        }\n",
    "    }\n",
    "    Ok(())\n",
    "}\n",
);

const FIXTURE_SCHEMA: &str = concat!(
    "pub(crate) const SCHEMA_V9_PERF_INDEXES_SQL: &str = \"",
    "CREATE INDEX IF NOT EXISTS idx_nodes_thread_rowid ON nodes (thread_id, rowid); ",
    "CREATE INDEX IF NOT EXISTS idx_wallet_ledger_job ON wallet_ledger (job_id) WHERE job_id IS NOT NULL;",
    "\";\n",
);

const FIXTURE_SPEC00: &str = concat!(
    "# Spec 00\n",
    "- `bistre-core`: organized into 3 domain modules (`agent/`, `mcp/`, `sync/`), exports `pub mod mcp`.\n",
    "- `bistre-ffi`: 2 sync metadata helpers (`alpha_json`, `beta_json`).\n",
);

const FIXTURE_SPEC01: &str = concat!(
    "# Spec 01\n",
    "- Required PRAGMAs:\n",
    "  - `PRAGMA busy_timeout = 5000;`\n",
    "  - `PRAGMA foreign_keys = ON;`\n",
    "  - `PRAGMA journal_mode = WAL;`\n",
    "  - `PRAGMA recursive_triggers = ON;`\n",
    "  - `PRAGMA cache_size = -8000;`\n",
    "- `kv_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)`: (`app_settings_v1`).\n",
    "## 6. Schema v9 Performance Indexes (`SCHEMA_V9_PERF_INDEXES_SQL`)\n",
    "- `idx_nodes_thread_rowid ON nodes (thread_id, rowid)`\n",
    "- `idx_wallet_ledger_job ON wallet_ledger (job_id) WHERE job_id IS NOT NULL`\n",
);

fn write_synced_fixture(root: &Path) -> Result<(), String> {
    atomic_write_bytes(
        &root.join("crates/bistre-core/src/lib.rs"),
        FIXTURE_CORE_LIB.as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-ffi/src/api/mod.rs"),
        FIXTURE_FFI_API.as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-storage/src/lib.rs"),
        FIXTURE_STORAGE_LIB.as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-storage/src/durability.rs"),
        FIXTURE_DURABILITY.as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("crates/bistre-storage/src/schema.rs"),
        FIXTURE_SCHEMA.as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("docs/specs/00-architecture.md"),
        FIXTURE_SPEC00.as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("docs/specs/01-canonical-history-and-storage.md"),
        FIXTURE_SPEC01.as_bytes(),
    )?;
    Ok(())
}

#[test]
fn spec_sync_passes_when_specs_match_live_code_facts() -> Result<(), String> {
    let tmp = make_tmp_dir("ok")?;
    write_synced_fixture(&tmp)?;

    let mut findings = Vec::new();
    check_spec_sync(&tmp, &mut findings);
    assert_eq!(
        findings.len(),
        0,
        "expected zero findings, got: {findings:?}"
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn spec_sync_detects_core_module_count_visibility_and_ffi_helper_drift() -> Result<(), String> {
    let tmp = make_tmp_dir("spec00_drift")?;
    write_synced_fixture(&tmp)?;

    let drifted_spec00 = concat!(
        "# Spec 00\n",
        "- `bistre-core`: organized into 2 domain modules (`agent/`, `mcp/`).\n",
        "- `bistre-ffi`: 1 sync metadata helpers (`alpha_json`).\n",
    );
    atomic_write_bytes(
        &tmp.join("docs/specs/00-architecture.md"),
        drifted_spec00.as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_sync(&tmp, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("domain modules"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("`sync/`"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("pub mod mcp"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("FFI sync helper"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("`beta_json`"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn spec_sync_detects_kv_key_writer_pragma_and_v9_index_drift() -> Result<(), String> {
    let tmp = make_tmp_dir("spec01_drift")?;
    write_synced_fixture(&tmp)?;

    let drifted_spec01 = concat!(
        "# Spec 01\n",
        "- Required PRAGMAs:\n",
        "  - `PRAGMA busy_timeout = 5000;`\n",
        "  - `PRAGMA foreign_keys = ON;`\n",
        "  - `PRAGMA journal_mode = WAL;`\n",
        "- `kv_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)`: (`app.settings.v1`).\n",
        "## 6. Schema v9 Performance Indexes (`SCHEMA_V9_PERF_INDEXES_SQL`)\n",
        "- `idx_nodes_thread_rowid ON nodes (thread_id, id)`\n",
        "- `idx_wallet_ledger_job ON wallet_ledger (job_id)`\n",
    );
    atomic_write_bytes(
        &tmp.join("docs/specs/01-canonical-history-and-storage.md"),
        drifted_spec01.as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_sync(&tmp, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("KV_APP_SETTINGS_KEY"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("PRAGMA recursive_triggers = ON"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "spec-sync" && f.message.contains("PRAGMA cache_size = -8000"))
    );
    assert!(findings.iter().any(|f| {
        f.rule == "spec-sync"
            && f.message
                .contains("idx_nodes_thread_rowid ON nodes (thread_id, rowid)")
    }));
    assert!(findings.iter().any(|f| {
        f.rule == "spec-sync"
            && f.message.contains(
                "idx_wallet_ledger_job ON wallet_ledger (job_id) WHERE job_id IS NOT NULL",
            )
    }));

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn spec_sync_rejects_removed_symbols_in_spec_00_and_spec_01() -> Result<(), String> {
    let tmp = make_tmp_dir("removed_syms")?;
    write_synced_fixture(&tmp)?;

    let bad_spec00 = concat!(
        "# Spec 00\n",
        "- `bistre-core`: organized into 3 domain modules (`agent/`, `mcp/`, `sync/`), exports `pub mod mcp`.\n",
        "- `bistre-ffi`: 2 sync metadata helpers (`alpha_json`, `beta_json`).\n",
        "- Uses `ResilientDesktopEngine`.\n",
    );
    let bad_spec01 = concat!(
        "# Spec 01\n",
        "- Required PRAGMAs:\n",
        "  - `PRAGMA busy_timeout = 5000;`\n",
        "  - `PRAGMA foreign_keys = ON;`\n",
        "  - `PRAGMA journal_mode = WAL;`\n",
        "  - `PRAGMA recursive_triggers = ON;`\n",
        "  - `PRAGMA cache_size = -8000;`\n",
        "- `kv_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)`: (`app_settings_v1`).\n",
        "## 5. Expand (`SCHEMA_V8_EXPAND_SQL`)\n",
        "## 6. Schema v9 Performance Indexes (`SCHEMA_V9_PERF_INDEXES_SQL`)\n",
        "- `idx_nodes_thread_rowid ON nodes (thread_id, rowid)`\n",
        "- `idx_wallet_ledger_job ON wallet_ledger (job_id) WHERE job_id IS NOT NULL`\n",
        "## 9. Repair (`apply_v13_wallet_purpose_repair`) via `run_tx_migration`\n",
    );
    atomic_write_bytes(
        &tmp.join("docs/specs/00-architecture.md"),
        bad_spec00.as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("docs/specs/01-canonical-history-and-storage.md"),
        bad_spec01.as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_sync(&tmp, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.file == "docs/specs/00-architecture.md"
                && f.message.contains("ResilientDesktopEngine"))
    );
    assert!(findings.iter().any(
        |f| f.file == "docs/specs/01-canonical-history-and-storage.md"
            && f.message.contains("run_tx_migration")
    ));
    assert!(findings.iter().any(
        |f| f.file == "docs/specs/01-canonical-history-and-storage.md"
            && f.message.contains("SCHEMA_V8_EXPAND_SQL")
    ));
    assert!(findings.iter().any(
        |f| f.file == "docs/specs/01-canonical-history-and-storage.md"
            && f.message.contains("apply_v13_wallet_purpose_repair")
    ));

    rm_dir(&tmp);
    Ok(())
}

//! Repository config sync checks (workspace app versions and permanent v1 internal format locks).

use crate::Finding;
use crate::version_surfaces::verify_all_version_surfaces;
use crate::workspace::WorkspaceIndex;

/// Internal Bistre wire, schema, storage, archive, cache, and manifest version constants
/// permanently locked at v1 (`SOUL.md`: sole user, fresh install, zero version creep).
const LOCKED_V1_CONSTANTS: &[(&str, &str, &str)] = &[
    (
        "crates/bistre-storage/src/lib.rs",
        "CURRENT_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-storage/src/durability/sentinel.rs",
        "CLEAN_SENTINEL_MAGIC",
        "= b\"BCN1\";",
    ),
    (
        "crates/bistre-protocol/src/events/rpc.rs",
        "IPC_PROTOCOL_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/binary_ipc/snapshots.rs",
        "SNAPSHOT_BIN_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/render_row/binary.rs",
        "BIN_WIRE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/branch_compare.rs",
        "BRANCH_COMPARE_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/branch_compare_bin.rs",
        "BIN_WIRE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/action_stream.rs",
        "ACTION_STREAM_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/action_stream_bin.rs",
        "BIN_WIRE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/display_frame/mod.rs",
        "DISPLAY_FRAME_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/display_frame/binary.rs",
        "BIN_WIRE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/render_row/mod.rs",
        "RENDER_PROJECTION_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/replay/mod.rs",
        "REPLAY_BUNDLE_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/settings_ui/schema.rs",
        "SETTINGS_PROJECTION_SCHEMA_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-protocol/src/settings_ui/binary.rs",
        "BIN_WIRE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-ffi/src/api/event_bin.rs",
        "HOT_EVENT_WIRE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-catalog/src/registry/mod.rs",
        "PRICE_CACHE_FORMAT",
        "= 1;",
    ),
    (
        "crates/bistre-ota/src/ota_manifest.rs",
        "MANIFEST_FORMAT",
        "= 1;",
    ),
    (
        "crates/bistre-crypto/src/snapshot_cipher.rs",
        "SNAPSHOT_ENVELOPE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-core/src/catalog/settings_bundle.rs",
        "BUNDLE_VERSION",
        "= 1;",
    ),
    (
        "crates/bistre-core/src/platform/chat_archive.rs",
        "CHAT_ARCHIVE_VERSION",
        "= 1;",
    ),
    (
        "apps/bistre_app/lib/bridge/snapshot_bin.dart",
        "kSnapshotBinVersion",
        "= 1;",
    ),
    (
        "apps/bistre_app/lib/bridge/engine_render_projection.dart",
        "_kRenderBinVersion",
        "= 1;",
    ),
    (
        "apps/bistre_app/lib/bridge/branch_compare_wire.dart",
        "_kBranchCompareBinVersion",
        "= 1;",
    ),
    (
        "apps/bistre_app/lib/bridge/action_stream.dart",
        "_kActionStreamBinVersion",
        "= 1;",
    ),
    (
        "apps/bistre_app/lib/bridge/display_frame_decoder.dart",
        "_kBinWireVersion",
        "= 1;",
    ),
    (
        "apps/bistre_app/lib/bridge/engine_settings_projection.dart",
        "_kSettingsBinVersion",
        "= 1;",
    ),
];

/// Verifies `Cargo.toml` `[workspace.package] version` matches all versioned surfaces
/// and that every internal Bistre format/wire/schema version stays permanently locked at v1.
pub fn check_version_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    verify_all_version_surfaces(idx, findings);
    check_internal_version_locks(idx, findings);
}

/// Verifies every registered internal format constant in `idx` remains locked at v1.
pub fn check_internal_version_locks(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let full_workspace = idx.get("crates/bistre-protocol/src/lib.rs").is_some();
    for &(rel, ident, expected_rhs) in LOCKED_V1_CONSTANTS {
        let Some(src) = idx.get(rel) else {
            if full_workspace {
                findings.push(Finding::error(
                    rel,
                    1,
                    "internal-version-lock",
                    format!(
                        "Missing v1-locked format file: `{rel}` (expected `{ident} ... {expected_rhs}`)."
                    ),
                    "Update `LOCKED_V1_CONSTANTS` in `tools/bistre-tool/src/text_checks/config_checks.rs` if the file moved (see `docs/ARCHITECTURE.md`).",
                ));
            }
            continue;
        };
        let mut found_line = None;
        for (i, line) in src.lines().enumerate() {
            let trimmed = line.trim();
            if trimmed.starts_with("//") {
                continue;
            }
            if trimmed.contains("const ") && trimmed.contains(ident) {
                found_line = Some((i + 1, trimmed));
                break;
            }
        }
        match found_line {
            Some((_line_no, line)) if line.ends_with(expected_rhs) => {}
            Some((line_no, line)) => {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "internal-version-lock",
                    format!(
                        "Internal version creep blocked: `{ident}` must stay permanently locked at v1 (`{expected_rhs}`), found `{line}`."
                    ),
                    "Keep internal Bistre formats locked at v1 without backward-compatibility shims (see `SOUL.md` and `docs/ARCHITECTURE.md`).",
                ));
            }
            None => {
                findings.push(Finding::error(
                    rel,
                    1,
                    "internal-version-lock",
                    format!("Missing v1-locked constant `{ident}` in `{rel}`."),
                    "Keep `{ident}` locked at v1 or update `LOCKED_V1_CONSTANTS` if the format was deleted.",
                ));
            }
        }
    }
}

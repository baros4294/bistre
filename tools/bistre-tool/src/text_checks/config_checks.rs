//! Repository config sync checks (workspace versions).

use crate::Finding;
use crate::version_surfaces::verify_all_version_surfaces;
use crate::workspace::WorkspaceIndex;

/// Verifies `Cargo.toml` `[workspace.package] version` matches all versioned surfaces
/// (`pubspec.yaml`, `bistre.iss`, Linux `AppStream` `metainfo.xml`, and `README.md`).
pub fn check_version_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    verify_all_version_surfaces(idx, findings);
}

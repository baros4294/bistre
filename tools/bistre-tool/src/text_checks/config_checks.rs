//! Repository config sync checks (workspace versions and Rust toolchain pin parity).

use crate::Finding;
use crate::version_surfaces::verify_all_version_surfaces;
use crate::workspace::WorkspaceIndex;

/// Verifies `Cargo.toml` `[workspace.package] version` matches all versioned surfaces
/// (`pubspec.yaml`, `bistre.iss`, Linux `AppStream` `metainfo.xml`, and `README.md`).
pub fn check_version_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    verify_all_version_surfaces(idx, findings);
}

/// Verifies `crates/bistre-ffi/rust-toolchain.toml` matches root `rust-toolchain.toml`.
pub fn check_rust_toolchain_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    const ROOT_REL: &str = "rust-toolchain.toml";
    const FFI_REL: &str = "crates/bistre-ffi/rust-toolchain.toml";

    let Some(root_toml) = idx.get(ROOT_REL) else {
        findings.push(Finding::error(
            ROOT_REL,
            1,
            "rust-toolchain-sync",
            "Missing Rust toolchain pin: root `rust-toolchain.toml` is absent.",
            "Restore root `rust-toolchain.toml` with the pinned Rust channel (see `docs/CI_RELEASE.md`).",
        ));
        return;
    };
    let Some(ffi_toml) = idx.get(FFI_REL) else {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "Missing FFI toolchain pin: `crates/bistre-ffi/rust-toolchain.toml` is absent.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` (see `docs/CI_RELEASE.md`).",
        ));
        return;
    };
    if root_toml.replace("\r\n", "\n") != ffi_toml.replace("\r\n", "\n") {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "Rust toolchain drift: `crates/bistre-ffi/rust-toolchain.toml` drifted from root `rust-toolchain.toml`.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` so `native_toolchain_rust` uses the same pinned channel (see `docs/CI_RELEASE.md`).",
        ));
    }
}

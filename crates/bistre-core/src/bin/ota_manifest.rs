//! Release tool for the OTA manifest v2 (Spec 10): written with the same types the app reads.
//!
//! - `build <dist> <tag> <repo> [notes_file]`: writes `<dist>/manifest.json`.
//! - `render-notes --dist-dir <dir> --tag <tag> --repo <repo> [--raw-notes <file>] [--changelog <file>] [--output <file>]`
//! - `verify-pre-sign [--manifest <file>] [--dist-dir <dir>] [--tag <tag>] [--repo <repo>]`
//! - `verify-post-sign [--manifest <file>] [--signature <file>] [--minisign-bin <path>]`

use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = Vec::new();
    for raw in std::env::args_os().skip(1) {
        let Ok(s) = raw.into_string() else {
            return ExitCode::FAILURE;
        };
        args.push(s);
    }
    bistre_core::run_ota_manifest_cli(&args)
}

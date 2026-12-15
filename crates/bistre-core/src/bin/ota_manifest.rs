//! Release tool for the OTA manifest v2 (Spec 10): written and checked with the same
//! types the app reads.
//!
//! - `build <dist> <tag> <repo> [notes_file]`: writes `<dist>/manifest.json`.
//! - `verify <dist> <pubkey_b64>`: verifies `<dist>/manifest.json(.minisig)`, parses it with
//!   the app's parser, and checks every listed file's digest and size. Fails closed.

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    bistre_core::run_ota_manifest_cli(&args)
}

//! Deterministic OTA manifest v2 release CLI (`bistre-ota`).

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();
    bistre_ota::run_ota_manifest_cli(&args)
}

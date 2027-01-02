//! Build script for `bistre-daemon`: strips `.eh_frame` and `.eh_frame_hdr` on Linux
//! `panic = "abort"` builds (`[profile.release-daemon]`) without affecting `bistre-ffi`
//! (`panic = "unwind"`).

#[path = "../bistre-ffi/build_linker.rs"]
mod build_linker;

use std::io::Write as _;
use std::path::PathBuf;

fn optional_env(key: &str) -> Option<String> {
    match std::env::var(key) {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=../bistre-ffi/build_linker.rs");
    println!("cargo:rerun-if-env-changed=CARGO_ENCODED_RUSTFLAGS");
    println!("cargo:rerun-if-env-changed=RUSTFLAGS");
    let target_linker_var = optional_env("TARGET").map(|t| build_linker::target_linker_env_var(&t));
    if let Some(ref key) = target_linker_var {
        println!("cargo:rerun-if-env-changed={key}");
    }
    let encoded_rustflags = optional_env("CARGO_ENCODED_RUSTFLAGS");
    let rustflags = optional_env("RUSTFLAGS");
    let target_linker = target_linker_var.as_deref().and_then(optional_env);
    let linker_kind = build_linker::detect_linker_kind(
        encoded_rustflags.as_deref(),
        rustflags.as_deref(),
        target_linker.as_deref(),
        false,
    );

    let is_linux = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux");
    let is_msvc = std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc");
    let is_size_profile = std::env::var("OPT_LEVEL").as_deref() == Ok("z");
    let is_release = std::env::var("PROFILE").as_deref() == Ok("release");
    if is_msvc {
        // Delay-load heavy Win32 DLLs not needed before IPC bind; restrict DLL search path.
        println!("cargo:rustc-link-lib=delayimp");
        println!("cargo:rustc-link-arg-bin=bistre-daemon=/DEPENDENTLOADFLAG:0x0A00");
        for dll in [
            "winhttp.dll",
            "ws2_32.dll",
            "user32.dll",
            "powrprof.dll",
            "crypt32.dll",
        ] {
            println!("cargo:rustc-link-arg-bin=bistre-daemon=/DELAYLOAD:{dll}");
        }
    }
    if is_linux && (is_size_profile || is_release) {
        println!("cargo:rustc-link-arg-bin=bistre-daemon=-Wl,--no-eh-frame-hdr");
        if is_size_profile {
            println!("cargo:rustc-link-arg-bin=bistre-daemon=-Wl,--icf=all");
            if let Some(script_body) = build_linker::discard_eh_frame_script(linker_kind)
                && let Ok(out_dir) = std::env::var("OUT_DIR")
            {
                let script = PathBuf::from(out_dir).join("discard-eh-frame.ld");
                if let Ok(mut file) = std::fs::File::create(&script)
                    && file.write_all(script_body.as_bytes()).is_ok()
                {
                    println!(
                        "cargo:rustc-link-arg-bin=bistre-daemon=-Wl,-T,{}",
                        script.display()
                    );
                }
            }
        }
    }
}

//! Build script for `bistre-ffi`: passes `-Wl,-Bsymbolic` for Linux/Android `cdylib`
//! (collapsing internal `.got` entries and relocations) and discards `.eh_frame` /
//! `.eh_frame_hdr` when built with `panic = "abort"` (Android release builds).

mod build_linker;

use std::io::Write as _;
use std::path::PathBuf;

const DISCARD_EH_FRAME_LD: &str =
    "SECTIONS { /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) } }\nINSERT AFTER .text;\n";

fn optional_env(key: &str) -> Option<String> {
    match std::env::var(key) {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=build_linker.rs");
    println!("cargo:rerun-if-env-changed=CARGO_ENCODED_RUSTFLAGS");
    println!("cargo:rerun-if-env-changed=RUSTFLAGS");
    println!("cargo:rerun-if-env-changed=CARGO_PROFILE_RELEASE_PANIC");
    println!("cargo:rerun-if-env-changed=CARGO_PROFILE_RELEASE_FFI_PANIC");
    let target_linker_var = optional_env("TARGET").map(|t| build_linker::target_linker_env_var(&t));
    if let Some(ref key) = target_linker_var {
        println!("cargo:rerun-if-env-changed={key}");
    }
    let encoded_rustflags = optional_env("CARGO_ENCODED_RUSTFLAGS");
    let rustflags = optional_env("RUSTFLAGS");
    let target_linker = target_linker_var.as_deref().and_then(optional_env);
    let uses_mold = build_linker::uses_mold_linker(
        encoded_rustflags.as_deref(),
        rustflags.as_deref(),
        target_linker.as_deref(),
    );

    let os = std::env::var("CARGO_CFG_TARGET_OS");
    let is_android = os.as_deref() == Ok("android");
    let is_elf = matches!(os.as_deref(), Ok("linux" | "android"));
    if !is_elf {
        return;
    }
    println!("cargo:rustc-cdylib-link-arg=-Wl,-Bsymbolic");
    let is_abort = is_android
        || std::env::var("CARGO_PROFILE_RELEASE_PANIC").as_deref() == Ok("abort")
        || std::env::var("CARGO_PROFILE_RELEASE_FFI_PANIC").as_deref() == Ok("abort");
    let is_size_or_release = std::env::var("OPT_LEVEL").as_deref() == Ok("z")
        || std::env::var("PROFILE").as_deref() == Ok("release");
    if is_abort
        && is_size_or_release
        && !uses_mold
        && let Ok(out_dir) = std::env::var("OUT_DIR")
    {
        let script = PathBuf::from(out_dir).join("discard-eh-frame.ld");
        if let Ok(mut file) = std::fs::File::create(&script)
            && file.write_all(DISCARD_EH_FRAME_LD.as_bytes()).is_ok()
        {
            println!("cargo:rustc-cdylib-link-arg=-Wl,-T,{}", script.display());
        }
    }
}

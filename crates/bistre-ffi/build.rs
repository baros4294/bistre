//! Build script for `bistre-ffi`: passes `-Wl,-Bsymbolic` for Linux/Android `cdylib`
//! (collapsing internal `.got` entries and relocations) and discards `.eh_frame` /
//! `.eh_frame_hdr` when built with `panic = "abort"` (Android release builds).

mod build_linker;

use std::io::Write as _;
use std::path::PathBuf;

const FFI_VERSION_SCRIPT: &str = "{\n  global:\n    bistre_*;\n    Java_*;\n  local:\n    *;\n};\n";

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
    println!("cargo:rerun-if-env-changed=CARGO_PROFILE_RELEASE_DAEMON_PANIC");
    let target_linker_var = optional_env("TARGET").map(|t| build_linker::target_linker_env_var(&t));
    if let Some(ref key) = target_linker_var {
        println!("cargo:rerun-if-env-changed={key}");
    }
    let encoded_rustflags = optional_env("CARGO_ENCODED_RUSTFLAGS");
    let rustflags = optional_env("RUSTFLAGS");
    let target_linker = target_linker_var.as_deref().and_then(optional_env);

    let os = std::env::var("CARGO_CFG_TARGET_OS");
    let is_android = os.as_deref() == Ok("android");
    let is_elf = matches!(os.as_deref(), Ok("linux" | "android"));
    if !is_elf {
        return;
    }
    let linker_kind = build_linker::detect_linker_kind(
        encoded_rustflags.as_deref(),
        rustflags.as_deref(),
        target_linker.as_deref(),
        is_android,
    );
    println!("cargo:rustc-cdylib-link-arg=-Wl,-Bsymbolic");
    let out_dir = optional_env("OUT_DIR");
    if let Some(ref dir) = out_dir {
        let ver_script = PathBuf::from(dir).join("bistre_ffi.ver");
        if let Ok(mut file) = std::fs::File::create(&ver_script)
            && file.write_all(FFI_VERSION_SCRIPT.as_bytes()).is_ok()
        {
            println!(
                "cargo:rustc-cdylib-link-arg=-Wl,--version-script={}",
                ver_script.display()
            );
        }
    }
    let profile = optional_env("PROFILE");
    let in_profile_dir = |name: &str| {
        out_dir.as_deref().is_some_and(|dir| {
            PathBuf::from(dir)
                .components()
                .any(|c| c.as_os_str() == name)
        })
    };
    let is_release_daemon_abort = (profile.as_deref() == Some("release-daemon")
        || in_profile_dir("release-daemon"))
        && std::env::var("CARGO_PROFILE_RELEASE_DAEMON_PANIC").as_deref() != Ok("unwind");
    let is_release_ffi_abort = (profile.as_deref() == Some("release-ffi")
        || in_profile_dir("release-ffi"))
        && std::env::var("CARGO_PROFILE_RELEASE_FFI_PANIC").as_deref() != Ok("unwind");
    let is_abort = is_android
        || is_release_daemon_abort
        || is_release_ffi_abort
        || std::env::var("CARGO_CFG_PANIC").as_deref() == Ok("abort")
        || std::env::var("CARGO_PROFILE_RELEASE_PANIC").as_deref() == Ok("abort")
        || std::env::var("CARGO_PROFILE_RELEASE_FFI_PANIC").as_deref() == Ok("abort");
    let is_size_or_release = std::env::var("OPT_LEVEL").as_deref() == Ok("z")
        || matches!(
            profile.as_deref(),
            Some("release" | "release-daemon" | "release-ffi")
        );
    if is_abort && is_size_or_release {
        println!("cargo:rustc-cdylib-link-arg=-Wl,--no-eh-frame-hdr");
        println!("cargo:rustc-cdylib-link-arg=-Wl,--icf=all");
        if let Some(script_body) = build_linker::discard_eh_frame_script(linker_kind)
            && let Some(ref dir) = out_dir
        {
            let script = PathBuf::from(dir).join("discard-eh-frame.ld");
            if let Ok(mut file) = std::fs::File::create(&script)
                && file.write_all(script_body.as_bytes()).is_ok()
            {
                println!("cargo:rustc-cdylib-link-arg=-Wl,-T,{}", script.display());
            }
        }
    }
}

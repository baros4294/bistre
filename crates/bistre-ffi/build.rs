//! Build script for `bistre-ffi`: passes `-Wl,-Bsymbolic` for Linux/Android `cdylib`
//! (collapsing internal `.got` entries and relocations) and discards `.eh_frame` /
//! `.eh_frame_hdr` when built with `panic = "abort"` (Android release builds).

use std::io::Write as _;
use std::path::PathBuf;

const DISCARD_EH_FRAME_LD: &str =
    "SECTIONS { /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) } }\nINSERT AFTER .text;\n";

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=CARGO_PROFILE_RELEASE_PANIC");
    println!("cargo:rerun-if-env-changed=CARGO_PROFILE_RELEASE_FFI_PANIC");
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

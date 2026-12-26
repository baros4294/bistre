//! Build script for `bistre-daemon`: strips `.eh_frame` and `.eh_frame_hdr` on Linux
//! `panic = "abort"` builds (`[profile.release-daemon]`) without affecting `bistre-ffi`
//! (`panic = "unwind"`).

use std::io::Write as _;
use std::path::PathBuf;

const DISCARD_EH_FRAME_LD: &str =
    "SECTIONS { /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) } }\nINSERT AFTER .text;\n";

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let is_linux = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux");
    let is_size_profile = std::env::var("OPT_LEVEL").as_deref() == Ok("z");
    let is_release = std::env::var("PROFILE").as_deref() == Ok("release");
    if is_linux && (is_size_profile || is_release) {
        println!("cargo:rustc-link-arg-bin=bistre-daemon=-Wl,--no-eh-frame-hdr");
        if is_size_profile && let Ok(out_dir) = std::env::var("OUT_DIR") {
            let script = PathBuf::from(out_dir).join("discard-eh-frame.ld");
            if let Ok(mut file) = std::fs::File::create(&script)
                && file.write_all(DISCARD_EH_FRAME_LD.as_bytes()).is_ok()
            {
                println!(
                    "cargo:rustc-link-arg-bin=bistre-daemon=-Wl,-T,{}",
                    script.display()
                );
            }
        }
    }
}

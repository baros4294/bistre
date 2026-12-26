//! Build script for `bistre-daemon`: strips `.eh_frame_hdr` on Linux release/size builds
//! where `[profile.release-daemon]` compiles with `panic = "abort"`, without affecting
//! `bistre-ffi` (`panic = "unwind"`).

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let is_linux = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux");
    let is_size_or_release = std::env::var("OPT_LEVEL").as_deref() == Ok("z")
        || std::env::var("PROFILE").as_deref() == Ok("release");
    if is_linux && is_size_or_release {
        println!("cargo:rustc-link-arg-bin=bistre-daemon=-Wl,--no-eh-frame-hdr");
    }
}

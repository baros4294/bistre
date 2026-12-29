//! FFI and daemon Cargo dependency graph isolation checks.

use std::path::Path;

use crate::io_util::run_cmd;

const FORBIDDEN_FFI_DEPS: &[&str] = &[
    "base64",
    "bistre-core",
    "bistre-storage",
    "rusqlite",
    "reqwest",
    "tiktoken",
    "rustls",
];

/// Verifies desktop `bistre-ffi` (default IPC-only features) does not pull in heavy core crates,
/// Android `bistre-ffi --no-default-features --features in-process-engine` excludes desktop-only
/// crates (`minisign-verify`, `regex-lite`, `tokio/{process,net,io-util}`), and `bistre-daemon`
/// excludes `regex-lite` from its production dependency graph.
pub fn check_ffi_isolation(repo_root: &Path) -> Result<(), String> {
    let out = run_cmd(
        "cargo",
        &["tree", "--locked", "-p", "bistre-ffi"],
        repo_root,
    )?;
    if !out.status.success() {
        return Err(format!(
            "cargo tree -p bistre-ffi failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    let tree = String::from_utf8_lossy(&out.stdout);
    let mut leaked = Vec::new();
    for dep in FORBIDDEN_FFI_DEPS {
        let needle = format!("{dep} v");
        if tree.contains(&needle) {
            leaked.push(*dep);
        }
    }
    if !leaked.is_empty() {
        return Err(format!(
            "desktop bistre-ffi (default features) leaked forbidden dependencies: {}",
            leaked.join(", ")
        ));
    }

    let android_out = run_cmd(
        "cargo",
        &[
            "tree",
            "--locked",
            "-p",
            "bistre-ffi",
            "--target",
            "aarch64-linux-android",
            "--no-default-features",
            "--features",
            "in-process-engine",
            "-e",
            "normal",
            "-f",
            "{p} [{f}]",
        ],
        repo_root,
    )?;
    if !android_out.status.success() {
        return Err(format!(
            "cargo tree -p bistre-ffi (in-process-engine) failed: {}",
            String::from_utf8_lossy(&android_out.stderr)
        ));
    }
    let android_tree = String::from_utf8_lossy(&android_out.stdout);
    let mut android_leaked = Vec::new();
    for dep in [
        "minisign-verify",
        "mio",
        "socket2",
        "cap-std",
        "cap-primitives",
        "rustix",
        "fs-set-times",
        "regex-lite",
    ] {
        let needle = format!("{dep} v");
        if android_tree.contains(&needle) {
            android_leaked.push(dep);
        }
    }
    for (feat, label) in [
        ("process", "tokio/process"),
        ("net", "tokio/net"),
        ("io-util", "tokio/io-util"),
    ] {
        let tokio_has_feat = android_tree.lines().any(|line| {
            if let Some((_, rest)) = line.split_once("tokio v")
                && let Some((_, feats)) = rest.split_once('[')
            {
                let feat_list = feats.split(']').next().unwrap_or(feats);
                return feat_list.split(',').any(|f| f.trim() == feat);
            }
            false
        });
        if tokio_has_feat {
            android_leaked.push(label);
        }
    }
    if !android_leaked.is_empty() {
        return Err(format!(
            "android bistre-ffi (in-process-engine) leaked desktop-only dependencies: {}",
            android_leaked.join(", ")
        ));
    }

    let daemon_out = run_cmd(
        "cargo",
        &["tree", "--locked", "-p", "bistre-daemon", "-e", "normal"],
        repo_root,
    )?;
    if !daemon_out.status.success() {
        return Err(format!(
            "cargo tree -p bistre-daemon failed: {}",
            String::from_utf8_lossy(&daemon_out.stderr)
        ));
    }
    if String::from_utf8_lossy(&daemon_out.stdout).contains("regex-lite v") {
        return Err(
            "bistre-daemon production dependency graph leaked forbidden dependency: regex-lite"
                .to_owned(),
        );
    }
    Ok(())
}

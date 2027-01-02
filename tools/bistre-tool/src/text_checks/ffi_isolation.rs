//! FFI, daemon, and workspace Cargo dependency-graph isolation checks.
//!
//! Runs all `cargo tree --locked` boundary checks concurrently via `std::thread::scope`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::io_util::run_cmd;

const CORE_BOUNDARY_PACKAGES: &[&str] = &[
    "bistre-protocol",
    "bistre-runtime",
    "bistre-crypto",
    "bistre-platform",
    "bistre-catalog",
    "bistre-ota",
    "bistre-ipc-client",
    "bistre-storage",
    "bistre-core",
];

const FORBIDDEN_CORE_SUBSTRS: &[&str] = &[
    "flutter_rust_bridge",
    "openssl-sys",
    "native-tls",
    "ksni",
    "tray-icon",
    "winit",
    "tao",
    "gtk",
];

const FORBIDDEN_HTTP_TLS_DEPS: &[&str] = &[
    "reqwest",
    "url",
    "idna",
    "idna_adapter",
    "tower-http",
    "async-compression",
    "hyper",
    "hyper-util",
    "hyper-rustls",
    "rustls",
    "tokio-rustls",
    "rustls-platform-verifier",
    "ring",
];

const FORBIDDEN_FFI_DEFAULT_DEPS: &[&str] = &[
    "base64",
    "bistre-core",
    "bistre-platform",
    "bistre-catalog",
    "bistre-ota",
    "bistre-daemon",
    "bistre-storage",
    "rusqlite",
    "reqwest",
    "tiktoken",
    "rustls",
];

const FORBIDDEN_DAEMON_NORMAL_DEPS: &[&str] = &["regex-lite", "globset", "ignore", "aho-corasick"];

const FORBIDDEN_ANDROID_FFI_DEPS: &[&str] = &[
    "bistre-ipc-client",
    "bistre-daemon",
    "mio",
    "socket2",
    "regex-lite",
    "combine",
    "jni",
    "cesu8",
];

fn run_cargo_tree(repo_root: &Path, args: &[&str], label: &str) -> Result<String, String> {
    let out = run_cmd("cargo", args, repo_root)?;
    if !out.status.success() {
        return Err(format!(
            "Dependency graph query failed: `cargo {}` ({label}) exited non-zero ({}). Fix Cargo manifest or lockfile errors and re-run `bistre-tool ffi-isolation` (see `docs/ARCHITECTURE.md`).",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn contains_crate_entry(tree: &str, dep: &str) -> bool {
    tree.lines().any(|line| {
        let mut iter = line.split_whitespace().peekable();
        while let Some(tok) = iter.next() {
            if tok == dep
                && let Some(next) = iter.peek()
                && next.starts_with('v')
                && next.as_bytes().get(1).is_some_and(u8::is_ascii_digit)
            {
                return true;
            }
        }
        false
    })
}

fn find_http_tls_icu_leaks(tree: &str) -> Vec<String> {
    let mut leaked = Vec::new();
    for dep in FORBIDDEN_HTTP_TLS_DEPS {
        if contains_crate_entry(tree, dep) {
            leaked.push((*dep).to_owned());
        }
    }
    for line in tree.lines() {
        for tok in line.split_whitespace() {
            if tok.starts_with("icu_")
                && tok
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
                && line.contains(&format!("{tok} v"))
                && !leaked.iter().any(|existing| existing == tok)
            {
                leaked.push(tok.to_owned());
            }
        }
    }
    leaked
}

fn check_core_boundaries(repo_root: &Path) -> Result<(), String> {
    let mut args = vec!["tree", "--locked", "--no-dedupe"];
    for &pkg in CORE_BOUNDARY_PACKAGES {
        args.push("-p");
        args.push(pkg);
    }
    let tree = run_cargo_tree(repo_root, &args, "core boundary crates")?;
    let mut seen_pkgs = BTreeSet::new();
    let mut leaks_by_pkg: BTreeMap<&str, BTreeSet<&str>> = BTreeMap::new();
    let mut current_pkg: Option<&str> = None;

    for line in tree.lines() {
        if line.trim().is_empty() {
            continue;
        }
        if let Some(first) = line.split_whitespace().next()
            && !line.starts_with(char::is_whitespace)
            && CORE_BOUNDARY_PACKAGES.contains(&first)
        {
            current_pkg = Some(first);
            seen_pkgs.insert(first);
        }
        if let Some(pkg) = current_pkg {
            for &needle in FORBIDDEN_CORE_SUBSTRS {
                if line.contains(needle) {
                    leaks_by_pkg.entry(pkg).or_default().insert(needle);
                }
            }
        }
    }

    let mut errs = Vec::new();
    for &pkg in CORE_BOUNDARY_PACKAGES {
        if !seen_pkgs.contains(pkg) {
            errs.push(format!(
                "Core boundary check incomplete: `cargo tree` omitted expected workspace crate `{pkg}`. Verify workspace membership in `Cargo.toml` (see `docs/ARCHITECTURE.md`)."
            ));
        }
    }
    for (pkg, leaked) in leaks_by_pkg {
        let joined: Vec<&str> = leaked.into_iter().collect();
        errs.push(format!(
            "Core crate boundary leak: `{pkg}` depends on forbidden crates ({}). Remove UI, FFI, or third-party TLS dependencies from `{pkg}` (see `docs/ARCHITECTURE.md`).",
            joined.join(", ")
        ));
    }
    if !errs.is_empty() {
        return Err(errs.join("\n"));
    }
    Ok(())
}

fn check_desktop_ffi_default(repo_root: &Path) -> Result<(), String> {
    let tree = run_cargo_tree(
        repo_root,
        &["tree", "--locked", "-p", "bistre-ffi"],
        "desktop bistre-ffi",
    )?;
    let leaked: Vec<&str> = FORBIDDEN_FFI_DEFAULT_DEPS
        .iter()
        .copied()
        .filter(|dep| contains_crate_entry(&tree, dep))
        .collect();
    if !leaked.is_empty() {
        return Err(format!(
            "Desktop FFI isolation leak: `bistre-ffi` (default features) pulled forbidden heavy crates ({}). Gate engine/storage dependencies behind `in-process-engine` (see `docs/ARCHITECTURE.md`).",
            leaked.join(", ")
        ));
    }
    Ok(())
}

fn check_desktop_ffi_normal(repo_root: &Path) -> Result<(), String> {
    let normal_tree = run_cargo_tree(
        repo_root,
        &["tree", "--locked", "-p", "bistre-ffi", "-e", "normal"],
        "desktop bistre-ffi normal",
    )?;
    let http_leaks = find_http_tls_icu_leaks(&normal_tree);
    if !http_leaks.is_empty() {
        return Err(format!(
            "Desktop FFI dependency leak: `bistre-ffi` normal graph pulled HTTP/TLS/ICU4X crates ({}). Use OS-native transports instead of Rust HTTP/TLS/ICU stacks (see `docs/ARCHITECTURE.md`).",
            http_leaks.join(", ")
        ));
    }
    Ok(())
}

fn check_ffi_in_process_host(repo_root: &Path) -> Result<(), String> {
    let tree = run_cargo_tree(
        repo_root,
        &[
            "tree",
            "--locked",
            "-p",
            "bistre-ffi",
            "--features",
            "in-process-engine",
            "-e",
            "normal",
        ],
        "bistre-ffi in-process-engine",
    )?;
    let leaks = find_http_tls_icu_leaks(&tree);
    if !leaks.is_empty() {
        return Err(format!(
            "In-process FFI dependency leak: `bistre-ffi --features in-process-engine` pulled HTTP/TLS/ICU4X crates ({}). Route network I/O through OS-native HTTP shims (see `docs/ARCHITECTURE.md`).",
            leaks.join(", ")
        ));
    }
    Ok(())
}

pub(crate) fn check_android_ffi_tree(tree: &str) -> Result<(), String> {
    let mut leaked: Vec<String> = FORBIDDEN_ANDROID_FFI_DEPS
        .iter()
        .filter(|dep| contains_crate_entry(tree, dep))
        .map(|dep| (*dep).to_owned())
        .collect();
    leaked.extend(find_http_tls_icu_leaks(tree));

    for (feat, label) in [
        ("process", "tokio/process"),
        ("net", "tokio/net"),
        ("io-util", "tokio/io-util"),
    ] {
        let tokio_has_feat = tree.lines().any(|line| {
            if let Some((_, rest)) = line.split_once("tokio v")
                && let Some((_, feats)) = rest.split_once('[')
            {
                let feat_list = feats.split(']').next().unwrap_or(feats);
                return feat_list.split(',').any(|f| f.trim() == feat);
            }
            false
        });
        if tokio_has_feat {
            leaked.push(label.to_owned());
        }
    }
    if !leaked.is_empty() {
        return Err(format!(
            "Android FFI dependency leak: `aarch64-linux-android` `bistre-ffi` pulled forbidden crates or features ({}). Gate desktop-only dependencies behind `desktop-host` or non-Android targets (see `docs/ARCHITECTURE.md`).",
            leaked.join(", ")
        ));
    }
    Ok(())
}

fn check_android_ffi(repo_root: &Path) -> Result<(), String> {
    let tree = run_cargo_tree(
        repo_root,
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
        "android bistre-ffi in-process-engine",
    )?;
    check_android_ffi_tree(&tree)
}

fn check_daemon_normal(repo_root: &Path) -> Result<(), String> {
    let tree = run_cargo_tree(
        repo_root,
        &["tree", "--locked", "-p", "bistre-daemon", "-e", "normal"],
        "bistre-daemon normal",
    )?;
    let mut leaked: Vec<String> = FORBIDDEN_DAEMON_NORMAL_DEPS
        .iter()
        .filter(|dep| contains_crate_entry(&tree, dep))
        .map(|dep| (*dep).to_owned())
        .collect();
    leaked.extend(find_http_tls_icu_leaks(&tree));
    if !leaked.is_empty() {
        return Err(format!(
            "Daemon dependency leak: `bistre-daemon` production graph pulled forbidden crates ({}). Remove regex/glob/HTTP/TLS/ICU bloat from production dependencies (see `docs/ARCHITECTURE.md`).",
            leaked.join(", ")
        ));
    }
    Ok(())
}

/// Verifies all workspace crate boundary, FFI isolation, Android in-process-engine,
/// and daemon production dependency-graph invariants concurrently.
pub fn check_ffi_isolation(repo_root: &Path) -> Result<(), String> {
    let mut errors = Vec::new();
    std::thread::scope(|scope| {
        let handles = [
            scope.spawn(move || check_core_boundaries(repo_root)),
            scope.spawn(move || check_desktop_ffi_default(repo_root)),
            scope.spawn(move || check_desktop_ffi_normal(repo_root)),
            scope.spawn(move || check_ffi_in_process_host(repo_root)),
            scope.spawn(move || check_android_ffi(repo_root)),
            scope.spawn(move || check_daemon_normal(repo_root)),
        ];

        for handle in handles {
            match handle.join() {
                Ok(Ok(())) => {}
                Ok(Err(msg)) => errors.push(msg),
                Err(_) => errors.push("cargo tree boundary worker thread panicked".to_owned()),
            }
        }
    });
    if !errors.is_empty() {
        return Err(errors.join("\n"));
    }
    Ok(())
}

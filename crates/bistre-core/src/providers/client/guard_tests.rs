//! Structural regression guards for the modular provider client and dead hop-guard removal.

use std::fs;
use std::path::{Path, PathBuf};

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            collect_rs_files(&path, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            out.push(path);
        }
    }
    Ok(())
}

#[test]
fn provider_client_has_no_too_many_lines_or_arguments_suppressions() -> std::io::Result<()> {
    let client_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/providers/client");
    let mut files = Vec::new();
    collect_rs_files(&client_dir, &mut files)?;
    assert!(
        !files.is_empty(),
        "expected modular client files under {}",
        client_dir.display()
    );

    let forbidden = [
        concat!("too_many_", "lines"),
        concat!("too_many_", "arguments"),
    ];
    let mut hits = Vec::new();
    for file in files {
        if file.file_name().and_then(|n| n.to_str()) == Some("guard_tests.rs") {
            continue;
        }
        let content = fs::read_to_string(&file)?;
        for token in forbidden {
            if content.contains(token) {
                hits.push(format!("{}: {token}", file.display()));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "unexpected lint suppression in providers/client: {hits:?}"
    );
    Ok(())
}

#[test]
fn dead_gemini_hop_guard_plumbing_is_absent_from_core() -> std::io::Result<()> {
    let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_rs_files(&src_dir, &mut files)?;
    assert!(!files.is_empty(), "expected rust sources under src/");

    let forbidden = [
        concat!("stream_completion_", "with_hop_guard"),
        concat!("HopGuard", "Fn"),
        concat!("reserve_gemini_", "hop_budget"),
        concat!("extra_", "reservations"),
    ];
    let mut hits = Vec::new();
    for file in files {
        if file.file_name().and_then(|n| n.to_str()) == Some("guard_tests.rs") {
            continue;
        }
        let content = fs::read_to_string(&file)?;
        for token in forbidden {
            if content.contains(token) {
                hits.push(format!("{}: {token}", file.display()));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "dead hop-guard plumbing references found: {hits:?}"
    );
    Ok(())
}

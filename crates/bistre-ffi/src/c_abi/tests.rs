//! Structural guards for `crates/bistre-ffi/src/`.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> Result<(), String> {
    let entries =
        std::fs::read_dir(dir).map_err(|err| format!("failed to read {}: {err}", dir.display()))?;
    for entry in entries {
        let entry = entry.map_err(|err| format!("failed to read dir entry: {err}"))?;
        let file_type = entry
            .file_type()
            .map_err(|err| format!("failed to inspect file type: {err}"))?;
        let path = entry.path();
        if file_type.is_dir() {
            collect_rs_files(&path, out)?;
        } else if path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
        {
            out.push(path);
        }
    }
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn bistre_ffi_prod_files_stay_within_sloc_budget() -> Result<(), String> {
    const MAX_PROD_SLOC: usize = 450;
    const MIN_PROD_SLOC: usize = 30;

    let src_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_rs_files(&src_root, &mut files)?;
    files.sort();

    let mut checked = BTreeSet::new();
    for path in files {
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name == "tests.rs" || name.ends_with("_tests.rs") {
            continue;
        }
        let rel = path
            .strip_prefix(&src_root)
            .map_err(|err| format!("failed to strip prefix {}: {err}", path.display()))?
            .to_string_lossy()
            .replace('\\', "/");
        let src = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)
            .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
        let sloc = count_prod_sloc(&src);
        assert!(
            sloc <= MAX_PROD_SLOC,
            "crates/bistre-ffi/src/{rel} has {sloc} prod SLOC (budget <= {MAX_PROD_SLOC})"
        );
        if name != "mod.rs" {
            assert!(
                sloc >= MIN_PROD_SLOC,
                "crates/bistre-ffi/src/{rel} has {sloc} prod SLOC (no <{MIN_PROD_SLOC}-SLOC splinters)"
            );
        }
        checked.insert(rel);
    }

    assert!(
        checked.len() >= 14,
        "expected at least 14 production files under crates/bistre-ffi/src/, found {}",
        checked.len()
    );
    for required in [
        "c_abi/mod.rs",
        "c_abi/runtime.rs",
        "c_abi/projections.rs",
        "c_abi/linux_host.rs",
        "state/mod.rs",
        "state/lifecycle.rs",
        "state/rpc_bin.rs",
    ] {
        assert!(
            checked.contains(required),
            "expected {required} to be checked by SLOC guard"
        );
    }
    Ok(())
}

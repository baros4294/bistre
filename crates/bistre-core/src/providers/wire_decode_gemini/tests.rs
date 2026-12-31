//! Structural SLOC budget guard for `crates/bistre-core/src/providers/wire_decode_gemini/`.

use std::fs;
use std::path::Path;

const MAX_PROD_SLOC: usize = 450;
const MIN_PROD_SLOC: usize = 30;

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
fn wire_decode_gemini_prod_submodules_stay_within_sloc_budget() -> Result<(), String> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/providers/wire_decode_gemini");
    let entries =
        fs::read_dir(&dir).map_err(|err| format!("failed to read {}: {err}", dir.display()))?;

    let mut checked = 0usize;
    for entry in entries {
        let entry = entry.map_err(|err| format!("dir entry error: {err}"))?;
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
            || name == "tests.rs"
        {
            continue;
        }
        let src = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)
            .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
        let sloc = count_prod_sloc(&src);
        assert!(
            sloc <= MAX_PROD_SLOC,
            "crates/bistre-core/src/providers/wire_decode_gemini/{name} has {sloc} prod SLOC (budget <= {MAX_PROD_SLOC})"
        );
        assert!(
            sloc >= MIN_PROD_SLOC,
            "crates/bistre-core/src/providers/wire_decode_gemini/{name} has {sloc} prod SLOC (no <{MIN_PROD_SLOC}-SLOC splinters)"
        );
        checked += 1;
    }

    assert!(
        checked >= 4,
        "expected at least 4 production submodules under src/providers/wire_decode_gemini/, found {checked}"
    );
    Ok(())
}

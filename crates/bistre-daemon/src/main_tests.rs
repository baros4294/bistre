use std::path::PathBuf;

use super::*;

fn count_prod_sloc(source: &str) -> usize {
    let mut sloc = 0usize;
    for line in source.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("#[cfg(test)]") {
            break;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        sloc += 1;
    }
    sloc
}

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if entry.file_type()?.is_dir() {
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

#[test]
fn daemon_runtime_bounds_workers_blocking_pool() -> std::io::Result<()> {
    assert_eq!(DAEMON_RUNTIME_LIMITS, (2, 8, Duration::from_secs(2)));
    let rt = build_daemon_runtime()?;
    let val = rt.block_on(async { spawn_blocking_erased(|| 42_u32).await });
    assert!(matches!(val, Ok(42)));
    Ok(())
}

#[test]
fn bistre_daemon_prod_files_stay_within_sloc_budget() -> Result<(), Box<dyn std::error::Error>> {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;

    let src_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_rs_files(&src_root, &mut files)?;
    files.sort();

    let mut checked = 0usize;
    let mut violations = Vec::new();
    for path in files {
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name == "tests.rs" || name.ends_with("_tests.rs") {
            continue;
        }
        let rel = path
            .strip_prefix(&src_root)?
            .to_string_lossy()
            .replace('\\', "/");
        let source = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)?;
        let sloc = count_prod_sloc(&source);
        checked += 1;
        if sloc > MAX_PROD_SLOC {
            violations.push(format!("{rel}: {sloc} prod SLOC (max {MAX_PROD_SLOC})"));
        } else if name != "mod.rs" && name != "lib.rs" && sloc < MIN_PROD_SLOC {
            violations.push(format!("{rel}: {sloc} prod SLOC (min {MIN_PROD_SLOC})"));
        }
    }

    assert!(
        checked >= 15,
        "expected at least 15 production files under {}, found {checked}",
        src_root.display()
    );
    assert!(
        violations.is_empty(),
        "bistre-daemon SLOC budget violations: {}",
        violations.join("; ")
    );
    Ok(())
}

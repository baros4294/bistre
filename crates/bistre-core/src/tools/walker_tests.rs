use std::ops::ControlFlow;
use std::path::Path;
use std::time::{Duration, Instant};

use tempfile::tempdir;

use super::{WalkLimits, walk_workspace_files_with_limits};
use crate::tools::dispatch::{tool_glob, tool_grep};
use crate::tools::glob::GlobMatcher;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn write_file(path: &Path, content: &str) -> TestResult {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    bistre_protocol::atomic_write_bytes(path, content.as_bytes())?;
    Ok(())
}

fn collect_walk(search_root: &Path, canon_root: &Path, limits: WalkLimits) -> (Vec<String>, bool) {
    let mut files = Vec::new();
    let capped = walk_workspace_files_with_limits(
        search_root,
        canon_root,
        canon_root,
        Instant::now(),
        limits,
        |rel| {
            files.push(rel);
            ControlFlow::Continue(())
        },
    );
    (files, capped)
}

#[test]
fn glob_supports_double_star_character_classes_and_braces() -> TestResult {
    let api_glob = GlobMatcher::new("crates/api/**/*.rs", false)?;
    assert!(api_glob.is_match("crates/api/lib.rs"));
    assert!(api_glob.is_match("crates/api/src/routes/mod.rs"));
    assert!(!api_glob.is_match("crates/other/lib.rs"));

    let leading_globstar = GlobMatcher::new("**/Cargo.toml", true)?;
    assert!(leading_globstar.is_match("Cargo.toml"));
    assert!(leading_globstar.is_match("crates/core/Cargo.toml"));
    assert!(!leading_globstar.is_match("myCargo.toml"));

    let sep_aware = GlobMatcher::new("src/*.rs", true)?;
    assert!(sep_aware.is_match("src/lib.rs"));
    assert!(!sep_aware.is_match("src/nested/lib.rs"));

    let brace_glob = GlobMatcher::new("crates/{core,{ffi,daemon}}/*.{rs,toml}", true)?;
    assert!(brace_glob.is_match("crates/core/lib.rs"));
    assert!(brace_glob.is_match("crates/ffi/Cargo.toml"));
    assert!(brace_glob.is_match("crates/daemon/main.rs"));
    assert!(!brace_glob.is_match("crates/web/lib.rs"));

    let class_glob = GlobMatcher::new("file_[a-c][!0-9]?.txt", true)?;
    assert!(class_glob.is_match("file_bxz.txt"));
    assert!(!class_glob.is_match("file_b5z.txt"));
    assert!(!class_glob.is_match("file_dxz.txt"));
    Ok(())
}

#[test]
fn glob_rejects_invalid_patterns_and_avoids_backtracking_blowup() -> TestResult {
    assert!(GlobMatcher::new("[unclosed", false).is_err());
    assert!(GlobMatcher::new("{unclosed,a", false).is_err());
    assert!(GlobMatcher::new("unmatched}", false).is_err());
    assert!(GlobMatcher::new("[z-a]", false).is_err());
    assert!(GlobMatcher::new("{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}", false).is_err());
    assert!(GlobMatcher::new(&"a".repeat(1025), false).is_err());

    let adversarial = GlobMatcher::new("a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b", false)?;
    let input = format!("{}c", "a".repeat(200));
    let started = Instant::now();
    assert!(!adversarial.is_match(&input));
    assert!(started.elapsed() < Duration::from_secs(1));

    let tmp = tempdir()?;
    assert!(tool_glob(tmp.path(), "[invalid").is_err());
    assert!(tool_grep(tmp.path(), "[invalid", None).is_err());
    assert!(tool_grep(tmp.path(), &"x".repeat(1025), None).is_err());
    Ok(())
}

#[test]
fn walker_honors_gitignore_comments_negation_dir_only_and_rooted_patterns() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    write_file(
        &ws.join(".gitignore"),
        "# comment line\n\n*.log\n!keep.log\nbuild/\n/root_only.txt\n",
    )?;
    write_file(&ws.join("drop.log"), "drop")?;
    write_file(&ws.join("keep.log"), "keep")?;
    write_file(&ws.join("build/artifact.o"), "obj")?;
    write_file(&ws.join("sub/build"), "file named build")?;
    write_file(&ws.join("root_only.txt"), "root")?;
    write_file(&ws.join("sub/root_only.txt"), "nested")?;

    let canon = std::fs::canonicalize(&ws)?;
    let (files, capped) = collect_walk(
        &canon,
        &canon,
        WalkLimits {
            max_entries: 1_000,
            max_duration: Duration::from_secs(5),
        },
    );
    assert!(!capped);
    assert!(files.contains(&"keep.log".to_owned()));
    assert!(!files.contains(&"drop.log".to_owned()));
    assert!(!files.contains(&"build/artifact.o".to_owned()));
    assert!(files.contains(&"sub/build".to_owned()));
    assert!(!files.contains(&"root_only.txt".to_owned()));
    assert!(files.contains(&"sub/root_only.txt".to_owned()));
    Ok(())
}

#[test]
fn walker_honors_nested_gitignore_precedence_and_subpath_ancestors() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    write_file(&ws.join(".gitignore"), "*.txt\n*.tmp\n")?;
    write_file(&ws.join("sub/.gitignore"), "!allow.txt\nlocal_skip.rs\n")?;
    write_file(&ws.join("root.txt"), "ignored")?;
    write_file(&ws.join("sub/allow.txt"), "re-included")?;
    write_file(&ws.join("sub/drop.txt"), "still ignored")?;
    write_file(&ws.join("sub/drop.tmp"), "ignored by ancestor")?;
    write_file(&ws.join("sub/local_skip.rs"), "ignored by nested")?;
    write_file(&ws.join("sub/keep.rs"), "kept")?;

    let canon = std::fs::canonicalize(&ws)?;
    let limits = WalkLimits {
        max_entries: 1_000,
        max_duration: Duration::from_secs(5),
    };
    let (all_files, _) = collect_walk(&canon, &canon, limits);
    assert!(!all_files.contains(&"root.txt".to_owned()));
    assert!(all_files.contains(&"sub/allow.txt".to_owned()));
    assert!(!all_files.contains(&"sub/drop.txt".to_owned()));
    assert!(!all_files.contains(&"sub/local_skip.rs".to_owned()));
    assert!(all_files.contains(&"sub/keep.rs".to_owned()));

    let (sub_files, _) = collect_walk(&canon.join("sub"), &canon, limits);
    assert!(sub_files.contains(&"sub/allow.txt".to_owned()));
    assert!(!sub_files.contains(&"sub/drop.tmp".to_owned()));
    assert!(sub_files.contains(&"sub/keep.rs".to_owned()));
    Ok(())
}

#[test]
fn walker_skips_hidden_entries_secret_paths_and_symlinks() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    let outside = tmp.path().join("outside");
    write_file(&outside.join("secret.txt"), "OUTSIDE")?;
    write_file(&ws.join("visible.rs"), "ok")?;
    write_file(&ws.join(".hidden.rs"), "hidden")?;
    write_file(&ws.join(".hidden_dir/nested.rs"), "hidden dir")?;
    write_file(&ws.join("id_rsa"), "PRIVATE KEY")?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(outside.join("secret.txt"), ws.join("link_file.rs"))?;
        symlink(&outside, ws.join("link_dir"))?;
    }

    let canon = std::fs::canonicalize(&ws)?;
    let (files, capped) = collect_walk(
        &canon,
        &canon,
        WalkLimits {
            max_entries: 1_000,
            max_duration: Duration::from_secs(5),
        },
    );
    assert!(!capped);
    assert_eq!(files, vec!["visible.rs".to_owned()]);
    Ok(())
}

#[test]
fn walker_enforces_entry_and_duration_caps() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    for i in 0..10_u8 {
        write_file(&ws.join(format!("f{i:02}.rs")), "x")?;
    }
    let canon = std::fs::canonicalize(&ws)?;

    let (entry_files, entry_capped) = collect_walk(
        &canon,
        &canon,
        WalkLimits {
            max_entries: 3,
            max_duration: Duration::from_secs(5),
        },
    );
    assert!(entry_capped);
    assert_eq!(entry_files.len(), 3);

    let (time_files, time_capped) = collect_walk(
        &canon,
        &canon,
        WalkLimits {
            max_entries: 1_000,
            max_duration: Duration::ZERO,
        },
    );
    assert!(time_capped);
    assert_eq!(time_files, Vec::<String>::new());
    Ok(())
}

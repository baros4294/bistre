//! Centralized filesystem and subprocess helpers for `bistre-tool`.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

pub(crate) fn path_is_dir(path: &Path) -> bool {
    match fs::metadata(path) {
        Ok(meta) => meta.is_dir(),
        Err(_) => false,
    }
}

pub(crate) fn path_is_file(path: &Path) -> bool {
    match fs::metadata(path) {
        Ok(meta) => meta.is_file(),
        Err(_) => false,
    }
}

pub(crate) fn read_string_opt(path: &Path) -> Option<String> {
    match fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(_) => None,
    }
}

pub(crate) fn write_string(path: &Path, content: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|err| format!("failed to create {}: {err}", parent.display()))?;
    }
    let mut file =
        File::create(path).map_err(|err| format!("failed to create {}: {err}", path.display()))?;
    file.write_all(content.as_bytes())
        .map_err(|err| format!("failed to write {}: {err}", path.display()))?;
    Ok(())
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone developer CLI outside bistre-core."
)]
pub(crate) fn run_cmd(program: &str, args: &[&str], cwd: &Path) -> Result<Output, String> {
    Command::new(program)
        .args(args)
        .current_dir(cwd)
        .output()
        .map_err(|err| format!("failed to run `{program}`: {err}"))
}

pub fn find_repo_root() -> Result<PathBuf, String> {
    let mut dir = std::env::current_dir().map_err(|err| format!("current_dir failed: {err}"))?;
    loop {
        if path_is_file(&dir.join("Cargo.toml")) && path_is_file(&dir.join("pubspec.yaml")) {
            return Ok(dir);
        }
        if !dir.pop() {
            return Err(
                "could not locate bistre repository root (Cargo.toml + pubspec.yaml)".into(),
            );
        }
    }
}

pub(crate) fn list_workspace_files(repo_root: &Path) -> Result<Vec<String>, String> {
    let out = run_cmd("git", &["ls-files", "-z"], repo_root)?;
    if !out.status.success() {
        return Err(format!(
            "git ls-files failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    let mut files = Vec::new();
    for raw in out.stdout.split(|&b| b == 0) {
        if raw.is_empty() {
            continue;
        }
        if let Ok(rel) = std::str::from_utf8(raw)
            && path_is_file(&repo_root.join(rel))
        {
            files.push(rel.to_owned());
        }
    }
    files.sort();
    Ok(files)
}

pub(crate) fn list_staged_blobs(repo_root: &Path) -> Result<BTreeMap<String, String>, String> {
    let out = run_cmd(
        "git",
        &["diff", "--cached", "--name-only", "--diff-filter=ACM", "-z"],
        repo_root,
    )?;
    if !out.status.success() {
        return Err(format!(
            "git diff --cached failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    let mut blobs = BTreeMap::new();
    for raw in out.stdout.split(|&b| b == 0) {
        if raw.is_empty() {
            continue;
        }
        let Ok(rel) = std::str::from_utf8(raw) else {
            continue;
        };
        let spec = format!(":{rel}");
        let show = run_cmd("git", &["show", &spec], repo_root)?;
        if show.status.success()
            && let Ok(text) = String::from_utf8(show.stdout)
        {
            blobs.insert(rel.to_owned(), text);
        }
    }
    Ok(blobs)
}

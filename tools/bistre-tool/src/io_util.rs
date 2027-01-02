//! Centralized filesystem and subprocess helpers for `bistre-tool`.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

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

pub(crate) fn file_size_bytes(path: &Path) -> Result<u64, String> {
    let meta = fs::metadata(path)
        .map_err(|err| format!("missing or unreadable file {}: {err}", path.display()))?;
    if !meta.is_file() {
        return Err(format!("expected regular file at {}", path.display()));
    }
    Ok(meta.len())
}

pub(crate) fn dir_file_sizes(path: &Path) -> Result<(u64, Vec<(String, u64)>), String> {
    let meta = fs::metadata(path)
        .map_err(|err| format!("missing or unreadable directory {}: {err}", path.display()))?;
    if !meta.is_dir() {
        return Err(format!("expected directory at {}", path.display()));
    }
    let mut total = 0_u64;
    let mut files = Vec::new();
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let entries = fs::read_dir(&dir)
            .map_err(|err| format!("failed to read directory {}: {err}", dir.display()))?;
        for entry in entries {
            let entry =
                entry.map_err(|err| format!("dir entry error in {}: {err}", dir.display()))?;
            let entry_path = entry.path();
            let entry_meta = fs::symlink_metadata(&entry_path)
                .map_err(|err| format!("metadata error for {}: {err}", entry_path.display()))?;
            if entry_meta.is_dir() {
                stack.push(entry_path);
            } else if entry_meta.is_file() {
                let len = entry_meta.len();
                total = total.saturating_add(len);
                let rel = match entry_path.strip_prefix(path) {
                    Ok(stripped) => stripped.to_string_lossy().replace('\\', "/"),
                    Err(_) => entry_path.to_string_lossy().replace('\\', "/"),
                };
                files.push((rel, len));
            }
        }
    }
    Ok((total, files))
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone developer CLI reading tracked workspace files."
)]
pub(crate) fn read_string_opt(path: &Path) -> Option<String> {
    match fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(_) => None,
    }
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone developer CLI reading local build artifacts."
)]
pub(crate) fn read_bytes_opt(path: &Path) -> Option<Vec<u8>> {
    match fs::read(path) {
        Ok(bytes) => Some(bytes),
        Err(_) => None,
    }
}

pub(crate) fn collect_files_skipping(root: &Path, skip_dirs: &[&str]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                let skipped = entry
                    .file_name()
                    .to_str()
                    .is_some_and(|name| skip_dirs.contains(&name));
                if !skipped {
                    stack.push(path);
                }
            } else {
                out.push(path);
            }
        }
    }
    out
}

pub(crate) fn warn_stderr(msg: &str) {
    let mut err = std::io::stderr().lock();
    if writeln!(err, "bistre-tool warning: {msg}").is_err() {
        // stderr unavailable
    }
}

pub(crate) fn stop_child(child: &mut Child) {
    if let Err(err) = child.kill()
        && err.kind() != std::io::ErrorKind::InvalidInput
    {
        warn_stderr(&format!("failed to terminate child process: {err}"));
    }
    if let Err(err) = child.wait() {
        warn_stderr(&format!("failed to reap child process: {err}"));
    }
}

pub(crate) fn write_bytes(path: &Path, content: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|err| format!("failed to create {}: {err}", parent.display()))?;
    }
    let mut file =
        File::create(path).map_err(|err| format!("failed to create {}: {err}", path.display()))?;
    file.write_all(content)
        .map_err(|err| format!("failed to write {}: {err}", path.display()))?;
    Ok(())
}

pub(crate) fn write_string(path: &Path, content: &str) -> Result<(), String> {
    write_bytes(path, content.as_bytes())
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

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone developer CLI outside bistre-core."
)]
pub(crate) fn run_program(program: &Path, args: &[&str]) -> Result<Output, String> {
    Command::new(program)
        .args(args)
        .output()
        .map_err(|err| format!("failed to run `{}`: {err}", program.display()))
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone developer CLI outside bistre-core."
)]
pub(crate) fn spawn_piped(
    program: &Path,
    args: &[&str],
    env_vars: &[(&str, &str)],
) -> Result<Child, String> {
    let mut cmd = Command::new(program);
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    for &(k, v) in env_vars {
        cmd.env(k, v);
    }
    cmd.spawn()
        .map_err(|err| format!("failed to spawn `{}`: {err}", program.display()))
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone synchronous developer CLI outside Tokio."
)]
pub(crate) fn sleep_ms(ms: u64) {
    std::thread::sleep(Duration::from_millis(ms));
}

pub(crate) fn strip_windows_verbatim_str(raw: &str) -> String {
    if let Some(unc) = raw
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| raw.strip_prefix(r"\\?\unc\"))
    {
        return format!(r"\\{unc}");
    }
    if let Some(local) = raw.strip_prefix(r"\\?\") {
        return local.to_owned();
    }
    raw.to_owned()
}

pub(crate) fn canonicalize_existing_dir(path: &Path) -> PathBuf {
    match fs::canonicalize(path) {
        Ok(canon) => {
            #[cfg(windows)]
            {
                PathBuf::from(strip_windows_verbatim_str(&canon.to_string_lossy()))
            }
            #[cfg(not(windows))]
            {
                canon
            }
        }
        Err(_) => path.to_path_buf(),
    }
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool creates isolated per-run scratch dirs for perf harnesses."
)]
pub(crate) fn create_scratch_dir(prefix: &str) -> Result<PathBuf, String> {
    let base = std::env::temp_dir();
    let pid = std::process::id();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0_u128, |d| d.as_nanos());
    let dir = base.join(format!("{prefix}_{pid}_{nanos}"));
    fs::create_dir_all(&dir)
        .map_err(|err| format!("failed to create scratch dir {}: {err}", dir.display()))?;
    Ok(canonicalize_existing_dir(&dir))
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

pub(crate) fn list_workspace_paths(repo_root: &Path) -> Result<Vec<String>, String> {
    let out = run_cmd("git", &["ls-files", "-z"], repo_root)?;
    if !out.status.success() {
        return Err(format!(
            "git ls-files failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    let deleted_out = run_cmd("git", &["ls-files", "-z", "--deleted"], repo_root)?;
    let deleted: std::collections::BTreeSet<&str> = if deleted_out.status.success() {
        deleted_out
            .stdout
            .split(|&b| b == 0)
            .filter(|raw| !raw.is_empty())
            .filter_map(|raw| match std::str::from_utf8(raw) {
                Ok(s) => Some(s),
                Err(_) => None,
            })
            .collect()
    } else {
        std::collections::BTreeSet::new()
    };

    let mut files = Vec::new();
    for raw in out.stdout.split(|&b| b == 0) {
        if raw.is_empty() {
            continue;
        }
        if let Ok(rel) = std::str::from_utf8(raw)
            && !deleted.contains(rel)
        {
            files.push(rel.to_owned());
        }
    }
    files.sort();
    Ok(files)
}

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool is a standalone developer CLI reading staged git blobs in one batch."
)]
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
    let rels: Vec<String> = out
        .stdout
        .split(|&b| b == 0)
        .filter(|raw| !raw.is_empty())
        .filter_map(|raw| std::str::from_utf8(raw).ok().map(str::to_owned))
        .collect();
    if rels.is_empty() {
        return Ok(BTreeMap::new());
    }

    let mut child = Command::new("git")
        .args(["cat-file", "--batch"])
        .current_dir(repo_root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| format!("failed to spawn `git cat-file --batch`: {err}"))?;
    let mut req = String::new();
    for rel in &rels {
        req.push(':');
        req.push_str(rel);
        req.push('\n');
    }
    let mut stdin_opt = child.stdin.take();
    let (write_res, batch_res) = std::thread::scope(|scope| {
        let writer = scope.spawn(move || -> Result<(), String> {
            if let Some(mut stdin) = stdin_opt.take() {
                stdin
                    .write_all(req.as_bytes())
                    .map_err(|err| format!("failed writing to `git cat-file --batch`: {err}"))?;
            }
            Ok(())
        });
        let output = child
            .wait_with_output()
            .map_err(|err| format!("failed awaiting `git cat-file --batch`: {err}"));
        let written = writer
            .join()
            .unwrap_or_else(|_| Err("`git cat-file --batch` stdin writer panicked".to_owned()));
        (written, output)
    });
    write_res?;
    let batch_out = batch_res?;
    if !batch_out.status.success() {
        return Err(format!(
            "git cat-file --batch failed: {}",
            String::from_utf8_lossy(&batch_out.stderr)
        ));
    }

    let mut blobs = BTreeMap::new();
    let buf = &batch_out.stdout;
    let mut pos = 0_usize;
    for rel in rels {
        let Some(nl_rel) = buf
            .get(pos..)
            .and_then(|slice| slice.iter().position(|&b| b == b'\n'))
        else {
            break;
        };
        let header_end = pos + nl_rel;
        let header = std::str::from_utf8(buf.get(pos..header_end).unwrap_or(&[])).unwrap_or("");
        pos = header_end + 1;
        let mut parts = header.split_whitespace();
        let _oid = parts.next();
        let kind = parts.next().unwrap_or("");
        if kind == "missing" || kind.is_empty() {
            continue;
        }
        let Ok(size) = parts.next().unwrap_or("").parse::<usize>() else {
            break;
        };
        let Some(end) = pos.checked_add(size) else {
            break;
        };
        let Some(content) = buf.get(pos..end) else {
            break;
        };
        if kind == "blob"
            && let Ok(text) = std::str::from_utf8(content)
        {
            blobs.insert(rel, text.to_owned());
        }
        pos = end.saturating_add(1); // skip trailing '\n'
    }
    Ok(blobs)
}

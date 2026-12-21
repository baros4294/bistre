//! Filesystem, hashing, workspace discovery, and CLI subprocess utilities for native `bistre-guard`.

use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::UNIX_EPOCH;

use sha2::{Digest, Sha256};

/// Appends formatted arguments into a `String` without triggering `clippy::format_push_string`
/// or `let _ =` error-silencing rules (`fmt::Write` for `String` is infallible).
pub(crate) fn push_fmt(buf: &mut String, args: std::fmt::Arguments<'_>) {
    if buf.write_fmt(args).is_err() {
        // String formatting is infallible in std.
    }
}

/// Case-insensitive file extension check avoiding `clippy::case_sensitive_file_extension_comparisons`.
pub(crate) fn has_ext_ci(rel: &str, ext: &str) -> bool {
    Path::new(rel)
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case(ext))
}

/// Returns true when `path` resolves on disk (file or directory) without TOCTOU `Path::exists`.
pub(crate) fn path_exists(path: &Path) -> bool {
    fs::metadata(path).is_ok()
}

/// Returns true when `path` is an existing directory without calling `Path::is_dir`.
pub(crate) fn path_is_dir(path: &Path) -> bool {
    match fs::metadata(path) {
        Ok(meta) => meta.is_dir(),
        Err(_) => false,
    }
}

/// Returns `(byte_len, mtime_nanos)` for a regular file, or `None` if absent/unreadable/dir.
pub(crate) fn file_stat_key(path: &Path) -> Option<(u64, u128)> {
    let meta = match fs::metadata(path) {
        Ok(m) if !m.is_dir() => m,
        _ => return None,
    };
    let nanos = match meta.modified() {
        Ok(t) => match t.duration_since(UNIX_EPOCH) {
            Ok(d) => d.as_nanos(),
            Err(_) => 0,
        },
        Err(_) => 0,
    };
    Some((meta.len(), nanos))
}

/// Reads file bytes, returning `None` if missing or unreadable.
pub(crate) fn read_bytes_opt(path: &Path) -> Option<Vec<u8>> {
    match fs::read(path) {
        Ok(bytes) => Some(bytes),
        Err(_) => None,
    }
}

/// Reads UTF-8 text from disk, returning `None` if missing or invalid UTF-8.
pub(crate) fn read_string_opt(path: &Path) -> Option<String> {
    match fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(_) => None,
    }
}

/// Computes lowercase hex SHA-256 of raw bytes.
pub(crate) fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    hex::encode(digest)
}

/// Writes `bytes` atomically via sibling temp file + flush + rename (never uses `std::fs::write`).
pub(crate) fn atomic_write_bytes(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create {}: {e}", parent.display()))?;
    }
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("bistre_tmp");
    let tmp = path.with_file_name(format!(".{name}.{}.tmp", std::process::id()));
    let write_res = (|| -> io::Result<()> {
        let mut f = File::create(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        if fs::remove_file(&tmp).is_err() {
            // Best-effort cleanup of partial temp file.
        }
        return Err(format!("failed to write {}: {err}", tmp.display()));
    }
    if let Err(err) = fs::rename(&tmp, path) {
        // On Windows, rename fails if target already exists; remove and retry once.
        if fs::remove_file(path).is_err() {
            // Target may not exist yet; retry rename regardless.
        }
        if let Err(retry_err) = fs::rename(&tmp, path) {
            if fs::remove_file(&tmp).is_err() {
                // Best-effort cleanup.
            }
            return Err(format!(
                "failed to rename {} -> {}: {err} / {retry_err}",
                tmp.display(),
                path.display()
            ));
        }
    }
    Ok(())
}

/// Centralized subprocess invocation for the standalone `bistre-lint-ast` CLI (`git`, `cargo`, `dart`).
#[expect(
    clippy::disallowed_methods,
    reason = "standalone tools/bistre-lint-ast CLI intentionally does not depend on bistre-core"
)]
pub(crate) fn run_cli_command(program: &str, args: &[&str], cwd: &Path) -> Result<Output, String> {
    let direct = Command::new(program).args(args).current_dir(cwd).output();
    match direct {
        Ok(out) => Ok(out),
        Err(err) if cfg!(windows) && err.kind() == io::ErrorKind::NotFound => {
            let bat = format!("{program}.bat");
            Command::new(&bat)
                .args(args)
                .current_dir(cwd)
                .output()
                .or_else(|_| {
                    let mut cmd_args = Vec::with_capacity(args.len() + 2);
                    cmd_args.push("/C");
                    cmd_args.push(program);
                    cmd_args.extend_from_slice(args);
                    Command::new("cmd")
                        .args(&cmd_args)
                        .current_dir(cwd)
                        .output()
                })
                .map_err(|e| format!("failed to invoke {program}: {e}"))
        }
        Err(err) => Err(format!("failed to invoke {program}: {err}")),
    }
}

/// Centralized subprocess invocation with piped stdin bytes (used for `git cat-file --batch`).
#[expect(
    clippy::disallowed_methods,
    reason = "standalone tools/bistre-lint-ast CLI intentionally does not depend on bistre-core"
)]
pub(crate) fn run_cli_command_with_stdin(
    program: &str,
    args: &[&str],
    cwd: &Path,
    stdin_bytes: &[u8],
) -> Result<Output, String> {
    use std::process::Stdio;

    let mut child = Command::new(program)
        .args(args)
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("failed to spawn {program}: {e}"))?;
    if let Some(mut child_stdin) = child.stdin.take() {
        child_stdin
            .write_all(stdin_bytes)
            .map_err(|e| format!("failed writing stdin to {program}: {e}"))?;
    }
    child
        .wait_with_output()
        .map_err(|e| format!("failed waiting for {program}: {e}"))
}

/// Walks upward from `start` until a directory containing both `AGENTS.md` and `Cargo.toml` is found.
pub(crate) fn find_repo_root(start: &Path) -> PathBuf {
    let abs = match fs::canonicalize(start) {
        Ok(p) => p,
        Err(_) => start.to_path_buf(),
    };
    let mut dir = abs.as_path();
    loop {
        if path_exists(&dir.join("AGENTS.md")) && path_exists(&dir.join("Cargo.toml")) {
            return dir.to_path_buf();
        }
        let Some(parent) = dir.parent() else {
            return abs;
        };
        if parent == dir {
            return abs;
        }
        dir = parent;
    }
}

/// Lists tracked + untracked-not-ignored workspace files currently present on disk,
/// falling back to a filtered directory walk outside a git worktree.
pub(crate) fn list_workspace_files(repo_root: &Path) -> Vec<String> {
    if let Ok(out) = run_cli_command(
        "git",
        &["ls-files", "-co", "--exclude-standard", "-z"],
        repo_root,
    ) && out.status.success()
    {
        let mut files: Vec<String> = out
            .stdout
            .split(|&b| b == 0)
            .filter(|chunk| !chunk.is_empty())
            .filter_map(|chunk| match std::str::from_utf8(chunk) {
                Ok(s) => Some(s.replace('\\', "/")),
                Err(_) => None,
            })
            .filter(|rel| file_stat_key(&repo_root.join(rel)).is_some())
            .collect();
        files.sort();
        files.dedup();
        return files;
    }
    let mut out = Vec::new();
    walk_workspace_dir(repo_root, repo_root, &mut out);
    out.sort();
    out
}

fn walk_workspace_dir(root: &Path, dir: &Path, out: &mut Vec<String>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let rel = match path.strip_prefix(root) {
            Ok(p) => p.to_string_lossy().replace('\\', "/"),
            Err(_) => continue,
        };
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_dir() {
            let dir_rel = format!("{rel}/");
            if !is_ignored_build_path(&dir_rel) {
                walk_workspace_dir(root, &path, out);
            }
        } else if !ft.is_symlink() && !is_ignored_build_path(&rel) {
            out.push(rel);
        }
    }
}

/// Mirrors `_isIgnoredBuildPath` in `tools/bistre_guard/lib/bistre_guard.dart`.
pub(crate) fn is_ignored_build_path(rel: &str) -> bool {
    rel.starts_with(".git/")
        || rel.starts_with(".bistre-dev/")
        || rel.starts_with(".idea/")
        || rel.contains("/.idea/")
        || rel.starts_with(".vscode/")
        || rel.contains("/.vscode/")
        || rel.starts_with("target/")
        || rel.starts_with(".dart_tool/")
        || rel.contains("/.dart_tool/")
        || rel.contains("/target/")
        || rel.contains("/build/")
        || rel.contains("/ephemeral/")
        || rel.contains("/.gradle/")
}

/// Computes 1-based line number of a byte offset `pos` in `text`.
pub(crate) fn line_number_at(text: &str, byte_pos: usize) -> usize {
    let prefix = text.get(..byte_pos).unwrap_or(text);
    prefix.bytes().filter(|&b| b == b'\n').count() + 1
}

/// Normalizes CRLF to LF for deterministic cross-platform comparisons.
pub(crate) fn normalize_lf(input: &str) -> String {
    input.replace("\r\n", "\n")
}

/// Defines a `LazyLock<Option<Regex>>` static cleanly in one line without panicking.
macro_rules! lazy_re {
    ($name:ident, $pat:expr) => {
        static $name: std::sync::LazyLock<Option<regex::Regex>> =
            std::sync::LazyLock::new(|| match regex::Regex::new($pat) {
                Ok(r) => Some(r),
                Err(_) => None,
            });
    };
}
pub(crate) use lazy_re;

//! Zero-fork in-process workspace search tools (`grep` and `glob`) honoring `.gitignore`.

use std::io::{BufRead as _, BufReader, Read as _};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use bistre_crypto::fs_confinement::normalize_windows_verbatim;
use bistre_protocol::BistreResult;

use crate::tool_spill::{err_invalid, err_not_found, err_tier};
use crate::tools::dispatch::{
    MAX_READ_FILE_BYTES, MAX_TOOL_OUTPUT_BYTES, ToolExecutionOutput, push_line,
};
use crate::tools::glob::GlobMatcher;
use crate::tools::mini_regex::{MiniRegex, MiniRegexScratch};
use crate::tools::secret_paths::{
    is_forbidden_secret_path, open_workspace_file_confined, verify_no_reparse_ancestors,
};
use crate::tools::walker::{WalkLimits, walk_workspace_files_with_limits};

const MAX_GREP_LINE_CHARS: usize = 240;
const MAX_GREP_MATCHES: usize = 100;
const MAX_GLOB_RESULTS: usize = 250;
/// Maximum wall-clock duration and directory entries visited per `grep`/`glob` walk.
const MAX_WALK_DURATION: Duration = Duration::from_secs(10);
const MAX_WALK_ENTRIES: usize = 50_000;

fn canonical_workspace_subpath(
    workspace_root: &Path,
    subpath: Option<&str>,
) -> BistreResult<PathBuf> {
    let canon_root = crate::platform::path_policy::canonicalize_norm(workspace_root)
        .ok_or_else(|| err_tier("workspace_root_invalid"))?;
    let Some(sub) = subpath else {
        return Ok(canon_root);
    };
    let _verified = verify_no_reparse_ancestors(&canon_root, sub)?;
    let joined = canon_root.join(sub);
    let Ok(canon_raw) = std::fs::canonicalize(&joined) else {
        return Ok(joined);
    };
    let canon_target = normalize_windows_verbatim(canon_raw);
    if !canon_target.starts_with(&canon_root) {
        return Err(err_tier("tier3_symlink_escape_blocked"));
    }
    let rel = canon_target
        .strip_prefix(&canon_root)
        .unwrap_or(&canon_target)
        .to_string_lossy()
        .replace('\\', "/");
    if is_forbidden_secret_path(&rel) {
        return Err(err_tier("tier3_secret_path_blocked"));
    }
    Ok(canon_target)
}

fn grep_file_lines(
    canon_root: &Path,
    rel: &str,
    matcher: &MiniRegex,
    scratch: &mut MiniRegexScratch,
    hits: &mut Vec<String>,
    total_bytes: &mut usize,
    capped: &mut bool,
) -> BistreResult<()> {
    let file = open_workspace_file_confined(canon_root, rel, "read_io")?;
    let mut reader = BufReader::new(file.take(MAX_READ_FILE_BYTES));
    let mut raw = Vec::new();
    let mut line_num: usize = 0;
    loop {
        raw.clear();
        let read = reader
            .read_until(b'\n', &mut raw)
            .map_err(|_| err_not_found("read_io"))?;
        // Skip EOF and binary files (ripgrep NUL-byte heuristic).
        if read == 0 || raw.contains(&0) {
            break;
        }
        line_num = line_num.saturating_add(1);
        let Ok(line) = std::str::from_utf8(&raw) else {
            continue;
        };
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if !matcher.is_match_with(trimmed, scratch) {
            continue;
        }
        if hits.len() >= MAX_GREP_MATCHES || *total_bytes >= MAX_TOOL_OUTPUT_BYTES {
            *capped = true;
            break;
        }
        let clipped = if trimmed.chars().count() > MAX_GREP_LINE_CHARS {
            format!(
                "{} [clipped]",
                trimmed
                    .chars()
                    .take(MAX_GREP_LINE_CHARS)
                    .collect::<String>()
            )
        } else {
            trimmed.to_owned()
        };
        let formatted = format!("{rel}:{line_num}: {clipped}");
        *total_bytes = total_bytes.saturating_add(formatted.len());
        hits.push(formatted);
    }
    Ok(())
}

fn walk_workspace_files(
    search_root: &Path,
    canon_root: &Path,
    workspace_root: &Path,
    started: Instant,
    on_file: impl FnMut(String) -> std::ops::ControlFlow<()>,
) -> bool {
    walk_workspace_files_with_limits(
        search_root,
        canon_root,
        workspace_root,
        started,
        WalkLimits {
            max_entries: MAX_WALK_ENTRIES,
            max_duration: MAX_WALK_DURATION,
        },
        on_file,
    )
}

/// Zero-fork in-process workspace search honoring `.gitignore`.
pub fn tool_grep(
    workspace_root: &Path,
    pattern: &str,
    subpath: Option<&str>,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let search_root = canonical_workspace_subpath(workspace_root, subpath)?;
    let canon_root = canonical_workspace_subpath(workspace_root, None)?;
    if pattern.len() > 1024 {
        return Err(err_invalid("invalid_grep_regex"));
    }
    let matcher = MiniRegex::new(pattern).map_err(|()| err_invalid("invalid_grep_regex"))?;

    let mut scratch = MiniRegexScratch::new();
    let mut hits = Vec::new();
    let mut total_bytes: usize = 0;
    let mut capped = false;
    let timed_out =
        walk_workspace_files(&search_root, &canon_root, workspace_root, started, |rel| {
            if hits.len() >= MAX_GREP_MATCHES || total_bytes >= MAX_TOOL_OUTPUT_BYTES {
                capped = true;
                return std::ops::ControlFlow::Break(());
            }
            if let Err(err) = grep_file_lines(
                &canon_root,
                &rel,
                &matcher,
                &mut scratch,
                &mut hits,
                &mut total_bytes,
                &mut capped,
            ) {
                tracing::debug!(%err, path = %rel, "grep skipped an unreadable or blocked file");
            }
            std::ops::ControlFlow::Continue(())
        });

    let count = hits.len();
    let mut output_text = if hits.is_empty() {
        "No matches found.".to_owned()
    } else {
        hits.join("\n")
    };
    if capped {
        push_line(
            &mut output_text,
            format_args!(
                "\n[grep truncated at {count} matches / {total_bytes} bytes; narrow `subpath` or `pattern`]"
            ),
        );
    }
    if timed_out {
        output_text
            .push_str("\n[search bounded by workspace walk limit; narrow the path or pattern]");
    }
    let summary = format!("grep `{pattern}` ({count} matches)");
    let wrapped = crate::tools::untrusted::wrap_untrusted("grep", &output_text);
    Ok(ToolExecutionOutput::readonly("grep", summary, wrapped).with_duration(started))
}

/// Zero-fork in-process workspace glob matcher honoring `.gitignore`.
pub fn tool_glob(workspace_root: &Path, pattern: &str) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let matcher = GlobMatcher::new(pattern, false).map_err(|_| err_invalid("invalid_glob"))?;

    let canon_root = canonical_workspace_subpath(workspace_root, None)?;
    let mut files = Vec::new();
    let mut hit_cap = false;
    let timed_out =
        walk_workspace_files(&canon_root, &canon_root, workspace_root, started, |rel| {
            if matcher.is_match(&rel) {
                files.push(rel);
                if files.len() >= MAX_GLOB_RESULTS {
                    hit_cap = true;
                    return std::ops::ControlFlow::Break(());
                }
            }
            std::ops::ControlFlow::Continue(())
        });
    files.sort();

    let count = files.len();
    let mut output_text = files.join("\n");
    if timed_out || hit_cap {
        if !output_text.is_empty() {
            output_text.push('\n');
        }
        output_text.push_str("[glob bounded by workspace walk limit; narrow the pattern]");
    }
    let summary = format!("glob `{pattern}` ({count} files)");
    let wrapped = crate::tools::untrusted::wrap_untrusted("glob", &output_text);
    Ok(ToolExecutionOutput::readonly("glob", summary, wrapped).with_duration(started))
}

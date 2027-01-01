//! Git diff resolution for `@diff` context mentions.

use std::path::{Path, PathBuf};
#[cfg(feature = "desktop-host")]
use std::time::Duration;

use bistre_protocol::{ContextMentionKind, ResolvedContextItem};

use super::{MAX_RESOLVED_BYTES, clip_utf8, error_item};
use crate::tools::secret_paths::is_forbidden_secret_path;
use crate::tools::untrusted::wrap_untrusted;
#[cfg(feature = "desktop-host")]
use bistre_platform::process_util::{no_window_command, run_bounded};

#[cfg(feature = "desktop-host")]
const DIFF_TIMEOUT: Duration = Duration::from_secs(5);

pub(super) async fn resolve_diff(roots: &[PathBuf], target: &str) -> ResolvedContextItem {
    if roots.is_empty() {
        return error_item(ContextMentionKind::Diff, target, "no_workspace_root");
    }
    let clean = target.trim();
    let is_staged = matches!(clean, "staged" | "--staged" | "--cached");
    if clean.is_empty() || is_staged {
        return resolve_workspace_diffs(roots, clean, is_staged).await;
    }
    if !clean.starts_with('-') && is_forbidden_secret_path(clean) {
        return error_item(ContextMentionKind::Diff, clean, "forbidden_secret_path");
    }
    if let Some((root, sub)) = match_diff_root_target(roots, clean) {
        if let Some(rel) = sub
            && is_forbidden_secret_path(rel)
        {
            return error_item(ContextMentionKind::Diff, clean, "forbidden_secret_path");
        }
        return run_single_root_diff(root, clean, false, sub).await;
    }
    let mut first_ok: Option<ResolvedContextItem> = None;
    let mut first_err: Option<ResolvedContextItem> = None;
    for root in roots {
        let item = run_single_root_diff(root, clean, false, Some(clean)).await;
        if item.ok {
            if !item.content.contains("(no uncommitted diff)") {
                return item;
            }
            if first_ok.is_none() {
                first_ok = Some(item);
            }
        } else if first_err.is_none() {
            first_err = Some(item);
        }
    }
    first_ok
        .or(first_err)
        .unwrap_or_else(|| error_item(ContextMentionKind::Diff, clean, "no_workspace_root"))
}

fn match_diff_root_target<'a>(
    roots: &'a [PathBuf],
    clean: &'a str,
) -> Option<(&'a Path, Option<&'a str>)> {
    if roots.len() <= 1 {
        return None;
    }
    let trimmed = clean.trim_start_matches("./");
    for root in roots {
        let Some(name) = root.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if trimmed == name {
            return Some((root.as_path(), None));
        }
        if let Some((head, tail)) = trimmed.split_once(['/', '\\'])
            && head == name
            && !tail.is_empty()
        {
            return Some((root.as_path(), Some(tail)));
        }
    }
    None
}

async fn resolve_workspace_diffs(
    roots: &[PathBuf],
    clean: &str,
    staged: bool,
) -> ResolvedContextItem {
    let mut sections = Vec::new();
    let mut any_ok = false;
    let mut first_err: Option<String> = None;
    for root in roots {
        match run_git_diff_stdout(root, staged, None).await {
            Ok(stdout) => {
                any_ok = true;
                if !stdout.trim().is_empty() {
                    if roots.len() > 1 {
                        let name = root
                            .file_name()
                            .and_then(|n| n.to_str())
                            .unwrap_or("workspace");
                        sections.push(format!("# {name}\n{stdout}"));
                    } else {
                        sections.push(stdout);
                    }
                }
            }
            Err(detail) => {
                if first_err.is_none() {
                    first_err = Some(detail);
                }
            }
        }
    }
    if !any_ok {
        return error_item(
            ContextMentionKind::Diff,
            clean,
            first_err.as_deref().unwrap_or("git_diff_failed"),
        );
    }
    let body = if sections.is_empty() {
        "(no uncommitted diff)".to_owned()
    } else {
        sections.join("\n\n")
    };
    build_diff_item(clean, &body)
}

async fn run_single_root_diff(
    root: &Path,
    clean: &str,
    staged: bool,
    path_arg: Option<&str>,
) -> ResolvedContextItem {
    match run_git_diff_stdout(root, staged, path_arg).await {
        Ok(raw) => {
            let body = if raw.trim().is_empty() {
                "(no uncommitted diff)".to_owned()
            } else {
                raw
            };
            build_diff_item(clean, &body)
        }
        Err(detail) => error_item(ContextMentionKind::Diff, clean, &detail),
    }
}

#[cfg(not(feature = "desktop-host"))]
async fn run_git_diff_stdout(
    _root: &Path,
    _staged: bool,
    _path_arg: Option<&str>,
) -> Result<String, String> {
    std::future::ready(Err("desktop_host_required".to_owned())).await
}

#[cfg(feature = "desktop-host")]
async fn run_git_diff_stdout(
    root: &Path,
    staged: bool,
    path_arg: Option<&str>,
) -> Result<String, String> {
    let mut cmd = no_window_command("git");
    cmd.current_dir(root);
    cmd.arg("diff");
    cmd.arg("--no-color");
    if staged {
        cmd.arg("--cached");
    } else if let Some(path) = path_arg
        && !path.is_empty()
        && !path.starts_with('-')
    {
        cmd.arg("--");
        cmd.arg(path);
    }
    let out = run_bounded(cmd, DIFF_TIMEOUT).await.map_err(|err| {
        err.detail_code
            .unwrap_or_else(|| err.key.as_key().to_owned())
    })?;
    if !out.status.success() {
        return Err("git_diff_failed".to_owned());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn build_diff_item(clean: &str, body: &str) -> ResolvedContextItem {
    let (clipped, truncated) = clip_utf8(body, MAX_RESOLVED_BYTES);
    ResolvedContextItem {
        kind: ContextMentionKind::Diff,
        target: clean.to_owned(),
        label: if clean.is_empty() {
            "@diff".to_owned()
        } else {
            format!("@diff:{clean}")
        },
        content: wrap_untrusted("git_diff", clipped),
        truncated,
        ok: true,
        error_detail: None,
    }
}

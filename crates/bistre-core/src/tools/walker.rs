//! Bounded recursive workspace walker honoring nested `.gitignore` files, symlink/reparse
//! confinement, hidden-file exclusion, and secret-path filtering (replacing `ignore`).

use std::io::Read as _;
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use bistre_crypto::fs_confinement::is_path_reparse_or_symlink;

use crate::tools::glob::GlobMatcher;
use crate::tools::secret_paths::is_forbidden_secret_path;

/// Maximum bytes read from a single `.gitignore` file.
const MAX_GITIGNORE_BYTES: u64 = 256 * 1024;
/// Maximum rules parsed from a single `.gitignore` file.
const MAX_GITIGNORE_RULES_PER_FILE: usize = 4_096;
/// Maximum directory recursion depth to guard the call stack on adversarial trees.
const MAX_WALK_DEPTH: usize = 64;

/// Entry-count and wall-clock bounds for a workspace traversal.
#[derive(Debug, Clone, Copy)]
pub(crate) struct WalkLimits {
    pub(crate) max_entries: usize,
    pub(crate) max_duration: Duration,
}

#[derive(Debug, Clone)]
struct GitignoreRule {
    matcher: GlobMatcher,
    negated: bool,
    dir_only: bool,
    rooted: bool,
}

#[derive(Debug, Clone)]
struct GitignoreScope {
    base_rel: String,
    rules: Vec<GitignoreRule>,
}

struct WalkState<'a> {
    canon_root: &'a Path,
    workspace_root: &'a Path,
    started: Instant,
    limits: WalkLimits,
    visited_entries: usize,
    capped: bool,
    scopes: Vec<GitignoreScope>,
    on_file: &'a mut dyn FnMut(String) -> ControlFlow<()>,
}

/// Recursively walks `search_root` under `canon_root`, skipping hidden entries, symlinks/reparse
/// points, `.gitignore` matches, and forbidden secret paths.
///
/// Returns `true` when traversal stopped early because `limits` were exceeded.
pub(crate) fn walk_workspace_files_with_limits(
    search_root: &Path,
    canon_root: &Path,
    workspace_root: &Path,
    started: Instant,
    limits: WalkLimits,
    mut on_file: impl FnMut(String) -> ControlFlow<()>,
) -> bool {
    walk_workspace_files_dyn(
        search_root,
        canon_root,
        workspace_root,
        started,
        limits,
        &mut on_file,
    )
}

fn walk_workspace_files_dyn(
    search_root: &Path,
    canon_root: &Path,
    workspace_root: &Path,
    started: Instant,
    limits: WalkLimits,
    on_file: &mut dyn FnMut(String) -> ControlFlow<()>,
) -> bool {
    let scopes = load_ancestor_gitignores(canon_root, search_root);
    let mut state = WalkState {
        canon_root,
        workspace_root,
        started,
        limits,
        visited_entries: 0,
        capped: false,
        scopes,
        on_file,
    };
    match walk_dir(&mut state, search_root, 0) {
        ControlFlow::Continue(()) | ControlFlow::Break(()) => {}
    }
    state.capped
}

fn walk_dir(state: &mut WalkState<'_>, dir: &Path, depth: usize) -> ControlFlow<()> {
    if depth > MAX_WALK_DEPTH {
        return ControlFlow::Continue(());
    }
    if state.started.elapsed() >= state.limits.max_duration {
        state.capped = true;
        return ControlFlow::Break(());
    }

    let dir_rel = relative_slash_path(dir, state.canon_root, state.workspace_root);
    let pushed_scope = if let Some(scope) = load_gitignore_scope(dir, &dir_rel) {
        state.scopes.push(scope);
        true
    } else {
        false
    };

    let flow = walk_dir_entries(state, dir, depth);

    if pushed_scope {
        state.scopes.pop();
    }
    flow
}

fn walk_dir_entries(state: &mut WalkState<'_>, dir: &Path, depth: usize) -> ControlFlow<()> {
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return ControlFlow::Continue(());
    };
    let mut entries: Vec<(std::ffi::OsString, PathBuf, std::fs::FileType)> = Vec::new();
    for entry in read_dir.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        entries.push((entry.file_name(), entry.path(), ft));
    }
    bistre_protocol::sort_by_thin(&mut entries, &mut |a, b| a.0.cmp(&b.0));

    for (name, path, ft) in entries {
        state.visited_entries = state.visited_entries.saturating_add(1);
        if state.visited_entries > state.limits.max_entries
            || state.started.elapsed() >= state.limits.max_duration
        {
            state.capped = true;
            return ControlFlow::Break(());
        }
        if name.to_string_lossy().starts_with('.') {
            continue;
        }
        if ft.is_symlink() || !matches!(is_path_reparse_or_symlink(&path), Ok(false)) {
            continue;
        }
        let rel = relative_slash_path(&path, state.canon_root, state.workspace_root);
        if is_forbidden_secret_path(&rel) {
            continue;
        }
        let is_dir = ft.is_dir();
        if is_ignored(&state.scopes, &rel, is_dir) {
            continue;
        }
        if is_dir {
            walk_dir(state, &path, depth + 1)?;
        } else {
            (state.on_file)(rel)?;
        }
    }
    ControlFlow::Continue(())
}

fn relative_slash_path(path: &Path, canon_root: &Path, workspace_root: &Path) -> String {
    path.strip_prefix(canon_root)
        .or_else(|_| path.strip_prefix(workspace_root))
        .unwrap_or(path)
        .to_string_lossy()
        .replace('\\', "/")
}

fn load_ancestor_gitignores(canon_root: &Path, search_root: &Path) -> Vec<GitignoreScope> {
    let mut scopes = Vec::new();
    let Ok(rel) = search_root.strip_prefix(canon_root) else {
        return scopes;
    };
    let mut cur = canon_root.to_path_buf();
    let mut cur_rel = String::new();
    let components: Vec<_> = rel.components().collect();
    if components.is_empty() {
        return scopes;
    }
    if let Some(scope) = load_gitignore_scope(&cur, &cur_rel) {
        scopes.push(scope);
    }
    // Load intermediate ancestors strictly between canon_root and search_root.
    for comp in components.iter().take(components.len().saturating_sub(1)) {
        cur.push(comp);
        if !cur_rel.is_empty() {
            cur_rel.push('/');
        }
        cur_rel.push_str(&comp.as_os_str().to_string_lossy());
        if let Some(scope) = load_gitignore_scope(&cur, &cur_rel) {
            scopes.push(scope);
        }
    }
    scopes
}

fn load_gitignore_scope(dir: &Path, base_rel: &str) -> Option<GitignoreScope> {
    let gi_path = dir.join(".gitignore");
    if !matches!(is_path_reparse_or_symlink(&gi_path), Ok(false)) {
        return None;
    }
    let Ok(file) = std::fs::File::open(&gi_path) else {
        return None;
    };
    let mut buf = Vec::new();
    if file
        .take(MAX_GITIGNORE_BYTES)
        .read_to_end(&mut buf)
        .is_err()
    {
        return None;
    }
    let text = String::from_utf8_lossy(&buf);
    let mut rules = Vec::new();
    for line in text.lines() {
        if rules.len() >= MAX_GITIGNORE_RULES_PER_FILE {
            break;
        }
        if let Some(rule) = parse_gitignore_line(line) {
            rules.push(rule);
        }
    }
    if rules.is_empty() {
        None
    } else {
        Some(GitignoreScope {
            base_rel: base_rel.to_owned(),
            rules,
        })
    }
}

fn parse_gitignore_line(raw: &str) -> Option<GitignoreRule> {
    let line = strip_unescaped_trailing_spaces(raw.trim_end_matches('\r'));
    if line.is_empty() || line.starts_with('#') {
        return None;
    }
    let (negated, rest) = match line.strip_prefix('!') {
        Some(after) => (true, after),
        None => (false, line),
    };
    let (dir_only, rest) = match rest.strip_suffix('/') {
        Some(before) => (true, before),
        None => (false, rest),
    };
    let (leading_slash, pat) = match rest.strip_prefix('/') {
        Some(after) => (true, after),
        None => (false, rest),
    };
    if pat.is_empty() {
        return None;
    }
    let rooted = leading_slash || pat.contains('/');
    let Ok(matcher) = GlobMatcher::new(pat, true) else {
        return None;
    };
    Some(GitignoreRule {
        matcher,
        negated,
        dir_only,
        rooted,
    })
}

fn strip_unescaped_trailing_spaces(s: &str) -> &str {
    let bytes = s.as_bytes();
    let mut end = bytes.len();
    while end > 0 && bytes.get(end - 1) == Some(&b' ') {
        let mut backslashes = 0_usize;
        let mut check = end - 1;
        while check > 0 && bytes.get(check - 1) == Some(&b'\\') {
            backslashes += 1;
            check -= 1;
        }
        if backslashes % 2 == 1 {
            break;
        }
        end -= 1;
    }
    s.get(..end).unwrap_or(s)
}

fn is_ignored(scopes: &[GitignoreScope], rel: &str, is_dir: bool) -> bool {
    let mut ignored = false;
    for scope in scopes {
        let scope_rel = if scope.base_rel.is_empty() {
            rel
        } else if let Some(rest) = rel
            .strip_prefix(scope.base_rel.as_str())
            .and_then(|r| r.strip_prefix('/'))
        {
            rest
        } else {
            continue;
        };
        let basename = scope_rel.rsplit('/').next().unwrap_or(scope_rel);
        for rule in &scope.rules {
            if rule.dir_only && !is_dir {
                continue;
            }
            let target = if rule.rooted { scope_rel } else { basename };
            if rule.matcher.is_match(target) {
                ignored = !rule.negated;
            }
        }
    }
    ignored
}

#[cfg(test)]
#[path = "walker_tests.rs"]
mod tests;

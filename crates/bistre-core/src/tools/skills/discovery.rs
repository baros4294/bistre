//! Workspace, user-global, and thread-scoped skill and instruction discovery.

use std::cmp::Ordering;
#[cfg(feature = "desktop-host")]
use std::collections::HashSet;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, normalize_windows_verbatim};
use bistre_protocol::BistreResult;
#[cfg(feature = "desktop-host")]
use cap_std::ambient_authority;
#[cfg(feature = "desktop-host")]
use cap_std::fs::Dir;

use super::SkillIndexEntry;
use super::frontmatter::parse_skill_frontmatter;
#[cfg(feature = "desktop-host")]
use super::fs::has_reparse_component;
use super::fs::{load_skill_body, read_confined_utf8_capped, relative_skill_path};
use crate::tools::secret_paths::is_forbidden_secret_path;

/// Maximum frontmatter discovery read per `SKILL.md` (`64 KiB`, `D1-01`).
const MAX_SKILL_DISCOVERY_BYTES: u64 = 64 * 1024;
/// Maximum indexed skills per workspace.
const MAX_INDEXED_SKILLS: usize = 64;

/// Workspace skill folders scanned in deterministic precedence order.
#[cfg(feature = "desktop-host")]
const WORKSPACE_SKILL_DIRS: &[&str] = &[
    ".agents/skills",
    "skills",
    ".claude/skills",
    concat!(".open", "code/skills"),
];

/// Opt-in user-global skill folders under `$HOME`, scanned in deterministic order.
#[cfg(feature = "desktop-host")]
const USER_GLOBAL_SKILL_DIRS: &[&str] = &[
    ".agents/skills",
    ".claude/skills",
    concat!(".open", "code/skills"),
];

#[cfg(feature = "desktop-host")]
fn discover_skills_under(root: &Path, subdirs: &[&str]) -> Vec<SkillIndexEntry> {
    let Ok(canon) = std::fs::canonicalize(root).map(normalize_windows_verbatim) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    let mut seen = HashSet::new();
    for rel_sub in subdirs {
        let rel_path = Path::new(rel_sub);
        if !has_reparse_component(&canon, rel_path) {
            for entry in discover_skills_in(&canon.join(rel_path)) {
                if seen.insert(entry.name.clone()) {
                    found.push(entry);
                }
            }
        }
    }
    bistre_protocol::sort_by_thin(&mut found, &mut cmp_skill_by_name);
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

/// Scans all supported workspace skill folders inside `workspace_root`, returning
/// deterministically deduplicated frontmatter entries without following symlinks or loading bodies.
#[cfg(feature = "desktop-host")]
pub fn discover_workspace_skills(workspace_root: &Path) -> Vec<SkillIndexEntry> {
    discover_skills_under(workspace_root, WORKSPACE_SKILL_DIRS)
}

/// Scans opt-in user-global skill directories under `home_dir` with deterministic deduplication
/// and handle confinement.
#[cfg(feature = "desktop-host")]
#[must_use]
pub fn discover_user_global_skills(home_dir: &Path) -> Vec<SkillIndexEntry> {
    discover_skills_under(home_dir, USER_GLOBAL_SKILL_DIRS)
}

/// Returns existing, non-reparse user-global skill root directories when external user dirs are
/// explicitly enabled.
#[cfg(feature = "desktop-host")]
fn user_global_skill_roots(
    storage: &bistre_storage::StorageHandle,
    home_dir: Option<&Path>,
) -> Vec<PathBuf> {
    if !crate::tools::rules::external_user_dirs_enabled(storage) {
        return Vec::new();
    }
    let Some(home) = home_dir else {
        return Vec::new();
    };
    let Ok(canon_home) = std::fs::canonicalize(home).map(normalize_windows_verbatim) else {
        return Vec::new();
    };
    USER_GLOBAL_SKILL_DIRS
        .iter()
        .filter_map(|rel_sub| {
            let rel_path = Path::new(rel_sub);
            let abs = canon_home.join(rel_path);
            (!has_reparse_component(&canon_home, rel_path)
                && std::fs::symlink_metadata(&abs).is_ok_and(|m| m.is_dir()))
            .then_some(abs)
        })
        .collect()
}

/// Whether opt-in user-global skill directories contain at least one indexed skill.
#[cfg(feature = "desktop-host")]
pub(crate) fn user_global_has_any_skills(storage: &bistre_storage::StorageHandle) -> bool {
    if !crate::tools::rules::external_user_dirs_enabled(storage) {
        return false;
    }
    crate::tools::rules::resolve_user_home_dir()
        .is_some_and(|home| !discover_user_global_skills(&home).is_empty())
}

#[cfg(feature = "desktop-host")]
fn list_dir_entry_names(canon_dir: &Path, limit: usize) -> Vec<std::ffi::OsString> {
    let Ok(cap_dir) = Dir::open_ambient_dir(canon_dir, ambient_authority()) else {
        return Vec::new();
    };
    let Ok(entries) = cap_dir.entries() else {
        return Vec::new();
    };
    entries
        .flatten()
        .take(limit)
        .map(|entry| entry.file_name())
        .collect()
}

#[cfg(not(feature = "desktop-host"))]
fn list_dir_entry_names(canon_dir: &Path, limit: usize) -> Vec<std::ffi::OsString> {
    let Ok(entries) = std::fs::read_dir(canon_dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .take(limit)
        .map(|entry| entry.file_name())
        .collect()
}

/// The skills in `dir` (`<dir>/<folder>/SKILL.md`), at most `MAX_INDEXED_SKILLS`, sorted by
/// name. A missing folder has none; symlinks, junctions, hardlinks, and secrets are skipped.
pub fn discover_skills_in(dir: &Path) -> Vec<SkillIndexEntry> {
    const MAX_SCAN_ENTRIES: usize = 512;
    let mut found = Vec::new();
    let Ok(canon_dir) = std::fs::canonicalize(dir).map(normalize_windows_verbatim) else {
        return found;
    };
    for name_os in list_dir_entry_names(&canon_dir, MAX_SCAN_ENTRIES) {
        let name_str = name_os.to_string_lossy();
        if name_str.starts_with('.') || is_forbidden_secret_path(&name_str) {
            continue;
        }
        let child_path = canon_dir.join(&name_os);
        if is_path_reparse_or_symlink(&child_path).unwrap_or(true) {
            continue;
        }
        let rel = PathBuf::from(&name_os).join("SKILL.md");
        let Some((raw, _)) = read_confined_utf8_capped(&canon_dir, &rel, MAX_SKILL_DISCOVERY_BYTES)
        else {
            continue;
        };
        let (name, description) = parse_skill_frontmatter(&raw, &name_str);
        found.push(SkillIndexEntry {
            name,
            description,
            path: canon_dir.join(&rel).display().to_string(),
        });
    }
    bistre_protocol::sort_by_thin(&mut found, &mut cmp_skill_by_name);
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

fn cmp_skill_by_name(a: &SkillIndexEntry, b: &SkillIndexEntry) -> Ordering {
    a.name.cmp(&b.name)
}

/// Discovers static workspace-level instruction files (`AGENTS.md`, `CLAUDE.md`,
/// `AGENTS.override.md`, `CLAUDE.local.md`, and unconditional `.claude/rules/*.md`) in
/// deterministic order, refusing symlinks/junctions/hardlinks and capping reads at 64 KiB.
#[cfg(feature = "desktop-host")]
pub fn discover_workspace_instructions(workspace_root: &Path) -> Vec<(PathBuf, String)> {
    crate::tools::rules::discover_workspace_static_instructions(workspace_root)
}

#[cfg(feature = "desktop-host")]
fn discover_all_skills_entries_with_home(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
    data_dir: Option<&Path>,
    home_dir: Option<&Path>,
) -> Vec<SkillIndexEntry> {
    let mut all = Vec::new();
    let mut seen = HashSet::new();
    let mut push_unique = |entries: Vec<SkillIndexEntry>| {
        for entry in entries {
            if seen.insert(entry.name.to_ascii_lowercase()) {
                all.push(entry);
            }
        }
    };
    for root in workspace_roots {
        push_unique(discover_workspace_skills(root));
    }
    for user_root in user_global_skill_roots(storage, home_dir) {
        push_unique(discover_skills_in(&user_root));
    }
    if let Some(dir) = data_dir {
        push_unique(discover_skills_in(&dir.join("skills")));
    }
    all
}

#[cfg(feature = "desktop-host")]
pub(super) fn discover_all_skills_entries(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
) -> Vec<SkillIndexEntry> {
    let home = crate::tools::rules::resolve_user_home_dir();
    discover_all_skills_entries_with_home(storage, workspace_roots, None, home.as_deref())
}

#[cfg(feature = "desktop-host")]
fn allowed_skill_roots_for_thread(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    home_dir: Option<&Path>,
) -> Vec<PathBuf> {
    let mut roots = crate::agent_context::workspace_roots_for(storage, thread_id);
    roots.extend(user_global_skill_roots(storage, home_dir));
    roots.push(data_dir.join("skills"));
    roots
}

#[cfg(feature = "desktop-host")]
pub(super) fn discover_skills_for_thread_with_home(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    home_dir: Option<&Path>,
) -> Vec<SkillIndexEntry> {
    let workspace_roots = crate::agent_context::workspace_roots_for(storage, thread_id);
    discover_all_skills_entries_with_home(storage, &workspace_roots, Some(data_dir), home_dir)
}

/// Discovers skills for `thread_id` across mounted workspace roots, opt-in user-global roots,
/// and installed app skills (`data_dir/skills`) in deterministic precedence order.
#[cfg(feature = "desktop-host")]
pub(crate) fn discover_skills_for_thread(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
) -> Vec<SkillIndexEntry> {
    let home = crate::tools::rules::resolve_user_home_dir();
    discover_skills_for_thread_with_home(storage, data_dir, thread_id, home.as_deref())
}

/// Discovers installed app skills (`data_dir/skills`) on non-desktop builds.
#[cfg(not(feature = "desktop-host"))]
pub(crate) fn discover_skills_for_thread(
    _storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    _thread_id: Option<&str>,
) -> Vec<SkillIndexEntry> {
    discover_skills_in(&data_dir.join("skills"))
}

#[cfg(feature = "desktop-host")]
pub(super) fn load_skill_body_for_thread_with_home(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    skill_path: &Path,
    home_dir: Option<&Path>,
) -> BistreResult<String> {
    let allowed_roots = allowed_skill_roots_for_thread(storage, data_dir, thread_id, home_dir);
    let mut saw_not_found = false;
    for root in &allowed_roots {
        let Ok(canon_root) = std::fs::canonicalize(root).map(normalize_windows_verbatim) else {
            continue;
        };
        if relative_skill_path(root, &canon_root, skill_path).is_none() {
            continue;
        }
        match load_skill_body(root, skill_path) {
            Ok(body) => return Ok(body),
            Err(err) if err.key == bistre_protocol::DiagnosticKey::StorageNotFound => {
                saw_not_found = true;
            }
            Err(err) => return Err(err),
        }
    }
    if saw_not_found {
        Err(crate::tool_spill::err_not_found("skill_not_found"))
    } else {
        Err(crate::tool_spill::err_path_denied(
            "skill_outside_allowed_roots",
        ))
    }
}

/// Loads a `SKILL.md` body confined to the thread's allowed roots (mounted workspace roots,
/// enabled user-global roots, or `data_dir/skills`).
#[cfg(feature = "desktop-host")]
pub(crate) fn load_skill_body_for_thread(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    skill_path: &Path,
) -> BistreResult<String> {
    let home = crate::tools::rules::resolve_user_home_dir();
    load_skill_body_for_thread_with_home(storage, data_dir, thread_id, skill_path, home.as_deref())
}

/// Loads a `SKILL.md` body confined to `data_dir/skills` on non-desktop builds.
#[cfg(not(feature = "desktop-host"))]
pub(crate) fn load_skill_body_for_thread(
    _storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    _thread_id: Option<&str>,
    skill_path: &Path,
) -> BistreResult<String> {
    let root = data_dir.join("skills");
    let Ok(canon_root) = std::fs::canonicalize(&root).map(normalize_windows_verbatim) else {
        return Err(crate::tool_spill::err_path_denied(
            "skill_outside_allowed_roots",
        ));
    };
    if relative_skill_path(&root, &canon_root, skill_path).is_none() {
        return Err(crate::tool_spill::err_path_denied(
            "skill_outside_allowed_roots",
        ));
    }
    load_skill_body(&root, skill_path)
}

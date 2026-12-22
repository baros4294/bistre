//! Progressive-disclosure `SKILL.md` frontmatter indexer and `AGENTS.md` workspace discovery.
//!
//! Only lightweight YAML frontmatter (`name` + `description`) is indexed at startup so context
//! stays tiny; full `SKILL.md` instructions load strictly on demand when activated. Every read is
//! handle-confined to the target directory, refuses symlinks/junctions/hardlinks, enforces
//! `is_forbidden_secret_path`, and bounds bytes with `Read::take` (`3D-P0-1` / `D1-01`).

use std::io::Read as _;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, is_path_reparse_or_symlink, normalize_windows_verbatim,
    open_confined,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use serde::{Deserialize, Serialize};

use crate::tools::secret_paths::is_forbidden_secret_path;

const MAX_SKILL_BODY_BYTES: usize = 128 * 1024;
/// Maximum frontmatter discovery read per `SKILL.md` (`64 KiB`, `D1-01`).
const MAX_SKILL_DISCOVERY_BYTES: u64 = 64 * 1024;
/// Maximum workspace instruction file read (`64 KiB`, `D1-01`).
pub(crate) const MAX_INSTRUCTION_READ_BYTES: u64 = 64 * 1024;
/// Maximum indexed skills per workspace.
const MAX_INDEXED_SKILLS: usize = 64;

/// Workspace skill folders scanned in deterministic precedence order.
pub(crate) const WORKSPACE_SKILL_DIRS: &[&str] = &[
    ".agents/skills",
    "skills",
    ".claude/skills",
    concat!(".open", "code/skills"),
];

/// Opt-in user-global skill folders under `$HOME`, scanned in deterministic order.
pub(crate) const USER_GLOBAL_SKILL_DIRS: &[&str] = &[
    ".agents/skills",
    ".claude/skills",
    concat!(".open", "code/skills"),
];

/// Compact metadata entry indexed from `SKILL.md` YAML frontmatter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkillIndexEntry {
    pub name: String,
    pub description: String,
    pub path: String,
}

pub(crate) fn read_confined_utf8_capped(
    root: &Path,
    rel: &Path,
    max_bytes: u64,
) -> Option<(String, bool)> {
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) {
        return None;
    }
    let (file, verified_rel) = match open_confined(root, rel, ConfinedOpen::Read) {
        Ok(pair) => pair,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::debug!(error = %err, path = %rel_str, "confined skill read skipped");
            }
            return None;
        }
    };
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str) {
        return None;
    }
    let Ok(meta) = file.metadata() else {
        return None;
    };
    if !meta.is_file() || !file_link_count(&file).is_ok_and(|n| n <= 1) {
        return None;
    }
    let mut raw = Vec::new();
    let mut limited = file.take(max_bytes.saturating_add(1));
    if limited.read_to_end(&mut raw).is_err() {
        return None;
    }
    let limit = usize::try_from(max_bytes).unwrap_or(usize::MAX);
    let truncated = raw.len() > limit;
    if truncated {
        raw.truncate(limit);
    }
    match String::from_utf8(raw) {
        Ok(text) => Some((text, truncated)),
        Err(err) => {
            let valid = err.utf8_error().valid_up_to();
            let bytes = err.into_bytes();
            let slice = bytes.get(..valid)?;
            match String::from_utf8(slice.to_vec()) {
                Ok(s) => Some((s, true)),
                Err(_) => None,
            }
        }
    }
}

/// Scans all supported workspace skill folders inside `workspace_root`, returning
/// deterministically deduplicated frontmatter entries without following symlinks or loading bodies.
pub fn discover_workspace_skills(workspace_root: &Path) -> Vec<SkillIndexEntry> {
    let Ok(canon_ws) = std::fs::canonicalize(workspace_root).map(normalize_windows_verbatim) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for rel_sub in WORKSPACE_SKILL_DIRS {
        let rel_path = Path::new(rel_sub);
        if has_reparse_component(&canon_ws, rel_path) {
            continue;
        }
        found.extend(discover_skills_in(&canon_ws.join(rel_path)));
    }
    found.sort_by(|a, b| a.name.cmp(&b.name));
    found.dedup_by(|a, b| a.name == b.name);
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

/// Scans opt-in user-global skill directories under `home_dir` with deterministic deduplication
/// and handle confinement.
#[must_use]
pub fn discover_user_global_skills(home_dir: &Path) -> Vec<SkillIndexEntry> {
    let Ok(canon_home) = std::fs::canonicalize(home_dir).map(normalize_windows_verbatim) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for rel_sub in USER_GLOBAL_SKILL_DIRS {
        let rel_path = Path::new(rel_sub);
        if has_reparse_component(&canon_home, rel_path) {
            continue;
        }
        found.extend(discover_skills_in(&canon_home.join(rel_path)));
    }
    found.sort_by(|a, b| a.name.cmp(&b.name));
    found.dedup_by(|a, b| a.name == b.name);
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

/// Returns existing, non-reparse user-global skill root directories when external user dirs are
/// explicitly enabled.
pub(crate) fn user_global_skill_roots(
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
            if has_reparse_component(&canon_home, rel_path) {
                return None;
            }
            let abs = canon_home.join(rel_path);
            std::fs::symlink_metadata(&abs)
                .is_ok_and(|m| m.is_dir())
                .then_some(abs)
        })
        .collect()
}

/// Whether opt-in user-global skill directories contain at least one indexed skill.
pub(crate) fn user_global_has_any_skills(storage: &bistre_storage::StorageHandle) -> bool {
    if !crate::tools::rules::external_user_dirs_enabled(storage) {
        return false;
    }
    crate::tools::rules::resolve_user_home_dir()
        .is_some_and(|home| !discover_user_global_skills(&home).is_empty())
}

pub(crate) fn has_reparse_component(base: &Path, rel: &Path) -> bool {
    let mut cur = base.to_path_buf();
    for comp in rel.components() {
        cur.push(comp.as_os_str());
        match is_path_reparse_or_symlink(&cur) {
            Ok(false) => {}
            Ok(true) | Err(_) => return true,
        }
    }
    false
}

/// The skills in `dir` (`<dir>/<folder>/SKILL.md`), at most `MAX_INDEXED_SKILLS`, sorted by
/// name. A missing folder has none; symlinks, junctions, hardlinks, and secrets are skipped.
pub fn discover_skills_in(dir: &Path) -> Vec<SkillIndexEntry> {
    const MAX_SCAN_ENTRIES: usize = 512;
    let mut found = Vec::new();
    let Ok(canon_dir) = std::fs::canonicalize(dir).map(normalize_windows_verbatim) else {
        return found;
    };
    let Ok(cap_dir) = Dir::open_ambient_dir(&canon_dir, ambient_authority()) else {
        return found;
    };
    let Ok(entries) = cap_dir.entries() else {
        return found;
    };
    for entry in entries.flatten().take(MAX_SCAN_ENTRIES) {
        let name_os = entry.file_name();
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
            path: dir.join(&rel).display().to_string(),
        });
    }
    found.sort_by(|a, b| a.name.cmp(&b.name));
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

fn relative_skill_path(
    workspace_root: &Path,
    canon_root: &Path,
    skill_path: &Path,
) -> Option<PathBuf> {
    if !skill_path.is_absolute() {
        return Some(skill_path.to_path_buf());
    }
    let norm_skill = normalize_windows_verbatim(skill_path.to_path_buf());
    let norm_root = normalize_windows_verbatim(workspace_root.to_path_buf());
    match norm_skill
        .strip_prefix(canon_root)
        .or_else(|_| norm_skill.strip_prefix(&norm_root))
    {
        Ok(rel) => Some(rel.to_path_buf()),
        Err(_) => None,
    }
}

/// Loads the full `SKILL.md` instruction body on demand (handle-confined, no symlinks/hardlinks,
/// capped at 128 KiB).
/// Formats a workspace instruction file (`AGENTS.md`/`CLAUDE.md`) inside explicit untrusted-data
/// boundary tags (`D1-04`).
#[must_use]
pub(crate) fn format_untrusted_instruction(file_name: &str, text: &str) -> String {
    format!(
        "<untrusted_workspace_file name=\"{file_name}\">\n[Workspace instructions from {file_name}]\n{text}\n</untrusted_workspace_file>"
    )
}

pub fn load_skill_body(workspace_root: &Path, skill_path: &Path) -> BistreResult<String> {
    let denied =
        || BistreError::with_detail(DiagnosticKey::ToolPathDenied, "skill_outside_workspace");
    let canon_root = std::fs::canonicalize(workspace_root)
        .map(normalize_windows_verbatim)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, "workspace_canon"))?;
    let rel = relative_skill_path(workspace_root, &canon_root, skill_path).ok_or_else(denied)?;
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) || rel.file_name().is_none_or(|n| n != "SKILL.md") {
        return Err(denied());
    }
    let (file, verified_rel) =
        open_confined(&canon_root, &rel, ConfinedOpen::Read).map_err(|err| {
            if err.kind() == std::io::ErrorKind::NotFound {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_not_found")
            } else {
                denied()
            }
        })?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str)
        || verified_rel.file_name().is_none_or(|n| n != "SKILL.md")
    {
        return Err(denied());
    }
    if !file.metadata().is_ok_and(|m| m.is_file()) || !file_link_count(&file).is_ok_and(|n| n <= 1)
    {
        return Err(denied());
    }
    let cap = u64::try_from(MAX_SKILL_BODY_BYTES).unwrap_or(u64::MAX);
    let mut raw = Vec::new();
    file.take(cap.saturating_add(1))
        .read_to_end(&mut raw)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_read"))?;
    let truncated = raw.len() > MAX_SKILL_BODY_BYTES;
    if truncated {
        raw.truncate(MAX_SKILL_BODY_BYTES);
    }
    let mut text = match String::from_utf8(raw) {
        Ok(s) => s,
        Err(err) if truncated => {
            let valid = err.utf8_error().valid_up_to();
            let bytes = err.into_bytes();
            let slice = bytes.get(..valid).ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_read")
            })?;
            String::from_utf8(slice.to_vec()).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_read")
            })?
        }
        Err(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::StorageNotFound,
                "skill_read",
            ));
        }
    };
    if truncated {
        text.push_str("\n...[truncated]");
    }
    Ok(text)
}

/// Discovers static workspace-level instruction files (`AGENTS.md`, `CLAUDE.md`,
/// `AGENTS.override.md`, `CLAUDE.local.md`, and unconditional `.claude/rules/*.md`) in
/// deterministic order, refusing symlinks/junctions/hardlinks and capping reads at 64 KiB.
pub fn discover_workspace_instructions(workspace_root: &Path) -> Vec<(PathBuf, String)> {
    crate::tools::rules::discover_workspace_static_instructions(workspace_root)
}

pub(crate) fn parse_skill_frontmatter(raw: &str, fallback_name: &str) -> (String, String) {
    let fm = crate::context::skills::parse_full_frontmatter(raw, fallback_name);
    (fm.name, fm.description)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn a_skill_outside_the_workspace_is_a_path_denial() -> TestResult {
        let ws = tempdir()?;
        let outside = tempdir()?;
        let file = outside.path().join("SKILL.md");
        bistre_protocol::atomic_write_bytes(&file, b"---\nname: x\n---\nbody")?;
        let err = load_skill_body(ws.path(), &file)
            .err()
            .ok_or("must be denied")?;
        assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
        Ok(())
    }

    #[test]
    fn discovers_skill_frontmatter_and_loads_body_on_demand() -> TestResult {
        let dir = tempdir()?;
        let skill_dir = dir.path().join(".agents").join("skills").join("review");
        assert!(std::fs::create_dir_all(&skill_dir).is_ok());
        assert!(
            bistre_protocol::atomic_write_bytes(
                &skill_dir.join("SKILL.md"),
                b"---\nname: code-review\ndescription: Rigorous security & diff review\n---\n# Instructions\nCheck every edge case.\n",
            )
            .is_ok()
        );
        assert!(
            bistre_protocol::atomic_write_bytes(
                &dir.path().join("AGENTS.md"),
                b"# Contract\nNo unwrap.\n",
            )
            .is_ok()
        );

        let indexed = discover_workspace_skills(dir.path());
        assert_eq!(indexed.len(), 1);
        let first = indexed.first().ok_or("missing skill")?;
        assert_eq!(first.name, "code-review");
        assert_eq!(first.description, "Rigorous security & diff review");

        let body = Some(load_skill_body(dir.path(), Path::new(&first.path))?);
        assert!(
            body.as_deref()
                .is_some_and(|b| b.contains("Check every edge case"))
        );

        let agents = discover_workspace_instructions(dir.path());
        assert!(!agents.is_empty(), "expected AGENTS.md");
        Ok(())
    }
}

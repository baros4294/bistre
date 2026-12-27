//! Handle-confined UTF-8 reading, reparse-point/symlink rejection, and path prefix stripping
//! for `SKILL.md` and workspace instruction files.

use std::io::Read as _;
use std::path::{Component, Path, PathBuf};

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, is_path_reparse_or_symlink, normalize_windows_verbatim,
    open_confined,
};
use bistre_protocol::BistreResult;

use crate::tools::secret_paths::is_forbidden_secret_path;

const MAX_SKILL_BODY_BYTES: usize = 128 * 1024;
/// Maximum workspace instruction file read (`64 KiB`, `D1-01`).
#[cfg(feature = "desktop-host")]
pub(crate) const MAX_INSTRUCTION_READ_BYTES: u64 = 64 * 1024;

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

#[cfg(feature = "desktop-host")]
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

fn path_component_eq(a: Component<'_>, b: Component<'_>) -> bool {
    if cfg!(windows) {
        a.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
    } else {
        a == b
    }
}

fn strip_path_prefix(path: &Path, prefix: &Path) -> Option<PathBuf> {
    let path_comps: Vec<_> = path.components().collect();
    let prefix_comps: Vec<_> = prefix.components().collect();
    if path_comps.len() <= prefix_comps.len()
        || !prefix_comps
            .iter()
            .zip(path_comps.iter())
            .all(|(&p, &c)| path_component_eq(p, c))
    {
        return None;
    }
    let mut rel = PathBuf::new();
    for comp in path_comps.iter().skip(prefix_comps.len()) {
        rel.push(comp.as_os_str());
    }
    Some(rel)
}

pub(super) fn relative_skill_path(
    workspace_root: &Path,
    canon_root: &Path,
    skill_path: &Path,
) -> Option<PathBuf> {
    if !skill_path.is_absolute() {
        return Some(skill_path.to_path_buf());
    }
    let norm_skill = normalize_windows_verbatim(skill_path.to_path_buf());
    let norm_root = normalize_windows_verbatim(workspace_root.to_path_buf());
    if let Some(rel) = strip_path_prefix(&norm_skill, canon_root)
        .or_else(|| strip_path_prefix(&norm_skill, &norm_root))
    {
        return Some(rel);
    }
    for anc in norm_skill.ancestors().skip(1) {
        match is_path_reparse_or_symlink(anc) {
            Ok(false) => {}
            Ok(true) | Err(_) => continue,
        }
        let Ok(canon_anc) = std::fs::canonicalize(anc).map(normalize_windows_verbatim) else {
            continue;
        };
        let same_root = canon_anc.components().count() == canon_root.components().count()
            && canon_anc
                .components()
                .zip(canon_root.components())
                .all(|(a, b)| path_component_eq(a, b));
        if same_root {
            return strip_path_prefix(&norm_skill, anc);
        }
    }
    None
}

/// Loads the full `SKILL.md` instruction body on demand (handle-confined, no symlinks/hardlinks,
/// capped at 128 KiB).
pub fn load_skill_body(workspace_root: &Path, skill_path: &Path) -> BistreResult<String> {
    let denied = || crate::tool_spill::err_path_denied("skill_outside_workspace");
    let canon_root = std::fs::canonicalize(workspace_root)
        .map(normalize_windows_verbatim)
        .map_err(|_| crate::tool_spill::err_not_found("workspace_canon"))?;
    let rel = relative_skill_path(workspace_root, &canon_root, skill_path).ok_or_else(denied)?;
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) || rel.file_name().is_none_or(|n| n != "SKILL.md") {
        return Err(denied());
    }
    let (file, verified_rel) =
        open_confined(&canon_root, &rel, ConfinedOpen::Read).map_err(|err| {
            if err.kind() == std::io::ErrorKind::NotFound {
                crate::tool_spill::err_not_found("skill_not_found")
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
        .map_err(|_| crate::tool_spill::err_not_found("skill_read"))?;
    let truncated = raw.len() > MAX_SKILL_BODY_BYTES;
    if truncated {
        raw.truncate(MAX_SKILL_BODY_BYTES);
    }
    let mut text = match String::from_utf8(raw) {
        Ok(s) => s,
        Err(err) if truncated => {
            let valid = err.utf8_error().valid_up_to();
            let bytes = err.into_bytes();
            let slice = bytes
                .get(..valid)
                .ok_or_else(|| crate::tool_spill::err_not_found("skill_read"))?;
            String::from_utf8(slice.to_vec())
                .map_err(|_| crate::tool_spill::err_not_found("skill_read"))?
        }
        Err(_) => {
            return Err(crate::tool_spill::err_not_found("skill_read"));
        }
    };
    if truncated {
        text.push_str("\n...[truncated]");
    }
    Ok(text)
}

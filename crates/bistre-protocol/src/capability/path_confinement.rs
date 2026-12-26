//! Workspace root normalization, Windows prefix handling, and symlink confinement.

use std::path::{Component, Path, PathBuf};

use super::CapabilityError;
#[cfg(any(windows, test))]
use crate::path_utils::strip_windows_verbatim_path;
use crate::path_utils::{
    canonicalize_existing_ancestor, normalize_path_lexical, normalize_windows_verbatim,
};

pub(super) fn normalize_root_lexical(path: &Path) -> PathBuf {
    let stripped = normalize_windows_verbatim(path.to_path_buf());
    normalize_path_lexical(&stripped)
}

pub(super) fn normalize_root(path: &Path) -> PathBuf {
    let lexical = normalize_root_lexical(path);
    normalize_root_lexical(&canonicalize_existing_ancestor(&lexical))
}

pub(super) fn normalize_roots(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::with_capacity(roots.len());
    for root in roots {
        let norm = normalize_root(root);
        if !norm.as_os_str().is_empty() && !out.iter().any(|existing| paths_equal(existing, &norm))
        {
            out.push(norm);
        }
    }
    out
}

#[cfg(any(windows, test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WindowsRootKind {
    Drive(u8),
    Unc,
    RootOnly,
    Relative,
}

#[cfg(any(windows, test))]
fn parse_windows_path(raw: &str) -> Option<(WindowsRootKind, Vec<String>)> {
    let stripped = strip_windows_verbatim_path(PathBuf::from(raw));
    let unified = stripped.to_string_lossy().replace('/', "\\");
    let (kind, rest) = if let Some(unc) = unified.strip_prefix("\\\\") {
        (WindowsRootKind::Unc, unc)
    } else if let [drive, b':', b'\\', ..] = unified.as_bytes()
        && drive.is_ascii_alphabetic()
        && let Some(after) = unified.get(3..)
    {
        (WindowsRootKind::Drive(drive.to_ascii_lowercase()), after)
    } else if let Some(rooted) = unified.strip_prefix('\\') {
        (WindowsRootKind::RootOnly, rooted)
    } else {
        (WindowsRootKind::Relative, unified.as_str())
    };
    let mut segs = Vec::new();
    for seg in rest.split('\\') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return None;
        }
        segs.push(seg.to_owned());
    }
    if kind == WindowsRootKind::Unc && segs.len() < 2 {
        return None;
    }
    Some((kind, segs))
}

#[cfg(any(windows, test))]
pub(super) fn strip_windows_path_prefix(candidate: &str, bound: &str) -> Option<PathBuf> {
    let (cand_kind, cand_segs) = parse_windows_path(candidate)?;
    let (bound_kind, bound_segs) = parse_windows_path(bound)?;
    if cand_kind != bound_kind || cand_segs.len() < bound_segs.len() {
        return None;
    }
    let matches = bound_segs
        .iter()
        .zip(cand_segs.iter())
        .all(|(b, c)| b.eq_ignore_ascii_case(c));
    if !matches {
        return None;
    }
    let mut rel = PathBuf::new();
    for seg in cand_segs.iter().skip(bound_segs.len()) {
        rel.push(seg);
    }
    Some(rel)
}

fn strip_path_prefix(candidate: &Path, bound: &Path) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        strip_windows_path_prefix(&candidate.to_string_lossy(), &bound.to_string_lossy())
    }
    #[cfg(not(windows))]
    {
        match candidate.strip_prefix(bound) {
            Ok(rel) => Some(rel.to_path_buf()),
            Err(_) => None,
        }
    }
}

pub(super) fn paths_equal(a: &Path, b: &Path) -> bool {
    strip_path_prefix(a, b).is_some_and(|rel| rel.as_os_str().is_empty())
}

pub(super) fn path_is_within(candidate: &Path, bound: &Path) -> bool {
    strip_path_prefix(candidate, bound).is_some()
}

pub(super) fn has_path_escape(raw: &str) -> bool {
    raw.contains('\0')
        || raw.starts_with(['/', '\\'])
        || Path::new(raw).is_absolute()
        || Path::new(raw).components().any(|c| {
            matches!(
                c,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        })
        || raw.replace('\\', "/").split('/').any(|seg| seg == "..")
}

fn is_symlink_or_reparse(path: &Path) -> std::io::Result<bool> {
    let meta = std::fs::symlink_metadata(path)?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        Ok(meta.file_type().is_symlink()
            || (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
    }
    #[cfg(not(windows))]
    {
        Ok(meta.file_type().is_symlink())
    }
}

fn relative_via_canonical_ancestor(norm_lex: &Path, canon_bound: &Path) -> Option<PathBuf> {
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = norm_lex;
    let mut matched: Option<PathBuf> = None;
    loop {
        match std::fs::canonicalize(cur) {
            Ok(canon_cur) => {
                let norm_cur = normalize_root_lexical(&canon_cur);
                if paths_equal(&norm_cur, canon_bound) {
                    let mut rel = PathBuf::new();
                    for seg in tail.iter().rev() {
                        rel.push(seg);
                    }
                    matched = Some(rel);
                } else if matched.is_some() {
                    break;
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return None,
        }
        let Some(name) = cur.file_name() else {
            break;
        };
        let Some(parent) = cur.parent() else {
            break;
        };
        tail.push(name.to_os_string());
        cur = parent;
    }
    matched
}

pub(super) struct ResolvedChildRoot {
    bound_lex: PathBuf,
    canon_bound: Option<PathBuf>,
    rel: PathBuf,
}

pub(super) fn resolve_relative_to_bound(
    bound: &Path,
    norm_lex: &Path,
) -> Result<Option<ResolvedChildRoot>, CapabilityError> {
    let widening = || CapabilityError::WideningAttempt {
        field: "workspace_roots",
    };
    let bound_lex = normalize_root_lexical(bound);
    if bound_lex.has_root() && !norm_lex.has_root() {
        return Ok(None);
    }
    let canon_bound = match std::fs::canonicalize(&bound_lex) {
        Ok(c) => Some(normalize_root_lexical(&c)),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => return Err(widening()),
    };
    if let Some(ref cb) = canon_bound
        && let Some(rel) = strip_path_prefix(norm_lex, cb)
    {
        return Ok(Some(ResolvedChildRoot {
            bound_lex,
            canon_bound: Some(cb.clone()),
            rel,
        }));
    }
    if let Some(rel) = strip_path_prefix(norm_lex, &bound_lex) {
        return Ok(Some(ResolvedChildRoot {
            bound_lex,
            canon_bound,
            rel,
        }));
    }
    if let Some(cb) = canon_bound {
        if let Some(rel) = relative_via_canonical_ancestor(norm_lex, &cb) {
            return Ok(Some(ResolvedChildRoot {
                bound_lex,
                canon_bound: Some(cb),
                rel,
            }));
        }
        return Ok(None);
    }
    let norm_anc = normalize_root(norm_lex);
    if let Some(rel) = strip_path_prefix(&norm_anc, &bound_lex) {
        return Ok(Some(ResolvedChildRoot {
            bound_lex,
            canon_bound: None,
            rel,
        }));
    }
    Ok(None)
}

pub(super) fn verify_canonical_child_root(
    resolved: ResolvedChildRoot,
) -> Result<PathBuf, CapabilityError> {
    let widening = || CapabilityError::WideningAttempt {
        field: "workspace_roots",
    };
    let ResolvedChildRoot {
        bound_lex,
        canon_bound,
        rel,
    } = resolved;
    let Some(canon_bound) = canon_bound else {
        let mut cur = bound_lex;
        for comp in rel.components() {
            match comp {
                Component::CurDir => {}
                Component::Normal(seg) => cur.push(seg),
                Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                    return Err(widening());
                }
            }
        }
        return Ok(cur);
    };
    let mut cur = canon_bound.clone();
    let mut missing = false;
    for comp in rel.components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(seg) => {
                cur.push(seg);
                if !missing {
                    match is_symlink_or_reparse(&cur) {
                        Ok(false) => {}
                        Err(err) if err.kind() == std::io::ErrorKind::NotFound => missing = true,
                        Ok(true) | Err(_) => return Err(widening()),
                    }
                }
            }
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(widening());
            }
        }
    }
    match std::fs::canonicalize(&cur) {
        Ok(canon_child) => {
            let norm_child = normalize_root_lexical(&canon_child);
            if path_is_within(&norm_child, &canon_bound) {
                Ok(norm_child)
            } else {
                Err(widening())
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(cur),
        Err(_) => Err(widening()),
    }
}

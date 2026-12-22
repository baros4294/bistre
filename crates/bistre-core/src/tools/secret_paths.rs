//! Shared secret-path policy, Windows reserved-name/8.3/ADS normalization, and handle-confined
//! workspace file I/O (`3D D1-03`, `A-051`, `A-052`, `A-054`, `A-176`).

use std::io::{self, Read as _, Write as _};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, is_path_reparse_or_symlink, normalize_windows_verbatim,
    open_confined, random_hex,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use cap_std::fs::Dir;

const FORBIDDEN_SECRET_DIRS: &[&str] = &[".git", ".ssh", ".gnupg", ".aws", ".kube", ".docker"];

const FORBIDDEN_SECRET_FILES: &[&str] = &[
    ".env",
    ".envrc",
    ".gitmodules",
    "vault.bin",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    ".npmrc",
    ".netrc",
    ".pypirc",
    "kubeconfig",
    "minisign.key",
    "key.properties",
    "secrets.yaml",
    "secrets.yml",
    "secrets.json",
    "credentials.json",
    ".htpasswd",
];

const FORBIDDEN_SECRET_EXTENSIONS: &[&str] =
    &["pem", "key", "p12", "pfx", "jks", "keystore", "kdbx"];

/// Prefixes of Windows 8.3 short names (`PREFIX~1`) that could alias secret files or directories
/// when NTFS 8.3 generation is enabled (`3D D1-03`).
const FORBIDDEN_SHORT_NAME_PREFIXES: &[&str] = &[
    "env", "envrc", "git", "gitmod", "ssh", "gnupg", "aws", "kube", "docker", "cred", "secret",
    "vault", "bistre", "id_rsa", "id_ed2", "id_ecd", "id_dsa", "npmrc", "netrc", "pypirc",
    "minisi", "key", "hooks", "config", "htpass",
];

/// Returns `true` when `segment` matches a Windows DOS reserved device name (`CON`, `PRN`, `AUX`,
/// `NUL`, `COM0..9`, `LPT0..9`), including extensions, trailing dots/spaces, or NTFS ADS (`:`).
#[must_use]
pub fn is_windows_reserved_device_name(segment: &str) -> bool {
    let before_ads = segment.split(':').next().unwrap_or(segment);
    let cleaned = before_ads.trim().trim_end_matches(['.', ' ']);
    let stem = cleaned.split('.').next().unwrap_or(cleaned);
    let upper = stem.to_ascii_uppercase();
    matches!(upper.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || upper
            .strip_prefix("COM")
            .or_else(|| upper.strip_prefix("LPT"))
            .is_some_and(|rest| rest.len() == 1 && rest.bytes().all(|b| b.is_ascii_digit()))
}

/// Returns `true` when a Windows-normalized segment is an 8.3 short-name alias (`NAME~1`) whose
/// stem matches a forbidden secret directory or filename prefix.
#[must_use]
pub fn is_suspicious_short_name(win_clean_lower: &str) -> bool {
    let base = win_clean_lower.split('.').next().unwrap_or(win_clean_lower);
    let Some((prefix, digits)) = base.split_once('~') else {
        return false;
    };
    let clean_prefix = prefix.trim_start_matches('.');
    !digits.is_empty()
        && digits.bytes().all(|b| b.is_ascii_digit())
        && clean_prefix.len() >= 3
        && FORBIDDEN_SHORT_NAME_PREFIXES
            .iter()
            .any(|p| p.starts_with(clean_prefix) || clean_prefix.starts_with(p))
}

/// Normalizes a workspace-relative path for `ReadLedger` comparison: trims whitespace, folds `\`
/// to `/`, drops leading/intermediate `.` and empty segments, and folds ASCII case on Windows
/// (`A-176`).
#[must_use]
pub fn normalize_rel(rel_path: &str) -> String {
    let joined = rel_path
        .trim()
        .replace('\\', "/")
        .split('/')
        .filter(|seg| !seg.is_empty() && *seg != ".")
        .collect::<Vec<_>>()
        .join("/");
    if cfg!(windows) {
        joined.to_ascii_lowercase()
    } else {
        joined
    }
}

/// Returns `true` when `raw` attempts traversal, uses Windows NT/UNC/ADS/device names, or targets
/// secret or VCS-hook paths across both read and write operations (`3D D1-03`, `A-052`).
#[must_use]
pub fn is_forbidden_secret_path(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed.contains('\0')
        || crate::net::is_windows_unc_path(trimmed)
        || trimmed.starts_with(['/', '\\'])
        || Path::new(trimmed).is_absolute()
        || Path::new(trimmed).components().any(|c| {
            matches!(
                c,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        })
    {
        return true;
    }
    let slash_norm = trimmed.replace('\\', "/");
    for seg in slash_norm.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.contains(':') || is_windows_reserved_device_name(seg) {
            return true;
        }
        let win_clean = seg.trim_end_matches(['.', ' ']).to_ascii_lowercase();
        if win_clean.is_empty() || win_clean == ".." || is_forbidden_secret_segment(&win_clean) {
            return true;
        }
    }
    false
}

/// Returns `true` when any path-bearing argument (including `rel_path` and `skill_resource`
/// `slug`) targets a forbidden secret or traversal path.
#[must_use]
pub(crate) fn has_forbidden_tool_path(tool_name: &str, args: &serde_json::Value) -> bool {
    let str_arg = |key| args.get(key).and_then(serde_json::Value::as_str);
    let blocked_slug = tool_name == "skill_resource"
        && str_arg("slug").is_some_and(|s| match s.trim().split_once(':') {
            Some((p, short)) => is_forbidden_secret_path(p) || is_forbidden_secret_path(short),
            None => is_forbidden_secret_path(s),
        });
    blocked_slug
        || (tool_name != "skill_load"
            && ["path", "file_path", "from", "to", "rel_path"]
                .into_iter()
                .filter_map(str_arg)
                .any(is_forbidden_secret_path))
}

fn is_forbidden_secret_segment(win_clean_lower: &str) -> bool {
    if is_suspicious_short_name(win_clean_lower)
        || FORBIDDEN_SECRET_DIRS.contains(&win_clean_lower)
        || FORBIDDEN_SECRET_FILES.contains(&win_clean_lower)
        || win_clean_lower.starts_with(".env.")
        || win_clean_lower.starts_with(".envrc.")
        || win_clean_lower.starts_with("bistre_vault")
        || win_clean_lower.starts_with("bistre.sqlite")
        || win_clean_lower.starts_with("bistre.db")
    {
        return true;
    }
    Path::new(win_clean_lower)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| FORBIDDEN_SECRET_EXTENSIONS.contains(&ext))
}

fn has_forbidden_secret_segment(raw: &str) -> bool {
    raw.trim().replace('\\', "/").split('/').any(|seg| {
        let before_ads = seg.split(':').next().unwrap_or(seg);
        let clean = before_ads.trim_end_matches(['.', ' ']).to_ascii_lowercase();
        !matches!(seg, "" | "." | "..") && !clean.is_empty() && is_forbidden_secret_segment(&clean)
    })
}

/// Returns `true` when shell command `cmd` references a blocked credential store substring or
/// targets a forbidden secret directory, filename, key extension, or 8.3 short-name alias.
#[must_use]
pub(crate) fn shell_command_targets_secret_path(cmd: &str) -> bool {
    const BLOCKED_SUBSTRS: &[&str] = &[
        "bistre_vault",
        "bistre.sqlite",
        "vault.bin",
        "id_rsa",
        "id_ed25519",
        "cryptunprotectdata",
    ];
    let lower = cmd.to_ascii_lowercase();
    BLOCKED_SUBSTRS.iter().any(|needle| lower.contains(needle))
        || cmd
            .split(|c: char| c.is_whitespace() || matches!(c, ';' | '|' | '&'))
            .any(|raw_tok| {
                let tok = raw_tok.trim_matches(['\'', '"', ',', '(', ')', '{', '}', '<', '>']);
                let eq_val = tok
                    .split_once('=')
                    .map(|(_, v)| v.trim_matches(['\'', '"']));
                let f_val = tok
                    .strip_prefix("-f")
                    .map(|r| r.trim_matches(['\'', '"']))
                    .filter(|r| !r.is_empty());
                [Some(tok), eq_val, f_val]
                    .into_iter()
                    .flatten()
                    .any(has_forbidden_secret_segment)
            })
}

/// Maps a low-level confinement `io::Error` into a typed `BistreError`.
pub(crate) fn map_confined_io_err(err: &io::Error, not_found_detail: &'static str) -> BistreError {
    match err.kind() {
        io::ErrorKind::NotFound => {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, not_found_detail)
        }
        io::ErrorKind::PermissionDenied => BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_symlink_or_hardlink_blocked",
        ),
        io::ErrorKind::InvalidData => {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "file_too_large")
        }
        io::ErrorKind::InvalidInput => {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "not_a_file")
        }
        _ => BistreError::with_detail(DiagnosticKey::StorageNotFound, not_found_detail),
    }
}

/// Reads at most `max_bytes` from an already-opened file using `Read::take(max_bytes + 1)`
/// (`A-132`, zero `metadata().len()` TOCTOU).
pub(crate) fn read_open_file_bounded(file: std::fs::File, max_bytes: u64) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut limited = file.take(max_bytes.saturating_add(1));
    limited.read_to_end(&mut out)?;
    if u64::try_from(out.len()).unwrap_or(u64::MAX) > max_bytes {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "file_too_large"));
    }
    Ok(out)
}

/// Opens a regular, non-symlink, single-link workspace file strictly inside `workspace_root`,
/// verifying BOTH logical `rel_path` and handle-resolved target path against
/// [`is_forbidden_secret_path`], and returns the opened `File`.
pub fn open_workspace_file_confined(
    workspace_root: &Path,
    rel_path: &str,
    not_found_detail: &'static str,
) -> BistreResult<std::fs::File> {
    let trimmed = rel_path.trim();
    if is_forbidden_secret_path(trimmed) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
    }
    let (file, verified_rel) =
        open_confined(workspace_root, Path::new(trimmed), ConfinedOpen::Read)
            .map_err(|err| map_confined_io_err(&err, not_found_detail))?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
    }
    let meta = file
        .metadata()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, not_found_detail))?;
    if !meta.is_file() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_a_file",
        ));
    }
    let links =
        file_link_count(&file).map_err(|err| map_confined_io_err(&err, not_found_detail))?;
    if links > 1 {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_hardlink_blocked",
        ));
    }
    Ok(file)
}

/// Reads a confined, non-symlink, single-link workspace file up to `max_bytes`.
pub fn read_workspace_file_confined(
    workspace_root: &Path,
    rel_path: &str,
    max_bytes: u64,
    not_found_detail: &'static str,
) -> BistreResult<Vec<u8>> {
    let file = open_workspace_file_confined(workspace_root, rel_path, not_found_detail)?;
    read_open_file_bounded(file, max_bytes)
        .map_err(|err| map_confined_io_err(&err, not_found_detail))
}

/// Verifies that no existing component along `rel_path` inside `workspace_root` is a symlink or
/// Windows reparse point/junction, returning the normalized canonical workspace root.
pub(crate) fn verify_no_reparse_ancestors(
    workspace_root: &Path,
    rel_path: &str,
) -> BistreResult<PathBuf> {
    let trimmed = rel_path.trim();
    if is_forbidden_secret_path(trimmed) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
    }
    let canon_root =
        normalize_windows_verbatim(std::fs::canonicalize(workspace_root).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "workspace_open")
        })?);
    let mut cur = canon_root.clone();
    for comp in Path::new(trimmed).components() {
        match comp {
            Component::Normal(seg) => {
                cur.push(seg);
                match is_path_reparse_or_symlink(&cur) {
                    Ok(true) => {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::ToolTierBlocked,
                            "tier3_symlink_escape_blocked",
                        ));
                    }
                    Ok(false) => {}
                    Err(err) if err.kind() == io::ErrorKind::NotFound => break,
                    Err(_) => {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::InternalError,
                            "write_target_check",
                        ));
                    }
                }
            }
            Component::CurDir => {}
            _ => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ToolTierBlocked,
                    "tier3_secret_path_blocked",
                ));
            }
        }
    }
    Ok(canon_root)
}

/// Verifies that no existing ancestor of `rel_path` inside `workspace_root` is a symlink/junction,
/// and if the target file already exists it is not a symlink, not secret, and has `nlink <= 1`
/// (`A-054`).
pub fn verify_workspace_target_writable(workspace_root: &Path, rel_path: &str) -> BistreResult<()> {
    let trimmed = rel_path.trim();
    let _canon = verify_no_reparse_ancestors(workspace_root, trimmed)?;
    match open_workspace_file_confined(workspace_root, trimmed, "target_missing") {
        Ok(_) => Ok(()),
        Err(err) if err.key == DiagnosticKey::StorageNotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Atomic CSPRNG `O_EXCL` temp-file write + rename inside `workspace_root` (`A-051`, `A-054`).
pub(crate) fn atomic_write_in_workspace(
    workspace_root: &Path,
    dir: &Dir,
    rel_path: &str,
    bytes: &[u8],
) -> BistreResult<()> {
    verify_workspace_target_writable(workspace_root, rel_path)?;
    let target = Path::new(rel_path);
    let parent = target.parent().unwrap_or_else(|| Path::new(""));
    let file_name = target
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let rand_hex = random_hex(16)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "temp_rng"))?;
    let tmp_name = format!(".{file_name}.{rand_hex}.tmp");
    let tmp_rel = if parent.as_os_str().is_empty() {
        PathBuf::from(tmp_name)
    } else {
        parent.join(tmp_name)
    };

    let (mut tmp, _) = open_confined(
        workspace_root,
        &tmp_rel,
        ConfinedOpen::CreateNew { private: false },
    )
    .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "temp_create"))?;
    if tmp.write_all(bytes).and_then(|()| tmp.sync_all()).is_err() {
        drop(tmp);
        if dir.remove_file(&tmp_rel).is_err() {
            tracing::debug!("atomic edit temp file cleanup skipped after write error");
        }
        return Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "temp_write",
        ));
    }
    drop(tmp);

    for attempt in 0..3_u64 {
        match dir.rename(&tmp_rel, dir, target) {
            Ok(()) => return Ok(()),
            Err(_) if attempt < 2 => {
                #[expect(
                    clippy::disallowed_methods,
                    reason = "bounded Windows sharing-violation retry (at most 75 ms in total) inside a synchronous file write"
                )]
                std::thread::sleep(Duration::from_millis(25 * (attempt + 1)));
            }
            Err(_) => {
                if dir.remove_file(&tmp_rel).is_err() {
                    tracing::debug!("atomic edit temp file was already gone");
                }
                return Err(BistreError::with_detail(
                    DiagnosticKey::InternalError,
                    "atomic_rename_failed",
                ));
            }
        }
    }
    Ok(())
}

/// Ensures `to` does not exist inside `dir` (without following symlinks) (`A-177`).
pub(crate) fn ensure_target_absent(dir: &Dir, to: &str) -> BistreResult<()> {
    match dir.symlink_metadata(to) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Ok(_) => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "move_target_exists",
        )),
        Err(_) => Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "move_target",
        )),
    }
}

/// Atomically renames `from` to `to` without overwrite inside `canon_root`, rolling back any
/// newly created empty parent directory on failure (`A-177`).
pub(crate) fn rename_with_rollback(
    canon_root: &Path,
    dir: &Dir,
    from: &str,
    to: &str,
) -> BistreResult<()> {
    let parent = Path::new(to).parent().filter(|p| !p.as_os_str().is_empty());
    let created_parent = parent.is_some_and(|p| dir.symlink_metadata(p).is_err());
    if let Some(p) = parent {
        dir.create_dir_all(p)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "parent_create"))?;
    }
    let Err(err) = bistre_crypto::fs_confinement::rename_noreplace(
        &canon_root.join(from),
        &canon_root.join(to),
    ) else {
        return Ok(());
    };
    if created_parent
        && let Some(p) = parent
        && dir.remove_dir(p).is_err()
    {
        tracing::debug!("move rollback left non-empty parent directory");
    }
    if err.kind() == io::ErrorKind::AlreadyExists {
        Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "move_target_exists",
        ))
    } else {
        Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "move_failed",
        ))
    }
}

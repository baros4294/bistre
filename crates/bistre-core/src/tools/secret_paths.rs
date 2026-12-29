//! Shared secret-path policy, Windows reserved-name/8.3/ADS normalization, and handle-confined
//! workspace file I/O (`3D D1-03`).

#[cfg(feature = "desktop-host")]
use std::io::{self, Read as _};
use std::path::{Component, Path};

#[cfg(feature = "desktop-host")]
#[path = "secret_paths_io.rs"]
mod io_helpers;

#[cfg(feature = "desktop-host")]
pub(crate) use io_helpers::{
    atomic_write_in_workspace, ensure_target_absent, verify_no_reparse_ancestors,
};
#[cfg(feature = "desktop-host")]
pub use io_helpers::{
    open_workspace_file_confined, read_workspace_file_confined, rename_with_rollback,
    verify_workspace_target_writable,
};

const FORBIDDEN_SECRET_DIRS: &[&str] = &[".git", ".ssh", ".gnupg", ".aws", ".kube", ".docker"];

const FORBIDDEN_SECRET_FILES: &str = ".env .envrc .gitmodules vault.bin id_rsa id_ed25519 \
    id_ecdsa id_dsa .npmrc .netrc .pypirc kubeconfig minisign.key key.properties secrets.yaml \
    secrets.yml secrets.json credentials.json .htpasswd";

const FORBIDDEN_SECRET_EXTENSIONS: &[&str] =
    &["pem", "key", "p12", "pfx", "jks", "keystore", "kdbx"];

/// Prefixes of Windows 8.3 short names (`PREFIX~1`) that could alias secret files or directories
/// when NTFS 8.3 generation is enabled (`3D D1-03`).
const FORBIDDEN_SHORT_NAME_PREFIXES: &str = "env envrc git gitmod ssh gnupg aws kube docker cred secret vault bistre id_rsa id_ed2 id_ecd id_dsa npmrc netrc pypirc minisi key hooks config htpass";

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
            .split_ascii_whitespace()
            .any(|p| p.starts_with(clean_prefix) || clean_prefix.starts_with(p))
}

/// Normalizes a workspace-relative path for storage, display, and confined I/O: trims whitespace,
/// folds `\` to `/`, and drops leading/intermediate `.` and empty segments while preserving
/// original path casing on all platforms.
#[must_use]
pub fn normalize_rel_display(rel_path: &str) -> String {
    rel_path
        .trim()
        .replace('\\', "/")
        .split('/')
        .filter(|seg| !seg.is_empty() && *seg != ".")
        .collect::<Vec<_>>()
        .join("/")
}

/// Normalizes a workspace-relative path into a comparison key with explicit case-folding control
/// (`case_insensitive = true` models Windows path-key semantics on any host OS).
#[must_use]
pub(crate) fn normalize_rel_key_with_case_fold(rel_path: &str, case_insensitive: bool) -> String {
    let display = normalize_rel_display(rel_path);
    if case_insensitive {
        display.to_ascii_lowercase()
    } else {
        display
    }
}

/// Normalizes a workspace-relative path for `ReadLedger` comparison: trims whitespace, folds `\`
/// to `/`, drops leading/intermediate `.` and empty segments, and folds ASCII case on Windows.
#[must_use]
pub fn normalize_rel(rel_path: &str) -> String {
    normalize_rel_key_with_case_fold(rel_path, cfg!(windows))
}

/// Returns `true` when `raw` attempts traversal, uses Windows NT/UNC/ADS/device names, or targets
/// secret or VCS-hook paths across both read and write operations (`3D D1-03`).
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

pub(crate) fn optional_str_field<'a>(
    obj: &'a serde_json::Map<String, serde_json::Value>,
    key: &str,
) -> Result<Option<&'a str>, ()> {
    match obj.get(key) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::String(s)) => Ok(Some(s.as_str())),
        Some(_) => Err(()),
    }
}

/// Returns `true` when any path-bearing argument (including `rel_path` and `skill_resource`
/// `slug`) targets a forbidden secret or traversal path, or when arguments fail typed probing.
#[must_use]
pub(crate) fn has_forbidden_tool_path(tool_name: &str, args: &serde_json::Value) -> bool {
    const PATH_KEYS: [&str; 6] = ["path", "file_path", "from", "to", "rel_path", "subpath"];
    let Some(obj) = args.as_object() else {
        return true;
    };
    let Ok(slug) = optional_str_field(obj, "slug") else {
        return true;
    };
    let blocked_slug = tool_name == "skill_resource"
        && slug.is_some_and(|s| match s.trim().split_once(':') {
            Some((p, short)) => is_forbidden_secret_path(p) || is_forbidden_secret_path(short),
            None => is_forbidden_secret_path(s),
        });
    #[cfg(feature = "desktop-host")]
    let blocked_speculative = tool_name == "speculative_edit"
        && crate::tools::speculative_edit::has_forbidden_speculative_args(args);
    #[cfg(not(feature = "desktop-host"))]
    let blocked_speculative = tool_name == "speculative_edit";
    if blocked_slug || blocked_speculative {
        return true;
    }
    for key in PATH_KEYS {
        let Ok(val) = optional_str_field(obj, key) else {
            return true;
        };
        if tool_name != "skill_load" && val.is_some_and(is_forbidden_secret_path) {
            return true;
        }
    }
    false
}

fn is_forbidden_secret_segment(win_clean_lower: &str) -> bool {
    if is_suspicious_short_name(win_clean_lower)
        || FORBIDDEN_SECRET_DIRS.contains(&win_clean_lower)
        || FORBIDDEN_SECRET_FILES
            .split_ascii_whitespace()
            .any(|f| f == win_clean_lower)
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

fn unescape_unix_shell(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars();
    let (mut in_single, mut in_double) = (false, false);
    while let Some(ch) = chars.next() {
        if in_single {
            if ch == '\'' {
                in_single = false;
            } else {
                out.push(ch);
            }
        } else if in_double {
            match ch {
                '"' => in_double = false,
                '\\' => match chars.next() {
                    Some(n @ ('"' | '\\' | '$' | '`')) => out.push(n),
                    Some(n) => {
                        out.push('\\');
                        out.push(n);
                    }
                    None => out.push('\\'),
                },
                _ => out.push(ch),
            }
        } else {
            match ch {
                '\'' => in_single = true,
                '"' => in_double = true,
                '\\' => {
                    if let Some(n) = chars.next() {
                        out.push(n);
                    }
                }
                _ => out.push(ch),
            }
        }
    }
    out
}

fn match_glob_bracket(pat: &[u8], start: usize, ch: u8) -> Option<(bool, usize)> {
    let mut i = start + 1;
    let negate = matches!(pat.get(i), Some(b'!' | b'^'));
    if negate {
        i += 1;
    }
    let mut matched = false;
    while let Some(&b) = pat.get(i) {
        if b == b']' && i > start + 1 + usize::from(negate) {
            return Some((matched ^ negate, i + 1));
        }
        if pat.get(i + 1) == Some(&b'-')
            && let Some(&end) = pat.get(i + 2).filter(|&&e| e != b']')
        {
            matched |= (b..=end).contains(&ch);
            i += 3;
        } else {
            matched |= b == ch;
            i += 1;
        }
    }
    None
}

fn glob_match_bytes(pat: &[u8], text: &[u8]) -> bool {
    let (mut pi, mut ti, mut star_pat, mut star_txt) = (0_usize, 0_usize, None, 0_usize);
    while let Some(&tc) = text.get(ti) {
        if pat.get(pi) == Some(&b'*') {
            star_pat = Some(pi);
            pi += 1;
            star_txt = ti;
        } else if pat.get(pi) == Some(&b'?') || pat.get(pi) == Some(&tc) {
            pi += 1;
            ti += 1;
        } else if pat.get(pi) == Some(&b'[')
            && let Some((true, next_pi)) = match_glob_bracket(pat, pi, tc)
        {
            pi = next_pi;
            ti += 1;
        } else if let Some(sp) = star_pat {
            pi = sp + 1;
            star_txt += 1;
            ti = star_txt;
        } else {
            return false;
        }
    }
    while pat.get(pi) == Some(&b'*') {
        pi += 1;
    }
    pi == pat.len()
}

fn glob_literal_count(pat: &str) -> usize {
    let bytes = pat.as_bytes();
    let (mut i, mut count) = (0_usize, 0_usize);
    while let Some(&b) = bytes.get(i) {
        if b == b'['
            && let Some((_, next_i)) = match_glob_bracket(bytes, i, 0)
        {
            if !matches!(bytes.get(i + 1), Some(b'!' | b'^')) {
                count += 1;
            }
            i = next_i;
            continue;
        }
        if !matches!(b, b'*' | b'?') {
            count += 1;
        }
        i += 1;
    }
    count
}

fn is_forbidden_secret_glob(seg: &str) -> bool {
    if !seg.contains(['*', '?', '[']) {
        return false;
    }
    let pat = seg.as_bytes();
    if seg.starts_with('.') {
        return FORBIDDEN_SECRET_DIRS
            .iter()
            .copied()
            .chain(
                FORBIDDEN_SECRET_FILES
                    .split_ascii_whitespace()
                    .filter(|f| f.starts_with('.')),
            )
            .chain([".env.local", ".envrc.local"])
            .any(|target| glob_match_bytes(pat, target.as_bytes()));
    }
    let stem = seg.rsplit_once('.').map_or(seg, |(s, _)| s);
    let stem_matches = !stem.starts_with('*')
        && glob_literal_count(stem) >= 2
        && FORBIDDEN_SECRET_FILES
            .split_ascii_whitespace()
            .filter(|f| !f.starts_with('.'))
            .chain(["bistre_vault", "bistre.sqlite", "bistre.db"])
            .any(|target| glob_match_bytes(pat, target.as_bytes()));
    let ext_matches = seg.rsplit_once('.').is_some_and(|(_, ext)| {
        ext.contains(['*', '?', '['])
            && glob_literal_count(ext) >= 2
            && FORBIDDEN_SECRET_EXTENSIONS
                .iter()
                .any(|target| glob_match_bytes(ext.as_bytes(), target.as_bytes()))
    });
    stem_matches || ext_matches
}

fn any_slash_segment_forbidden(path_like: &str) -> bool {
    path_like.split('/').any(|seg| {
        !matches!(seg, "" | "." | "..")
            && seg.split(':').any(|part| {
                let clean = part.trim_end_matches(['.', ' ']).to_ascii_lowercase();
                !matches!(part, "" | "." | "..")
                    && !clean.is_empty()
                    && (is_forbidden_secret_segment(&clean) || is_forbidden_secret_glob(&clean))
            })
    })
}

fn has_forbidden_secret_segment(raw: &str) -> bool {
    let trimmed = raw.trim();
    let win_norm = trimmed.replace(['\'', '"'], "").replace('\\', "/");
    if any_slash_segment_forbidden(&win_norm) {
        return true;
    }
    let unix_norm = unescape_unix_shell(trimmed);
    unix_norm != win_norm && any_slash_segment_forbidden(&unix_norm)
}

/// Yields candidate path values from a shell token: the token itself, any value after `=`, and
/// each non-empty suffix following leading ASCII alphabetic letters of a single-dash short-flag
/// token (stripping surrounding quotes).
pub(crate) fn token_path_candidates(token: &str) -> impl Iterator<Item = &str> {
    fn strip(s: &str) -> &str {
        s.trim().trim_matches(['\'', '"']).trim()
    }
    let trimmed = token.trim();
    let eq_val = trimmed.split_once('=').map(|(_, v)| strip(v));
    let short_rest = trimmed
        .strip_prefix('-')
        .filter(|r| !r.is_empty() && !r.starts_with('-'))
        .unwrap_or("");
    let mut offset = 0_usize;
    let short_tails = std::iter::from_fn(move || {
        let b = *short_rest.as_bytes().get(offset)?;
        if !b.is_ascii_alphabetic() {
            offset = short_rest.len();
            return None;
        }
        offset += 1;
        short_rest.get(offset..).map(strip)
    });
    [Some(strip(trimmed)), eq_val]
        .into_iter()
        .flatten()
        .chain(short_tails)
        .filter(|s| !s.is_empty())
}

/// Returns `true` when shell command `cmd` references a blocked credential store substring or
/// targets a forbidden secret directory, filename, key extension, or 8.3 short-name alias.
#[must_use]
pub fn shell_command_targets_secret_path(cmd: &str) -> bool {
    const BLOCKED: &str =
        "bistre_vault bistre.sqlite vault.bin id_rsa id_ed25519 cryptunprotectdata";
    let lower = cmd.to_ascii_lowercase();
    BLOCKED
        .split_ascii_whitespace()
        .any(|needle| lower.contains(needle))
        || cmd
            .split(|c: char| c.is_whitespace() || matches!(c, ';' | '|' | '&' | '<' | '>'))
            .any(|raw_tok| {
                let tok = raw_tok.trim_matches([',', '(', ')', '{', '}']);
                if token_path_candidates(tok).any(has_forbidden_secret_segment) {
                    return true;
                }
                let unquoted = unescape_unix_shell(tok);
                unquoted != tok
                    && token_path_candidates(&unquoted).any(has_forbidden_secret_segment)
            })
}

/// Reads at most `max_bytes` from an already-opened file using `Read::take(max_bytes + 1)`
/// (zero `metadata().len()` TOCTOU).
#[cfg(feature = "desktop-host")]
pub(crate) fn read_open_file_bounded(file: std::fs::File, max_bytes: u64) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut limited = file.take(max_bytes.saturating_add(1));
    limited.read_to_end(&mut out)?;
    if u64::try_from(out.len()).unwrap_or(u64::MAX) > max_bytes {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "file_too_large"));
    }
    Ok(out)
}

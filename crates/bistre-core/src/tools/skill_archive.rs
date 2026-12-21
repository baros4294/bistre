//! Hardened skill archive parser, slug validator, and atomic staging/promotion helpers
//! (`D2-08`, `A-126`, `A-132`).

use std::io::Read as _;
use std::path::{Component, Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use uuid::Uuid;

use crate::skills;
use crate::tools::secret_paths::{is_forbidden_secret_path, is_windows_reserved_device_name};

/// Maximum ZIP central-directory entries accepted in a skill archive (`D2-08`).
pub const MAX_SKILL_ZIP_ENTRIES: usize = 256;
/// Most files one skill folder may hold.
pub const MAX_SKILL_FILES: usize = 200;
/// Most uncompressed bytes one skill folder or ZIP extraction may hold (`8 MiB`).
pub const MAX_SKILL_BYTES: u64 = 8 * 1024 * 1024;
/// Longest skill folder name, in characters.
pub const MAX_SKILL_NAME_CHARS: usize = 64;
/// Canonical skill entrypoint filename.
pub const SKILL_FILE: &str = "SKILL.md";

fn invalid(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn io_err(detail: &'static str) -> impl Fn(std::io::Error) -> BistreError {
    move |err| {
        tracing::warn!(error = %err, detail, "skill staging operation failed");
        BistreError::with_detail(DiagnosticKey::InternalError, detail)
    }
}

/// Validates and converts a skill display name into a safe lowercase slug, rejecting empty names
/// and Windows reserved DOS device names (`con`, `prn`, `aux`, `nul`, `com0..9`, `lpt0..9`) (`D2-08`).
pub fn validate_skill_slug(name: &str) -> BistreResult<String> {
    let mut out = String::new();
    for ch in name.trim().chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_lowercase() || lower.is_ascii_digit() {
            out.push(lower);
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
        if out.len() >= MAX_SKILL_NAME_CHARS {
            break;
        }
    }
    let clean = out.trim_matches('-').to_owned();
    if clean.is_empty() {
        return Err(invalid("skill_name_empty"));
    }
    if is_windows_reserved_device_name(&clean) {
        return Err(invalid("skill_name_reserved"));
    }
    Ok(clean)
}

/// The files of one skill, relative to its folder, with `SKILL.md` among them.
#[derive(Debug)]
pub struct SkillFiles {
    pub files: Vec<(PathBuf, Vec<u8>)>,
    pub total_bytes: u64,
}

impl SkillFiles {
    #[must_use]
    pub fn new() -> Self {
        Self {
            files: Vec::new(),
            total_bytes: 0,
        }
    }

    pub fn add(&mut self, rel: PathBuf, bytes: Vec<u8>) -> BistreResult<()> {
        let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
        self.total_bytes = self.total_bytes.saturating_add(len);
        if self.files.len() >= MAX_SKILL_FILES || self.total_bytes > MAX_SKILL_BYTES {
            return Err(invalid("skill_too_large"));
        }
        self.files.push((rel, bytes));
        Ok(())
    }

    pub fn skill_text(&self) -> BistreResult<String> {
        let (_, bytes) = self
            .files
            .iter()
            .find(|(rel, _)| rel.as_os_str() == SKILL_FILE)
            .ok_or_else(|| invalid("skill_file_missing"))?;
        String::from_utf8(bytes.clone()).map_err(|_| invalid("skill_file_not_text"))
    }
}

impl Default for SkillFiles {
    fn default() -> Self {
        Self::new()
    }
}

/// Validates a raw ZIP entry path for zip-slip (`..`, absolute, backslashes, drive/ADS `:`),
/// NUL bytes, and Windows reserved device names (`D2-08`).
fn validate_raw_zip_entry_path(raw: &str) -> BistreResult<PathBuf> {
    if raw.is_empty()
        || raw.contains('\0')
        || raw.contains('\\')
        || raw.contains(':')
        || raw.starts_with('/')
    {
        return Err(invalid("skill_zip_unsafe_path"));
    }
    let mut clean = PathBuf::new();
    for seg in raw.split('/') {
        if seg.is_empty() {
            continue;
        }
        if seg == "." || seg == ".." || is_windows_reserved_device_name(seg) {
            return Err(invalid("skill_zip_unsafe_path"));
        }
        let trimmed = seg.trim_end_matches(['.', ' ']);
        if trimmed.is_empty() || trimmed == ".." {
            return Err(invalid("skill_zip_unsafe_path"));
        }
        clean.push(seg);
    }
    if clean.as_os_str().is_empty() {
        return Err(invalid("skill_zip_unsafe_path"));
    }
    Ok(clean)
}

fn plain_relative(path: &Path) -> Option<PathBuf> {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::Normal(p) => out.push(p),
            Component::CurDir => {}
            _ => return None,
        }
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

fn is_git_or_secret_rel(rel: &Path) -> bool {
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) {
        return true;
    }
    rel.components()
        .any(|c| c.as_os_str().to_string_lossy().eq_ignore_ascii_case(".git"))
}

/// Parses and validates a skill ZIP archive with strict entry-count, symlink, zip-slip,
/// reserved-device-name, secret-path, and streaming total-uncompressed-byte caps (`D2-08`, `A-132`).
pub fn parse_skill_zip(bytes: &[u8], subdir: Option<&Path>) -> BistreResult<SkillFiles> {
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes))
        .map_err(|_| invalid("skill_zip_unreadable"))?;
    if archive.len() > MAX_SKILL_ZIP_ENTRIES {
        return Err(invalid("skill_too_large"));
    }
    let mut names: Vec<PathBuf> = Vec::with_capacity(archive.len());
    for i in 0..archive.len() {
        let entry = archive
            .by_index(i)
            .map_err(|_| invalid("skill_zip_unreadable"))?;
        let is_unix_symlink = entry
            .unix_mode()
            .is_some_and(|mode| (mode & 0o170_000) == 0o120_000);
        if entry.is_symlink() || is_unix_symlink {
            return Err(invalid("skill_zip_symlink_blocked"));
        }
        let raw_name = entry.name().map_err(|_| invalid("skill_zip_unreadable"))?;
        let validated = validate_raw_zip_entry_path(&raw_name)?;
        if entry.enclosed_name().is_none() {
            return Err(invalid("skill_zip_unsafe_path"));
        }
        if entry.is_file() {
            names.push(validated);
        }
    }
    let root = resolve_skill_zip_root(&names, subdir)?;
    extract_skill_zip_entries(&mut archive, &root)
}

fn resolve_skill_zip_root(names: &[PathBuf], subdir: Option<&Path>) -> BistreResult<PathBuf> {
    match subdir {
        Some(sub) => {
            let top = names
                .first()
                .and_then(|p| p.components().next())
                .ok_or_else(|| invalid("skill_file_missing"))?;
            Ok(PathBuf::from(top.as_os_str()).join(sub))
        }
        None => names
            .iter()
            .filter(|p| p.file_name().is_some_and(|n| n == SKILL_FILE))
            .min_by_key(|p| p.components().count())
            .and_then(|p| p.parent().map(Path::to_path_buf))
            .ok_or_else(|| invalid("skill_file_missing")),
    }
}

fn extract_skill_zip_entries(
    archive: &mut zip::ZipArchive<std::io::Cursor<&[u8]>>,
    root: &Path,
) -> BistreResult<SkillFiles> {
    let mut files = SkillFiles::new();
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|_| invalid("skill_zip_unreadable"))?;
        if !entry.is_file() {
            continue;
        }
        let Some(path) = entry.enclosed_name() else {
            return Err(invalid("skill_zip_unsafe_path"));
        };
        let Ok(stripped) = path.strip_prefix(root) else {
            continue;
        };
        let Some(rel) = plain_relative(stripped) else {
            return Err(invalid("skill_zip_unsafe_path"));
        };
        if is_git_or_secret_rel(&rel) {
            return Err(invalid("skill_zip_secret_blocked"));
        }
        let remaining = MAX_SKILL_BYTES.saturating_sub(files.total_bytes);
        let mut buf = Vec::new();
        entry
            .by_ref()
            .take(remaining.saturating_add(1))
            .read_to_end(&mut buf)
            .map_err(|_| invalid("skill_zip_unreadable"))?;
        if u64::try_from(buf.len()).unwrap_or(u64::MAX) > remaining {
            return Err(invalid("skill_too_large"));
        }
        files.add(rel, buf)?;
    }
    let _text = files.skill_text()?;
    Ok(files)
}

/// RAII staged skill directory inside `<data_dir>/skills/.tmp-<uuid>` promoted only after SQLite
/// commit succeeds (`A-126`). Unpromoted stages are removed automatically on drop.
pub(crate) struct StagedSkill {
    staging: PathBuf,
    dest: PathBuf,
    root: PathBuf,
    armed: bool,
}

impl Drop for StagedSkill {
    fn drop(&mut self) {
        if self.armed && std::fs::remove_dir_all(&self.staging).is_err() {
            tracing::debug!("unpromoted staged skill cleanup skipped");
        }
    }
}

/// Validates and stages one portable `SKILL.md` into `<data_dir>/skills/.tmp-<uuid>` without
/// touching any installed skill folder (`A-126`).
pub(crate) fn stage_skill_markdown(
    data_dir: &Path,
    fallback_name: &str,
    markdown: &str,
) -> BistreResult<StagedSkill> {
    let mut files = SkillFiles::new();
    files.add(PathBuf::from(SKILL_FILE), markdown.as_bytes().to_vec())?;
    let text = files.skill_text()?;
    let (name, _) = skills::parse_skill_frontmatter(&text, fallback_name);
    let folder = validate_skill_slug(&name)?;
    let root = data_dir.join("skills");
    bistre_protocol::ensure_private_dir(&root).map_err(io_err("skills_dir"))?;
    let staging = root.join(format!(".tmp-{}", Uuid::now_v7()));
    let dest_file = staging.join(SKILL_FILE);
    if let Err(err) = bistre_protocol::atomic_write_bytes_private(&dest_file, markdown.as_bytes()) {
        if std::fs::remove_dir_all(&staging).is_err() {
            tracing::debug!("staged skill cleanup skipped after write failure");
        }
        return Err(io_err("skill_write")(err));
    }
    Ok(StagedSkill {
        staging,
        dest: root.join(folder),
        root,
        armed: true,
    })
}

/// Atomically swaps a staged skill directory into place after SQLite commit succeeds (`A-126`).
pub(crate) fn promote_staged_skill(mut staged: StagedSkill) -> BistreResult<()> {
    let old = staged.root.join(format!(".old-{}", Uuid::now_v7()));
    let had_old = match std::fs::rename(&staged.dest, &old) {
        Ok(()) => true,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Err(err) => return Err(io_err("skill_swap")(err)),
    };
    if let Err(err) = std::fs::rename(&staged.staging, &staged.dest) {
        if had_old && std::fs::rename(&old, &staged.dest).is_err() {
            tracing::warn!("old skill not restored after promotion failure");
        }
        return Err(io_err("skill_swap")(err));
    }
    staged.armed = false;
    if had_old && std::fs::remove_dir_all(&old).is_err() {
        tracing::warn!("replaced skill cleanup skipped");
    }
    Ok(())
}

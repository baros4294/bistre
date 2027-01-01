//! Bounded installer for Bistre app skills (`<data_dir>/skills/<slug>/SKILL.md`).
//!
//! Supports local `SKILL.md` files, local skill folders, `.zip` archives, and `https://github.com/`
//! links with path-traversal, symlink, secret-path, and size bounds.

use std::path::{Component, Path, PathBuf};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, open_file_nofollow};
use bistre_platform::mini_zip::MiniZipArchive;
use bistre_protocol::{BistreError, BistreResult};
use uuid::Uuid;

use crate::{
    skills::{self, SkillIndexEntry},
    tools::secret_paths::{
        is_forbidden_secret_path, is_windows_reserved_device_name, read_open_file_bounded,
    },
};

pub(crate) const SKILL_FILE: &str = "SKILL.md";
pub(crate) const MAX_SKILL_ZIP_BYTES: usize = 32 * 1024 * 1024;
const MAX_SKILL_ZIP_ENTRIES: usize = 1024;
const MAX_SKILL_FILES: usize = 128;
const MAX_SKILL_BYTES: u64 = 4 * 1024 * 1024;
const MAX_SKILL_SLUG_CHARS: usize = 64;

fn invalid(detail: &str) -> BistreError {
    crate::tool_spill::err_invalid(detail)
}

fn io_err(detail: &str) -> impl Fn(std::io::Error) -> BistreError + '_ {
    move |err| {
        tracing::warn!(error = %err, detail, "skill file operation failed");
        crate::tool_spill::err_internal(detail)
    }
}

struct SkillFiles {
    files: Vec<(PathBuf, Vec<u8>)>,
    total_bytes: u64,
}

impl SkillFiles {
    fn new() -> Self {
        Self {
            files: Vec::new(),
            total_bytes: 0,
        }
    }

    fn add(&mut self, rel: PathBuf, bytes: Vec<u8>) -> BistreResult<()> {
        if self.files.len() >= MAX_SKILL_FILES {
            return Err(invalid("skill_too_large"));
        }
        let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
        self.total_bytes = self.total_bytes.saturating_add(len);
        if self.total_bytes > MAX_SKILL_BYTES {
            return Err(invalid("skill_too_large"));
        }
        self.files.push((rel, bytes));
        Ok(())
    }

    fn skill_text(&self) -> BistreResult<String> {
        let (_, bytes) = self
            .files
            .iter()
            .find(|(rel, _)| rel.as_os_str() == SKILL_FILE)
            .ok_or_else(|| invalid("skill_file_missing"))?;
        String::from_utf8(bytes.clone()).map_err(|_| invalid("skill_file_not_text"))
    }
}

fn validate_skill_slug(name: &str) -> BistreResult<String> {
    let mut slug = String::new();
    let mut prev_dash = false;
    for ch in name.trim().chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_alphanumeric() {
            slug.push(lower);
            prev_dash = false;
        } else if !slug.is_empty() && !prev_dash {
            slug.push('-');
            prev_dash = true;
        }
        if slug.len() >= MAX_SKILL_SLUG_CHARS {
            break;
        }
    }
    let clean = slug.trim_matches('-').to_owned();
    if clean.is_empty() || is_windows_reserved_device_name(&clean) {
        return Err(invalid("skill_name_invalid"));
    }
    Ok(clean)
}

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

fn parse_skill_zip(bytes: &[u8], subdir: Option<&Path>) -> BistreResult<SkillFiles> {
    let mut archive = MiniZipArchive::new(std::io::Cursor::new(bytes))
        .map_err(|_| invalid("skill_zip_unreadable"))?;
    if archive.len() > MAX_SKILL_ZIP_ENTRIES {
        return Err(invalid("skill_too_large"));
    }
    let mut file_entries: Vec<(usize, PathBuf)> = Vec::with_capacity(archive.len());
    for i in 0..archive.len() {
        let meta = archive
            .entry_meta(i)
            .ok_or_else(|| invalid("skill_zip_unreadable"))?;
        if meta.is_symlink() {
            return Err(invalid("skill_zip_symlink_blocked"));
        }
        if meta.name.ends_with('/') {
            continue;
        }
        let validated = validate_raw_zip_entry_path(&meta.name)?;
        if meta.enclosed_name().is_none() {
            return Err(invalid("skill_zip_unsafe_path"));
        }
        file_entries.push((i, validated));
    }
    let names: Vec<PathBuf> = file_entries.iter().map(|(_, p)| p.clone()).collect();
    let root = resolve_skill_zip_root(&names, subdir)?;
    let mut files = SkillFiles::new();
    for (idx, path) in file_entries {
        let Ok(stripped) = path.strip_prefix(&root) else {
            continue;
        };
        let rel = plain_relative(stripped).ok_or_else(|| invalid("skill_zip_unsafe_path"))?;
        if is_git_or_secret_rel(&rel) {
            return Err(invalid("skill_zip_secret_blocked"));
        }
        let remaining = usize::try_from(MAX_SKILL_BYTES.saturating_sub(files.total_bytes))
            .unwrap_or(usize::MAX);
        let data = archive
            .read_entry_bounded(idx, remaining)
            .map_err(|_| invalid("skill_zip_unreadable"))?;
        files.add(rel, data)?;
    }
    let _text = files.skill_text()?;
    Ok(files)
}

fn read_bounded_skill_file(
    file: std::fs::File,
    limit: u64,
    err_tag: &str,
) -> BistreResult<Vec<u8>> {
    read_open_file_bounded(file, limit).map_err(|err| {
        if err.kind() == std::io::ErrorKind::InvalidData {
            invalid("skill_too_large")
        } else {
            io_err(err_tag)(err)
        }
    })
}

fn write_skill(
    data_dir: &Path,
    files: &SkillFiles,
    fallback_name: &str,
) -> BistreResult<SkillIndexEntry> {
    let text = files.skill_text()?;
    let (name, _) = skills::parse_skill_frontmatter(&text, fallback_name);
    let folder = validate_skill_slug(&name)?;
    let root = data_dir.join("skills");
    bistre_protocol::ensure_private_dir(&root).map_err(io_err("skills_dir"))?;
    let staging = root.join(format!(".tmp-{}", Uuid::now_v7()));
    let staged = (|| -> std::io::Result<()> {
        for (rel, bytes) in &files.files {
            bistre_protocol::atomic_write_bytes_private(&staging.join(rel), bytes)?;
        }
        Ok(())
    })();
    if let Err(err) = staged {
        if let Err(clean) = std::fs::remove_dir_all(&staging) {
            tracing::warn!(error = %clean, "staged skill not removed");
        }
        return Err(io_err("skill_write")(err));
    }
    let dest = root.join(&folder);
    let old = root.join(format!(".old-{}", Uuid::now_v7()));
    let cleanup = |p: &Path, msg: &str| {
        if let Err(clean) = std::fs::remove_dir_all(p) {
            tracing::warn!(error = %clean, "{msg}");
        }
    };
    let had_old = match std::fs::rename(&dest, &old) {
        Ok(()) => true,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Err(err) => {
            cleanup(&staging, "staged skill not removed");
            return Err(io_err("skill_swap")(err));
        }
    };
    if let Err(err) = std::fs::rename(&staging, &dest) {
        if had_old && let Err(back) = std::fs::rename(&old, &dest) {
            tracing::warn!(error = %back, "old skill not restored");
        }
        cleanup(&staging, "staged skill not removed");
        return Err(io_err("skill_swap")(err));
    }
    if had_old {
        cleanup(&old, "replaced skill not removed");
    }
    let (name, description) = skills::parse_skill_frontmatter(&text, &folder);
    Ok(SkillIndexEntry {
        name,
        description,
        path: dest.join(SKILL_FILE).display().to_string(),
    })
}

fn read_folder(dir: &Path) -> BistreResult<SkillFiles> {
    let mut files = SkillFiles::new();
    let mut pending = vec![PathBuf::new()];
    while let Some(rel) = pending.pop() {
        let cur_dir = dir.join(&rel);
        if !matches!(is_path_reparse_or_symlink(&cur_dir), Ok(false)) {
            continue;
        }
        let entries = std::fs::read_dir(&cur_dir).map_err(io_err("skill_folder_read"))?;
        for entry in entries {
            let entry = entry.map_err(io_err("skill_folder_read"))?;
            let kind = entry.file_type().map_err(io_err("skill_folder_read"))?;
            let name = entry.file_name();
            let entry_path = entry.path();
            if kind.is_symlink()
                || !matches!(is_path_reparse_or_symlink(&entry_path), Ok(false))
                || name.to_string_lossy().eq_ignore_ascii_case(".git")
            {
                continue;
            }
            let child = rel.join(&name);
            let child_str = child.to_string_lossy().replace('\\', "/");
            if is_forbidden_secret_path(&child_str) {
                continue;
            }
            if kind.is_dir() {
                if pending.len() + files.files.len() >= MAX_SKILL_FILES {
                    return Err(invalid("skill_too_large"));
                }
                pending.push(child);
            } else {
                let remaining = MAX_SKILL_BYTES.saturating_sub(files.total_bytes);
                let file =
                    open_file_nofollow(&entry_path, false).map_err(io_err("skill_folder_read"))?;
                if !file.metadata().is_ok_and(|m| m.is_file()) {
                    continue;
                }
                let bytes = read_bounded_skill_file(file, remaining, "skill_folder_read")?;
                files.add(child, bytes)?;
            }
        }
    }
    Ok(files)
}

/// Installs a skill from a local folder, `SKILL.md` file, or `.zip` archive.
pub(crate) fn install_from_path(data_dir: &Path, source: &Path) -> BistreResult<SkillIndexEntry> {
    if !matches!(is_path_reparse_or_symlink(source), Ok(false)) {
        return Err(invalid("skill_source_symlink"));
    }
    let meta = std::fs::symlink_metadata(source).map_err(io_err("skill_source_read"))?;
    let fallback = source
        .file_stem()
        .map_or_default(|s| s.to_string_lossy().into_owned());
    if meta.is_dir() {
        return write_skill(data_dir, &read_folder(source)?, &fallback);
    }
    let is_skill_md = source
        .file_name()
        .is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case(SKILL_FILE));
    if is_skill_md {
        let file = open_file_nofollow(source, false).map_err(io_err("skill_source_read"))?;
        let bytes = read_bounded_skill_file(file, MAX_SKILL_BYTES, "skill_source_read")?;
        let mut files = SkillFiles::new();
        files.add(PathBuf::from(SKILL_FILE), bytes)?;
        let parent = source
            .parent()
            .and_then(Path::file_name)
            .map_or_default(|n| n.to_string_lossy().into_owned());
        return write_skill(data_dir, &files, &parent);
    }
    let is_zip = source
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("zip"));
    if is_zip {
        let cap = u64::try_from(MAX_SKILL_ZIP_BYTES).unwrap_or(u64::MAX);
        let file = open_file_nofollow(source, false).map_err(io_err("skill_source_read"))?;
        let bytes = read_bounded_skill_file(file, cap, "skill_source_read")?;
        return write_skill(data_dir, &parse_skill_zip(&bytes, None)?, &fallback);
    }
    Err(invalid("skill_source_kind"))
}

/// Maps a `https://github.com/` repo, tree, or blob link to its archive URL and subdirectory.
pub(crate) fn github_archive(url: &str) -> BistreResult<(String, PathBuf)> {
    let rest = url
        .trim()
        .strip_prefix("https://github.com/")
        .ok_or_else(|| invalid("skill_url_not_github"))?;
    let rest = rest.split(['?', '#']).next().unwrap_or_default();
    let parts: Vec<&str> = rest.split('/').filter(|p| !p.is_empty()).collect();
    let valid = |p: &str| {
        p.chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
            && p != ".."
            && p != "."
    };
    let (owner, repo) = match parts.as_slice() {
        [owner, repo, ..] if valid(owner) && valid(repo) => (*owner, repo.trim_end_matches(".git")),
        _ => return Err(invalid("skill_url_not_github")),
    };
    let (git_ref, path_parts) = match parts.get(2..) {
        Some([kind, git_ref, path @ ..]) if matches!(*kind, "tree" | "blob") => {
            (*git_ref, path.to_vec())
        }
        Some([]) | None => ("HEAD", Vec::new()),
        Some(_) => return Err(invalid("skill_url_not_github")),
    };
    if !valid(git_ref) || !path_parts.iter().all(|p| valid(p)) {
        return Err(invalid("skill_url_not_github"));
    }
    let mut sub: PathBuf = path_parts.iter().collect();
    if sub.file_name().is_some_and(|n| n == SKILL_FILE) {
        sub.pop();
    }
    Ok((
        format!("https://github.com/{owner}/{repo}/archive/{git_ref}.zip"),
        sub,
    ))
}

/// Downloads and installs a skill from a GitHub link via `PublicWebTransport`.
pub(crate) async fn install_from_github(
    web: &bistre_platform::ssrf::PublicWebTransport,
    data_dir: PathBuf,
    url: &str,
) -> BistreResult<SkillIndexEntry> {
    let (archive_url, sub) = github_archive(url)?;
    let fetched = web.get(&archive_url, MAX_SKILL_ZIP_BYTES).await?;
    if fetched.status != 200 {
        return Err(crate::tool_spill::err_provider("skill_download"));
    }
    if fetched.truncated {
        return Err(invalid("skill_too_large"));
    }
    let fallback = sub
        .file_name()
        .map_or_default(|n| n.to_string_lossy().into_owned());
    crate::off_worker::blocking(move || {
        let files = parse_skill_zip(&fetched.body, Some(&sub))?;
        write_skill(&data_dir, &files, &fallback)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn zip_of(entries: &[(&str, &str)]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
        let mut buf = Vec::new();
        {
            let mut out =
                bistre_platform::mini_zip::MiniZipWriter::new(std::io::Cursor::new(&mut buf));
            for (name, text) in entries {
                out.start_file(*name, true)?;
                out.write_all(text.as_bytes())?;
            }
            out.finish()?;
        }
        Ok(buf)
    }

    #[test]
    fn folder_zip_install_reinstall_replaces() -> TestResult {
        let data = tempdir()?;
        let src = tempdir()?;
        let skill = src.path().join("review");
        std::fs::create_dir_all(skill.join("refs"))?;
        bistre_protocol::atomic_write_bytes(
            &skill.join(SKILL_FILE),
            b"---\nname: Code Review\ndescription: d\n---\nv1",
        )?;
        bistre_protocol::atomic_write_bytes(&skill.join("refs").join("a.md"), b"ref")?;
        let first = install_from_path(data.path(), &skill)?;
        assert_eq!(first.name, "Code Review");
        let folder = data.path().join("skills").join("code-review");
        assert!(std::fs::metadata(folder.join("refs").join("a.md")).is_ok_and(|m| m.is_file()));

        let zip_path = src.path().join("pack.zip");
        bistre_protocol::atomic_write_bytes(
            &zip_path,
            &zip_of(&[
                ("pack/x/SKILL.md", "---\nname: code review\n---\nv2"),
                ("pack/x/notes.txt", "n"),
                ("pack/readme.md", "outside"),
            ])?,
        )?;
        install_from_path(data.path(), &zip_path)?;
        assert_eq!(
            bistre_protocol::read_bounded_to_string(&folder.join(SKILL_FILE), 16 * 1024 * 1024)?,
            "---\nname: code review\n---\nv2"
        );
        assert!(std::fs::metadata(folder.join("notes.txt")).is_ok_and(|m| m.is_file()));
        assert!(std::fs::symlink_metadata(folder.join("refs")).is_err());
        assert!(std::fs::symlink_metadata(folder.join("readme.md")).is_err());
        Ok(())
    }

    #[test]
    fn zip_rejects_traversal_missing_skill_file() -> TestResult {
        let bytes = zip_of(&[
            ("s/SKILL.md", "---\nname: s\n---\nb"),
            ("s/../../evil.txt", "x"),
        ])?;
        assert!(parse_skill_zip(&bytes, None).is_err());
        assert!(parse_skill_zip(&zip_of(&[("a/readme.md", "x")])?, None).is_err());
        Ok(())
    }

    #[test]
    fn github_links_map_to_archive_subdir() -> TestResult {
        let (url, sub) = github_archive("https://github.com/o/r")?;
        assert_eq!(url, "https://github.com/o/r/archive/HEAD.zip");
        assert_eq!(sub, PathBuf::new());
        let (url, sub) = github_archive("https://github.com/o/r/tree/main/skills/pdf")?;
        assert_eq!(url, "https://github.com/o/r/archive/main.zip");
        assert_eq!(sub, PathBuf::from("skills").join("pdf"));
        let (_, sub) = github_archive("https://github.com/o/r/blob/v1/skills/pdf/SKILL.md")?;
        assert_eq!(sub, PathBuf::from("skills").join("pdf"));
        assert!(github_archive("https://example.com/o/r").is_err());
        assert!(github_archive("https://github.com/o/r/tree/main/../x").is_err());
        Ok(())
    }
}

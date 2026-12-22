//! Bistre's own skills, offered in every chat with tools on: `<data dir>/skills/<name>/SKILL.md`.
//! A skill is installed from a folder, a `SKILL.md` file, a zip, or a GitHub link, or saved
//! from a reply. Installing a skill whose name is taken replaces it; saving a reply never does.

use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, open_file_nofollow};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_storage::StorageHandle;
use uuid::Uuid;

use crate::skills::{self, SkillIndexEntry};
use crate::tools::secret_paths::{is_forbidden_secret_path, read_open_file_bounded};
use crate::tools::skill_archive::{
    MAX_SKILL_BYTES, MAX_SKILL_FILES, MAX_SKILL_NAME_CHARS, SKILL_FILE, SkillFiles,
    parse_skill_zip, validate_skill_slug,
};

/// Largest zip (a file or a GitHub download) read for a skill.
pub(crate) const MAX_SKILL_ZIP_BYTES: usize = 32 * 1024 * 1024;
/// Longest description a saved reply gets, in characters.
const MAX_SAVED_DESCRIPTION_CHARS: usize = 200;
/// Most numbered names tried for a saved reply whose name is taken.
const MAX_NAME_SUFFIX: u32 = 99;

fn invalid(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn io_err(detail: &str) -> impl Fn(std::io::Error) -> BistreError + '_ {
    move |err| {
        tracing::warn!(error = %err, detail, "skill file operation failed");
        BistreError::with_detail(DiagnosticKey::InternalError, detail)
    }
}

/// `<data dir>/skills`.
pub(crate) fn skills_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("skills")
}

/// Bistre's skills folder beside the database `storage` opened.
pub(crate) fn app_skills_dir(storage: &StorageHandle) -> Option<PathBuf> {
    storage.db_path().parent().map(skills_dir)
}

/// `roots` with Bistre's skills folder last, for `skill_load`.
pub(crate) fn with_app_skills(storage: &StorageHandle, mut roots: Vec<PathBuf>) -> Vec<PathBuf> {
    roots.extend(app_skills_dir(storage));
    roots
}

/// Whether Bistre's skills folder holds a skill (so `skill_load` is offered without a workspace).
pub(crate) fn has_app_skills(storage: &StorageHandle) -> bool {
    app_skills_dir(storage).is_some_and(|dir| {
        std::fs::read_dir(dir).is_ok_and(|entries| {
            entries.flatten().any(|e| {
                !e.file_name().to_string_lossy().starts_with('.')
                    && std::fs::metadata(e.path().join(SKILL_FILE)).is_ok_and(|m| m.is_file())
            })
        })
    })
}

/// Bistre's installed skills, sorted by name.
pub(crate) fn list(data_dir: &Path) -> Vec<SkillIndexEntry> {
    skills::discover_skills_in(&skills_dir(data_dir))
}

/// Reads up to `max_skills` installed app skill `SKILL.md` files (each capped at
/// `max_bytes_each`) for portable settings export.
pub(crate) fn list_skill_sources(
    data_dir: &Path,
    max_skills: usize,
    max_bytes_each: usize,
) -> Vec<(String, String)> {
    let root = skills_dir(data_dir);
    let Ok(entries) = std::fs::read_dir(&root) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let skill_md = entry.path().join(SKILL_FILE);
        if !matches!(is_path_reparse_or_symlink(&skill_md), Ok(false)) {
            continue;
        }
        let Ok(file) = open_file_nofollow(&skill_md, false) else {
            continue;
        };
        let cap = u64::try_from(max_bytes_each).unwrap_or(u64::MAX);
        if let Ok(raw) = read_open_file_bounded(file, cap)
            && let Ok(text) = String::from_utf8(raw)
        {
            out.push((name, text));
        }
        if out.len() >= max_skills {
            break;
        }
    }
    out.sort_by(|a, b| a.0.cmp(&b.0));
    out
}

/// Installs one portable `SKILL.md` text under `fallback_name` (replacing same slug).
#[cfg(test)]
pub(crate) fn install_skill_markdown(
    data_dir: &Path,
    fallback_name: &str,
    markdown: &str,
) -> BistreResult<SkillIndexEntry> {
    let mut files = SkillFiles::new();
    files.add(PathBuf::from(SKILL_FILE), markdown.as_bytes().to_vec())?;
    write_skill(data_dir, &files, fallback_name, true)
}

/// Removes all installed app skills under `<data_dir>/skills` during user settings reset.
pub(crate) fn clear_all_app_skills(data_dir: &Path) -> BistreResult<()> {
    let root = skills_dir(data_dir);
    match std::fs::remove_dir_all(&root) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(io_err("skills_clear")(err)),
    }
}

/// A folder name from a skill name: lowercase letters, digits, and single hyphens, rejecting
/// Windows reserved DOS device names (`D2-08`).
fn slug(name: &str) -> BistreResult<String> {
    validate_skill_slug(name)
}

/// Writes `files` as the skill named in its `SKILL.md` (else `fallback_name`). The folder is
/// written beside the old one and swapped in by rename, so a failed write leaves the old skill.
fn write_skill(
    data_dir: &Path,
    files: &SkillFiles,
    fallback_name: &str,
    replace: bool,
) -> BistreResult<SkillIndexEntry> {
    let text = files.skill_text()?;
    let (name, _) = skills::parse_skill_frontmatter(&text, fallback_name);
    let base = slug(&name)?;
    let root = skills_dir(data_dir);
    bistre_protocol::ensure_private_dir(&root).map_err(io_err("skills_dir"))?;
    let folder = if replace {
        base
    } else {
        (1..=MAX_NAME_SUFFIX)
            .map(|n| {
                if n == 1 {
                    base.clone()
                } else {
                    format!("{base}-{n}")
                }
            })
            .find(|f| {
                matches!(
                    std::fs::symlink_metadata(root.join(f)),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound
                )
            })
            .ok_or_else(|| invalid("skill_name_taken"))?
    };
    let staging = root.join(format!(".tmp-{}", Uuid::now_v7()));
    let staged = (|| -> std::io::Result<()> {
        for (rel, bytes) in &files.files {
            let dest = staging.join(rel);
            bistre_protocol::atomic_write_bytes_private(&dest, bytes)?;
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
    if is_installed_skill_read_only(&dest) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "skill_read_only",
        ));
    }
    if let Some(existing_text) = read_existing_skill_text(&dest) {
        crate::context::skills::validate_template_tokens_preserved(&existing_text, &text)?;
    }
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

/// Every file under `dir` (symlinks, `.git`, and secret files skipped case-insensitively),
/// bounded via `Read::take` on no-follow handles (`A-132`).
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
            let name_str = name.to_string_lossy();
            let entry_path = entry.path();
            if kind.is_symlink()
                || !matches!(is_path_reparse_or_symlink(&entry_path), Ok(false))
                || name_str.eq_ignore_ascii_case(".git")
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
                let bytes = read_open_file_bounded(file, remaining).map_err(|err| {
                    if err.kind() == std::io::ErrorKind::InvalidData {
                        invalid("skill_too_large")
                    } else {
                        io_err("skill_folder_read")(err)
                    }
                })?;
                files.add(child, bytes)?;
            }
        }
    }
    Ok(files)
}

/// The skill inside a zip: delegated to [`parse_skill_zip`] (`D2-08`, `A-132`).
fn read_zip(bytes: &[u8], subdir: Option<&Path>) -> BistreResult<SkillFiles> {
    parse_skill_zip(bytes, subdir)
}

/// Installs the skill at `source`: a folder with `SKILL.md`, a `SKILL.md` file, or a zip.
pub(crate) fn install_from_path(data_dir: &Path, source: &Path) -> BistreResult<SkillIndexEntry> {
    if !matches!(is_path_reparse_or_symlink(source), Ok(false)) {
        return Err(invalid("skill_source_symlink"));
    }
    let meta = std::fs::symlink_metadata(source).map_err(io_err("skill_source_read"))?;
    let fallback = source
        .file_stem()
        .map_or_default(|s| s.to_string_lossy().into_owned());
    if meta.is_dir() {
        return write_skill(data_dir, &read_folder(source)?, &fallback, true);
    }
    let is_named = |want: &str| {
        source
            .file_name()
            .is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case(want))
    };
    let is_zip = source
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("zip"));
    if is_named(SKILL_FILE) {
        let file = open_file_nofollow(source, false).map_err(io_err("skill_source_read"))?;
        let bytes = read_open_file_bounded(file, MAX_SKILL_BYTES).map_err(|err| {
            if err.kind() == std::io::ErrorKind::InvalidData {
                invalid("skill_too_large")
            } else {
                io_err("skill_source_read")(err)
            }
        })?;
        let mut files = SkillFiles::new();
        files.add(PathBuf::from(SKILL_FILE), bytes)?;
        let parent = source
            .parent()
            .and_then(Path::file_name)
            .map_or_default(|n| n.to_string_lossy().into_owned());
        return write_skill(data_dir, &files, &parent, true);
    }
    if is_zip {
        let cap = u64::try_from(MAX_SKILL_ZIP_BYTES).unwrap_or(u64::MAX);
        let file = open_file_nofollow(source, false).map_err(io_err("skill_source_read"))?;
        let bytes = read_open_file_bounded(file, cap).map_err(|err| {
            if err.kind() == std::io::ErrorKind::InvalidData {
                invalid("skill_too_large")
            } else {
                io_err("skill_source_read")(err)
            }
        })?;
        return write_skill(data_dir, &read_zip(&bytes, None)?, &fallback, true);
    }
    Err(invalid("skill_source_kind"))
}

/// A GitHub link to a repository, or to a folder or `SKILL.md` in it, as the archive URL to
/// download and the skill's folder inside the archive. `/tree/<ref>/…` and `/blob/<ref>/…`
/// links take the first part after `tree` or `blob` as the branch or tag.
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

/// Downloads and installs the skill a GitHub link points at (through `PublicWebTransport`).
pub(crate) async fn install_from_github(
    web: &crate::ssrf::PublicWebTransport,
    data_dir: PathBuf,
    url: &str,
) -> BistreResult<SkillIndexEntry> {
    let (archive_url, sub) = github_archive(url)?;
    let fetched = web.get(&archive_url, MAX_SKILL_ZIP_BYTES).await?;
    if fetched.status != 200 {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "skill_download",
        ));
    }
    if fetched.truncated {
        return Err(invalid("skill_too_large"));
    }
    let fallback = sub
        .file_name()
        .map_or_default(|n| n.to_string_lossy().into_owned());
    crate::off_worker::blocking(move || {
        let files = read_zip(&fetched.body, Some(&sub))?;
        write_skill(&data_dir, &files, &fallback, true)
    })
    .await
}

/// Saves `body` as a new skill named `name` (a free numbered name when it is taken), its
/// description the first line of `body`.
pub(crate) fn save_text_as_skill(
    data_dir: &Path,
    name: &str,
    body: &str,
) -> BistreResult<SkillIndexEntry> {
    let body = body.trim();
    if body.is_empty() {
        return Err(invalid("skill_body_empty"));
    }
    let one_line = |text: &str, max: usize| -> String {
        text.lines()
            .map(str::trim)
            .find(|l| !l.is_empty())
            .unwrap_or_default()
            .trim_start_matches('#')
            .trim()
            .chars()
            .take(max)
            .collect()
    };
    let name_line = one_line(name, MAX_SKILL_NAME_CHARS);
    let description = one_line(body, MAX_SAVED_DESCRIPTION_CHARS);
    let frontmatter =
        crate::context::skills::serialize_safe_frontmatter(&name_line, &description, &[]);
    let text = format!("{frontmatter}\n{body}\n");
    let mut files = SkillFiles::new();
    files.add(PathBuf::from(SKILL_FILE), text.into_bytes())?;
    write_skill(data_dir, &files, &name_line, false)
}

fn read_existing_skill_text(skill_dir: &Path) -> Option<String> {
    let skill_md = skill_dir.join(SKILL_FILE);
    if !matches!(is_path_reparse_or_symlink(&skill_md), Ok(false)) {
        return None;
    }
    let Ok(file) = open_file_nofollow(&skill_md, false) else {
        return None;
    };
    let Ok(raw) = read_open_file_bounded(file, MAX_SKILL_BYTES) else {
        return None;
    };
    match String::from_utf8(raw) {
        Ok(text) => Some(text),
        Err(_) => None,
    }
}

fn is_installed_skill_read_only(skill_dir: &Path) -> bool {
    let Some(text) = read_existing_skill_text(skill_dir) else {
        return false;
    };
    crate::context::skills::parse_full_frontmatter(&text, "").read_only
}

/// Removes the installed skill whose `SKILL.md` is at `skill_path` (inside Bistre's folder).
pub(crate) fn remove(data_dir: &Path, skill_path: &Path) -> BistreResult<()> {
    if !matches!(is_path_reparse_or_symlink(skill_path), Ok(false)) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "skill_symlink",
        ));
    }
    let root = std::fs::canonicalize(skills_dir(data_dir)).map_err(io_err("skills_dir"))?;
    let file = std::fs::canonicalize(skill_path).map_err(io_err("skill_not_found"))?;
    let folder = file
        .parent()
        .filter(|f| f.parent() == Some(root.as_path()))
        .filter(|_| file.file_name().is_some_and(|n| n == SKILL_FILE))
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::ToolPathDenied, "skill_outside"))?;
    if is_installed_skill_read_only(folder) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "skill_read_only",
        ));
    }
    std::fs::remove_dir_all(folder).map_err(io_err("skill_remove"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn zip_of(entries: &[(&str, &str)]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
        let mut out = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        for (name, text) in entries {
            out.start_file(*name, zip::write::SimpleFileOptions::default())?;
            out.write_all(text.as_bytes())?;
        }
        Ok(out.finish()?.into_inner())
    }

    /// A folder, a zip, and a replaced install all land as one skill folder named by the
    /// skill, with the files beside `SKILL.md`.
    #[test]
    fn a_folder_or_zip_installs_and_a_reinstall_replaces() -> TestResult {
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
        let folder = skills_dir(data.path()).join("code-review");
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
            std::fs::read_to_string(folder.join(SKILL_FILE))?,
            "---\nname: code review\n---\nv2"
        );
        assert!(std::fs::metadata(folder.join("notes.txt")).is_ok_and(|m| m.is_file()));
        assert!(
            std::fs::symlink_metadata(folder.join("refs")).is_err(),
            "reinstall replaces old"
        );
        assert!(std::fs::symlink_metadata(folder.join("readme.md")).is_err());
        let listed = list(data.path());
        assert_eq!(listed.len(), 1);
        let first_path = &listed.first().ok_or("missing skill")?.path;
        remove(data.path(), Path::new(first_path))?;
        assert_eq!(list(data.path()), Vec::<SkillIndexEntry>::new());
        Ok(())
    }

    /// A zip entry that climbs out of its folder is rejected fail-closed, and a zip without a
    /// `SKILL.md` installs nothing.
    #[test]
    fn a_zip_never_writes_outside_its_skill() -> TestResult {
        let data = tempdir()?;
        let bytes = zip_of(&[
            ("s/SKILL.md", "---\nname: s\n---\nb"),
            ("s/../../evil.txt", "x"),
        ])?;
        assert!(read_zip(&bytes, None).is_err());
        assert!(read_zip(&zip_of(&[("a/readme.md", "x")])?, None).is_err());
        assert_eq!(list(data.path()), Vec::<SkillIndexEntry>::new());
        Ok(())
    }

    #[test]
    fn github_links_map_to_their_archive_and_folder() -> TestResult {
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

    /// A saved reply becomes a skill named by its chat, described by its first line, and a
    /// second save under the same name gets a numbered folder.
    #[test]
    fn a_saved_reply_never_replaces_a_skill() -> TestResult {
        let data = tempdir()?;
        let first = save_text_as_skill(data.path(), "Trip plan", "# Steps\nBook early.")?;
        assert_eq!(first.name, "Trip plan");
        assert_eq!(first.description, "Steps");
        save_text_as_skill(data.path(), "Trip plan", "Other")?;
        let p2 = skills_dir(data.path()).join("trip-plan-2").join(SKILL_FILE);
        assert!(std::fs::metadata(p2).is_ok_and(|m| m.is_file()));
        assert!(save_text_as_skill(data.path(), "x", "  ").is_err());
        Ok(())
    }
}

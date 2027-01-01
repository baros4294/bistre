//! Engine calls beside the chat runs: the files of a chat, Bistre's own skills, a drafted next
//! message, an assistant's opening message, and every chat as a zip with its files.

use std::{
    io::{Read, Write},
    path::Path,
};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRole, ThreadSummary};
use bistre_storage::StorageHandle;

use crate::{
    attachments::MAX_ATTACHMENT_BYTES,
    off_worker::off_worker,
    utility::{UtilitySlot, clip_chars},
    utility_chat::latest_transcript,
    {BoxFuture, InProcessEngine, chat_files},
};

/// `kv_meta` key prefix of an assistant's opening message (`<prefix><assistant id>`).
pub(crate) const GREETING_KEY_PREFIX: &str = "assistant_greeting:";
/// Longest opening message, in characters.
pub(crate) const MAX_GREETING_CHARS: usize = 8_000;
/// Longest note a drafted message follows, in characters.
const MAX_DRAFT_NOTE_CHARS: usize = 2_000;
/// Longest drafted message, in characters.
const MAX_DRAFT_CHARS: usize = 8_000;
/// Largest chats zip read, and most entries it may hold.
const MAX_CHATS_ZIP_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const MAX_CHATS_ZIP_ENTRIES: usize = 20_000;
const CHATS_FILE: &str = "chats.json";

const DRAFT_MESSAGE_PROMPT: &str = "Write the user's next message in the conversation below, in the user's voice and language, as the user would send it. When the user left a note, the message does what the note says. Return only the message text.";

fn invalid(detail: &str) -> BistreError {
    crate::tool_spill::err_invalid(detail)
}

fn io_err(detail: &'static str) -> impl Fn(std::io::Error) -> BistreError {
    move |err| {
        tracing::warn!(error = %err, detail, "file operation failed");
        crate::tool_spill::err_internal(detail)
    }
}

/// A new chat with an assistant that has an opening message starts with it as the first reply.
pub(crate) fn open_with_greeting(
    storage: &StorageHandle,
    thread: ThreadSummary,
) -> BistreResult<ThreadSummary> {
    if thread.assistant_id.is_empty() {
        return Ok(thread);
    }
    let key = format!("{GREETING_KEY_PREFIX}{}", thread.assistant_id);
    let Some(greeting) = storage.get_kv_meta(&key)?.filter(|g| !g.trim().is_empty()) else {
        return Ok(thread);
    };
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::Assistant,
        clip_chars(greeting.trim(), MAX_GREETING_CHARS),
        Some(r#"{"greeting":true}"#.to_owned()),
    )?;
    storage
        .get_thread(&thread.id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))
}

/// Writes every chat (`chats.json`, the format chat import reads) and the files its messages
/// carry (`attachments/`) to a zip at `dest`, through a temporary file renamed into place.
/// Returns how many files went in; a file missing on disk is logged and left out.
pub(crate) fn export_chats_zip(
    storage: &StorageHandle,
    data_dir: &Path,
    dest: &Path,
) -> BistreResult<u32> {
    let exported = crate::platform::chat_archive::export_all_threads_with_blobs(storage)?;
    let tmp = bistre_protocol::unique_sibling_tmp(dest);
    let mut guard = bistre_protocol::TempFileGuard::new(tmp.clone());
    let file = std::fs::File::create(&tmp).map_err(io_err("zip_create"))?;
    bistre_protocol::restrict_file_permissions(&tmp).map_err(io_err("zip_perms"))?;
    let mut zip = bistre_platform::mini_zip::MiniZipWriter::new(file);
    zip.start_file(CHATS_FILE, true)
        .map_err(|_| invalid("zip_write"))?;
    zip.write_all(exported.json.as_bytes())
        .map_err(io_err("zip_write"))?;
    let mut count = 0_u32;
    let mut copy_buf = vec![0_u8; 64 * 1024];
    for rel in exported.attachment_rel_paths {
        let att = bistre_protocol::StoredAttachment {
            id: String::new(),
            name: String::new(),
            mime_type: String::new(),
            blob_rel_path: rel.clone(),
            size_bytes: 0,
            blake3_hex: String::new(),
        };
        let Some(path) = crate::attachments::resolve_blob_path(data_dir, &att) else {
            tracing::warn!("export: a file path outside attachments/ was left out");
            continue;
        };
        if stream_bounded_attachment_to_zip(&path, &rel, &mut copy_buf, &mut zip)? {
            count = count.saturating_add(1);
        }
    }
    let finished_file = zip.finish().map_err(|_| invalid("zip_write"))?;
    finished_file.sync_all().map_err(io_err("zip_sync"))?;
    drop(finished_file);
    std::fs::rename(&tmp, dest).map_err(io_err("zip_rename"))?;
    guard.disarm();
    Ok(count)
}

/// Streams one regular non-symlink attachment into `zip` using a fixed 64 KiB buffer and a
/// strict `Read::take` cap tied to the validated file size.
fn stream_bounded_attachment_to_zip(
    path: &Path,
    rel: &str,
    buf: &mut [u8],
    zip: &mut bistre_platform::mini_zip::MiniZipWriter<std::fs::File>,
) -> BistreResult<bool> {
    let (src, expected) =
        match crate::platform::storage_gc::open_regular_bounded_file(path, MAX_ATTACHMENT_BYTES) {
            Ok(pair) => pair,
            Err(err) => {
                tracing::warn!(
                    detail = err.detail_code.as_deref().unwrap_or(""),
                    "export: attachment skipped"
                );
                return Ok(false);
            }
        };
    zip.start_file(rel.replace('\\', "/"), true)
        .map_err(|_| invalid("zip_write"))?;
    let mut limited = src.take(expected);
    loop {
        let n = limited.read(buf).map_err(io_err("zip_read"))?;
        if n == 0 {
            break;
        }
        zip.write_all(buf.get(..n).unwrap_or(&[]))
            .map_err(io_err("zip_write"))?;
    }
    Ok(true)
}

/// Imports a zip from `export_chats_zip`: validates `chats.json` schema and budgets FIRST,
/// extracts and deduplicates referenced attachments into a private staged directory with blake3
/// verification, promotes staged blobs atomically into `<data_dir>/attachments/` before SQLite
/// commit, and unlinks only newly promoted blobs if the SQLite commit fails.
pub(crate) fn import_chats_zip(
    storage: &StorageHandle,
    data_dir: &Path,
    src: &Path,
) -> BistreResult<u32> {
    const MAX_CHATS_JSON_BYTES: u64 = 32 * 1024 * 1024;
    let file = std::fs::File::open(src).map_err(io_err("zip_open"))?;
    let meta = file.metadata().map_err(io_err("zip_open"))?;
    if !meta.is_file() || meta.len() > MAX_CHATS_ZIP_BYTES {
        return Err(invalid("import_too_large"));
    }
    let mut zip = bistre_platform::mini_zip::MiniZipArchive::new(file)
        .map_err(|_| invalid("zip_unreadable"))?;
    if zip.len() > MAX_CHATS_ZIP_ENTRIES {
        return Err(invalid("import_too_large"));
    }
    let chats = {
        let idx = zip
            .find_index(CHATS_FILE)
            .ok_or_else(|| invalid("zip_without_chats"))?;
        let raw = zip
            .read_entry_bounded(
                idx,
                usize::try_from(MAX_CHATS_JSON_BYTES + 1).unwrap_or(usize::MAX),
            )
            .map_err(|_| invalid("zip_unreadable"))?;
        if u64::try_from(raw.len()).unwrap_or(u64::MAX) > MAX_CHATS_JSON_BYTES {
            return Err(invalid("import_too_large"));
        }
        String::from_utf8(raw).map_err(|_| invalid("zip_unreadable"))?
    };
    let prepared = crate::platform::chat_archive::prepare_chat_import(&chats, Some(data_dir))?;
    let suffix = bistre_crypto::fs_confinement::random_hex(12).map_err(io_err("zip_stage"))?;
    let stage_dir = data_dir.join(format!(".bistre_import_stage_{suffix}"));
    bistre_protocol::ensure_private_dir(&stage_dir).map_err(io_err("zip_stage"))?;
    let stage = StageDirGuard(stage_dir);
    let staged = bistre_platform::archive_validate::stage_referenced_zip_attachments(
        &mut zip,
        &prepared.referenced_blobs,
        &stage.0,
        u64::try_from(chats.len()).unwrap_or(u64::MAX),
        MAX_ATTACHMENT_BYTES,
        MAX_CHATS_ZIP_BYTES,
    )?;
    let promoted = bistre_platform::archive_validate::promote_staged_attachments(data_dir, staged)?;
    match crate::platform::chat_archive::commit_prepared_chat_import(storage, prepared) {
        Ok(imported) => Ok(imported),
        Err(err) => {
            bistre_platform::archive_validate::rollback_promoted_blobs(&promoted);
            Err(err)
        }
    }
}

struct StageDirGuard(std::path::PathBuf);

impl Drop for StageDirGuard {
    fn drop(&mut self) {
        if let Err(err) = std::fs::remove_dir_all(&self.0)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!("zip stage cleanup skipped: {}", err.kind());
        }
    }
}

impl InProcessEngine {
    async fn draft_next_message_inner(
        &self,
        thread_id: String,
        note: String,
    ) -> BistreResult<String> {
        let note = note.trim();
        if note.chars().count() > MAX_DRAFT_NOTE_CHARS {
            return Err(invalid("draft_note_length"));
        }
        let tid = thread_id.clone();
        let history = off_worker(&self.storage, move |s| {
            let has_messages = s
                .get_thread(&tid)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
                .active_head_node_id
                .is_some();
            if has_messages {
                crate::utility_chat::active_history_in(s, &tid)
            } else {
                Ok(Vec::new())
            }
        })
        .await?;
        let mut prompt = latest_transcript(&history);
        if prompt.is_empty() {
            prompt.push_str("[The conversation has no messages yet]");
        }
        if !note.is_empty() {
            prompt.push_str("\n\n[The user's note for the message]\n");
            prompt.push_str(note);
        }
        let out = self
            .run_utility_completion(
                UtilitySlot::SideQuestion,
                Some(&thread_id),
                DRAFT_MESSAGE_PROMPT,
                &prompt,
                2048,
            )
            .await?;
        if out.text.is_empty() {
            return Err(crate::tool_spill::err_provider("empty_draft"));
        }
        Ok(clip_chars(&out.text, MAX_DRAFT_CHARS))
    }

    super::engine_impl::async_methods! {
        self.list_chat_files(thread_id: String) -> Vec<chat_files::ChatFile> => {
            off_worker(&self.storage, move |s| chat_files::list(s, &thread_id)).await
        };
        self.export_chats_zip(dest_path: String) -> u32 => {
            let dir = self.data_dir.clone();
            off_worker(&self.storage, move |s| export_chats_zip(s, &dir, Path::new(&dest_path))).await
        };
        self.import_chats_zip(src_path: String) -> u32 => {
            let dir = self.data_dir.clone();
            off_worker(&self.storage, move |s| import_chats_zip(s, &dir, Path::new(&src_path))).await
        };
        self.list_app_skills() -> Vec<crate::skills::SkillIndexEntry> => {
            let dir = self.data_dir.join("skills");
            crate::off_worker::blocking(move || Ok(crate::skills::discover_skills_in(&dir))).await
        };
        self.install_skill(source: String) -> crate::skills::SkillIndexEntry => {
            let (dir, src) = (self.data_dir.clone(), source.trim().to_owned());
            if src.starts_with("https://") {
                crate::tools::skill_install::install_from_github(self.web(), dir, &src).await
            } else {
                crate::off_worker::blocking(move || {
                    crate::tools::skill_install::install_from_path(&dir, Path::new(&src))
                })
                .await
            }
        };
        self.save_reply_as_skill(thread_id: String, node_id: String) -> crate::skills::SkillIndexEntry => {
            let skills_dir = self.data_dir.join("skills");
            off_worker(&self.storage, move |s| {
                let node = s
                    .get_node(&thread_id, &node_id)?
                    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
                let slug = format!("skill-{}", node.id.chars().take(8).collect::<String>());
                let dir = skills_dir.join(&slug);
                let content = format!(
                    "---\nname: {slug}\ndescription: Saved from reply\n---\n\n{}\n",
                    node.content.trim()
                );
                let path = dir.join("SKILL.md");
                let path_str = path.display().to_string();
                bistre_protocol::ensure_private_dir(&dir).map_err(io_err("skill_dir"))?;
                bistre_protocol::atomic_write_bytes(&path, content.as_bytes())
                    .map_err(io_err("skill_write"))?;
                Ok(crate::skills::SkillIndexEntry {
                    name: slug,
                    description: "Saved from reply".to_owned(),
                    path: path_str,
                })
            }).await
        };
        self.remove_app_skill(skill_path: String) -> () => {
            let skills_root = self.data_dir.join("skills");
            crate::off_worker::blocking(move || {
                let canon_root = std::fs::canonicalize(&skills_root).map_err(io_err("skill_root"))?;
                let canon_target = std::fs::canonicalize(&skill_path).map_err(io_err("skill_path"))?;
                if !canon_target.starts_with(&canon_root) || canon_target == canon_root {
                    return Err(invalid("skill_path_outside_root"));
                }
                if let Some(parent) = canon_target.parent()
                    && parent.starts_with(&canon_root)
                    && parent != canon_root
                {
                    std::fs::remove_dir_all(parent).map_err(io_err("skill_remove"))?;
                }
                Ok(())
            }).await
        };
        self.draft_next_message(thread_id: String, note: String) -> String => {
            self.draft_next_message_inner(thread_id, note).await
        };
    }
}

#[cfg(test)]
#[path = "chat_extras_tests.rs"]
mod tests;

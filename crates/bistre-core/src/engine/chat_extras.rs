//! Engine calls beside the chat runs: the files of a chat, Bistre's own skills, a drafted next
//! message, an assistant's opening message, every chat as a zip with its files, and a
//! character card saved as a PNG.

use std::io::{Read, Write};
use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRole, ThreadSummary};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::attachments::{MAX_ATTACHMENT_BYTES, store_attachment_bytes};
use crate::off_worker::{blocking, off_worker};
use crate::skills::SkillIndexEntry;
use crate::utility::{UtilitySlot, clip_chars};
use crate::utility_chat::latest_transcript;
use crate::{BoxFuture, InProcessEngine, chat_files, skill_install};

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
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn io_err(detail: &'static str) -> impl Fn(std::io::Error) -> BistreError {
    move |err| {
        tracing::warn!(error = %err, detail, "file operation failed");
        BistreError::with_detail(DiagnosticKey::InternalError, detail)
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
        Some(serde_json::json!({ "greeting": true }).to_string()),
    )?;
    storage
        .get_thread(&thread.id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))
}

/// The blob paths of every file the archive's messages carry.
fn archive_blobs(archive: &Value) -> Vec<String> {
    let mut out = Vec::new();
    let threads = archive.get("threads").and_then(Value::as_array);
    for node in threads
        .into_iter()
        .flatten()
        .filter_map(|t| t.get("nodes").and_then(Value::as_array))
        .flatten()
    {
        let meta = node.get("provider_meta_json").and_then(Value::as_str);
        for att in crate::attachments::parse_node_attachments(meta) {
            if !out.contains(&att.blob_rel_path) {
                out.push(att.blob_rel_path);
            }
        }
    }
    out
}

/// Writes every chat (`chats.json`, the format chat import reads) and the files its messages
/// carry (`attachments/`) to a zip at `dest`, through a temporary file renamed into place.
/// Returns how many files went in; a file missing on disk is logged and left out.
pub(crate) fn export_chats_zip(
    storage: &StorageHandle,
    data_dir: &Path,
    dest: &Path,
) -> BistreResult<u32> {
    let json = crate::storage_files::export_all_threads_json(storage)?;
    let archive: Value = serde_json::from_str(&json).map_err(|_| invalid("export_json"))?;
    let tmp = bistre_protocol::unique_sibling_tmp(dest);
    let mut guard = bistre_protocol::TempFileGuard::new(tmp.clone());
    let file = std::fs::File::create(&tmp).map_err(io_err("zip_create"))?;
    bistre_protocol::restrict_file_permissions(&tmp).map_err(io_err("zip_perms"))?;
    let mut zip = zip::ZipWriter::new(file);
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated)
        .large_file(true);
    zip.start_file(CHATS_FILE, opts)
        .map_err(|_| invalid("zip_write"))?;
    zip.write_all(json.as_bytes())
        .map_err(io_err("zip_write"))?;
    let mut count = 0_u32;
    let mut copy_buf = vec![0_u8; 64 * 1024];
    for rel in archive_blobs(&archive) {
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
        if stream_bounded_attachment_to_zip(&path, &rel, opts, &mut copy_buf, &mut zip)? {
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
/// strict `Read::take` cap tied to the validated file size (`A-124`).
fn stream_bounded_attachment_to_zip(
    path: &Path,
    rel: &str,
    opts: zip::write::SimpleFileOptions,
    buf: &mut [u8],
    zip: &mut zip::ZipWriter<std::fs::File>,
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
    zip.start_file(rel.replace('\\', "/"), opts)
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

/// Imports a zip from `export_chats_zip`: each file is checked against its content hash
/// (the name) before it is stored, then the chats are imported. Returns the chats imported.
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
    let mut zip = zip::ZipArchive::new(file).map_err(|_| invalid("zip_unreadable"))?;
    if zip.len() > MAX_CHATS_ZIP_ENTRIES {
        return Err(invalid("import_too_large"));
    }
    let mut chats: Option<String> = None;
    let mut total_extracted_bytes = 0_u64;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|_| invalid("zip_unreadable"))?;
        let Some(name) = entry.enclosed_name() else {
            continue;
        };
        let name = name.to_string_lossy().replace('\\', "/");
        if name == CHATS_FILE {
            let mut text = String::new();
            entry
                .by_ref()
                .take(MAX_CHATS_JSON_BYTES + 1)
                .read_to_string(&mut text)
                .map_err(|_| invalid("zip_unreadable"))?;
            let read_len = u64::try_from(text.len()).unwrap_or(u64::MAX);
            if read_len > MAX_CHATS_JSON_BYTES {
                return Err(invalid("import_too_large"));
            }
            total_extracted_bytes = total_extracted_bytes.saturating_add(read_len);
            if total_extracted_bytes > MAX_CHATS_ZIP_BYTES {
                return Err(invalid("import_too_large"));
            }
            chats = Some(text);
            continue;
        }
        let Some(file_name) = name.strip_prefix("attachments/") else {
            continue;
        };
        let Some((hash, _)) = file_name.split_once('.') else {
            continue;
        };
        if entry.size() > MAX_ATTACHMENT_BYTES {
            return Err(invalid("attachment_too_large"));
        }
        let mut bytes = Vec::new();
        entry
            .by_ref()
            .take(MAX_ATTACHMENT_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| invalid("zip_unreadable"))?;
        let read_len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
        if read_len > MAX_ATTACHMENT_BYTES {
            return Err(invalid("attachment_too_large"));
        }
        total_extracted_bytes = total_extracted_bytes.saturating_add(read_len);
        if total_extracted_bytes > MAX_CHATS_ZIP_BYTES {
            return Err(invalid("import_too_large"));
        }
        if blake3::hash(&bytes).to_hex().as_str() != hash {
            return Err(invalid("zip_file_changed"));
        }
        store_attachment_bytes(
            data_dir,
            file_name.to_owned(),
            "application/octet-stream".to_owned(),
            &bytes,
        )?;
    }
    let chats = chats.ok_or_else(|| invalid("zip_without_chats"))?;
    crate::storage_files::import_threads_json(storage, &chats)
}

impl InProcessEngine {
    /// The open chat's files, newest first (`chat_files`).
    pub fn list_chat_files(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<chat_files::ChatFile>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            chat_files::list(s, &thread_id)
        }))
    }

    /// Bistre's installed skills.
    pub fn list_app_skills(&self) -> BoxFuture<'_, BistreResult<Vec<SkillIndexEntry>>> {
        let dir = self.data_dir.clone();
        Box::pin(blocking(move || Ok(skill_install::list(&dir))))
    }

    /// Installs a skill from a GitHub link (`https://github.com/...`) or a local folder,
    /// `SKILL.md`, or zip path.
    pub fn install_skill(&self, source: String) -> BoxFuture<'_, BistreResult<SkillIndexEntry>> {
        let dir = self.data_dir.clone();
        Box::pin(async move {
            let source = source.trim().to_owned();
            if source.starts_with("https://") {
                return skill_install::install_from_github(&self.web, dir, &source).await;
            }
            blocking(move || skill_install::install_from_path(&dir, Path::new(&source))).await
        })
    }

    /// Saves a reply as a new skill named by its chat.
    pub fn save_reply_as_skill(
        &self,
        thread_id: String,
        node_id: String,
    ) -> BoxFuture<'_, BistreResult<SkillIndexEntry>> {
        let dir = self.data_dir.clone();
        Box::pin(off_worker(&self.storage, move |s| {
            let thread = s
                .get_thread(&thread_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let node = s
                .list_branch(&thread_id, &node_id)?
                .pop()
                .filter(|n| n.id == node_id && n.role == NodeRole::Assistant)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            skill_install::save_text_as_skill(&dir, &thread.title, &node.content)
        }))
    }

    /// Removes an installed skill by the path of its `SKILL.md`.
    pub fn remove_app_skill(&self, skill_path: String) -> BoxFuture<'_, BistreResult<()>> {
        let dir = self.data_dir.clone();
        Box::pin(blocking(move || {
            skill_install::remove(&dir, Path::new(&skill_path))
        }))
    }

    /// Drafts the user's next message (to edit before sending), following `note` when given.
    /// Nothing is saved to the chat; the spend is booked on it.
    pub fn draft_next_message(
        &self,
        thread_id: String,
        note: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let note = note.trim();
            if note.chars().count() > MAX_DRAFT_NOTE_CHARS {
                return Err(invalid("draft_note_length"));
            }
            // A chat with no messages yet gets an opening message.
            let has_messages = self
                .storage
                .get_thread(&thread_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
                .active_head_node_id
                .is_some();
            let history = if has_messages {
                self.active_history(&thread_id)?
            } else {
                Vec::new()
            };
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
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "empty_draft",
                ));
            }
            Ok(clip_chars(&out.text, MAX_DRAFT_CHARS))
        })
    }

    /// Writes every chat with its files to a zip at `dest_path`; returns the files written.
    pub fn export_chats_zip(&self, dest_path: String) -> BoxFuture<'_, BistreResult<u32>> {
        let dir = self.data_dir.clone();
        Box::pin(off_worker(&self.storage, move |s| {
            export_chats_zip(s, &dir, Path::new(&dest_path))
        }))
    }

    /// Imports the chats and files of a zip from `export_chats_zip`.
    pub fn import_chats_zip(&self, src_path: String) -> BoxFuture<'_, BistreResult<u32>> {
        let dir = self.data_dir.clone();
        Box::pin(off_worker(&self.storage, move |s| {
            import_chats_zip(s, &dir, Path::new(&src_path))
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::ThreadMode;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    /// Every chat and its files survive a zip round trip, and a file changed inside the zip
    /// stops the import before any chat is added.
    #[test]
    fn chats_and_their_files_round_trip_through_a_zip() -> TestResult {
        let src_dir = tempdir()?;
        let src = StorageHandle::open(src_dir.path().join("a.sqlite"))?;
        let att = store_attachment_bytes(
            src_dir.path(),
            "p.png".to_owned(),
            "image/png".to_owned(),
            b"png",
        )?;
        let t = src.create_thread(None, "Trip", ThreadMode::Act, None, None)?;
        src.append_node(
            t.id,
            None,
            NodeRole::User,
            "see".to_owned(),
            Some(serde_json::json!({ "attachments": [att] }).to_string()),
        )?;
        let zip_path = src_dir.path().join("chats.zip");
        assert_eq!(export_chats_zip(&src, src_dir.path(), &zip_path)?, 1);

        let dest_dir = tempdir()?;
        let dest = StorageHandle::open(dest_dir.path().join("b.sqlite"))?;
        assert_eq!(import_chats_zip(&dest, dest_dir.path(), &zip_path)?, 1);
        let blob = dest_dir.path().join(&att.blob_rel_path);
        assert_eq!(std::fs::read(blob)?, b"png");
        let imported = dest.list_threads(None)?;
        let [imported_thread] = imported.as_slice() else {
            return Err("expected 1 imported thread".into());
        };
        let files = chat_files::list(&dest, &imported_thread.id)?;
        assert_eq!(files.len(), 1);

        let bad = src_dir.path().join("bad.zip");
        let mut zip = zip::ZipWriter::new(std::fs::File::create(&bad)?);
        let opts = zip::write::SimpleFileOptions::default();
        zip.start_file(CHATS_FILE, opts)?;
        zip.write_all(crate::storage_files::export_all_threads_json(&src)?.as_bytes())?;
        zip.start_file(att.blob_rel_path.clone(), opts)?;
        zip.write_all(b"changed")?;
        zip.finish()?;
        let fresh = StorageHandle::open(dest_dir.path().join("c.sqlite"))?;
        assert!(import_chats_zip(&fresh, dest_dir.path(), &bad).is_err());
        assert_eq!(fresh.list_threads(None)?, Vec::<ThreadSummary>::new());
        Ok(())
    }

    /// An assistant's opening message starts its new chats outside Write mode.
    #[test]
    fn an_opening_message_starts_the_assistants_new_chats() -> TestResult {
        let dir = tempdir()?;
        let s = StorageHandle::open(dir.path().join("g.sqlite"))?;
        let assistant = s
            .list_assistants()?
            .into_iter()
            .next()
            .ok_or("no assistant")?;
        s.set_kv_meta(
            format!("{GREETING_KEY_PREFIX}{}", assistant.id),
            "Hello there".to_owned(),
        )?;
        let chat = s.create_thread(None, "c", ThreadMode::Act, None, Some(&assistant.id))?;
        let opened = open_with_greeting(&s, chat)?;
        let nodes = s.list_nodes(&opened.id)?;
        let [first] = nodes.as_slice() else {
            return Err("expected 1 node".into());
        };
        assert_eq!(first.role, NodeRole::Assistant);
        let head = opened.active_head_node_id.as_deref();
        assert_eq!(head, Some(first.id.as_str()));
        Ok(())
    }

    #[test]
    fn the_draft_prompt_follows_the_prompt_rules() {
        let breaks = crate::test_support::prompt_rule_breaks(DRAFT_MESSAGE_PROMPT);
        assert_eq!(breaks, Vec::<String>::new());
    }
}

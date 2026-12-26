//! Every file in a chat, newest first: the files you sent and the files replies and tools
//! made, read from the messages that carry them (all branches, loaded or not).

use std::collections::HashSet;

use bistre_protocol::{BistreResult, NodeRole};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};

/// Most messages with files one list reads (the newest).
const MAX_FILE_MESSAGES: usize = 500;
/// Most files one list holds.
pub(crate) const MAX_CHAT_FILES: usize = 500;

/// One file of a chat and the message it came with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatFile {
    pub node_id: String,
    /// You sent it; otherwise a reply or a tool made it.
    pub from_user: bool,
    pub name: String,
    pub mime_type: String,
    pub size_bytes: u64,
    pub blob_rel_path: String,
    pub created_at_ms: i64,
}

/// The chat's files, newest first; a file sent again (an edited message keeps its files)
/// shows once, at its newest message.
pub(crate) fn list(storage: &StorageHandle, thread_id: &str) -> BistreResult<Vec<ChatFile>> {
    let nodes = storage.list_nodes_with_files(thread_id, MAX_FILE_MESSAGES)?;
    Ok(from_nodes(nodes))
}

/// Projects chat files from pre-fetched file-bearing nodes without touching SQLite.
pub(crate) fn from_nodes(nodes: Vec<bistre_protocol::NodeRecord>) -> Vec<ChatFile> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for node in nodes {
        for att in crate::attachments::parse_node_attachments(node.provider_meta_json.as_deref()) {
            if out.len() >= MAX_CHAT_FILES {
                return out;
            }
            if !seen.insert(att.blob_rel_path.clone()) {
                continue;
            }
            out.push(ChatFile {
                node_id: node.id.clone(),
                from_user: node.role == NodeRole::User,
                name: att.name,
                mime_type: att.mime_type,
                size_bytes: att.size_bytes,
                blob_rel_path: att.blob_rel_path,
                created_at_ms: node.created_at_ms,
            });
        }
    }
    out
}

pub(crate) fn build_remote_delete_request(
    target: &super::remote_cleanup::RemoteDeleteTarget<'_>,
    auth_mode: crate::providers::AuthMode,
    custom_headers: &[crate::custom_headers::CustomHeader],
) -> BistreResult<(String, http::header::HeaderMap)> {
    crate::privacy_policy::require_secure_provider_url(
        target.base_url,
        target.allow_insecure_http,
    )?;
    let mut url = if target.dialect == bistre_protocol::ProviderDialect::GoogleGemini {
        let clean_base = target.dialect.api_root(target.base_url);
        let clean_name = target.file_id.trim_start_matches('/');
        format!("{clean_base}/v1beta/{clean_name}")
    } else {
        format!(
            "{}/files/{}",
            target.base_url.trim_end_matches('/'),
            target.file_id
        )
    };
    let mut headers = http::header::HeaderMap::new();
    for h in custom_headers {
        headers.insert(h.name().clone(), h.value().clone());
    }
    if target.dialect == bistre_protocol::ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            http::header::HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION),
        );
        headers.insert(
            "anthropic-beta",
            http::header::HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_BETA_FILES),
        );
    }
    match auth_mode {
        crate::providers::AuthMode::Query => {
            let trimmed_key = target.api_key.trim();
            if trimmed_key.is_empty() {
                return Err(bistre_protocol::BistreError::new(
                    bistre_protocol::DiagnosticKey::ProviderAuthFailed,
                ));
            }
            let mut parsed = crate::url_parse::Url::parse(&url).map_err(|_| {
                bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::InvalidInput)
            })?;
            parsed.query_pairs_mut().append_pair("key", trimmed_key);
            url = parsed.to_string();
        }
        crate::providers::AuthMode::Bearer => {
            crate::credentials::apply_auth_header(
                bistre_protocol::ProviderDialect::CustomOpenAi,
                target.api_key,
                &mut headers,
            )?;
        }
        crate::providers::AuthMode::Native => {
            crate::credentials::apply_auth_header(target.dialect, target.api_key, &mut headers)?;
        }
    }
    Ok((url, headers))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn meta(files: &[(&str, &str)]) -> String {
        let list: Vec<_> = files
            .iter()
            .map(|(name, blob)| {
                serde_json::json!({
                    "id": format!("att_{name}"), "name": name, "mime_type": "image/png",
                    "blob_rel_path": blob, "size_bytes": 3, "blake3_hex": "",
                })
            })
            .collect();
        serde_json::json!({ "attachments": list }).to_string()
    }

    /// Files from every branch are listed newest first, a re-sent file once, and messages
    /// without files are skipped.
    #[test]
    fn the_chat_lists_sent_and_made_files_once_newest_first() -> TestResult {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("f.sqlite"))?;
        let t =
            storage.create_thread(None, "Files", bistre_protocol::ThreadMode::Act, None, None)?;
        let ask = storage.append_node(
            t.id.clone(),
            None,
            NodeRole::User,
            "see".to_owned(),
            Some(meta(&[("a.png", "attachments/a.png")])),
        )?;
        storage.append_node(
            t.id.clone(),
            Some(ask.id.clone()),
            NodeRole::Assistant,
            "plain".to_owned(),
            None,
        )?;
        let reply = storage.append_node(
            t.id.clone(),
            Some(ask.id.clone()),
            NodeRole::Assistant,
            "made".to_owned(),
            Some(meta(&[("b.png", "attachments/b.png")])),
        )?;
        storage.append_node(
            t.id.clone(),
            Some(reply.id.clone()),
            NodeRole::User,
            "again".to_owned(),
            Some(meta(&[("a.png", "attachments/a.png")])),
        )?;
        let files = list(&storage, &t.id)?;
        let names: Vec<(&str, bool)> = files
            .iter()
            .map(|f| (f.name.as_str(), f.from_user))
            .collect();
        assert_eq!(names, [("a.png", true), ("b.png", false)]);
        assert_eq!(
            files.get(1).map(|f| f.node_id.as_str()),
            Some(reply.id.as_str())
        );
        Ok(())
    }
}

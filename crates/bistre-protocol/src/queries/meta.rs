//! Single-pass UI node metadata projection stripping opaque replay keys.

use crate::StoredAttachment;

/// Keys of a node's metadata the app never reads: opaque reasoning payloads and
/// signatures, server chain state, and parts delivered typed elsewhere (grounding through
/// `list_thread_grounding`, attachments on the node DTO). They stay in storage for replay.
pub const UI_HIDDEN_META_KEYS: [&str; 5] = [
    "reasoning_blocks",
    "server_state",
    "grounding",
    "attachments",
    "origin",
];

/// Single-pass projection of a stored `NodeRecord.provider_meta_json` for UI DTOs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProjectedNodeMeta {
    pub slim_meta_json: Option<String>,
    pub attachments: Vec<StoredAttachment>,
    pub context_chips: Vec<crate::ContextAttachmentChip>,
    pub interrupted: bool,
    pub truncated: bool,
}

pub(crate) fn append_json_key(buf: &mut String, key: &str) {
    if key.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\') {
        buf.push('"');
        buf.push_str(key);
        buf.push_str("\":");
    } else if let Ok(escaped) = serde_json::to_string(key) {
        buf.push_str(&escaped);
        buf.push(':');
    }
}

struct ProjectedMetaVisitor<'a> {
    raw_len: usize,
    _marker: core::marker::PhantomData<&'a ()>,
}

impl<'de> serde::de::Visitor<'de> for ProjectedMetaVisitor<'de> {
    type Value = ProjectedNodeMeta;

    fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
    where
        A: serde::de::MapAccess<'de>,
    {
        let mut out = ProjectedNodeMeta::default();
        let mut slim = String::with_capacity(self.raw_len.clamp(2, 256));
        slim.push('{');
        let mut first = true;

        while let Some(key) = map.next_key::<std::borrow::Cow<'de, str>>()? {
            match key.as_ref() {
                "attachments" => {
                    let raw_atts: &'de serde_json::value::RawValue = map.next_value()?;
                    match serde_json::from_str::<Vec<StoredAttachment>>(raw_atts.get()) {
                        Ok(v) => out.attachments = v,
                        Err(err) => {
                            tracing::debug!(error = %err, "parse node attachments failed");
                        }
                    }
                }
                "context_attachments" => {
                    let raw_ctx: &'de serde_json::value::RawValue = map.next_value()?;
                    match serde_json::from_str::<Vec<crate::ResolvedContextItem>>(raw_ctx.get()) {
                        Ok(items) => {
                            out.context_chips = items
                                .iter()
                                .filter(|item| item.ok && !item.content.trim().is_empty())
                                .map(crate::ContextAttachmentChip::from)
                                .collect();
                        }
                        Err(err) => {
                            tracing::debug!(error = %err, "parse node context attachments failed");
                        }
                    }
                }
                k if UI_HIDDEN_META_KEYS.contains(&k) => {
                    let _ignored: serde::de::IgnoredAny = map.next_value()?;
                }
                k => {
                    let raw_val: &'de serde_json::value::RawValue = map.next_value()?;
                    let trimmed = raw_val.get().trim();
                    if k == "interrupted" {
                        out.interrupted = trimmed == "true";
                    } else if k == "truncated" {
                        out.truncated = trimmed == "true";
                    }
                    if !first {
                        slim.push(',');
                    }
                    first = false;
                    append_json_key(&mut slim, k);
                    slim.push_str(trimmed);
                }
            }
        }
        slim.push('}');
        out.slim_meta_json = Some(slim);
        Ok(out)
    }
}

/// Parses `NodeRecord.provider_meta_json` in a single pass, extracting `interrupted`,
/// `truncated`, `attachments`, and compact `context_chips` while stripping
/// [`UI_HIDDEN_META_KEYS`] and raw context payloads from the UI-visible metadata payload.
#[must_use]
pub fn project_node_meta_single_pass(raw: Option<&str>) -> ProjectedNodeMeta {
    let Some(text) = raw else {
        return ProjectedNodeMeta::default();
    };
    let mut de = serde_json::Deserializer::from_str(text);
    let visitor = ProjectedMetaVisitor {
        raw_len: text.len(),
        _marker: core::marker::PhantomData,
    };
    if let Ok(projected) = serde::Deserializer::deserialize_map(&mut de, visitor)
        && de.end().is_ok()
    {
        return projected;
    }
    ProjectedNodeMeta {
        slim_meta_json: Some(text.to_owned()),
        ..ProjectedNodeMeta::default()
    }
}

/// Returns the slim UI metadata JSON (everything except [`UI_HIDDEN_META_KEYS`]).
#[must_use]
pub fn ui_node_meta(raw: Option<&str>) -> Option<String> {
    project_node_meta_single_pass(raw).slim_meta_json
}

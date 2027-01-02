//! Rich MCP `tools/call` output parsing with bounded media attachment caps and magic-byte MIME
//! verification.

use bistre_protocol::ThinDeserialize;
use std::path::Path;

use base64::Engine as _;
use bistre_protocol::finish::{OptBool, OptStr};
use bistre_protocol::{BistreResult, StoredAttachment};
use serde::Deserialize;
use serde_json::value::RawValue;

use crate::mcp::MAX_MCP_TOOL_RESULT_BYTES;
use crate::mcp::mcp_support::mcp_err;

/// Maximum content items scanned in one MCP `tools/call` result.
const MAX_MCP_CONTENT_ITEMS: usize = 256;
/// Maximum media attachments persisted from one MCP `tools/call` result.
pub(crate) const MAX_MCP_MEDIA_ATTACHMENTS: usize = 8;
/// Maximum decoded byte size for one MCP media blob (`16 MiB`).
const MAX_MCP_MEDIA_BLOB_BYTES: usize = 16 * 1024 * 1024;
/// Upper bound on base64 input bytes before decoding (`16 MiB` decoded).
const MAX_MCP_MEDIA_B64_BYTES: usize = (MAX_MCP_MEDIA_BLOB_BYTES / 3 + 2) * 4;

/// Parsed rich outcome of an MCP `tools/call` invocation (`content[]` + `isError`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpToolCallOutput {
    pub text: String,
    pub is_error: bool,
    pub media_attachments: Vec<StoredAttachment>,
}

#[derive(Default)]
struct BoundedContent<'a>(Vec<&'a RawValue>);

impl<'de: 'a, 'a> Deserialize<'de> for BoundedContent<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ContentVisitor;
        impl<'de> serde::de::Visitor<'de> for ContentVisitor {
            type Value = BoundedContent<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("an optional content array")
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut items = Vec::new();
                while items.len() < MAX_MCP_CONTENT_ITEMS {
                    let Some(item) = seq.next_element::<&'de RawValue>()? else {
                        return Ok(BoundedContent(items));
                    };
                    items.push(item);
                }
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(BoundedContent(items))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_some<D2: serde::Deserializer<'de>>(
                self,
                d: D2,
            ) -> Result<Self::Value, D2::Error> {
                d.deserialize_any(self)
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map
                    .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                    .is_some()
                {}
                Ok(BoundedContent::default())
            }
        }
        deserializer.deserialize_any(ContentVisitor)
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct McpCallResultWire<'a> {
    #[thin_serde(rename = "isError")]
    is_error_camel: OptBool,
    is_error: OptBool,
    content: BoundedContent<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ContentItemWire<'a> {
    #[thin_serde(rename = "type")]
    kind: OptStr<'a>,
    text: OptStr<'a>,
    #[thin_serde(rename = "mimeType")]
    mime_type_camel: OptStr<'a>,
    mime_type: OptStr<'a>,
    data: OptStr<'a>,
    uri: OptStr<'a>,
    name: OptStr<'a>,
    resource: Option<&'a RawValue>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ResourceWire<'a> {
    uri: OptStr<'a>,
    text: OptStr<'a>,
}

/// Parses an MCP `tools/call` raw JSON-RPC `result` (`content[]`, `isError`) without building a
/// `serde_json::Value` DOM, persisting up to [`MAX_MCP_MEDIA_ATTACHMENTS`] verified base64
/// `image` / `audio` payloads into `<data_dir>/attachments/` after magic-byte MIME sniffing, and
/// capping text at `256 KiB`.
pub(crate) fn parse_mcp_call_result_raw(
    raw: &RawValue,
    data_dir: Option<&Path>,
) -> BistreResult<McpToolCallOutput> {
    let raw_str = raw.get();
    let wire = if raw_str.trim_start().starts_with('{') {
        serde_json::from_str::<McpCallResultWire<'_>>(raw_str).map_err(|err| {
            tracing::debug!(%err, "mcp tools/call result json decode failed");
            mcp_err("mcp_json")
        })?
    } else {
        serde_json::from_str::<serde::de::IgnoredAny>(raw_str).map_err(|err| {
            tracing::debug!(%err, "mcp tools/call scalar result json decode failed");
            mcp_err("mcp_json")
        })?;
        McpCallResultWire::default()
    };
    let is_error = wire.is_error_camel.0.or(wire.is_error.0).unwrap_or(false);
    let mut text_acc = BoundedTextAccumulator::default();
    let mut media_attachments: Vec<StoredAttachment> = Vec::new();

    for item_raw in wire.content.0 {
        parse_content_item(item_raw, data_dir, &mut text_acc, &mut media_attachments);
    }

    let rendered = if text_acc.has_part {
        text_acc.finish()
    } else {
        if raw_str.len() > MAX_MCP_TOOL_RESULT_BYTES {
            let cut = raw_str.floor_char_boundary(MAX_MCP_TOOL_RESULT_BYTES);
            let prefix = raw_str.get(..cut).unwrap_or(raw_str);
            return Ok(McpToolCallOutput {
                text: format!("{prefix}...[truncated_256kib]"),
                is_error,
                media_attachments,
            });
        }
        raw_str.to_owned()
    };
    Ok(McpToolCallOutput {
        text: rendered,
        is_error,
        media_attachments,
    })
}

#[derive(Default)]
struct BoundedTextAccumulator {
    buf: String,
    has_part: bool,
    truncated: bool,
}

impl BoundedTextAccumulator {
    fn push(&mut self, piece: &str) {
        if self.truncated {
            return;
        }
        if self.has_part {
            if self.buf.len() >= MAX_MCP_TOOL_RESULT_BYTES {
                self.truncated = true;
                return;
            }
            self.buf.push('\n');
        }
        self.has_part = true;
        let remaining = MAX_MCP_TOOL_RESULT_BYTES.saturating_sub(self.buf.len());
        if piece.len() <= remaining {
            self.buf.push_str(piece);
        } else {
            let cut = piece.floor_char_boundary(remaining);
            self.buf.push_str(piece.get(..cut).unwrap_or(""));
            self.truncated = true;
        }
    }

    fn finish(mut self) -> String {
        if self.truncated {
            self.buf.push_str("...[truncated_256kib]");
        }
        self.buf
    }
}

fn parse_content_item(
    item_raw: &RawValue,
    data_dir: Option<&Path>,
    text_acc: &mut BoundedTextAccumulator,
    media_attachments: &mut Vec<StoredAttachment>,
) {
    let raw_str = item_raw.get();
    let item = if raw_str.trim_start().starts_with('{') {
        match serde_json::from_str::<ContentItemWire<'_>>(raw_str) {
            Ok(parsed) => parsed,
            Err(err) => {
                tracing::debug!(%err, "mcp content item failed wire parse");
                ContentItemWire::default()
            }
        }
    } else {
        ContentItemWire::default()
    };
    let kind = item.kind.as_deref().unwrap_or("");
    match kind {
        "text" => {
            if let Some(t) = item.text.as_deref() {
                text_acc.push(t);
            }
        }
        "image" | "audio" => {
            handle_media_item(&item, kind, data_dir, text_acc, media_attachments);
        }
        "resource" => {
            if let Some(res_raw) = item.resource {
                let res_str = res_raw.get();
                let res = if res_str.trim_start().starts_with('{') {
                    match serde_json::from_str::<ResourceWire<'_>>(res_str) {
                        Ok(parsed) => parsed,
                        Err(err) => {
                            tracing::debug!(%err, "mcp resource content failed wire parse");
                            ResourceWire::default()
                        }
                    }
                } else {
                    ResourceWire::default()
                };
                let uri = res.uri.as_deref().unwrap_or("resource");
                if let Some(t) = res.text.as_deref() {
                    if !text_acc.truncated {
                        text_acc.push(&format!("[Resource: {uri}]\n{t}"));
                    }
                } else {
                    text_acc.push(&format!("[Binary resource: {uri}]"));
                }
            }
        }
        "resource_link" => {
            let uri = item.uri.as_deref().unwrap_or("");
            let name = item.name.as_deref().unwrap_or(uri);
            text_acc.push(&format!("[Resource link: {name} ({uri})]"));
        }
        _ => {
            if !text_acc.truncated {
                let compacted = compact_raw_json_bounded(raw_str, MAX_MCP_TOOL_RESULT_BYTES + 1);
                text_acc.push(&compacted);
            }
        }
    }
}

fn handle_media_item(
    item: &ContentItemWire<'_>,
    kind: &str,
    data_dir: Option<&Path>,
    text_acc: &mut BoundedTextAccumulator,
    media_attachments: &mut Vec<StoredAttachment>,
) {
    let claimed_mime = item
        .mime_type_camel
        .as_deref()
        .or_else(|| item.mime_type.as_deref())
        .unwrap_or(if kind == "image" {
            "image/png"
        } else {
            "audio/wav"
        });
    if media_attachments.len() >= MAX_MCP_MEDIA_ATTACHMENTS {
        text_acc.push(&format!("[MCP {kind} omitted: attachment cap reached]"));
        return;
    }
    if let Some(b64) = item.data.as_deref()
        && let Some(dir) = data_dir
        && let Some(att) = persist_mcp_media_blob(dir, kind, claimed_mime, b64)
    {
        text_acc.push(&format!("[MCP {kind}: {} ({})]", att.name, att.mime_type));
        media_attachments.push(att);
    } else {
        text_acc.push(&format!("[MCP {kind} content ({claimed_mime})]"));
    }
}

fn compact_raw_json_bounded(raw: &str, max_bytes: usize) -> String {
    let mut out = String::with_capacity(raw.len().min(max_bytes));
    let mut in_string = false;
    let mut escaped = false;
    for ch in raw.chars() {
        let should_push = if in_string {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
            true
        } else if ch == '"' {
            in_string = true;
            true
        } else {
            !ch.is_ascii_whitespace()
        };
        if should_push {
            if out.len().saturating_add(ch.len_utf8()) > max_bytes {
                break;
            }
            out.push(ch);
        }
    }
    out
}

/// Decodes and persists an MCP media blob ONLY when its leading magic bytes match an expected
/// `image/*` or `audio/*` format, ignoring spoofed `mimeType` claims.
fn persist_mcp_media_blob(
    data_dir: &Path,
    kind: &str,
    claimed_mime: &str,
    b64: &str,
) -> Option<StoredAttachment> {
    let trimmed = b64.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_MCP_MEDIA_B64_BYTES {
        tracing::warn!(
            kind,
            claimed_mime,
            b64_len = trimmed.len(),
            "rejected mcp media blob with empty or oversized base64 payload"
        );
        return None;
    }
    let bytes = match base64::engine::general_purpose::STANDARD.decode(trimmed) {
        Ok(decoded) => decoded,
        Err(err) => {
            tracing::warn!(%err, kind, claimed_mime, "rejected mcp media blob with invalid base64");
            return None;
        }
    };
    if bytes.is_empty() || bytes.len() > MAX_MCP_MEDIA_BLOB_BYTES {
        tracing::warn!(
            kind,
            claimed_mime,
            decoded_len = bytes.len(),
            "rejected mcp media blob exceeding decoded byte cap"
        );
        return None;
    }
    let Some(sniffed) = crate::mime_sniff::sniff(&bytes) else {
        tracing::warn!(
            kind,
            claimed_mime,
            "rejected mcp media blob with unrecognized magic bytes"
        );
        return None;
    };
    let family_matches = (kind == "image" && sniffed.starts_with("image/"))
        || (kind == "audio" && sniffed.starts_with("audio/"));
    if !family_matches {
        tracing::warn!(
            kind,
            claimed_mime,
            sniffed,
            "rejected mcp media blob with mismatched magic bytes"
        );
        return None;
    }
    let ext = match crate::media_wire::extension_for(sniffed) {
        "bin" if kind == "image" => "png",
        ext => ext,
    };
    let name = format!("mcp_{kind}.{ext}");
    crate::events::ok_or_warn(
        crate::attachments::store_attachment_bytes(data_dir, name, sniffed.to_owned(), &bytes),
        "mcp media result not saved",
    )
}

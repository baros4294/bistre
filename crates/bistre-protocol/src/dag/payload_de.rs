//! Direct tag-dispatch `Deserialize` for [`NodePayload`] without `serde::private::de::content`.

use serde::Deserialize;
use serde::de::{self, Deserializer};

use super::{NodeId, NodePayload, PlanScope};
use crate::{NodeRole, ToolRiskTier};

#[derive(Deserialize)]
struct RawNodePayload {
    kind: String,
    #[serde(default)]
    role: Option<NodeRole>,
    #[serde(default)]
    content: Option<String>,
    #[serde(default)]
    provider_meta_json: Option<String>,
    #[serde(default)]
    sub_run_id: Option<String>,
    #[serde(default)]
    legacy_node_id: Option<String>,
    #[serde(default)]
    scope: Option<PlanScope>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    status: Option<String>,
    #[serde(default)]
    body_json: Option<String>,
    #[serde(default)]
    file_path: Option<String>,
    #[serde(default)]
    before_blake3: Option<String>,
    #[serde(default)]
    after_blake3: Option<String>,
    #[serde(default)]
    pre_image_hex: Option<String>,
    #[serde(default)]
    run_id: Option<String>,
    #[serde(default)]
    legacy_checkpoint_id: Option<String>,
    #[serde(default)]
    step_index: Option<u32>,
    #[serde(default)]
    tool_name: Option<String>,
    #[serde(default)]
    risk_tier: Option<ToolRiskTier>,
    #[serde(default)]
    idempotency_key: Option<String>,
    #[serde(default)]
    input_json: Option<String>,
    #[serde(default)]
    output_json: Option<String>,
    #[serde(default)]
    duration_ms: Option<i64>,
    #[serde(default)]
    completed_at_ms: Option<i64>,
    #[serde(default)]
    legacy_step_id: Option<String>,
    #[serde(default)]
    artifact_kind: Option<String>,
    #[serde(default)]
    filename: Option<String>,
    #[serde(default)]
    mime_type: Option<String>,
    #[serde(default)]
    byte_len: Option<u64>,
    #[serde(default)]
    sha256: Option<String>,
    #[serde(default)]
    storage_rel_path: Option<String>,
    #[serde(default)]
    extracted_text: Option<String>,
    #[serde(default)]
    legacy_attachment_id: Option<String>,
    #[serde(default)]
    key: Option<String>,
    #[serde(default)]
    value: Option<String>,
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    folded_branch_head: Option<NodeId>,
    #[serde(default)]
    folded_count: Option<u32>,
}

const NODE_PAYLOAD_VARIANTS: &[&str] = &[
    "message",
    "plan",
    "diff",
    "tool_call",
    "artifact",
    "session_meta",
    "branch_fold",
];

fn req<T, E: de::Error>(val: Option<T>, field: &'static str) -> Result<T, E> {
    val.ok_or_else(|| E::missing_field(field))
}

impl<'de> Deserialize<'de> for NodePayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = RawNodePayload::deserialize(deserializer)?;
        match raw.kind.as_str() {
            "message" => Ok(Self::Message {
                role: req(raw.role, "role")?,
                content: req(raw.content, "content")?,
                provider_meta_json: raw.provider_meta_json,
                sub_run_id: raw.sub_run_id,
                legacy_node_id: raw.legacy_node_id,
            }),
            "plan" => Ok(Self::Plan {
                scope: req(raw.scope, "scope")?,
                title: req(raw.title, "title")?,
                status: req(raw.status, "status")?,
                body_json: req(raw.body_json, "body_json")?,
            }),
            "diff" => Ok(Self::Diff {
                file_path: req(raw.file_path, "file_path")?,
                before_blake3: req(raw.before_blake3, "before_blake3")?,
                after_blake3: req(raw.after_blake3, "after_blake3")?,
                pre_image_hex: req(raw.pre_image_hex, "pre_image_hex")?,
                run_id: raw.run_id,
                legacy_checkpoint_id: raw.legacy_checkpoint_id,
            }),
            "tool_call" => Ok(Self::ToolCall {
                run_id: req(raw.run_id, "run_id")?,
                step_index: req(raw.step_index, "step_index")?,
                tool_name: req(raw.tool_name, "tool_name")?,
                risk_tier: req(raw.risk_tier, "risk_tier")?,
                idempotency_key: req(raw.idempotency_key, "idempotency_key")?,
                status: req(raw.status, "status")?,
                input_json: req(raw.input_json, "input_json")?,
                output_json: req(raw.output_json, "output_json")?,
                duration_ms: req(raw.duration_ms, "duration_ms")?,
                completed_at_ms: raw.completed_at_ms,
                legacy_step_id: raw.legacy_step_id,
            }),
            "artifact" => Ok(Self::Artifact {
                artifact_kind: req(raw.artifact_kind, "artifact_kind")?,
                filename: req(raw.filename, "filename")?,
                mime_type: req(raw.mime_type, "mime_type")?,
                byte_len: req(raw.byte_len, "byte_len")?,
                sha256: req(raw.sha256, "sha256")?,
                storage_rel_path: req(raw.storage_rel_path, "storage_rel_path")?,
                extracted_text: req(raw.extracted_text, "extracted_text")?,
                legacy_attachment_id: raw.legacy_attachment_id,
            }),
            "session_meta" => Ok(Self::SessionMeta {
                key: req(raw.key, "key")?,
                value: req(raw.value, "value")?,
            }),
            "branch_fold" => Ok(Self::BranchFold {
                summary: req(raw.summary, "summary")?,
                folded_branch_head: req(raw.folded_branch_head, "folded_branch_head")?,
                folded_count: req(raw.folded_count, "folded_count")?,
            }),
            other => Err(de::Error::unknown_variant(other, NODE_PAYLOAD_VARIANTS)),
        }
    }
}

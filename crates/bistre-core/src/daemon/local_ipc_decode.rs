//! Pure wire response decoding for `LocalIpcEngine` JSON and binary RPC payloads.

use bistre_protocol::{BinaryRpcPayload, DaemonRpcResponse, NodeRecord, ProviderProfile};
use serde::de::DeserializeOwned;

use super::RpcCallError;
use crate::tool_spill::err_internal;

pub(super) fn decode_binary_response<W: 'static>(
    response: DaemonRpcResponse,
) -> Result<W, RpcCallError> {
    let binary = response
        .binary_payload
        .ok_or_else(|| RpcCallError::Remote(err_internal("rpc_bin_required")))?;
    decode_binary_rpc_payload(binary)
}

pub(super) fn decode_json_or_binary_response<W: DeserializeOwned + 'static>(
    response: DaemonRpcResponse,
) -> Result<W, RpcCallError> {
    if let Some(binary) = response.binary_payload {
        return decode_binary_rpc_payload(binary);
    }
    serde_json::from_str(response.payload.get()).map_err(|err| {
        tracing::debug!(error = %err, "IPC JSON response decode failed");
        RpcCallError::Remote(err_internal("rpc_decode"))
    })
}

fn decode_binary_rpc_payload<R: 'static>(binary: BinaryRpcPayload) -> Result<R, RpcCallError> {
    let boxed = decode_binary_rpc_any(binary)?;
    boxed.downcast::<R>().map(|val| *val).map_err(|_| {
        tracing::debug!("IPC binary response downcast type mismatch");
        RpcCallError::Remote(err_internal("rpc_decode"))
    })
}

fn map_decode_err(err: bistre_protocol::BistreError) -> RpcCallError {
    tracing::debug!(key = err.key.as_key(), "IPC binary payload decode failed");
    drop(err);
    RpcCallError::Remote(err_internal("rpc_decode"))
}

fn decode_binary_rpc_any(binary: BinaryRpcPayload) -> Result<Box<dyn std::any::Any>, RpcCallError> {
    use BinaryRpcPayload as P;
    Ok(match binary {
        P::ProjectedNodesBytes(b) => Box::new(
            bistre_protocol::decode_projected_nodes(&b)
                .map_err(map_decode_err)?
                .into_iter()
                .map(bistre_protocol::ProjectedNodeRecord::into_node_record)
                .collect::<Vec<NodeRecord>>(),
        ),
        P::ThreadsBytes(b) => {
            Box::new(bistre_protocol::decode_thread_summaries(&b).map_err(map_decode_err)?)
        }
        P::TreeOutlineBytes(b) => {
            Box::new(bistre_protocol::decode_tree_outline(&b).map_err(map_decode_err)?)
        }
        P::RenderProjectionBytes(b) => {
            Box::new(bistre_protocol::decode_render_projection(&b).map_err(map_decode_err)?)
        }
        P::SettingsProjectionBytes(b) => {
            Box::new(bistre_protocol::decode_settings_projection(&b).map_err(map_decode_err)?)
        }
        P::SettingMutationResultBytes(b) => {
            Box::new(bistre_protocol::decode_setting_mutation_result(&b).map_err(map_decode_err)?)
        }
        P::BootSnapshotBytes(b) => Box::new(
            bistre_protocol::decode_boot_snapshot_ui(&b)
                .map_err(map_decode_err)?
                .into_boot_snapshot(),
        ),
        P::ThreadSnapshotBytes(b) => Box::new(
            bistre_protocol::decode_thread_snapshot_ui(&b)
                .map_err(map_decode_err)?
                .into_thread_snapshot(),
        ),
        P::UnfoldBranchBytes(b) => {
            Box::new(bistre_protocol::decode_unfold_branch_response(&b).map_err(map_decode_err)?)
        }
        P::HealthBytes(b) => Box::new(bistre_protocol::decode_health(&b).map_err(map_decode_err)?),
        P::SettingsBytes(b) => {
            Box::new(bistre_protocol::decode_settings(&b).map_err(map_decode_err)?)
        }
        P::ProvidersBytes(b) => Box::new(
            bistre_protocol::decode_projected_providers(&b)
                .map_err(map_decode_err)?
                .into_iter()
                .map(bistre_protocol::ProjectedProviderProfile::into_provider_profile)
                .collect::<Vec<ProviderProfile>>(),
        ),
        P::ProviderBytes(b) => Box::new(
            bistre_protocol::decode_projected_provider(&b)
                .map_err(map_decode_err)?
                .into_provider_profile(),
        ),
        P::AssistantsBytes(b) => {
            Box::new(bistre_protocol::decode_assistants(&b).map_err(map_decode_err)?)
        }
        P::AssistantBytes(b) => {
            Box::new(bistre_protocol::decode_assistant(&b).map_err(map_decode_err)?)
        }
        P::ThreadBytes(b) => {
            Box::new(bistre_protocol::decode_thread_summary(&b).map_err(map_decode_err)?)
        }
        P::ProjectedNodeBytes(b) => Box::new(
            bistre_protocol::decode_projected_node(&b)
                .map_err(map_decode_err)?
                .into_node_record(),
        ),
        P::SteeringMessagesBytes(b) => {
            Box::new(bistre_protocol::decode_steering_messages(&b).map_err(map_decode_err)?)
        }
        P::SteeringMessageBytes(b) => {
            Box::new(bistre_protocol::decode_steering_message(&b).map_err(map_decode_err)?)
        }
        P::OptSteeringMessageBytes(b) => {
            Box::new(bistre_protocol::decode_opt_steering_message(&b).map_err(map_decode_err)?)
        }
        P::CheckpointsBytes(b) => {
            Box::new(bistre_protocol::decode_checkpoints(&b).map_err(map_decode_err)?)
        }
        P::TodosBytes(b) => Box::new(bistre_protocol::decode_todos(&b).map_err(map_decode_err)?),
        P::BackgroundTasksBytes(b) => {
            Box::new(bistre_protocol::decode_background_tasks(&b).map_err(map_decode_err)?)
        }
        P::OptBackgroundTaskBytes(b) => {
            Box::new(bistre_protocol::decode_opt_background_task(&b).map_err(map_decode_err)?)
        }
        P::OptGoalBytes(b) => {
            Box::new(bistre_protocol::decode_opt_goal(&b).map_err(map_decode_err)?)
        }
        P::DefaultModelsBytes(b) => {
            Box::new(bistre_protocol::decode_default_models(&b).map_err(map_decode_err)?)
        }
        P::ThreadNodeSummaryBytes(b) => {
            Box::new(bistre_protocol::decode_thread_node_summary(&b).map_err(map_decode_err)?)
        }
        P::RawBytes(b) => Box::new(b),
        P::OptRawBytes(b) => {
            Box::new(bistre_protocol::decode_opt_raw_bytes(&b).map_err(map_decode_err)?)
        }
        P::LinuxClipboardBytes(_) | P::AgentRunBytes(_) | P::AgentRunsBytes(_) | P::RpcBytes(_) => {
            return Err(RpcCallError::Remote(err_internal("rpc_decode")));
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_rejects_missing_binary_malformed_json_and_type_mismatch()
    -> Result<(), Box<dyn std::error::Error>> {
        let json_only = DaemonRpcResponse::ok_json(1, Box::default());
        let missing_bin = decode_binary_response::<Vec<u8>>(json_only);
        assert!(matches!(
            missing_bin,
            Err(RpcCallError::Remote(ref err))
                if err.detail_code.as_deref() == Some("rpc_bin_required")
        ));

        let bad_json = DaemonRpcResponse::ok_json(
            2,
            serde_json::value::RawValue::from_string(r#""not-a-u32""#.to_owned())?,
        );
        let json_err = decode_json_or_binary_response::<u32>(bad_json);
        assert!(matches!(
            json_err,
            Err(RpcCallError::Remote(ref err))
                if err.detail_code.as_deref() == Some("rpc_decode")
        ));

        let wrong_type = DaemonRpcResponse::ok_binary(3, BinaryRpcPayload::RawBytes(vec![1, 2, 3]));
        let downcast_err = decode_binary_response::<String>(wrong_type);
        assert!(matches!(
            downcast_err,
            Err(RpcCallError::Remote(ref err))
                if err.detail_code.as_deref() == Some("rpc_decode")
        ));

        let non_engine =
            DaemonRpcResponse::ok_binary(4, BinaryRpcPayload::LinuxClipboardBytes(vec![1]));
        let unsupported_err = decode_binary_response::<Vec<u8>>(non_engine);
        assert!(matches!(
            unsupported_err,
            Err(RpcCallError::Remote(ref err))
                if err.detail_code.as_deref() == Some("rpc_decode")
        ));
        Ok(())
    }
}

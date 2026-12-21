//! Pre-send request cost estimation from [`crate::registry::ModelRates`], paid server tools,
//! and service-tier surcharges.

use bistre_protocol::{BistreResult, MoneyMicros, ServiceTier};
use bistre_storage::StorageHandle;

use crate::context_breakdown::{ContextCategory, ContextCategoryKind};

/// Token counts fed into [`build_categories`].
pub(crate) struct CategoryInputs {
    pub(crate) messages: u64,
    pub(crate) turns: u32,
    pub(crate) built_in: (u64, u32),
    pub(crate) mcp_sent: (u64, u32),
    pub(crate) deferred: (u64, u32),
    pub(crate) system_tokens: u64,
    pub(crate) project_tokens: u64,
    pub(crate) workspace_tokens: u64,
    pub(crate) attachments: (u64, u32),
    pub(crate) draft_tokens: u64,
}

/// Converts per-section token counts and tool totals into non-empty `ContextCategory` rows.
pub(crate) fn build_categories(inputs: &CategoryInputs) -> Vec<ContextCategory> {
    [
        (
            ContextCategoryKind::Messages,
            inputs.messages,
            Some(inputs.turns),
            true,
        ),
        (
            ContextCategoryKind::BuiltInTools,
            inputs.built_in.0,
            Some(inputs.built_in.1),
            true,
        ),
        (
            ContextCategoryKind::McpTools,
            inputs.mcp_sent.0,
            Some(inputs.mcp_sent.1),
            true,
        ),
        (
            ContextCategoryKind::SystemPrompt,
            inputs.system_tokens,
            None,
            true,
        ),
        (
            ContextCategoryKind::ProjectInstructions,
            inputs.project_tokens,
            None,
            true,
        ),
        (
            ContextCategoryKind::WorkspaceInstructions,
            inputs.workspace_tokens,
            None,
            true,
        ),
        (
            ContextCategoryKind::Attachments,
            inputs.attachments.0,
            Some(inputs.attachments.1),
            true,
        ),
        (ContextCategoryKind::Draft, inputs.draft_tokens, None, true),
        (
            ContextCategoryKind::DeferredMcpTools,
            inputs.deferred.0,
            Some(inputs.deferred.1),
            false,
        ),
    ]
    .into_iter()
    .filter(|(_, tokens, _, _)| *tokens > 0)
    .map(|(kind, tokens, count, sent)| ContextCategory {
        kind,
        tokens,
        count,
        sent,
    })
    .collect()
}

/// The model's context window: the provider's per-model override, else `rates.context_tokens`.
pub(crate) fn context_limit(
    storage: &StorageHandle,
    provider_id: Option<&str>,
    model: &str,
    rates: Option<&crate::registry::ModelRates>,
) -> Option<u64> {
    provider_id
        .and_then(|pid| {
            crate::provider_prefs::load_provider_advanced(storage, pid)
                .model_overrides
                .get(model)
                .and_then(|ov| ov.context_tokens)
                .map(u64::from)
        })
        .or_else(|| rates.and_then(|r| r.context_tokens).map(u64::from))
}

/// Estimates the pre-send cost for `total_sent` input tokens plus paid-tool and service-tier
/// surcharges. Returns `None` for unpriced models (`rates` is `None`).
pub(crate) fn estimate_request_cost(
    storage: &StorageHandle,
    thread_id: &str,
    provider_id: Option<&str>,
    rates: Option<&crate::registry::ModelRates>,
    total_sent: u64,
    tools_enabled: bool,
) -> BistreResult<Option<MoneyMicros>> {
    let Some(rates) = rates else {
        return Ok(None);
    };
    let base_cost = if total_sent > 0 && rates.input_per_mtok > 0 {
        let raw = (i128::from(total_sent) * i128::from(rates.input_per_mtok)) / 1_000_000;
        i64::try_from(raw).unwrap_or(i64::MAX)
    } else {
        0
    };
    let (paid_tools, service_tier) =
        resolve_surcharge_inputs(storage, thread_id, provider_id, rates, tools_enabled)?;
    // `total_sent` already includes active tool schema tokens, so pass `schema_tokens = 0`
    // to avoid double-counting schemas while still charging paid tools and service-tier deltas.
    let surcharge = crate::wallet::estimate_preflight_tool_and_tier_surcharge(
        rates,
        total_sent,
        0,
        paid_tools,
        service_tier,
    );
    Ok(Some(
        MoneyMicros::from_micros(base_cost.max(0)).saturating_add(surcharge),
    ))
}

fn resolve_surcharge_inputs(
    storage: &StorageHandle,
    thread_id: &str,
    provider_id: Option<&str>,
    rates: &crate::registry::ModelRates,
    tools_enabled: bool,
) -> BistreResult<(crate::paid_tools::PaidTools, ServiceTier)> {
    let Some(pid) = provider_id else {
        return Ok((crate::paid_tools::PaidTools::default(), ServiceTier::Auto));
    };
    let prov_adv = crate::provider_prefs::load_provider_advanced(storage, pid);
    let dialect = storage
        .list_providers()?
        .into_iter()
        .find(|p| p.id == pid)
        .map(|p| prov_adv.speaking(&p).dialect);
    let paid_tools = dialect.map_or_else(crate::paid_tools::PaidTools::default, |d| {
        crate::paid_tools::paid_tools(
            &prov_adv,
            d,
            Some(rates),
            tools_enabled,
            crate::turn_context::spending_capped(storage, thread_id),
        )
    });
    Ok((paid_tools, prov_adv.service_tier))
}

#[cfg(test)]
mod tests {
    use bistre_protocol::{MoneyMicros, NodeRole, ProviderDialect, ThreadMode, ThreadPatch};
    use bistre_storage::StorageHandle;

    use crate::context_breakdown::branch_context_breakdown;
    use crate::registry::{ModelRates, TierRates};

    #[test]
    fn priced_and_unpriced_models_estimate_request_cost_micros()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cost.sqlite"))?;
        let thread = storage.create_thread(None, "Cost", ThreadMode::Act, None, None)?;
        storage.update_thread(
            thread.id.clone(),
            ThreadPatch {
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..ThreadPatch::default()
            },
        )?;
        let user = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "hello world ".repeat(200),
            None,
        )?;
        let unpriced =
            branch_context_breakdown(&storage, None, &thread.id, &user.id, "draft text", &|_| {
                None
            })?;
        assert_eq!(unpriced.estimated_request_cost_micros, None);

        let rates = ModelRates {
            input_per_mtok: 2_500_000,
            context_tokens: Some(128_000),
            ..ModelRates::default()
        };
        let priced =
            branch_context_breakdown(&storage, None, &thread.id, &user.id, "draft text", &|_| {
                Some(rates.clone())
            })?;
        let expected = i64::try_from(
            (i128::from(priced.total_sent()) * i128::from(rates.input_per_mtok)) / 1_000_000,
        )?;
        assert!(expected > 0);
        assert_eq!(
            priced.estimated_request_cost_micros,
            Some(MoneyMicros::from_micros(expected))
        );
        Ok(())
    }

    #[test]
    fn request_cost_includes_paid_tool_and_service_tier_surcharges()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("surcharge.sqlite"))?;
        let provider = storage.create_provider(
            "OpenAI",
            ProviderDialect::OpenAi,
            "https://api.example.test/v1",
            "test-chat-model",
            "",
            "",
        )?;
        storage.set_kv_meta(
            format!("provider.adv:{}", provider.id),
            r#"{"serviceTier":"priority","paidProviderTools":true}"#.to_owned(),
        )?;

        let thread = storage.create_thread(None, "Tier", ThreadMode::Act, None, None)?;
        storage.update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(provider.id.clone())),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..ThreadPatch::default()
            },
        )?;
        let user = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "token ".repeat(500),
            None,
        )?;
        let rates = ModelRates {
            input_per_mtok: 2_000_000,
            per_search_micros: Some(10_000),
            tiers: Some(Box::new(TierRates {
                priority_input_per_mtok: Some(4_000_000),
                ..TierRates::default()
            })),
            ..ModelRates::default()
        };
        let b = branch_context_breakdown(&storage, None, &thread.id, &user.id, "extra", &|_| {
            Some(rates.clone())
        })?;
        let base_in = i64::try_from(
            (i128::from(b.total_sent()) * i128::from(rates.input_per_mtok)) / 1_000_000,
        )?;
        let expected = base_in * 2 + 10_000;
        assert_eq!(
            b.estimated_request_cost_micros,
            Some(MoneyMicros::from_micros(expected))
        );
        Ok(())
    }
}

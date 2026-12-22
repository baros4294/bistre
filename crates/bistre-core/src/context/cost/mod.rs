//! Pre-send request cost estimation from [`crate::registry::ModelRates`], paid server tools,
//! and service-tier surcharges.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreResult, MoneyMicros, ServiceTier, lock_or_recover};
use bistre_storage::StorageHandle;

use crate::compaction;
use crate::context_breakdown::{ContextBreakdown, ContextCategory, ContextCategoryKind};
use crate::paid_tools::{self, PaidTools};
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::registry::{ModelRates, RateTable};

const BREAKDOWN_CACHE_MAX_ENTRIES: usize = 16;
const BREAKDOWN_CACHE_TTL: Duration = Duration::from_secs(10);

pub(crate) type BreakdownCacheKey = (String, String, u64);
type CacheEntry = (Arc<InvariantBreakdown>, Arc<RateTable>, Instant);

/// Pre-resolved pricing inputs for cheap per-draft cost estimation.
#[derive(Debug, Clone)]
pub(crate) struct RequestCostContext {
    pub(crate) rates: Option<ModelRates>,
    pub(crate) paid_tools: PaidTools,
    pub(crate) service_tier: ServiceTier,
}

/// Draft-independent breakdown snapshot reused across composer typing pauses.
#[derive(Debug, Clone)]
pub(crate) struct InvariantBreakdown {
    pub(crate) model: Option<String>,
    pub(crate) base: ContextBreakdown,
    pub(crate) cost_ctx: RequestCostContext,
}

impl InvariantBreakdown {
    #[must_use]
    pub(crate) fn with_draft(&self, draft: &str) -> ContextBreakdown {
        let draft_tokens =
            compaction::estimate_tokens_for_model(draft.trim(), self.model.as_deref());
        let mut out = self.base.clone();
        if draft_tokens > 0 {
            let pos = out
                .categories
                .iter()
                .position(|c| c.kind == ContextCategoryKind::DeferredMcpTools)
                .unwrap_or(out.categories.len());
            out.categories.insert(
                pos,
                ContextCategory {
                    kind: ContextCategoryKind::Draft,
                    tokens: draft_tokens,
                    count: None,
                    sent: true,
                },
            );
        }
        out.estimated_request_cost_micros = estimate_request_cost_from_context(
            &self.cost_ctx,
            self.base.total_sent().saturating_add(draft_tokens),
        );
        out
    }
}

/// Bounded TTL cache for [`InvariantBreakdown`] snapshots.
#[derive(Debug, Default, Clone)]
pub(crate) struct InvariantBreakdownCache {
    pub(crate) entries: Arc<Mutex<HashMap<BreakdownCacheKey, CacheEntry>>>,
}

impl InvariantBreakdownCache {
    pub(crate) fn get(
        &self,
        key: &BreakdownCacheKey,
        rate_table: &Arc<RateTable>,
    ) -> Option<Arc<InvariantBreakdown>> {
        let mut map = lock_or_recover(&self.entries, "breakdown_cache");
        let (snap, table, inserted_at) = map.get(key)?;
        if inserted_at.elapsed() < BREAKDOWN_CACHE_TTL && Arc::ptr_eq(table, rate_table) {
            return Some(Arc::clone(snap));
        }
        map.remove(key);
        None
    }

    pub(crate) fn insert(
        &self,
        key: BreakdownCacheKey,
        rate_table: Arc<RateTable>,
        snapshot: Arc<InvariantBreakdown>,
    ) {
        let now = Instant::now();
        let mut map = lock_or_recover(&self.entries, "breakdown_cache");
        map.retain(|_, (_, _, t)| now.duration_since(*t) < BREAKDOWN_CACHE_TTL);
        if !map.contains_key(&key)
            && map.len() >= BREAKDOWN_CACHE_MAX_ENTRIES
            && let Some(oldest) = map
                .iter()
                .min_by_key(|(_, (_, _, t))| *t)
                .map(|(k, _)| k.clone())
        {
            map.remove(&oldest);
        }
        map.insert(key, (snapshot, rate_table, now));
    }
}

/// The model's context window: the provider's per-model override, else `rates.context_tokens`.
pub(crate) fn context_limit(
    prov_adv: Option<&ProviderAdvancedPrefs>,
    model: &str,
    rates: Option<&ModelRates>,
) -> Option<u64> {
    prov_adv
        .and_then(|adv| adv.model_overrides.get(model))
        .and_then(|o| o.context_tokens)
        .or_else(|| rates.and_then(|r| r.context_tokens))
        .map(u64::from)
}

/// Resolves provider dialect, paid-tool surcharges, and service tier once per breakdown.
pub(crate) fn resolve_request_cost_context(
    storage: &StorageHandle,
    thread_id: &str,
    provider_id: Option<&str>,
    prov_adv: Option<&ProviderAdvancedPrefs>,
    rates: Option<ModelRates>,
    tools_enabled: bool,
) -> BistreResult<RequestCostContext> {
    let mut ctx = RequestCostContext {
        rates,
        paid_tools: PaidTools::default(),
        service_tier: ServiceTier::Auto,
    };
    if let (Some(rates_ref), Some(pid), Some(adv)) = (ctx.rates.as_ref(), provider_id, prov_adv) {
        if let Some(p) = storage.get_provider(pid)? {
            let capped = crate::turn_context::spending_capped(storage, thread_id);
            ctx.paid_tools = paid_tools::paid_tools(
                adv,
                adv.speaking(&p).dialect,
                Some(rates_ref),
                tools_enabled,
                capped,
            );
        }
        ctx.service_tier = adv.service_tier;
    }
    Ok(ctx)
}

/// Estimates the pre-send cost for `total_sent` input tokens from pre-resolved rates,
/// paid server tools, and service-tier surcharges. Returns `None` for unpriced models.
#[must_use]
pub(crate) fn estimate_request_cost_from_context(
    ctx: &RequestCostContext,
    total_sent: u64,
) -> Option<MoneyMicros> {
    let rates = ctx.rates.as_ref()?;
    let raw = (i128::from(total_sent) * i128::from(rates.input_per_mtok.max(0))) / 1_000_000;
    let base_cost = i64::try_from(raw).unwrap_or(i64::MAX);
    // `total_sent` already includes active tool schema tokens, so pass `schema_tokens = 0`.
    let surcharge = crate::wallet::estimate_preflight_tool_and_tier_surcharge(
        rates,
        total_sent,
        0,
        ctx.paid_tools,
        ctx.service_tier,
    );
    Some(MoneyMicros::from_micros(base_cost.max(0)).saturating_add(surcharge))
}

#[cfg(test)]
mod tests {
    use bistre_protocol::{MoneyMicros, NodeRole, ProviderDialect, ThreadMode, ThreadPatch};
    use bistre_storage::StorageHandle;

    use crate::context_breakdown::branch_context_breakdown;
    use crate::registry::{ModelRates, TierRates};

    fn seed_cost_thread(
        storage: &StorageHandle,
        provider_id: Option<String>,
        text: String,
    ) -> Result<(String, String), Box<dyn std::error::Error>> {
        let thread = storage.create_thread(None, "Cost", ThreadMode::Act, None, None)?;
        storage.update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: provider_id.map(Some),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..ThreadPatch::default()
            },
        )?;
        let user = storage.append_node(thread.id.clone(), None, NodeRole::User, text, None)?;
        Ok((thread.id, user.id))
    }

    fn base_input_micros(total_sent: u64, rate: i64) -> Result<i64, Box<dyn std::error::Error>> {
        Ok(i64::try_from(
            (i128::from(total_sent) * i128::from(rate)) / 1_000_000,
        )?)
    }

    #[test]
    fn priced_and_unpriced_models_estimate_request_cost_micros()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cost.sqlite"))?;
        let (tid, uid) = seed_cost_thread(&storage, None, "hello world ".repeat(200))?;
        let unpriced =
            branch_context_breakdown(&storage, None, &tid, &uid, "draft text", &|_| None)?;
        assert_eq!(unpriced.estimated_request_cost_micros, None);

        let rates = ModelRates {
            input_per_mtok: 2_500_000,
            context_tokens: Some(128_000),
            ..ModelRates::default()
        };
        let priced = branch_context_breakdown(&storage, None, &tid, &uid, "draft text", &|_| {
            Some(rates.clone())
        })?;
        let expected = base_input_micros(priced.total_sent(), rates.input_per_mtok)?;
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
        let (tid, uid) = seed_cost_thread(&storage, Some(provider.id), "token ".repeat(500))?;
        let rates = ModelRates {
            input_per_mtok: 2_000_000,
            per_search_micros: Some(10_000),
            tiers: Some(Box::new(TierRates {
                priority_input_per_mtok: Some(4_000_000),
                ..TierRates::default()
            })),
            ..ModelRates::default()
        };
        let b = branch_context_breakdown(&storage, None, &tid, &uid, "extra", &|_| {
            Some(rates.clone())
        })?;
        let expected = base_input_micros(b.total_sent(), rates.input_per_mtok)? * 2 + 10_000;
        assert_eq!(
            b.estimated_request_cost_micros,
            Some(MoneyMicros::from_micros(expected))
        );
        Ok(())
    }

    #[test]
    fn pure_cost_helper_scales_with_tokens_and_context_limit_prefers_override() {
        use super::{RequestCostContext, context_limit, estimate_request_cost_from_context};
        use crate::paid_tools::PaidTools;
        use crate::provider_prefs::{ModelOverride, ProviderAdvancedPrefs};
        use bistre_protocol::ServiceTier;

        let rates = ModelRates {
            input_per_mtok: 2_000_000,
            context_tokens: Some(128_000),
            per_search_micros: Some(10_000),
            tiers: Some(Box::new(TierRates {
                priority_input_per_mtok: Some(4_000_000),
                ..TierRates::default()
            })),
            ..ModelRates::default()
        };
        let mut adv = ProviderAdvancedPrefs::default();
        adv.model_overrides.insert(
            "test-chat-model".to_owned(),
            ModelOverride {
                context_tokens: Some(64_000),
                ..ModelOverride::default()
            },
        );
        assert_eq!(
            context_limit(Some(&adv), "test-chat-model", Some(&rates)),
            Some(64_000)
        );
        assert_eq!(
            context_limit(None, "test-chat-model", Some(&rates)),
            Some(128_000)
        );

        let ctx = RequestCostContext {
            rates: Some(rates.clone()),
            paid_tools: PaidTools {
                search: true,
                code: false,
            },
            service_tier: ServiceTier::Priority,
        };
        let small = estimate_request_cost_from_context(&ctx, 1_000);
        let large = estimate_request_cost_from_context(&ctx, 2_000);
        assert_eq!(small, Some(MoneyMicros::from_micros(4_000 + 10_000)));
        assert_eq!(large, Some(MoneyMicros::from_micros(8_000 + 10_000)));
        let unpriced = RequestCostContext {
            rates: None,
            paid_tools: PaidTools::default(),
            service_tier: ServiceTier::Auto,
        };
        assert_eq!(estimate_request_cost_from_context(&unpriced, 1_000), None);
    }
}

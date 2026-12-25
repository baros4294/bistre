//! Isolated failpoint integration tests for `AgentRunMachine` finalization and wallet spend
//! settlement when `commit_assistant_turn_atomic` fails.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_core::run_machine::{ProviderStreamRequest, ProviderStreamTransport, StreamOutcome};
use bistre_core::{BoxFuture, InProcessEngine};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, NodeRole, ProviderDialect,
    RunStatus, ThreadMode, UsageMetrics,
};
use bistre_storage::failpoints::{FailAction, FailpointScope};
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

const TEST_MODEL: &str = "test-local-model";

struct ScriptedTransport {
    turns: Mutex<VecDeque<StreamOutcome>>,
}

impl ScriptedTransport {
    fn new(turns: Vec<StreamOutcome>) -> Arc<Self> {
        Arc::new(Self {
            turns: Mutex::new(turns.into()),
        })
    }
}

impl ProviderStreamTransport for ScriptedTransport {
    fn stream_turn<'a>(
        &'a self,
        _request: &'a ProviderStreamRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>> {
        let next = bistre_protocol::lock_or_recover(&self.turns, "scripted_turns").pop_front();
        Box::pin(async move {
            next.ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InternalError, "scripted_turns_exhausted")
            })
        })
    }
}

#[tokio::test]
async fn commit_failure_settles_wallet_and_records_cost_delta() -> TestResult {
    let dir = tempdir()?;
    let mut turn = StreamOutcome::default();
    turn.full_text = "Billed reply whose commit fails.".to_owned();
    turn.dispatched = true;
    turn.usage = UsageMetrics {
        input_tokens: 1_000,
        output_tokens: 500,
        ..Default::default()
    };
    let turns = vec![turn];
    let engine = InProcessEngine::replay_builder(dir.path())
        .with_transport(ScriptedTransport::new(turns))
        .with_workspace(dir.path())
        .build()?;
    let provider = engine
        .create_provider(
            "Failpoint Provider".to_owned(),
            ProviderDialect::CustomOpenAi,
            "https://api.example.test/v1".to_owned(),
            TEST_MODEL.to_owned(),
            String::new(),
            String::new(),
            Some("sk-failpoint-test".to_owned()),
        )
        .await?;
    let pricing = serde_json::json!({
        "modelOverrides": {
            TEST_MODEL: {
                "inputPerMillion": "2.00",
                "outputPerMillion": "4.00"
            }
        }
    });
    engine
        .storage()
        .set_kv_meta(format!("provider.adv:{}", provider.id), pricing.to_string())?;
    let mut settings = engine.storage().load_settings()?;
    settings.active_provider_id = provider.id;
    settings.active_model_id = TEST_MODEL.to_owned();
    settings.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(1_000_000));
    engine.storage().save_settings(settings)?;
    let thread = engine
        .create_thread(None, "Commit fail".to_owned(), ThreadMode::Act, None, None)
        .await?;

    let mut rx = engine.subscribe_events();
    let failed = {
        let mut fp = FailpointScope::new();
        fp.arm_once("turn_commit_before_commit", FailAction::Error, 0);
        let _user = engine
            .send_and_stream_reply(thread.id.clone(), None, "Bill me".to_owned())
            .await?;
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                match rx.recv().await {
                    Ok(EngineEvent::RunFinished {
                        thread_id: tid,
                        failed,
                        ..
                    }) if tid == thread.id => {
                        return Ok::<bool, Box<dyn std::error::Error>>(failed);
                    }
                    Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                    Err(err) => return Err(err.into()),
                }
            }
        })
        .await??
    };
    assert!(failed);
    let nodes = engine.storage().list_nodes(&thread.id)?;
    assert_eq!(
        nodes
            .iter()
            .filter(|n| n.role == NodeRole::Assistant)
            .count(),
        0
    );
    let expected_cost = MoneyMicros::from_micros(4_000);
    assert_eq!(
        engine.storage().thread_spend_micros(&thread.id)?,
        expected_cost
    );
    assert_eq!(engine.storage().release_all_wallet_reservations()?, 0);
    let runs = engine
        .storage()
        .list_agent_runs(Some(&thread.id), false, 10)?;
    let run = runs.first().ok_or("missing failed run")?;
    assert_eq!(run.status, RunStatus::Failed);
    assert!(run.error_key.is_some());
    assert_eq!(run.cost_micros, expected_cost);
    engine.shutdown().await?;
    Ok(())
}

//! Unit and async integration tests for `computer_use`.

use std::{borrow::Cow, sync::Arc, time::Duration};

use bistre_protocol::{DiagnosticKey, EngineEvent, lock_or_recover};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::sync::{broadcast, oneshot};

use super::action::TermuxShellAction;
use super::broker::MAX_PENDING_HOST_ACTIONS;
use super::{
    ComputerUseAction, DisplayBounds, HostActionBroker, HostActionResponse, KeyChord, MAX_COORD,
    MAX_KEY_LEN, MAX_TRANSIENT_SCREENSHOT_B64_BYTES, MAX_TYPE_CHARS, ScreenCoord, ScreenPoint,
    ScrollDelta, is_computer_use_enabled, parse_action,
};
use crate::providers::AtomicStopSignal;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn parse_action_enforces_strict_bounds() -> TestResult {
    assert_eq!(
        parse_action(&json!({"action": "screenshot"}))?,
        ComputerUseAction::Screenshot
    );
    assert_eq!(
        parse_action(&json!({"action": "click", "x": 120, "y": 340}))?,
        ComputerUseAction::Click {
            x: ScreenCoord::try_new(120)?,
            y: ScreenCoord::try_new(340)?,
        }
    );
    assert!(parse_action(&json!({"action": "click", "x": -1, "y": 10})).is_err());
    assert!(parse_action(&json!({"action": "click", "x": 20_000, "y": 10})).is_err());
    assert!(
        parse_action(&json!({"action": "type", "text": "a".repeat(MAX_TYPE_CHARS + 1)})).is_err()
    );
    assert!(parse_action(&json!({"action": "type", "text": "hi\x07"})).is_err());
    assert_eq!(
        parse_action(&json!({"action": "key", "key": " Ctrl+C "}))?,
        ComputerUseAction::Key {
            key: KeyChord::try_new("Ctrl+C")?,
        }
    );
    assert!(parse_action(&json!({"action": "key", "key": "   "})).is_err());
    assert!(parse_action(&json!({"action": "key", "key": "a".repeat(MAX_KEY_LEN + 1)})).is_err());
    assert!(parse_action(&json!({"action": "key", "key": "Ctrl C"})).is_err());
    assert_eq!(
        parse_action(&json!({"action": "scroll", "x": 10, "y": 10, "delta_y": -120}))?,
        ComputerUseAction::Scroll {
            x: ScreenCoord::try_new(10)?,
            y: ScreenCoord::try_new(10)?,
            delta_x: ScrollDelta::try_new(0)?,
            delta_y: ScrollDelta::try_new(-120)?,
        }
    );
    assert!(
        parse_action(&json!({"action": "scroll", "x": 10, "y": 10, "delta_y": 99_999})).is_err()
    );
    assert!(parse_action(&json!({"action": "drop_db"})).is_err());
    Ok(())
}

#[test]
fn display_bounds_validate_dimensions_scale_deterministic() -> TestResult {
    assert!(DisplayBounds::try_new(0, 1080, 1000).is_err());
    assert!(DisplayBounds::try_new(1920, 0, 1000).is_err());
    let over = u32::try_from(MAX_COORD)? + 1;
    assert!(DisplayBounds::try_new(over, 1080, 1000).is_err());
    assert!(DisplayBounds::try_new(1920, 1080, 249).is_err());
    assert!(DisplayBounds::try_new(1920, 1080, 8001).is_err());

    let hidpi = DisplayBounds::try_new(1920, 1080, 1500)?;
    let inside = ScreenPoint::try_new(101, 200)?;
    assert_eq!(hidpi.scale_to_physical(inside)?, (152, 300));

    let outside_x = ScreenPoint::try_new(1920, 10)?;
    assert_eq!(
        hidpi.scale_to_physical(outside_x).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    let outside_y = ScreenPoint::try_new(10, 1080)?;
    assert_eq!(
        hidpi.scale_to_physical(outside_y).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    Ok(())
}

#[test]
fn computer_use_is_off_by_default_fails_closed() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cu.sqlite"))?;
    assert!(!is_computer_use_enabled(&storage));

    storage.set_kv_meta("settings.ui_prefs".to_owned(), "not-json".to_owned())?;
    assert!(!is_computer_use_enabled(&storage));

    storage.set_kv_meta(
        "settings.ui_prefs".to_owned(),
        r#"{"computerUseEnabled":false}"#.to_owned(),
    )?;
    assert!(!is_computer_use_enabled(&storage));

    storage.set_kv_meta(
        "settings.ui_prefs".to_owned(),
        r#"{"computerUseEnabled":true}"#.to_owned(),
    )?;
    assert!(is_computer_use_enabled(&storage));
    Ok(())
}

#[tokio::test]
async fn host_action_broker_delivers_response_keeps_screenshots_transient() -> TestResult {
    let broker = Arc::new(HostActionBroker::new());
    let (tx, mut rx) = broadcast::channel::<crate::BroadcastEvent>(16);
    let cancel = Arc::new(AtomicStopSignal::new());

    let b2 = Arc::clone(&broker);
    let responder = crate::task_spawn::spawn_erased(async move {
        if let Ok(ev) = rx.recv().await
            && let EngineEvent::HostActionRequested { request_id, .. } = ev.into_event()
        {
            let delivered = b2.deliver(
                &request_id,
                HostActionResponse {
                    ok: true,
                    output_text: String::new(),
                    image_base64: Some("iVBORw0KGgo=".to_owned()),
                },
            );
            assert!(delivered);
        }
    });

    let out = broker
        .execute(&tx, &cancel, "t1", "run1", &json!({"action": "screenshot"}))
        .await?;
    responder.await?;
    assert!(out.ok);
    assert!(
        out.media_attachments.is_empty(),
        "screenshots must never persist as attachments"
    );

    let shots = broker.peek_transient_screenshots("run1");
    assert_eq!(shots, vec!["iVBORw0KGgo=".to_owned()]);
    assert_eq!(
        broker.peek_transient_screenshots("run1"),
        vec!["iVBORw0KGgo=".to_owned()],
        "peek must preserve queued screenshots for stream retries"
    );
    broker.clear_run("run1");
    assert!(
        broker.peek_transient_screenshots("run1").is_empty(),
        "transient screenshot must be cleared after clear_run"
    );
    Ok(())
}

#[tokio::test]
async fn host_action_broker_rejects_oversized_invalid_screenshots_fail() -> TestResult {
    let broker = Arc::new(HostActionBroker::new());
    let (tx, mut rx) = broadcast::channel::<crate::BroadcastEvent>(16);
    let cancel = Arc::new(AtomicStopSignal::new());

    let b_over = Arc::clone(&broker);
    let r1 = crate::task_spawn::spawn_erased(async move {
        if let Ok(ev) = rx.recv().await
            && let EngineEvent::HostActionRequested { request_id, .. } = ev.into_event()
        {
            assert!(b_over.deliver(
                &request_id,
                HostActionResponse {
                    ok: true,
                    output_text: String::new(),
                    image_base64: Some("A".repeat(MAX_TRANSIENT_SCREENSHOT_B64_BYTES + 1)),
                },
            ));
        }
    });
    let err_over = broker
        .execute(
            &tx,
            &cancel,
            "t1",
            "run_over",
            &json!({"action": "screenshot"}),
        )
        .await;
    r1.await?;
    assert_eq!(
        err_over.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::InvalidInput,
            Some("screenshot_too_large".to_owned())
        ))
    );
    assert_eq!(
        broker.peek_transient_screenshots("run_over"),
        Vec::<String>::new()
    );

    let mut rx2 = tx.subscribe();
    let b_bad = Arc::clone(&broker);
    let r2 = crate::task_spawn::spawn_erased(async move {
        if let Ok(ev) = rx2.recv().await
            && let EngineEvent::HostActionRequested { request_id, .. } = ev.into_event()
        {
            assert!(b_bad.deliver(
                &request_id,
                HostActionResponse {
                    ok: true,
                    output_text: String::new(),
                    image_base64: Some("not valid base64!!!".to_owned()),
                },
            ));
        }
    });
    let err_bad = broker
        .execute(
            &tx,
            &cancel,
            "t1",
            "run_bad",
            &json!({"action": "screenshot"}),
        )
        .await;
    r2.await?;
    assert_eq!(
        err_bad.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::InvalidInput,
            Some("invalid_screenshot_base64".to_owned())
        ))
    );
    Ok(())
}

#[tokio::test]
async fn send_host_action_rejects_pre_cancelled_timeout_overflow() -> TestResult {
    let broker = HostActionBroker::new();
    let (events_tx, mut rx) = broadcast::channel::<crate::BroadcastEvent>(16);

    let pre_cancel = Arc::new(AtomicStopSignal::new());
    pre_cancel.request_user_cancel();
    let cancelled = broker
        .execute(
            &events_tx,
            &pre_cancel,
            "t1",
            "run_pre",
            &json!({"action": "screenshot"}),
        )
        .await;
    assert_eq!(
        cancelled.err().map(|e| e.key),
        Some(DiagnosticKey::ProviderStreamInterrupted)
    );
    assert!(
        rx.try_recv().is_err(),
        "pre-cancelled run must not emit event"
    );

    let live_cancel = Arc::new(AtomicStopSignal::new());
    let timed_out = broker
        .send_host_action(
            &events_tx,
            &live_cancel,
            "t1",
            "run_to",
            r#"{"action":"screenshot"}"#.to_owned(),
            Duration::from_millis(20),
        )
        .await;
    assert_eq!(
        timed_out.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::InternalError,
            Some("host_action_timeout".to_owned())
        ))
    );
    assert!(lock_or_recover(&broker.pending, "host_actions").is_empty());

    let bad_shell = broker
        .execute_termux_shell(&events_tx, &live_cancel, "t1", "run_sh", "   ", None, 10)
        .await;
    assert_eq!(
        bad_shell.err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    Ok(())
}

#[tokio::test]
async fn send_host_action_drop_cleans_pending_slots_after_repeated() -> TestResult {
    let broker = Arc::new(HostActionBroker::new());
    let (events_tx, _) = broadcast::channel::<crate::BroadcastEvent>(32);
    let mut last_cancelled_id = String::new();

    for i in 0..20 {
        let cancel = Arc::new(AtomicStopSignal::new());
        let cancel_trigger = Arc::clone(&cancel);
        let mut rx = events_tx.subscribe();
        let (id_tx, id_rx) = oneshot::channel();
        let trigger = crate::task_spawn::spawn_erased(async move {
            if let Ok(ev) = rx.recv().await
                && let EngineEvent::HostActionRequested { request_id, .. } = ev.into_event()
            {
                cancel_trigger.request_user_cancel();
                assert!(id_tx.send(request_id).is_ok());
            }
        });

        let run_id = format!("run_{i}");
        let cancelled = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(&cancel) => true,
            _ = broker.send_host_action(
                &events_tx,
                &cancel,
                "t1",
                &run_id,
                r#"{"action":"screenshot"}"#.to_owned(),
                Duration::from_secs(30),
            ) => false,
        };
        assert!(cancelled, "iteration {i} must cancel via biased select");
        trigger.await?;
        last_cancelled_id = id_rx.await?;
    }

    assert!(
        lock_or_recover(&broker.pending, "host_actions").is_empty(),
        "pending map must be empty after dropped host-action futures"
    );
    assert!(
        !broker.deliver(
            &last_cancelled_id,
            HostActionResponse {
                ok: true,
                output_text: "late".to_owned(),
                image_base64: None,
            },
        ),
        "late delivery for a cancelled request must return false"
    );

    let cancel = Arc::new(AtomicStopSignal::new());
    let mut rx = events_tx.subscribe();
    let b2 = Arc::clone(&broker);
    let responder = crate::task_spawn::spawn_erased(async move {
        if let Ok(ev) = rx.recv().await
            && let EngineEvent::HostActionRequested { request_id, .. } = ev.into_event()
        {
            let delivered = b2.deliver(
                &request_id,
                HostActionResponse {
                    ok: true,
                    output_text: "ok-after-cancels".to_owned(),
                    image_base64: None,
                },
            );
            assert!(delivered);
        }
    });

    let response = broker
        .send_host_action(
            &events_tx,
            &cancel,
            "t1",
            "run_after",
            r#"{"action":"screenshot"}"#.to_owned(),
            Duration::from_secs(5),
        )
        .await?;
    responder.await?;
    assert!(response.ok);
    assert_eq!(response.output_text, "ok-after-cancels");
    assert!(lock_or_recover(&broker.pending, "host_actions").is_empty());
    Ok(())
}

#[tokio::test]
async fn send_host_action_prunes_closed_senders_before_limit_check() -> TestResult {
    let broker = Arc::new(HostActionBroker::new());
    {
        let mut map = lock_or_recover(&broker.pending, "host_actions");
        for i in 0..MAX_PENDING_HOST_ACTIONS {
            let (tx, rx) = oneshot::channel();
            drop(rx);
            map.insert(format!("stale_{i}"), tx);
        }
    }

    let (events_tx, mut events_rx) = broadcast::channel::<crate::BroadcastEvent>(16);
    let cancel = Arc::new(AtomicStopSignal::new());
    let b2 = Arc::clone(&broker);
    let responder = crate::task_spawn::spawn_erased(async move {
        if let Ok(ev) = events_rx.recv().await
            && let EngineEvent::HostActionRequested { request_id, .. } = ev.into_event()
        {
            let delivered = b2.deliver(
                &request_id,
                HostActionResponse {
                    ok: true,
                    output_text: "pruned".to_owned(),
                    image_base64: None,
                },
            );
            assert!(delivered);
        }
    });

    let response = broker
        .send_host_action(
            &events_tx,
            &cancel,
            "t1",
            "run_prune",
            r#"{"action":"screenshot"}"#.to_owned(),
            Duration::from_secs(5),
        )
        .await?;
    responder.await?;
    assert!(response.ok);
    assert_eq!(response.output_text, "pruned");
    assert!(lock_or_recover(&broker.pending, "host_actions").is_empty());
    Ok(())
}

#[test]
fn termux_shell_action_serializes_exact_wire_shape() -> TestResult {
    let with_dir = serde_json::to_string(&TermuxShellAction {
        action: "termux_shell",
        command: "ls -la",
        work_dir: Some(Cow::Borrowed("/tmp")),
        timeout_secs: 30,
    })?;
    assert_eq!(
        serde_json::from_str::<Value>(&with_dir)?,
        json!({
            "action": "termux_shell",
            "command": "ls -la",
            "work_dir": "/tmp",
            "timeout_secs": 30,
        })
    );
    let without_dir = serde_json::to_string(&TermuxShellAction {
        action: "termux_shell",
        command: "pwd",
        work_dir: None,
        timeout_secs: 10,
    })?;
    assert_eq!(
        serde_json::from_str::<Value>(&without_dir)?,
        json!({
            "action": "termux_shell",
            "command": "pwd",
            "work_dir": null,
            "timeout_secs": 10,
        })
    );
    Ok(())
}

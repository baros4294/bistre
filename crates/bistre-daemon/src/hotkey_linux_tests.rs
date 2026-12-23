use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll};

use super::*;

struct PendingStream;

impl Stream for PendingStream {
    type Item = ();

    fn poll_next(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        Poll::Pending
    }
}

struct VecStream<T>(VecDeque<T>);

impl<T: Unpin> Stream for VecStream<T> {
    type Item = T;

    fn poll_next(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        Poll::Ready(self.0.pop_front())
    }
}

#[test]
fn sanitizes_dbus_unique_sender_names() {
    assert_eq!(sanitize_dbus_sender(":1.42"), "1_42");
    assert_eq!(sanitize_dbus_sender(":1.123.45"), "1_123_45");
    assert_eq!(sanitize_dbus_sender("1.7"), "1_7");
    assert_eq!(sanitize_dbus_sender(""), "");
}

#[test]
fn formats_portal_request_path_and_rejects_invalid_inputs() {
    let valid = portal_request_path(":1.42", "bistre_gs_req_1");
    assert_eq!(
        valid.as_ref().map(|p| p.as_str()),
        Some("/org/freedesktop/portal/desktop/request/1_42/bistre_gs_req_1")
    );
    assert_eq!(portal_request_path("", "bistre_gs_req_1"), None);
    assert_eq!(portal_request_path(":1.42", ""), None);
    assert_eq!(portal_request_path(":1.42", "bad/token"), None);
}

#[test]
fn selects_separate_timeouts_for_create_and_bind_requests() {
    assert_eq!(portal_request_timeout(false), Duration::from_secs(5));
    assert_eq!(portal_request_timeout(true), Duration::from_secs(60));
    assert!(PORTAL_SESSION_CLOSE_TIMEOUT < STOP_WAIT_TIMEOUT);
}

#[tokio::test]
async fn bind_failure_and_cancel_close_portal_session_and_success_keeps_it_open() {
    let closed = Arc::new(AtomicUsize::new(0));
    let fail_count = Arc::clone(&closed);
    let (_stop_tx, mut stop_rx) = watch::channel(false);
    assert!(
        !bind_or_close_session(
            async { false },
            async move {
                fail_count.fetch_add(1, Ordering::SeqCst);
            },
            &mut stop_rx,
        )
        .await
    );
    assert_eq!(closed.load(Ordering::SeqCst), 1);

    // Cancelling an in-flight BindShortcuts future must close the already-created session.
    let cancel_count = Arc::clone(&closed);
    let (cancel_tx, mut cancel_rx) = watch::channel(false);
    let cancel_task = tokio::spawn(async move {
        bind_or_close_session(
            std::future::pending::<bool>(),
            async move {
                cancel_count.fetch_add(1, Ordering::SeqCst);
            },
            &mut cancel_rx,
        )
        .await
    });
    tokio::task::yield_now().await;
    cancel_tx.send_replace(true);
    assert!(
        !tokio::time::timeout(STOP_WAIT_TIMEOUT, cancel_task)
            .await
            .is_ok_and(|res| matches!(res, Ok(true)))
    );
    assert_eq!(closed.load(Ordering::SeqCst), 2);

    let ok_count = Arc::clone(&closed);
    assert!(
        bind_or_close_session(
            async { true },
            async move {
                ok_count.fetch_add(1, Ordering::SeqCst);
            },
            &mut stop_rx,
        )
        .await
    );
    assert_eq!(closed.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn signal_loop_closes_session_and_distinguishes_stop_from_disconnect() {
    let closed_stop = Arc::new(AtomicUsize::new(0));
    let (stop_tx, stop_rx) = watch::channel(false);
    let c1 = Arc::clone(&closed_stop);
    let task = tokio::spawn(async move {
        drive_portal_signal_loop(Some(PendingStream), stop_rx, |()| {}, async move {
            c1.fetch_add(1, Ordering::SeqCst);
        })
        .await
    });
    tokio::task::yield_now().await;
    stop_tx.send_replace(true);
    let stop_exit = tokio::time::timeout(STOP_WAIT_TIMEOUT, task).await;
    assert!(matches!(stop_exit, Ok(Ok(false))));
    assert_eq!(closed_stop.load(Ordering::SeqCst), 1);

    let closed_eof = Arc::new(AtomicUsize::new(0));
    let mut handled = 0_u32;
    let (_eof_tx, eof_rx) = watch::channel(false);
    let eof_exit = drive_portal_signal_loop(
        Some(VecStream(VecDeque::from([1_u32, 2_u32]))),
        eof_rx,
        |_| handled += 1,
        async {
            closed_eof.fetch_add(1, Ordering::SeqCst);
        },
    )
    .await;
    assert_eq!(handled, 2);
    assert!(eof_exit);
    assert_eq!(closed_eof.load(Ordering::SeqCst), 1);

    let closed_err = Arc::new(AtomicUsize::new(0));
    let (_err_tx, err_rx) = watch::channel(false);
    let err_exit = drive_portal_signal_loop::<PendingStream, ()>(None, err_rx, |()| {}, async {
        closed_err.fetch_add(1, Ordering::SeqCst);
    })
    .await;
    assert!(err_exit);
    assert_eq!(closed_err.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn pre_cancelled_watch_exits_hotkey_task_immediately()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let (stop_tx, stop_rx) = watch::channel(true);
    let task = spawn_linux_hotkey_task(
        Arc::clone(&engine),
        Arc::new(AttachedApps::default()),
        stop_rx,
    );
    assert!(tokio::time::timeout(STOP_WAIT_TIMEOUT, task).await.is_ok());
    assert!(
        engine
            .storage()
            .get_kv_meta(HOTKEY_STATUS_KV_KEY)?
            .is_none()
    );
    drop(stop_tx);
    Ok(())
}

#[tokio::test]
async fn unexpected_x11_disconnect_downgrades_hotkey_status_to_unsupported()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    write_hotkey_status(&engine, "Ctrl+Alt+Shift+B", "active", "x11").await;
    let (client, server) = tokio::net::UnixStream::pair()?;
    let grab = X11ActiveGrab {
        stream: client,
        keycode: 38,
        mods: 0,
    };
    let handle = spawn_x11_handle(
        grab,
        &engine,
        &Arc::new(AttachedApps::default()),
        "Ctrl+Alt+Shift+B",
    );
    drop(server);
    tokio::time::timeout(STOP_WAIT_TIMEOUT, handle.task).await??;
    let stored = engine
        .storage()
        .get_kv_meta(HOTKEY_STATUS_KV_KEY)?
        .ok_or("missing hotkey status")?;
    let parsed: serde_json::Value = serde_json::from_str(&stored)?;
    assert_eq!(
        parsed.get("status").and_then(|v| v.as_str()),
        Some("unsupported")
    );
    assert_eq!(parsed.get("backend").and_then(|v| v.as_str()), Some("none"));
    Ok(())
}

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
async fn bind_failure_closes_portal_session_and_success_keeps_it_open() {
    let closed = Arc::new(AtomicUsize::new(0));
    let fail_count = Arc::clone(&closed);
    assert!(
        !bind_or_close_session(async { false }, async move {
            fail_count.fetch_add(1, Ordering::SeqCst);
        })
        .await
    );
    assert_eq!(closed.load(Ordering::SeqCst), 1);

    let ok_count = Arc::clone(&closed);
    assert!(
        bind_or_close_session(async { true }, async move {
            ok_count.fetch_add(1, Ordering::SeqCst);
        })
        .await
    );
    assert_eq!(closed.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn signal_loop_closes_session_on_stop_stream_end_and_setup_error() {
    let closed_stop = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(Notify::new());
    let stop_trigger = Arc::clone(&stop);
    let c1 = Arc::clone(&closed_stop);
    let task = tokio::spawn(async move {
        drive_portal_signal_loop(Some(PendingStream), &stop, |()| {}, async move {
            c1.fetch_add(1, Ordering::SeqCst);
        })
        .await;
    });
    tokio::task::yield_now().await;
    stop_trigger.notify_waiters();
    assert!(tokio::time::timeout(STOP_WAIT_TIMEOUT, task).await.is_ok());
    assert_eq!(closed_stop.load(Ordering::SeqCst), 1);

    let closed_eof = Arc::new(AtomicUsize::new(0));
    let mut handled = 0_u32;
    drive_portal_signal_loop(
        Some(VecStream(VecDeque::from([1_u32, 2_u32]))),
        &Notify::new(),
        |_| handled += 1,
        async {
            closed_eof.fetch_add(1, Ordering::SeqCst);
        },
    )
    .await;
    assert_eq!(handled, 2);
    assert_eq!(closed_eof.load(Ordering::SeqCst), 1);

    let closed_err = Arc::new(AtomicUsize::new(0));
    drive_portal_signal_loop::<PendingStream, ()>(None, &Notify::new(), |()| {}, async {
        closed_err.fetch_add(1, Ordering::SeqCst);
    })
    .await;
    assert_eq!(closed_err.load(Ordering::SeqCst), 1);
}

use tokio::sync::oneshot;

use super::*;

struct MockSignal(Option<oneshot::Receiver<()>>);

impl MockSignal {
    fn pair() -> (oneshot::Sender<()>, Self) {
        let (tx, rx) = oneshot::channel();
        (tx, Self(Some(rx)))
    }
}

impl SignalRecv for MockSignal {
    async fn recv_signal(&mut self) {
        if let Some(rx) = self.0.take() {
            if rx.await.is_err() {
                tracing::debug!("mock signal sender dropped");
            }
        } else {
            std::future::pending::<()>().await;
        }
    }
}

#[tokio::test]
async fn ctrl_c_resolves_when_optional_handlers_are_absent() {
    let kind = wait_for_console_signals(
        async { Ok(()) },
        Option::<MockSignal>::None,
        Option::<MockSignal>::None,
        Option::<MockSignal>::None,
    )
    .await;
    assert_eq!(kind, ConsoleSignalKind::CtrlC);
}

#[tokio::test]
async fn each_console_event_arm_resolves_its_own_signal_kind() {
    for (idx, expected) in [
        ConsoleSignalKind::CtrlClose,
        ConsoleSignalKind::CtrlLogoff,
        ConsoleSignalKind::CtrlShutdown,
    ]
    .into_iter()
    .enumerate()
    {
        let (tx0, s0) = MockSignal::pair();
        let (tx1, s1) = MockSignal::pair();
        let (tx2, s2) = MockSignal::pair();
        let mut senders = [Some(tx0), Some(tx1), Some(tx2)];
        assert!(
            senders
                .get_mut(idx)
                .and_then(Option::take)
                .is_some_and(|tx| tx.send(()).is_ok())
        );
        let got =
            wait_for_console_signals(std::future::pending(), Some(s0), Some(s1), Some(s2)).await;
        assert_eq!(got, expected);
        drop(senders);
    }
}

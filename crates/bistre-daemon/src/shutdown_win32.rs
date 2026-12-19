//! Windows console-control (`CTRL_C`/`CTRL_CLOSE`/`CTRL_LOGOFF`/`CTRL_SHUTDOWN`) signal listener
//! (`A-081`, `D5-5`).

#![cfg(windows)]

/// Waits for any Windows console shutdown signal (`CTRL_C`, `CTRL_CLOSE`, `CTRL_LOGOFF`,
/// `CTRL_SHUTDOWN`) (`A-081`).
pub(crate) async fn wait_for_windows_console_signal() {
    let mut ctrl_close = match tokio::signal::windows::ctrl_close() {
        Ok(sig) => Some(sig),
        Err(err) => {
            tracing::warn!(error = %err, "failed to register Windows CTRL_CLOSE handler");
            None
        }
    };
    let mut ctrl_logoff = match tokio::signal::windows::ctrl_logoff() {
        Ok(sig) => Some(sig),
        Err(err) => {
            tracing::warn!(error = %err, "failed to register Windows CTRL_LOGOFF handler");
            None
        }
    };
    let mut ctrl_shutdown = match tokio::signal::windows::ctrl_shutdown() {
        Ok(sig) => Some(sig),
        Err(err) => {
            tracing::warn!(error = %err, "failed to register Windows CTRL_SHUTDOWN handler");
            None
        }
    };

    tokio::select! {
        res = tokio::signal::ctrl_c() => {
            if let Err(err) = res {
                tracing::warn!(error = %err, "Windows CTRL_C handler ended with error");
            }
            tracing::info!("received Windows CTRL_C signal");
        }
        () = wait_opt(&mut ctrl_close) => {
            tracing::info!("received Windows CTRL_CLOSE_EVENT");
        }
        () = wait_opt(&mut ctrl_logoff) => {
            tracing::info!("received Windows CTRL_LOGOFF_EVENT");
        }
        () = wait_opt(&mut ctrl_shutdown) => {
            tracing::info!("received Windows CTRL_SHUTDOWN_EVENT");
        }
    }
}

async fn wait_opt<T>(sig: &mut Option<T>)
where
    T: SignalRecv,
{
    match sig.as_mut() {
        Some(s) => s.recv_signal().await,
        None => std::future::pending::<()>().await,
    }
}

trait SignalRecv {
    async fn recv_signal(&mut self);
}

impl SignalRecv for tokio::signal::windows::CtrlClose {
    async fn recv_signal(&mut self) {
        if self.recv().await.is_none() {
            tracing::debug!("CTRL_CLOSE signal stream ended");
        }
    }
}

impl SignalRecv for tokio::signal::windows::CtrlLogoff {
    async fn recv_signal(&mut self) {
        if self.recv().await.is_none() {
            tracing::debug!("CTRL_LOGOFF signal stream ended");
        }
    }
}

impl SignalRecv for tokio::signal::windows::CtrlShutdown {
    async fn recv_signal(&mut self) {
        if self.recv().await.is_none() {
            tracing::debug!("CTRL_SHUTDOWN signal stream ended");
        }
    }
}

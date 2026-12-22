//! Windows console-control (`CTRL_C`/`CTRL_CLOSE`/`CTRL_LOGOFF`/`CTRL_SHUTDOWN`) signal listener
//! (`A-081`, `D5-5`).

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ConsoleSignalKind {
    CtrlC,
    CtrlClose,
    CtrlLogoff,
    CtrlShutdown,
}

#[cfg(windows)]
fn register_signal<T>(name: &'static str, res: std::io::Result<T>) -> Option<T> {
    let Ok(sig) = res.inspect_err(|e| tracing::warn!(error = %e, "register Windows {name} failed"))
    else {
        return None;
    };
    Some(sig)
}

/// Waits for any Windows console shutdown signal (`CTRL_C`, `CTRL_CLOSE`, `CTRL_LOGOFF`,
/// `CTRL_SHUTDOWN`) (`A-081`).
#[cfg(windows)]
pub(crate) async fn wait_for_windows_console_signal() {
    let close = register_signal("CTRL_CLOSE", tokio::signal::windows::ctrl_close());
    let logoff = register_signal("CTRL_LOGOFF", tokio::signal::windows::ctrl_logoff());
    let shutdown = register_signal("CTRL_SHUTDOWN", tokio::signal::windows::ctrl_shutdown());
    let _kind = wait_for_console_signals(tokio::signal::ctrl_c(), close, logoff, shutdown).await;
}

async fn wait_for_console_signals<
    C: Future<Output = std::io::Result<()>>,
    Cl: SignalRecv,
    Lo: SignalRecv,
    Sh: SignalRecv,
>(
    ctrl_c: C,
    mut ctrl_close: Option<Cl>,
    mut ctrl_logoff: Option<Lo>,
    mut ctrl_shutdown: Option<Sh>,
) -> ConsoleSignalKind {
    tokio::select! {
        res = ctrl_c => {
            if let Err(err) = res {
                tracing::warn!(error = %err, "Windows CTRL_C handler ended with error");
            }
            tracing::info!("received Windows CTRL_C signal");
            ConsoleSignalKind::CtrlC
        }
        () = wait_opt(&mut ctrl_close) => { tracing::info!("received Windows CTRL_CLOSE_EVENT"); ConsoleSignalKind::CtrlClose }
        () = wait_opt(&mut ctrl_logoff) => { tracing::info!("received Windows CTRL_LOGOFF_EVENT"); ConsoleSignalKind::CtrlLogoff }
        () = wait_opt(&mut ctrl_shutdown) => { tracing::info!("received Windows CTRL_SHUTDOWN_EVENT"); ConsoleSignalKind::CtrlShutdown }
    }
}

async fn wait_opt<T: SignalRecv>(sig: &mut Option<T>) {
    match sig.as_mut() {
        Some(s) => s.recv_signal().await,
        None => std::future::pending::<()>().await,
    }
}

trait SignalRecv {
    async fn recv_signal(&mut self);
}

#[cfg(windows)]
macro_rules! impl_win_signal {
    ($($ty:ty => $name:literal),+ $(,)?) => {
        $(impl SignalRecv for $ty {
            async fn recv_signal(&mut self) {
                if self.recv().await.is_none() {
                    tracing::debug!(concat!($name, " signal stream ended"));
                }
            }
        })+
    };
}

#[cfg(windows)]
impl_win_signal!(
    tokio::signal::windows::CtrlClose => "CTRL_CLOSE",
    tokio::signal::windows::CtrlLogoff => "CTRL_LOGOFF",
    tokio::signal::windows::CtrlShutdown => "CTRL_SHUTDOWN",
);

#[cfg(test)]
#[path = "shutdown_win32_tests.rs"]
mod tests;

//! Linux OS-native HTTP/2 + HTTP/1.1 multi transport driver backed by dynamic `libcurl.so.4`.

use std::collections::HashMap;
use std::ffi::{c_int, c_long};
use std::future::poll_fn;
use std::os::fd::RawFd;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use bistre_protocol::lock_or_recover;
use tokio::io::unix::AsyncFd;
use tokio::io::{Interest, Ready};
use tokio::sync::{Notify, mpsc, oneshot};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::curl_easy::{ActiveTransfer, build_easy_handle};
use super::curl_ffi::{
    BorrowedSocket, CURL_CSELECT_IN, CURL_CSELECT_OUT, CURL_POLL_IN, CURL_POLL_INOUT,
    CURL_POLL_OUT, CURL_POLL_REMOVE, CURL_SOCKET_TIMEOUT, CURLE_OK, CURLE_OPERATION_TIMEDOUT,
    CurlLib, CurlMultiSink, CurlSocket, SafeMulti, curl_error_string, curl_lib,
    poll_fd_nonblocking, register_borrowed_fd,
};

const CMD_CHANNEL_CAP: usize = 64;

pub(super) enum DriverCmd {
    Start {
        id: usize,
        req: Box<TransportRequest>,
        resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
    },
    Cancel(usize),
}

pub(super) fn send_cancel(cmd_tx: &mpsc::WeakSender<DriverCmd>, id: usize) {
    if let Some(tx) = cmd_tx.upgrade() {
        match tx.try_send(DriverCmd::Cancel(id)) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Full(cmd)) => {
                if let Ok(handle) = tokio::runtime::Handle::try_current() {
                    bistre_runtime::task_spawn::spawn_on_erased(&handle, async move {
                        if tx.send(cmd).await.is_err() {
                            tracing::trace!(id, "curl cancel dropped after driver closed");
                        }
                    });
                } else {
                    tracing::debug!(id, "curl cancel dropped: channel full outside runtime");
                }
            }
            Err(mpsc::error::TrySendError::Closed(_)) => {
                tracing::trace!(id, "curl cancel dropped after driver closed");
            }
        }
    }
}

struct PreHeaderCancelGuard {
    id: usize,
    cmd_tx: mpsc::WeakSender<DriverCmd>,
    armed: bool,
}

impl Drop for PreHeaderCancelGuard {
    fn drop(&mut self) {
        if self.armed {
            send_cancel(&self.cmd_tx, self.id);
        }
    }
}

struct LazyDriver {
    lib: &'static CurlLib,
    cfg: TransportConfig,
    next_id: AtomicUsize,
    drivers: Mutex<HashMap<tokio::runtime::Id, mpsc::Sender<DriverCmd>>>,
}

#[derive(Clone)]
pub(super) struct PlatformTransport {
    driver: Arc<LazyDriver>,
}

impl PlatformTransport {
    pub(super) fn new(cfg: TransportConfig) -> Result<Self, HttpError> {
        let lib = curl_lib().map_err(HttpError::msg)?;
        Ok(Self {
            driver: Arc::new(LazyDriver {
                lib,
                cfg,
                next_id: AtomicUsize::new(1),
                drivers: Mutex::new(HashMap::new()),
            }),
        })
    }

    fn ensure_driver(&self) -> mpsc::Sender<DriverCmd> {
        let rt_id = tokio::runtime::Handle::current().id();
        let mut guard = lock_or_recover(&self.driver.drivers, "curl_driver");
        guard.retain(|_, tx| !tx.is_closed());
        if let Some(tx) = guard.get(&rt_id) {
            return tx.clone();
        }
        let (cmd_tx, cmd_rx) = mpsc::channel(CMD_CHANNEL_CAP);
        let driver_tx = cmd_tx.downgrade();
        bistre_runtime::task_spawn::spawn_erased(run_multi_driver(
            self.driver.lib,
            self.driver.cfg.clone(),
            cmd_rx,
            driver_tx,
        ));
        guard.insert(rt_id, cmd_tx.clone());
        cmd_tx
    }

    pub(super) async fn send(&self, req: TransportRequest) -> Result<TransportResponse, HttpError> {
        let cmd_tx = self.ensure_driver();
        let id = self.driver.next_id.fetch_add(1, Ordering::Relaxed);
        let (resp_tx, resp_rx) = oneshot::channel();
        cmd_tx
            .send(DriverCmd::Start {
                id,
                req: Box::new(req),
                resp_tx,
            })
            .await
            .map_err(|_| HttpError::msg("curl_driver_closed"))?;
        let mut cancel_guard = PreHeaderCancelGuard {
            id,
            cmd_tx: cmd_tx.downgrade(),
            armed: true,
        };
        let res = resp_rx.await;
        cancel_guard.armed = false;
        res.map_err(|_| HttpError::msg("curl_response_dropped"))?
    }
}

struct MultiState {
    sockets: HashMap<RawFd, (AsyncFd<BorrowedSocket>, Interest)>,
    paused_fds: HashMap<RawFd, Interest>,
    timer_ms: Option<i64>,
    timer_dirty: bool,
}

impl CurlMultiSink for MultiState {
    fn on_socket(&mut self, fd: RawFd, what: c_int) {
        if what == CURL_POLL_REMOVE {
            self.sockets.remove(&fd);
            self.paused_fds.remove(&fd);
            return;
        }
        let interest = match what {
            CURL_POLL_IN => Interest::READABLE,
            CURL_POLL_OUT => Interest::WRITABLE,
            CURL_POLL_INOUT => Interest::READABLE | Interest::WRITABLE,
            _ => return,
        };
        if let Some(saved) = self.paused_fds.get_mut(&fd) {
            *saved = interest;
            return;
        }
        if self
            .sockets
            .get(&fd)
            .is_some_and(|(_, existing)| *existing == interest)
        {
            return;
        }
        self.sockets.remove(&fd);
        match register_borrowed_fd(fd, interest) {
            Ok(afd) => {
                self.sockets.insert(fd, (afd, interest));
            }
            Err(err) => {
                tracing::warn!(%err, fd, "curl socket register failed");
            }
        }
    }

    fn on_timer(&mut self, timeout_ms: c_long) {
        self.timer_ms = (timeout_ms >= 0).then_some(timeout_ms);
        self.timer_dirty = true;
    }
}

async fn run_multi_driver(
    lib: &'static CurlLib,
    cfg: TransportConfig,
    mut cmd_rx: mpsc::Receiver<DriverCmd>,
    driver_tx: mpsc::WeakSender<DriverCmd>,
) {
    // Declare `state` before `multi` so `multi` drops before `state` on exit.
    let mut state = Box::new(MultiState {
        sockets: HashMap::new(),
        paused_fds: HashMap::new(),
        timer_ms: None,
        timer_dirty: false,
    });
    let Some(multi) = SafeMulti::new(lib, &mut *state) else {
        return;
    };

    let mut transfers: HashMap<usize, ActiveTransfer> = HashMap::new();
    let mut easy_to_id: HashMap<usize, usize> = HashMap::new();
    let unpause_notify = Arc::new(Notify::new());
    let mut running: c_int = 0;
    let mut timer: Option<Pin<Box<tokio::time::Sleep>>> = None;

    loop {
        if state.timer_dirty {
            state.timer_dirty = false;
            timer = state.timer_ms.map(|ms| {
                Box::pin(tokio::time::sleep(Duration::from_millis(
                    u64::try_from(ms).unwrap_or(0),
                )))
            });
        }
        tokio::select! {
            cmd = cmd_rx.recv() => {
                let Some(cmd) = cmd else { break };
                handle_driver_cmd(lib, &multi, &cfg, cmd, &driver_tx, &unpause_notify, &mut transfers, &mut easy_to_id, &mut running);
            }
            () = unpause_notify.notified() => {
                resume_paused_transfers(&multi, &mut state, &transfers, &unpause_notify, &mut running);
            }
            () = async {
                if let Some(sleep) = timer.as_mut() {
                    sleep.await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {
                timer = None;
                if let Err(rc) = multi.socket_action(CURL_SOCKET_TIMEOUT, 0, &mut running) {
                    tracing::warn!(rc, "curl_multi_socket_action timeout failed");
                }
            }
            ev = wait_any_socket(&mut state.sockets) => {
                drive_ready_socket(&multi, &mut state, &transfers, ev.0, ev.1, &mut running);
            }
        }
        drain_completed(lib, &multi, &mut transfers, &mut easy_to_id);
        if !state.paused_fds.is_empty() && count_paused_transfers(&transfers) == 0 {
            restore_paused_fds(&mut state);
        }
    }

    state.sockets.clear();
    state.paused_fds.clear();
    for (_, active) in transfers.drain() {
        if let Err(rc) = multi.remove_handle(&active.easy) {
            tracing::trace!(rc, "curl_multi_remove_handle failed during driver shutdown");
        }
    }
    drop(multi);
}

fn count_paused_transfers(transfers: &HashMap<usize, ActiveTransfer>) -> usize {
    transfers
        .values()
        .filter(|active| active.ctx.paused.load(Ordering::Acquire))
        .count()
}

fn restore_paused_fds(state: &mut MultiState) {
    for (fd, interest) in state.paused_fds.drain() {
        if state.sockets.contains_key(&fd) {
            continue;
        }
        match register_borrowed_fd(fd, interest) {
            Ok(afd) => {
                state.sockets.insert(fd, (afd, interest));
            }
            Err(err) => {
                tracing::warn!(%err, fd, "curl socket restore failed after unpause");
            }
        }
    }
}

fn drive_ready_socket(
    multi: &SafeMulti,
    state: &mut MultiState,
    transfers: &HashMap<usize, ActiveTransfer>,
    fd: CurlSocket,
    mut mask: c_int,
    running: &mut c_int,
) {
    for _ in 0..64 {
        let paused_before = count_paused_transfers(transfers);
        if let Err(rc) = multi.socket_action(fd, mask, running) {
            tracing::warn!(rc, fd, "curl_multi_socket_action failed on ready socket");
            return;
        }
        if count_paused_transfers(transfers) > paused_before {
            // Work around libcurl 8.5.0 (curl#12632): CURL_WRITEFUNC_PAUSE may omit
            // CURL_POLL_REMOVE. Suspend epoll polling on this fd until unpause resumes it.
            if let Some((old_afd, interest)) = state.sockets.remove(&fd) {
                drop(old_afd);
                state.paused_fds.insert(fd, interest);
            }
            return;
        }
        let Some((_, interest)) = state.sockets.get(&fd) else {
            return;
        };
        let next = poll_fd_nonblocking(fd, interest.is_readable(), interest.is_writable());
        if next == 0 {
            return;
        }
        mask = next;
    }
    // Still ready after 64 steps; drop old AsyncFd before re-registering so epoll_ctl(DEL)
    // runs before epoll_ctl(ADD) (avoiding EEXIST) and Tokio wakes on the next tick.
    if let Some((old_afd, interest)) = state.sockets.remove(&fd) {
        drop(old_afd);
        match register_borrowed_fd(fd, interest) {
            Ok(afd) => {
                state.sockets.insert(fd, (afd, interest));
            }
            Err(err) => {
                tracing::warn!(%err, fd, "curl socket re-register failed after burst");
            }
        }
    }
}

fn resume_paused_transfers(
    multi: &SafeMulti,
    state: &mut MultiState,
    transfers: &HashMap<usize, ActiveTransfer>,
    unpause_notify: &Arc<Notify>,
    running: &mut c_int,
) {
    let mut resumed = false;
    let mut re_notify = false;
    for active in transfers.values() {
        if active.ctx.paused.load(Ordering::Acquire) && active.ctx.body_tx.capacity() > 0 {
            active.ctx.paused.store(false, Ordering::SeqCst);
            if let Err(err) = active.easy.pause_cont() {
                tracing::debug!(%err, id = active.ctx.id, "curl_easy_pause resume failed");
            }
            resumed = true;
            if active.ctx.paused.load(Ordering::Acquire) && active.ctx.body_tx.capacity() > 0 {
                re_notify = true;
            }
        }
    }
    if resumed {
        if let Err(rc) = multi.socket_action(CURL_SOCKET_TIMEOUT, 0, running) {
            tracing::warn!(rc, "curl_multi_socket_action failed after resume");
        }
        if count_paused_transfers(transfers) == 0 {
            restore_paused_fds(state);
        }
    }
    if re_notify {
        unpause_notify.notify_one();
    }
}

fn handle_driver_cmd(
    lib: &'static CurlLib,
    multi: &SafeMulti,
    cfg: &TransportConfig,
    cmd: DriverCmd,
    driver_tx: &mpsc::WeakSender<DriverCmd>,
    unpause_notify: &Arc<Notify>,
    transfers: &mut HashMap<usize, ActiveTransfer>,
    easy_to_id: &mut HashMap<usize, usize>,
    running: &mut c_int,
) {
    match cmd {
        DriverCmd::Start { id, req, resp_tx } => {
            if resp_tx.is_closed() {
                return;
            }
            match build_easy_handle(
                lib,
                cfg,
                id,
                *req,
                driver_tx.clone(),
                Arc::clone(unpause_notify),
            ) {
                Ok(mut active) => {
                    if let Err(rc) = multi.add_handle(&active.easy) {
                        tracing::warn!(rc, id, "curl_multi_add_handle failed");
                        if resp_tx
                            .send(Err(HttpError::msg(format!("curl_multi_add_failed:{rc}"))))
                            .is_err()
                        {
                            tracing::trace!(
                                id,
                                "curl add_handle error dropped after receiver closed"
                            );
                        }
                        return;
                    }
                    active.ctx.resp_tx = Some(resp_tx);
                    easy_to_id.insert(active.easy.id(), id);
                    transfers.insert(id, active);
                    if let Err(rc) = multi.socket_action(CURL_SOCKET_TIMEOUT, 0, running) {
                        tracing::warn!(rc, id, "curl_multi_socket_action failed on start");
                    }
                }
                Err(err) => {
                    tracing::debug!(%err, "failed to configure libcurl easy handle");
                    if resp_tx.send(Err(err)).is_err() {
                        tracing::trace!(id, "curl setup error dropped after receiver closed");
                    }
                }
            }
        }
        DriverCmd::Cancel(id) => {
            if let Some(active) = transfers.remove(&id) {
                easy_to_id.remove(&active.easy.id());
                if let Err(rc) = multi.remove_handle(&active.easy) {
                    tracing::trace!(rc, id, "curl_multi_remove_handle failed on cancel");
                }
                drop(active);
                if let Err(rc) = multi.socket_action(CURL_SOCKET_TIMEOUT, 0, running) {
                    tracing::trace!(rc, id, "curl_multi_socket_action failed on cancel");
                }
            }
        }
    }
}

async fn wait_any_socket(
    sockets: &mut HashMap<RawFd, (AsyncFd<BorrowedSocket>, Interest)>,
) -> (CurlSocket, c_int) {
    poll_fn(|cx: &mut Context<'_>| {
        for (&fd, (afd, interest)) in sockets.iter() {
            let mut mask = 0_i32;
            if interest.is_readable()
                && let Poll::Ready(Ok(mut guard)) = afd.poll_read_ready(cx)
            {
                let clear = if interest.is_writable() {
                    Ready::READABLE | Ready::READ_CLOSED
                } else {
                    Ready::READABLE | Ready::READ_CLOSED | Ready::ERROR
                };
                guard.clear_ready_matching(clear);
                mask |= CURL_CSELECT_IN;
            }
            if interest.is_writable()
                && let Poll::Ready(Ok(mut guard)) = afd.poll_write_ready(cx)
            {
                guard.clear_ready_matching(Ready::WRITABLE | Ready::WRITE_CLOSED | Ready::ERROR);
                mask |= CURL_CSELECT_OUT;
            }
            if mask != 0 {
                return Poll::Ready((fd, mask));
            }
        }
        Poll::Pending
    })
    .await
}

fn drain_completed(
    lib: &'static CurlLib,
    multi: &SafeMulti,
    transfers: &mut HashMap<usize, ActiveTransfer>,
    easy_to_id: &mut HashMap<usize, usize>,
) {
    while let Some((easy_id, result_code)) = multi.next_done() {
        let Some(id) = easy_to_id.remove(&easy_id) else {
            continue;
        };
        let Some(mut active) = transfers.remove(&id) else {
            continue;
        };
        if let Err(rc) = multi.remove_handle(&active.easy) {
            tracing::trace!(rc, id, "curl_multi_remove_handle failed after completion");
        }
        if result_code != CURLE_OK {
            let err = if result_code == CURLE_OPERATION_TIMEDOUT {
                HttpError::timeout("curl_timeout")
            } else {
                HttpError::msg(curl_error_string(lib, result_code))
            };
            if let Some(tx) = active.ctx.resp_tx.take() {
                if tx.send(Err(err)).is_err() {
                    tracing::trace!(id, "curl error dropped after receiver closed");
                }
            } else if let Some(err_tx) = active.ctx.terminal_err_tx.take()
                && err_tx.send(err).is_err()
            {
                tracing::trace!(id, "curl terminal error dropped after receiver closed");
            }
        }
    }
}

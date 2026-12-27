//! Linux OS-native HTTP/1.1 multi transport driver backed by dynamic `libcurl.so.4`.

use std::collections::HashMap;
use std::ffi::{c_int, c_long, c_void};
use std::future::poll_fn;
use std::os::fd::{AsRawFd, RawFd};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use bistre_protocol::lock_or_recover;
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use tokio::sync::{mpsc, oneshot};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::curl_easy::{ActiveTransfer, build_easy_handle};
use super::curl_ffi::{
    CURL_CSELECT_IN, CURL_CSELECT_OUT, CURL_POLL_IN, CURL_POLL_INOUT, CURL_POLL_OUT,
    CURL_POLL_REMOVE, CURL_SOCKET_TIMEOUT, CURLE_OK, CURLE_OPERATION_TIMEDOUT, CURLMOPT_SOCKETDATA,
    CURLMOPT_SOCKETFUNCTION, CURLMOPT_TIMERDATA, CURLMOPT_TIMERFUNCTION, CURLMSG_DONE,
    CURLPAUSE_CONT, CurlEasy, CurlLib, CurlMulti, CurlSocket, curl_error_string, curl_lib,
};

const CMD_CHANNEL_CAP: usize = 64;

pub(super) enum DriverCmd {
    Start {
        req: Box<TransportRequest>,
        resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
    },
    Unpause(usize),
}

struct LazyDriver {
    lib: &'static CurlLib,
    cfg: TransportConfig,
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
        tokio::spawn(run_multi_driver(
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
        let (resp_tx, resp_rx) = oneshot::channel();
        cmd_tx
            .send(DriverCmd::Start {
                req: Box::new(req),
                resp_tx,
            })
            .await
            .map_err(|_| HttpError::msg("curl_driver_closed"))?;
        resp_rx
            .await
            .map_err(|_| HttpError::msg("curl_response_dropped"))?
    }
}

struct BorrowedSocket(RawFd);

impl AsRawFd for BorrowedSocket {
    fn as_raw_fd(&self) -> RawFd {
        self.0
    }
}

struct SendMulti(*mut CurlMulti);

#[expect(
    unsafe_code,
    reason = "CURLM handle is owned exclusively by the single run_multi_driver task."
)]
// SAFETY: `SendMulti` is owned and polled exclusively by the single `run_multi_driver` Tokio task.
unsafe impl Send for SendMulti {}

struct MultiState {
    sockets: HashMap<RawFd, (AsyncFd<BorrowedSocket>, Interest)>,
    timer_ms: Option<i64>,
    timer_dirty: bool,
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes CURLMOPT_SOCKETFUNCTION from curl_multi_socket_action on the driver task."
)]
unsafe extern "C" fn socket_callback(
    _easy: *mut CurlEasy,
    fd: CurlSocket,
    what: c_int,
    userp: *mut c_void,
    _socketp: *mut c_void,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: `userp` points to the driver-owned `MultiState` for the lifetime of `multi`.
        let state = unsafe { &mut *userp.cast::<MultiState>() };
        if what == CURL_POLL_REMOVE {
            state.sockets.remove(&fd);
            return 0;
        }
        let interest = match what {
            CURL_POLL_IN => Interest::READABLE,
            CURL_POLL_OUT => Interest::WRITABLE,
            CURL_POLL_INOUT => Interest::READABLE | Interest::WRITABLE,
            _ => return 0,
        };
        state.sockets.remove(&fd);
        // SAFETY: libcurl invokes `CURL_POLL_REMOVE` before closing `fd`, dropping `AsyncFd` first.
        if let Ok(afd) = unsafe { AsyncFd::register_with_interest(BorrowedSocket(fd), interest) } {
            state.sockets.insert(fd, (afd, interest));
        }
        0
    }))
    .unwrap_or(-1)
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes CURLMOPT_TIMERFUNCTION from curl_multi_* calls on the driver task."
)]
unsafe extern "C" fn timer_callback(
    _multi: *mut CurlMulti,
    timeout_ms: c_long,
    userp: *mut c_void,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: `userp` points to the driver-owned `MultiState` for the lifetime of `multi`.
        let state = unsafe { &mut *userp.cast::<MultiState>() };
        state.timer_ms = (timeout_ms >= 0).then_some(timeout_ms);
        state.timer_dirty = true;
        0
    }))
    .unwrap_or(-1)
}

async fn run_multi_driver(
    lib: &'static CurlLib,
    cfg: TransportConfig,
    mut cmd_rx: mpsc::Receiver<DriverCmd>,
    driver_tx: mpsc::WeakSender<DriverCmd>,
) {
    let mut state = Box::new(MultiState {
        sockets: HashMap::new(),
        timer_ms: None,
        timer_dirty: false,
    });
    let state_ptr: *mut c_void = (&raw mut *state).cast();
    #[expect(
        unsafe_code,
        reason = "Initializes a dedicated CURLM handle owned exclusively by this driver task."
    )]
    // SAFETY: `state` is heap-allocated and outlives `multi`.
    let multi = SendMulti(unsafe {
        let m = (lib.multi_init)();
        if m.is_null() {
            return;
        }
        (lib.multi_setopt_socket_cb)(m, CURLMOPT_SOCKETFUNCTION, socket_callback);
        (lib.multi_setopt_ptr)(m, CURLMOPT_SOCKETDATA, state_ptr);
        (lib.multi_setopt_timer_cb)(m, CURLMOPT_TIMERFUNCTION, timer_callback);
        (lib.multi_setopt_ptr)(m, CURLMOPT_TIMERDATA, state_ptr);
        m
    });

    let mut transfers: HashMap<usize, ActiveTransfer> = HashMap::new();
    let mut easy_to_id: HashMap<usize, usize> = HashMap::new();
    let mut next_id = 1_usize;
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
                handle_driver_cmd(lib, multi.0, &cfg, cmd, &driver_tx, &mut next_id, &mut transfers, &mut easy_to_id, &mut running);
            }
            () = async {
                if let Some(sleep) = timer.as_mut() {
                    sleep.await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {
                timer = None;
                drive_socket_action(lib, multi.0, CURL_SOCKET_TIMEOUT, 0, &mut running);
            }
            ev = wait_any_socket(&mut state.sockets) => {
                drive_ready_socket(lib, multi.0, &mut state, ev.0, ev.1, &mut running);
            }
        }
        drain_completed(lib, multi.0, &mut transfers, &mut easy_to_id);
    }

    cleanup_multi(lib, multi.0, &mut state, &mut transfers);
}

fn drive_ready_socket(
    lib: &'static CurlLib,
    multi: *mut CurlMulti,
    state: &mut MultiState,
    fd: CurlSocket,
    mut mask: c_int,
    running: &mut c_int,
) {
    for _ in 0..64 {
        drive_socket_action(lib, multi, fd, mask, running);
        let Some((_, interest)) = state.sockets.get(&fd) else {
            return;
        };
        let next = super::curl_ffi::poll_fd_nonblocking(
            fd,
            interest.is_readable(),
            interest.is_writable(),
        );
        if next == 0 {
            return;
        }
        mask = next;
    }
    // Still ready after 64 steps; re-register AsyncFd so Tokio wakes on the next tick.
    if let Some((_, interest)) = state.sockets.remove(&fd) {
        #[expect(
            unsafe_code,
            reason = "Re-registers libcurl-owned fd with Tokio AsyncFd while still tracked by CURLM."
        )]
        // SAFETY: `fd` is still registered in `state.sockets` and owned by `multi`.
        if let Ok(afd) = unsafe { AsyncFd::register_with_interest(BorrowedSocket(fd), interest) } {
            state.sockets.insert(fd, (afd, interest));
        }
    }
}

fn handle_driver_cmd(
    lib: &'static CurlLib,
    multi: *mut CurlMulti,
    cfg: &TransportConfig,
    cmd: DriverCmd,
    driver_tx: &mpsc::WeakSender<DriverCmd>,
    next_id: &mut usize,
    transfers: &mut HashMap<usize, ActiveTransfer>,
    easy_to_id: &mut HashMap<usize, usize>,
    running: &mut c_int,
) {
    match cmd {
        DriverCmd::Start { req, resp_tx } => {
            let id = *next_id;
            *next_id = next_id.wrapping_add(1);
            match build_easy_handle(lib, cfg, id, *req, resp_tx, driver_tx.clone()) {
                Ok(active) => {
                    let easy = active.easy.0;
                    easy_to_id.insert(easy as usize, id);
                    transfers.insert(id, active);
                    #[expect(
                        unsafe_code,
                        reason = "Adds the initialized easy handle to the driver-owned CURLM handle."
                    )]
                    // SAFETY: `multi` and `easy` are valid handles owned by this driver task.
                    unsafe {
                        let _rc = (lib.multi_add_handle)(multi, easy);
                    }
                    drive_socket_action(lib, multi, CURL_SOCKET_TIMEOUT, 0, running);
                }
                Err(err) => {
                    tracing::debug!(%err, "failed to configure libcurl easy handle");
                }
            }
        }
        DriverCmd::Unpause(id) => {
            if let Some(active) = transfers.get_mut(&id)
                && active.ctx.paused
            {
                active.ctx.paused = false;
                #[expect(
                    unsafe_code,
                    reason = "Resumes a paused libcurl easy handle after the consumer drained chunks."
                )]
                // SAFETY: `active.easy` is valid and owned by this driver task.
                unsafe {
                    let _rc = (lib.easy_pause)(active.easy.0, CURLPAUSE_CONT);
                }
                drive_socket_action(lib, multi, CURL_SOCKET_TIMEOUT, 0, running);
            }
        }
    }
}

fn drive_socket_action(
    lib: &'static CurlLib,
    multi: *mut CurlMulti,
    fd: CurlSocket,
    ev_bitmask: c_int,
    running: &mut c_int,
) {
    #[expect(
        unsafe_code,
        reason = "Advances libcurl multi state machine on socket or timer readiness."
    )]
    // SAFETY: `multi` is valid and owned exclusively by the driver task.
    unsafe {
        let _rc = (lib.multi_socket_action)(multi, fd, ev_bitmask, running);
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
                guard.clear_ready();
                mask |= CURL_CSELECT_IN;
            }
            if interest.is_writable()
                && let Poll::Ready(Ok(mut guard)) = afd.poll_write_ready(cx)
            {
                guard.clear_ready();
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
    multi: *mut CurlMulti,
    transfers: &mut HashMap<usize, ActiveTransfer>,
    easy_to_id: &mut HashMap<usize, usize>,
) {
    loop {
        let mut msgs_left: c_int = 0;
        #[expect(
            unsafe_code,
            reason = "curl_multi_info_read returns completed transfer messages owned by multi."
        )]
        // SAFETY: `multi` is valid and owned exclusively by this driver task.
        let msg_ptr = unsafe { (lib.multi_info_read)(multi, &raw mut msgs_left) };
        if msg_ptr.is_null() {
            break;
        }
        #[expect(
            unsafe_code,
            reason = "Reads CURLMsg fields returned by curl_multi_info_read."
        )]
        // SAFETY: `msg_ptr` is non-null and valid until the next multi call.
        let (msg_kind, easy, result_code) = unsafe {
            let m = &*msg_ptr;
            (m.msg, m.easy_handle, m.data.result)
        };
        if msg_kind != CURLMSG_DONE {
            continue;
        }
        let Some(id) = easy_to_id.remove(&(easy as usize)) else {
            continue;
        };
        #[expect(unsafe_code, reason = "Removes and cleans up a completed easy handle.")]
        // SAFETY: `easy` belongs to `multi` and is cleaned up after removal.
        unsafe {
            let _rc = (lib.multi_remove_handle)(multi, easy);
            (lib.easy_cleanup)(easy);
        }
        if let Some(mut active) = transfers.remove(&id)
            && result_code != CURLE_OK
        {
            let err = if result_code == CURLE_OPERATION_TIMEDOUT {
                HttpError::timeout("curl_timeout")
            } else {
                HttpError::msg(curl_error_string(lib, result_code))
            };
            if let Some(tx) = active.ctx.resp_tx.take() {
                if tx.send(Err(err)).is_err() {
                    tracing::trace!(id, "curl error dropped after receiver closed");
                }
            } else if active.ctx.body_tx.try_send(Err(err)).is_err() {
                tracing::trace!(id, "curl body error dropped after receiver closed");
            }
        }
    }
}

fn cleanup_multi(
    lib: &'static CurlLib,
    multi: *mut CurlMulti,
    state: &mut MultiState,
    transfers: &mut HashMap<usize, ActiveTransfer>,
) {
    state.sockets.clear();
    for (_, active) in transfers.drain() {
        #[expect(
            unsafe_code,
            reason = "Removes and cleans up remaining easy handles when the pool is evicted."
        )]
        // SAFETY: Each `active.easy` was added to `multi` and is cleaned up once here.
        unsafe {
            let _rc = (lib.multi_remove_handle)(multi, active.easy.0);
            (lib.easy_cleanup)(active.easy.0);
        }
    }
    #[expect(
        unsafe_code,
        reason = "Frees the CURLM multi handle and closes all pooled sockets on drop."
    )]
    // SAFETY: `multi` is valid and all easy handles were removed above.
    unsafe {
        let _rc = (lib.multi_cleanup)(multi);
    }
}

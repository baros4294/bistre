//! Safe `libcurl.so.4` C ABI constants, socket wrapper, and callback sink traits.

use std::ffi::{c_char, c_int, c_long, c_void};
use std::os::fd::{AsRawFd, RawFd};

pub(super) type CurlSocket = c_int;
pub(super) type CurlEasy = c_void;
pub(super) type CurlMulti = c_void;
pub(super) type CurlSlist = c_void;

#[repr(C)]
pub(super) union CurlMsgData {
    pub(super) _whatever: *mut c_void,
    pub(super) result: c_int,
}

#[repr(C)]
pub(super) struct CurlMsg {
    pub(super) msg: c_int,
    pub(super) easy_handle: *mut CurlEasy,
    pub(super) data: CurlMsgData,
}

pub(super) type WriteCb = unsafe extern "C" fn(*const c_char, usize, usize, *mut c_void) -> usize;
pub(super) type SocketCb =
    unsafe extern "C" fn(*mut CurlEasy, CurlSocket, c_int, *mut c_void, *mut c_void) -> c_int;
pub(super) type TimerCb = unsafe extern "C" fn(*mut CurlMulti, c_long, *mut c_void) -> c_int;

pub(super) struct CurlLib {
    pub(super) easy_init: unsafe extern "C" fn() -> *mut CurlEasy,
    pub(super) easy_cleanup: unsafe extern "C" fn(*mut CurlEasy),
    pub(super) easy_setopt_ptr: unsafe extern "C" fn(*mut CurlEasy, c_int, *const c_void) -> c_int,
    pub(super) easy_setopt_long: unsafe extern "C" fn(*mut CurlEasy, c_int, c_long) -> c_int,
    pub(super) easy_setopt_i64: unsafe extern "C" fn(*mut CurlEasy, c_int, i64) -> c_int,
    pub(super) easy_setopt_write_cb: unsafe extern "C" fn(*mut CurlEasy, c_int, WriteCb) -> c_int,
    pub(super) easy_perform: unsafe extern "C" fn(*mut CurlEasy) -> c_int,
    pub(super) easy_pause: unsafe extern "C" fn(*mut CurlEasy, c_int) -> c_int,
    pub(super) easy_getinfo_socket:
        unsafe extern "C" fn(*mut CurlEasy, c_int, *mut CurlSocket) -> c_int,
    pub(super) easy_recv:
        unsafe extern "C" fn(*mut CurlEasy, *mut c_void, usize, *mut usize) -> c_int,
    pub(super) easy_send:
        unsafe extern "C" fn(*mut CurlEasy, *const c_void, usize, *mut usize) -> c_int,
    pub(super) easy_strerror: unsafe extern "C" fn(c_int) -> *const c_char,
    pub(super) slist_append: unsafe extern "C" fn(*mut CurlSlist, *const c_char) -> *mut CurlSlist,
    pub(super) slist_free_all: unsafe extern "C" fn(*mut CurlSlist),
    pub(super) multi_init: unsafe extern "C" fn() -> *mut CurlMulti,
    pub(super) multi_cleanup: unsafe extern "C" fn(*mut CurlMulti) -> c_int,
    pub(super) multi_add_handle: unsafe extern "C" fn(*mut CurlMulti, *mut CurlEasy) -> c_int,
    pub(super) multi_remove_handle: unsafe extern "C" fn(*mut CurlMulti, *mut CurlEasy) -> c_int,
    pub(super) multi_setopt_ptr:
        unsafe extern "C" fn(*mut CurlMulti, c_int, *const c_void) -> c_int,
    pub(super) multi_setopt_long: unsafe extern "C" fn(*mut CurlMulti, c_int, c_long) -> c_int,
    pub(super) multi_setopt_socket_cb:
        unsafe extern "C" fn(*mut CurlMulti, c_int, SocketCb) -> c_int,
    pub(super) multi_setopt_timer_cb: unsafe extern "C" fn(*mut CurlMulti, c_int, TimerCb) -> c_int,
    pub(super) multi_socket_action:
        unsafe extern "C" fn(*mut CurlMulti, CurlSocket, c_int, *mut c_int) -> c_int,
    pub(super) multi_info_read: unsafe extern "C" fn(*mut CurlMulti, *mut c_int) -> *mut CurlMsg,
}

pub(super) struct BorrowedSocket(pub(super) RawFd);

impl AsRawFd for BorrowedSocket {
    fn as_raw_fd(&self) -> RawFd {
        self.0
    }
}

pub(super) trait CurlTransferSink {
    /// Processes one HTTP header line. Returns `false` to abort the transfer.
    fn on_header(&mut self, line: &[u8]) -> bool;
    fn on_write(&mut self, chunk: &[u8]) -> usize;
}

pub(super) trait CurlMultiSink {
    fn on_socket(&mut self, fd: RawFd, what: c_int);
    fn on_timer(&mut self, timeout_ms: c_long);
}

pub(super) const MAX_RESPONSE_HEADER_BYTES: usize = 256 * 1024;
pub(super) const MAX_RESPONSE_HEADERS: usize = 512;

pub(super) const CURL_GLOBAL_DEFAULT: c_long = 3;
pub(super) const CURLE_OK: c_int = 0;
pub(super) const CURLM_OK: c_int = 0;
pub(super) const CURLE_OPERATION_TIMEDOUT: c_int = 28;
pub(super) const CURLE_AGAIN: c_int = 81;
pub(super) const CURL_WRITEFUNC_PAUSE: usize = 0x1000_0001;
pub(super) const CURLPAUSE_CONT: c_int = 0;
pub(super) const CURL_HTTP_VERSION_1_1: c_long = 2;
pub(super) const CURL_HTTP_VERSION_2TLS: c_long = 4;
pub(super) const CURLPIPE_MULTIPLEX: c_long = 2;

pub(super) const CURLOPT_WRITEDATA: c_int = 10_001;
pub(super) const CURLOPT_URL: c_int = 10_002;
pub(super) const CURLOPT_PROXY: c_int = 10_004;
pub(super) const CURLOPT_PROXYUSERPWD: c_int = 10_006;
pub(super) const CURLOPT_POSTFIELDS: c_int = 10_015;
pub(super) const CURLOPT_HTTPHEADER: c_int = 10_023;
pub(super) const CURLOPT_HEADERDATA: c_int = 10_029;
pub(super) const CURLOPT_CUSTOMREQUEST: c_int = 10_036;
pub(super) const CURLOPT_NOBODY: c_int = 44;
pub(super) const CURLOPT_FOLLOWLOCATION: c_int = 52;
pub(super) const CURLOPT_SSL_VERIFYPEER: c_int = 64;
pub(super) const CURLOPT_SSL_VERIFYHOST: c_int = 81;
pub(super) const CURLOPT_HTTP_VERSION: c_int = 84;
pub(super) const CURLOPT_NOSIGNAL: c_int = 99;
pub(super) const CURLOPT_TCP_NODELAY: c_int = 121;
pub(super) const CURLOPT_CONNECT_ONLY: c_int = 141;
pub(super) const CURLOPT_CONNECTTIMEOUT_MS: c_int = 156;
pub(super) const CURLOPT_RESOLVE: c_int = 10_203;
pub(super) const CURLOPT_TCP_KEEPALIVE: c_int = 213;
pub(super) const CURLOPT_TCP_KEEPIDLE: c_int = 214;
pub(super) const CURLOPT_TCP_KEEPINTVL: c_int = 215;
pub(super) const CURLOPT_SUPPRESS_CONNECT_HEADERS: c_int = 265;
pub(super) const CURLOPT_MAXAGE_CONN: c_int = 288;
pub(super) const CURLOPT_POSTFIELDSIZE_LARGE: c_int = 30_120;
pub(super) const CURLOPT_WRITEFUNCTION: c_int = 20_011;
pub(super) const CURLOPT_HEADERFUNCTION: c_int = 20_079;
pub(super) const CURLINFO_ACTIVESOCKET: c_int = 0x0050_002C;

pub(super) const CURLMOPT_PIPELINING: c_int = 3;
pub(super) const CURLMOPT_SOCKETFUNCTION: c_int = 20_001;
pub(super) const CURLMOPT_SOCKETDATA: c_int = 10_002;
pub(super) const CURLMOPT_TIMERFUNCTION: c_int = 20_004;
pub(super) const CURLMOPT_TIMERDATA: c_int = 10_005;

pub(super) const CURL_POLL_IN: c_int = 1;
pub(super) const CURL_POLL_OUT: c_int = 2;
pub(super) const CURL_POLL_INOUT: c_int = 3;
pub(super) const CURL_POLL_REMOVE: c_int = 4;
pub(super) const CURL_CSELECT_IN: c_int = 0x01;
pub(super) const CURL_CSELECT_OUT: c_int = 0x02;
pub(super) const CURL_SOCKET_TIMEOUT: CurlSocket = -1;
pub(super) const CURLMSG_DONE: c_int = 1;

/// Selects `CURL_HTTP_VERSION_2TLS` for HTTPS (automatic ALPN fallback to HTTP/1.1)
/// and keeps cleartext HTTP on HTTP/1.1.
pub(super) const fn preferred_curl_http_version(is_https: bool) -> c_long {
    if is_https {
        CURL_HTTP_VERSION_2TLS
    } else {
        CURL_HTTP_VERSION_1_1
    }
}

/// Maps `libc::pollfd::revents` into the libcurl `CURL_CSELECT_*` readiness bitmask.
pub(super) const fn decode_poll_revents(
    revents: libc::c_short,
    readable: bool,
    writable: bool,
) -> c_int {
    let in_mask = if (revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR)) != 0 && readable {
        CURL_CSELECT_IN
    } else {
        0
    };
    let out_mask = if (revents & (libc::POLLOUT | libc::POLLERR)) != 0 && writable {
        CURL_CSELECT_OUT
    } else {
        0
    };
    in_mask | out_mask
}

#[cfg(test)]
mod tests {
    use super::{
        CURL_CSELECT_IN, CURL_CSELECT_OUT, CURL_HTTP_VERSION_1_1, CURL_HTTP_VERSION_2TLS,
        CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX, decode_poll_revents, preferred_curl_http_version,
    };

    #[test]
    fn preferred_curl_http_version_uses_h2_for_https_only() {
        assert_eq!(preferred_curl_http_version(true), CURL_HTTP_VERSION_2TLS);
        assert_eq!(preferred_curl_http_version(false), CURL_HTTP_VERSION_1_1);
        assert_eq!(CURLMOPT_PIPELINING, 3);
        assert_eq!(CURLPIPE_MULTIPLEX, 2);
    }

    #[test]
    fn decode_poll_revents_respects_interest_error_flags() {
        assert_eq!(
            decode_poll_revents(libc::POLLIN, true, false),
            CURL_CSELECT_IN
        );
        assert_eq!(decode_poll_revents(libc::POLLIN, false, true), 0);
        assert_eq!(
            decode_poll_revents(libc::POLLHUP, true, true),
            CURL_CSELECT_IN
        );
        assert_eq!(
            decode_poll_revents(libc::POLLERR, true, true),
            CURL_CSELECT_IN | CURL_CSELECT_OUT
        );
        assert_eq!(
            decode_poll_revents(libc::POLLOUT, false, true),
            CURL_CSELECT_OUT
        );
        assert_eq!(decode_poll_revents(0, true, true), 0);
    }
}

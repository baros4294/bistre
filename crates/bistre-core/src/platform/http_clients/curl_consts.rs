//! Safe `libcurl.so.4` C ABI constants, socket wrapper, and callback sink traits.

use std::ffi::{c_int, c_long};
use std::os::fd::{AsRawFd, RawFd};

pub(super) type CurlSocket = c_int;

pub(super) struct BorrowedSocket(pub(super) RawFd);

impl AsRawFd for BorrowedSocket {
    fn as_raw_fd(&self) -> RawFd {
        self.0
    }
}

pub(super) trait CurlTransferSink {
    fn on_header(&mut self, line: &[u8]);
    fn on_write(&mut self, chunk: &[u8]) -> usize;
}

pub(super) trait CurlMultiSink {
    fn on_socket(&mut self, fd: RawFd, what: c_int);
    fn on_timer(&mut self, timeout_ms: c_long);
}

pub(super) const CURL_GLOBAL_DEFAULT: c_long = 3;
pub(super) const CURLE_OK: c_int = 0;
pub(super) const CURLE_OPERATION_TIMEDOUT: c_int = 28;
pub(super) const CURLE_AGAIN: c_int = 81;
pub(super) const CURL_WRITEFUNC_PAUSE: usize = 0x1000_0001;
pub(super) const CURLPAUSE_CONT: c_int = 0;
pub(super) const CURL_HTTP_VERSION_1_1: c_long = 2;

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

//! Safe `WinHTTP` async state machine, SSRF UTF-16 peer validation, and bounded read helpers.

use std::net::IpAddr;
use std::task::Waker;

use super::client::HttpError;

pub(super) const READ_BUF_CAP: usize = 16 * 1024;
pub(super) const MAX_RESPONSE_HEADER_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum AsyncEvent {
    SendComplete,
    HeadersAvailable,
    DataAvailable(u32),
    ReadComplete(usize),
    Error(u32),
}

pub(super) struct AsyncStateCore {
    pub(super) event: Option<AsyncEvent>,
    pub(super) waker: Option<Waker>,
    pub(super) ssrf_blocked: bool,
    pub(super) closed: bool,
}

impl AsyncStateCore {
    pub(super) const fn new() -> Self {
        Self {
            event: None,
            waker: None,
            ssrf_blocked: false,
            closed: false,
        }
    }

    pub(super) fn check_open(&self, handle_is_null: bool) -> Result<(), HttpError> {
        if self.ssrf_blocked {
            return Err(HttpError::msg("ssrf_non_public_peer_blocked"));
        }
        if handle_is_null || self.closed {
            return Err(HttpError::msg("winhttp_handle_closed"));
        }
        Ok(())
    }

    pub(super) fn prepare_op(&mut self, handle_is_null: bool) -> Result<(), HttpError> {
        self.check_open(handle_is_null)?;
        self.event = None;
        Ok(())
    }

    pub(super) fn take_ready(
        &mut self,
        context: &'static str,
        map_win32_err: impl FnOnce(&str, u32) -> HttpError,
    ) -> Option<Result<AsyncEvent, HttpError>> {
        if self.ssrf_blocked {
            return Some(Err(HttpError::msg("ssrf_non_public_peer_blocked")));
        }
        if let Some(ev) = self.event.take() {
            return Some(match ev {
                AsyncEvent::Error(code) => Err(map_win32_err(context, code)),
                other => Ok(other),
            });
        }
        self.closed
            .then(|| Err(HttpError::msg("winhttp_handle_closed")))
    }

    pub(super) fn mark_closed(&mut self) -> Option<Waker> {
        self.closed = true;
        self.waker.take()
    }

    pub(super) fn mark_ssrf_blocked(&mut self) -> Option<Waker> {
        self.ssrf_blocked = true;
        self.waker.take()
    }

    pub(super) fn push_event(&mut self, ev: AsyncEvent) -> Option<Waker> {
        self.event = Some(ev);
        self.waker.take()
    }
}

/// Returns `true` only when `wide` decodes to a valid public IP address literal.
pub(super) fn is_public_peer_utf16(wide: &[u16]) -> bool {
    if wide.is_empty() {
        return false;
    }
    let trimmed = wide.split(|&c| c == 0).next().unwrap_or(&[]);
    let ip_str = String::from_utf16_lossy(trimmed);
    ip_str
        .trim()
        .trim_matches(['[', ']'])
        .parse::<IpAddr>()
        .is_ok_and(crate::ssrf::is_public_ip)
}

/// Bounds a reported `WinHTTP` read byte count against the requested cap and backing buffer length.
pub(super) fn bound_read_len(requested: usize, reported: usize, buf_len: usize) -> usize {
    reported.min(requested.min(READ_BUF_CAP)).min(buf_len)
}

#[cfg(test)]
mod tests {
    use super::{
        AsyncEvent, AsyncStateCore, MAX_RESPONSE_HEADER_BYTES, READ_BUF_CAP, bound_read_len,
        is_public_peer_utf16,
    };
    use crate::http_clients::HttpError;

    fn to_u16(s: &str) -> Vec<u16> {
        s.encode_utf16().collect()
    }

    #[test]
    fn is_public_peer_utf16_validates_public_and_blocks_private_ips() {
        assert!(is_public_peer_utf16(&to_u16("93.184.216.34\0")));
        assert!(is_public_peer_utf16(&to_u16("[2606:2800:220:1::1]\0")));
        assert!(!is_public_peer_utf16(&to_u16("127.0.0.1\0")));
        assert!(!is_public_peer_utf16(&to_u16("10.0.0.1\0")));
        assert!(!is_public_peer_utf16(&to_u16("[::1]\0")));
        assert!(!is_public_peer_utf16(&to_u16("not-an-ip")));
        assert!(!is_public_peer_utf16(&[]));
    }

    #[test]
    fn state_core_enforces_ssrf_and_closed_precedence() {
        let mut core = AsyncStateCore::new();
        assert!(core.prepare_op(false).is_ok());
        assert!(core.prepare_op(true).is_err());

        assert!(core.push_event(AsyncEvent::SendComplete).is_none());
        let send_ev = core.take_ready("send", |c, n| HttpError::msg(format!("{c}:{n}")));
        assert!(matches!(send_ev, Some(Ok(AsyncEvent::SendComplete))));

        assert!(core.push_event(AsyncEvent::DataAvailable(128)).is_none());
        let avail_ev = core.take_ready("avail", |c, n| HttpError::msg(format!("{c}:{n}")));
        assert!(matches!(avail_ev, Some(Ok(AsyncEvent::DataAvailable(128)))));

        assert!(core.push_event(AsyncEvent::ReadComplete(64)).is_none());
        let read_ev = core.take_ready("read", |c, n| HttpError::msg(format!("{c}:{n}")));
        assert!(matches!(read_ev, Some(Ok(AsyncEvent::ReadComplete(64)))));

        assert!(core.push_event(AsyncEvent::Error(12_002)).is_none());
        assert!(
            core.take_ready("send", |c, n| HttpError::msg(format!("{c}:{n}")))
                .is_some_and(|r| r.is_err())
        );

        assert!(core.mark_ssrf_blocked().is_none());
        assert!(core.push_event(AsyncEvent::HeadersAvailable).is_none());
        let ssrf_err = core.take_ready("recv", |c, n| HttpError::msg(format!("{c}:{n}")));
        assert!(ssrf_err.is_some_and(|r| r.is_err()));
        assert!(core.check_open(false).is_err());

        let mut closed = AsyncStateCore::new();
        assert!(closed.mark_closed().is_none());
        assert!(closed.check_open(false).is_err());
        assert!(
            closed
                .take_ready("read", |c, n| HttpError::msg(format!("{c}:{n}")))
                .is_some_and(|r| r.is_err())
        );
    }

    #[test]
    fn bound_read_len_clamps_to_requested_cap_and_buffer() {
        assert_eq!(bound_read_len(1024, 512, READ_BUF_CAP), 512);
        assert_eq!(bound_read_len(1024, 4096, READ_BUF_CAP), 1024);
        assert_eq!(
            bound_read_len(READ_BUF_CAP * 4, READ_BUF_CAP * 2, READ_BUF_CAP),
            READ_BUF_CAP
        );
        assert_eq!(bound_read_len(1024, 512, 128), 128);
        assert_eq!(MAX_RESPONSE_HEADER_BYTES, 256 * 1024);
    }
}

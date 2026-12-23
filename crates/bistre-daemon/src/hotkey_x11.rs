//! Pure-Rust, zero-`unsafe` X11 global hotkey grabber (`XGrabKey`) for `bistre-daemon`.
//!
//! Used as the Linux X11 fallback when XDG Desktop Portal `GlobalShortcuts` is unavailable.
//! Speaks the core X11 wire protocol directly over the local Unix domain socket so Bistre
//! links zero X11 C libraries (`libX11`/`libxcb`).

#![cfg(any(target_os = "linux", test))]

/// Parses a local X11 `DISPLAY` string (`:0`, `:1.0`, `unix:0`) into its display number.
pub(crate) fn parse_x11_display_number(display: &str) -> Option<u32> {
    let trimmed = display.trim();
    let num_part = trimmed
        .strip_prefix(':')
        .or_else(|| trimmed.strip_prefix("unix:"))?
        .split('.')
        .next()
        .filter(|s| !s.is_empty() && s.len() <= 5)?;
    match num_part.parse::<u32>() {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

pub(crate) fn parse_xauthority_bytes(
    bytes: &[u8],
    display_num: &str,
) -> Option<(Vec<u8>, Vec<u8>)> {
    let mut pos = 0_usize;
    let mut fallback: Option<(Vec<u8>, Vec<u8>)> = None;
    while pos + 2 <= bytes.len() {
        let _family = u16::from_be_bytes([*bytes.get(pos)?, *bytes.get(pos + 1)?]);
        pos += 2;
        let (_addr, next) = read_xauth_counted(bytes, pos)?;
        let (number, next) = read_xauth_counted(bytes, next)?;
        let (name, next) = read_xauth_counted(bytes, next)?;
        let (data, next) = read_xauth_counted(bytes, next)?;
        pos = next;
        if name == b"MIT-MAGIC-COOKIE-1" {
            let pair = (name.to_vec(), data.to_vec());
            if number == display_num.as_bytes() {
                return Some(pair);
            }
            if fallback.is_none() {
                fallback = Some(pair);
            }
        }
    }
    fallback
}

fn read_xauth_counted(bytes: &[u8], pos: usize) -> Option<(&[u8], usize)> {
    let len = usize::from(u16::from_be_bytes([*bytes.get(pos)?, *bytes.get(pos + 1)?]));
    let start = pos.checked_add(2)?;
    let end = start.checked_add(len)?;
    let slice = bytes.get(start..end)?;
    Some((slice, end))
}

#[cfg(target_os = "linux")]
mod linux {
    use std::os::linux::net::SocketAddrExt;
    use std::os::unix::net::{SocketAddr, UnixStream as StdUnixStream};
    use std::path::PathBuf;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::UnixStream;
    use tokio::sync::watch;

    use super::{parse_x11_display_number, parse_xauthority_bytes};
    pub(crate) use crate::hotkey_spec::HotkeySpec;

    const X11_LOCK_MASK: u16 = 1 << 1;
    const X11_MOD2_MASK: u16 = 1 << 4;
    const X11_BAD_ACCESS: u8 = 10;
    const X11_GENERIC_EVENT: u8 = 35;
    const X11_IO_TIMEOUT: Duration = Duration::from_secs(2);
    const MAX_X11_EXTRA_BYTES: usize = 256 * 1024;
    const MAX_GRAB_VERIFY_PACKETS: usize = 64;

    /// Active X11 grab ready to drive its event loop until stopped or disconnected.
    pub(crate) struct X11ActiveGrab {
        pub(crate) stream: UnixStream,
        pub(crate) keycode: u8,
        pub(crate) mods: u16,
    }

    impl X11ActiveGrab {
        /// Runs until `stop` becomes `true` (returns `false`) or X11 disconnects (returns `true`).
        pub(crate) async fn run<F>(mut self, mut stop: watch::Receiver<bool>, on_trigger: F) -> bool
        where
            F: Fn() + Send + Sync + 'static,
        {
            let ignore_mask = !(X11_LOCK_MASK | X11_MOD2_MASK);
            let mut pkt = [0_u8; 32];
            while !*stop.borrow() {
                let Some(res) = crate::race_stop(&mut stop, self.stream.read_exact(&mut pkt)).await
                else {
                    return false;
                };
                if res.is_err() {
                    return true;
                }
                let raw_type = pkt[0];
                let ev_type = raw_type & 0x7F;
                if (raw_type == 1 || ev_type == X11_GENERIC_EVENT)
                    && !drain_x11_extra_bytes(&mut self.stream, &pkt, X11_IO_TIMEOUT, &mut stop)
                        .await
                {
                    return !*stop.borrow();
                }
                let state = u16::from_le_bytes([pkt[28], pkt[29]]);
                if ev_type == 2 && pkt[1] == self.keycode && (state & ignore_mask) == self.mods {
                    on_trigger();
                }
            }
            false
        }
    }

    /// Result of attempting to bind a global hotkey on X11.
    pub(crate) enum X11BindOutcome {
        Bound(X11ActiveGrab),
        Conflict,
        Unavailable,
    }

    struct X11Setup {
        root_window: u32,
        min_keycode: u8,
        max_keycode: u8,
    }

    pub(super) enum GrabResult {
        Ok,
        Conflict,
        IoError,
    }

    async fn io_bounded<T, E>(
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
        fut: impl Future<Output = Result<T, E>>,
    ) -> bool {
        matches!(
            crate::race_stop(stop, tokio::time::timeout(timeout, fut)).await,
            Some(Ok(Ok(_)))
        )
    }

    async fn drain_x11_extra_bytes(
        stream: &mut UnixStream,
        pkt: &[u8; 32],
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
    ) -> bool {
        let words = u32::from_le_bytes([pkt[4], pkt[5], pkt[6], pkt[7]]);
        let Some(mut remaining) = usize::try_from(words)
            .map_or(None, |w| w.checked_mul(4))
            .filter(|&bytes| bytes <= MAX_X11_EXTRA_BYTES)
        else {
            return false;
        };
        let mut scratch = [0_u8; 4096];
        while remaining > 0 {
            let take = remaining.min(scratch.len());
            let Some(chunk) = scratch.get_mut(..take) else {
                return false;
            };
            if !io_bounded(timeout, stop, stream.read_exact(chunk)).await {
                return false;
            }
            remaining -= take;
        }
        true
    }

    /// Attempts to grab `spec` globally on the local X11 display, cancelling immediately on `stop`.
    pub(crate) async fn bind_x11_hotkey(
        spec: HotkeySpec,
        stop: &mut watch::Receiver<bool>,
    ) -> X11BindOutcome {
        let Some(display_num) = (!*stop.borrow())
            .then(|| std::env::var("DISPLAY"))
            .and_then(|res| match res {
                Ok(d) => parse_x11_display_number(&d),
                Err(_) => None,
            })
        else {
            return X11BindOutcome::Unavailable;
        };
        let path = format!("/tmp/.X11-unix/X{display_num}");
        let stream = match crate::race_stop(
            stop,
            tokio::time::timeout(X11_IO_TIMEOUT, UnixStream::connect(&path)),
        )
        .await
        {
            None => return X11BindOutcome::Unavailable,
            Some(Ok(Ok(stream))) => stream,
            Some(_) => match connect_abstract_unix_socket(path, X11_IO_TIMEOUT, stop).await {
                Some(stream) => stream,
                None => return X11BindOutcome::Unavailable,
            },
        };
        bind_x11_on_stream(stream, display_num, &spec, X11_IO_TIMEOUT, stop).await
    }

    pub(super) async fn bind_x11_on_stream(
        mut stream: UnixStream,
        display_num: u32,
        spec: &HotkeySpec,
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
    ) -> X11BindOutcome {
        let Some(setup) = x11_handshake(&mut stream, display_num, timeout, stop).await else {
            return X11BindOutcome::Unavailable;
        };
        let (keycode, mods) = (
            x11_find_keycode(&mut stream, &setup, spec.x11_keysym(), timeout, stop).await,
            spec.x11_modifiers(),
        );
        let Some(keycode) = keycode else {
            return X11BindOutcome::Unavailable;
        };
        match x11_grab_key_variants(&mut stream, setup.root_window, keycode, mods, timeout, stop)
            .await
        {
            GrabResult::Ok => X11BindOutcome::Bound(X11ActiveGrab {
                stream,
                keycode,
                mods,
            }),
            GrabResult::Conflict => X11BindOutcome::Conflict,
            GrabResult::IoError => X11BindOutcome::Unavailable,
        }
    }

    pub(super) async fn connect_abstract_unix_socket(
        abstract_name: String,
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
    ) -> Option<UnixStream> {
        let Ok(Ok(Ok(std_stream))) = crate::race_stop(
            stop,
            tokio::time::timeout(
                timeout,
                tokio::task::spawn_blocking(move || -> std::io::Result<StdUnixStream> {
                    let addr = SocketAddr::from_abstract_name(abstract_name.as_bytes())?;
                    let stream = StdUnixStream::connect_addr(&addr)?;
                    stream.set_nonblocking(true)?;
                    Ok(stream)
                }),
            ),
        )
        .await?
        else {
            return None;
        };
        match UnixStream::from_std(std_stream) {
            Ok(stream) => Some(stream),
            Err(_) => None,
        }
    }

    fn read_xauthority_cookie(display_num: u32) -> Option<(Vec<u8>, Vec<u8>)> {
        let path = std::env::var_os("XAUTHORITY")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".Xauthority")))?;
        let Ok(bytes) = std::fs::read(path) else {
            return None;
        };
        parse_xauthority_bytes(&bytes, &display_num.to_string())
    }

    async fn x11_handshake(
        stream: &mut UnixStream,
        display_num: u32,
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
    ) -> Option<X11Setup> {
        let (auth_name, auth_data) = read_xauthority_cookie(display_num).unwrap_or_default();
        let pad = |len: usize| (4 - (len % 4)) % 4;
        let nlen = u16::try_from(auth_name.len()).unwrap_or(0).to_le_bytes();
        let dlen = u16::try_from(auth_data.len()).unwrap_or(0).to_le_bytes();
        let mut req = Vec::with_capacity(12 + auth_name.len() + auth_data.len() + 8);
        req.extend_from_slice(&[
            b'l', 0, 11, 0, 0, 0, nlen[0], nlen[1], dlen[0], dlen[1], 0, 0,
        ]);
        req.extend_from_slice(&auth_name);
        req.resize(req.len() + pad(auth_name.len()), 0);
        req.extend_from_slice(&auth_data);
        req.resize(req.len() + pad(auth_data.len()), 0);
        let mut header = [0_u8; 8];
        if !io_bounded(timeout, stop, stream.write_all(&req)).await
            || !io_bounded(timeout, stop, stream.read_exact(&mut header)).await
            || header[0] != 1
        {
            return None;
        }
        let extra_bytes = usize::from(u16::from_le_bytes([header[6], header[7]])).checked_mul(4)?;
        if extra_bytes > MAX_X11_EXTRA_BYTES {
            return None;
        }
        let mut body = vec![0_u8; extra_bytes];
        io_bounded(timeout, stop, stream.read_exact(&mut body))
            .await
            .then(|| parse_x11_setup_body(&body))?
    }

    fn parse_x11_setup_body(body: &[u8]) -> Option<X11Setup> {
        let vendor_len = usize::from(u16::from_le_bytes([*body.get(16)?, *body.get(17)?]));
        let num_formats = usize::from(*body.get(21)?);
        let (min_keycode, max_keycode) = (*body.get(26)?, *body.get(27)?);
        let off = 32_usize
            .checked_add((vendor_len + 3) & !3)?
            .checked_add(num_formats.checked_mul(8)?)?;
        let r = body.get(off..off.checked_add(4)?)?;
        let root_window = u32::from_le_bytes([*r.first()?, *r.get(1)?, *r.get(2)?, *r.get(3)?]);
        Some(X11Setup {
            root_window,
            min_keycode,
            max_keycode,
        })
    }

    async fn x11_find_keycode(
        stream: &mut UnixStream,
        setup: &X11Setup,
        target_keysym: u32,
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
    ) -> Option<u8> {
        let count = setup
            .max_keycode
            .saturating_sub(setup.min_keycode)
            .saturating_add(1);
        let req = [101_u8, 0, 2, 0, setup.min_keycode, count, 0, 0];
        let mut hdr = [0_u8; 32];
        if !io_bounded(timeout, stop, stream.write_all(&req)).await
            || !io_bounded(timeout, stop, stream.read_exact(&mut hdr)).await
            || hdr[0] != 1
        {
            return None;
        }
        let keysyms_per_kc = usize::from(hdr[1]);
        let reply_bytes = usize::try_from(u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]))
            .map_or(None, |w| w.checked_mul(4))
            .filter(|&b| keysyms_per_kc > 0 && b <= MAX_X11_EXTRA_BYTES)?;
        let mut data = vec![0_u8; reply_bytes];
        if !io_bounded(timeout, stop, stream.read_exact(&mut data)).await {
            return None;
        }
        for kc_idx in 0..usize::from(count) {
            for sym_idx in 0..keysyms_per_kc.min(2) {
                let off = (kc_idx * keysyms_per_kc + sym_idx).checked_mul(4)?;
                let b = data.get(off..off.checked_add(4)?)?;
                if u32::from_le_bytes([*b.first()?, *b.get(1)?, *b.get(2)?, *b.get(3)?])
                    == target_keysym
                {
                    return setup
                        .min_keycode
                        .checked_add(u8::try_from(kc_idx).unwrap_or(0));
                }
            }
        }
        None
    }

    pub(super) async fn x11_grab_key_variants(
        stream: &mut UnixStream,
        root_window: u32,
        keycode: u8,
        mods: u16,
        timeout: Duration,
        stop: &mut watch::Receiver<bool>,
    ) -> GrabResult {
        let root = root_window.to_le_bytes();
        for mask in [
            mods,
            mods | X11_LOCK_MASK,
            mods | X11_MOD2_MASK,
            mods | X11_LOCK_MASK | X11_MOD2_MASK,
        ] {
            let m = mask.to_le_bytes();
            // GrabKey (opcode 33), length 4 words, pointer_mode=Async(1), keyboard_mode=Async(1).
            let req = [
                33, 0, 4, 0, root[0], root[1], root[2], root[3], m[0], m[1], keycode, 1, 1, 0, 0, 0,
            ];
            if !io_bounded(timeout, stop, stream.write_all(&req)).await {
                return GrabResult::IoError;
            }
        }
        // GetInputFocus (opcode 43) acts as a round-trip barrier so any GrabKey BadAccess arrives first.
        if !io_bounded(timeout, stop, stream.write_all(&[43, 0, 1, 0])).await {
            return GrabResult::IoError;
        }
        let mut conflict = false;
        for _ in 0..MAX_GRAB_VERIFY_PACKETS {
            let mut pkt = [0_u8; 32];
            if !io_bounded(timeout, stop, stream.read_exact(&mut pkt)).await {
                return GrabResult::IoError;
            }
            if (pkt[0] == 1 || (pkt[0] & 0x7F) == X11_GENERIC_EVENT)
                && !drain_x11_extra_bytes(stream, &pkt, timeout, stop).await
            {
                return GrabResult::IoError;
            }
            if pkt[0] == 0 {
                conflict |= pkt[1] == X11_BAD_ACCESS;
            } else if pkt[0] == 1 {
                return if conflict {
                    GrabResult::Conflict
                } else {
                    GrabResult::Ok
                };
            }
        }
        GrabResult::IoError
    }
}

#[cfg(target_os = "linux")]
pub(crate) use linux::{HotkeySpec, X11ActiveGrab, X11BindOutcome, bind_x11_hotkey};

#[cfg(test)]
#[path = "hotkey_x11_tests.rs"]
mod tests;

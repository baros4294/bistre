//! Pure-Rust, zero-`unsafe` X11 global hotkey grabber (`XGrabKey`) for `bistre-daemon`.
//!
//! Used as the Linux X11 fallback when XDG Desktop Portal `GlobalShortcuts` is unavailable.
//! Speaks the core X11 wire protocol directly over the local Unix domain socket so Bistre
//! links zero X11 C libraries (`libX11`/`libxcb`).

#![cfg(any(target_os = "linux", test))]

#[cfg(target_os = "linux")]
use std::path::PathBuf;
#[cfg(target_os = "linux")]
use std::sync::Arc;
#[cfg(target_os = "linux")]
use tokio::io::{AsyncReadExt, AsyncWriteExt};
#[cfg(target_os = "linux")]
use tokio::net::UnixStream;
#[cfg(target_os = "linux")]
use tokio::sync::Notify;

#[cfg(target_os = "linux")]
pub(crate) use crate::hotkey_spec::HotkeySpec;

/// Parses a local X11 `DISPLAY` string (`:0`, `:1.0`, `unix:0`) into its display number.
pub(crate) fn parse_x11_display_number(display: &str) -> Option<u32> {
    let trimmed = display.trim();
    let after_colon = trimmed
        .strip_prefix(':')
        .or_else(|| trimmed.strip_prefix("unix:"))?;
    let num_part = after_colon.split('.').next()?;
    if num_part.is_empty() || num_part.len() > 5 {
        return None;
    }
    match num_part.parse::<u32>() {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

/// Result of attempting to bind a global hotkey on X11.
#[cfg(target_os = "linux")]
pub(crate) enum X11BindOutcome {
    Bound(tokio::task::JoinHandle<()>),
    Conflict,
    Unavailable,
}

#[cfg(target_os = "linux")]
const X11_LOCK_MASK: u16 = 1 << 1;
#[cfg(target_os = "linux")]
const X11_MOD2_MASK: u16 = 1 << 4;
#[cfg(target_os = "linux")]
const X11_BAD_ACCESS: u8 = 10;

/// Attempts to grab `spec` globally on the local X11 display and invokes `on_trigger` on press.
#[cfg(target_os = "linux")]
pub(crate) async fn bind_x11_hotkey<F>(
    spec: HotkeySpec,
    stop: Arc<Notify>,
    on_trigger: F,
) -> X11BindOutcome
where
    F: Fn() + Send + Sync + 'static,
{
    let Some(display) = std::env::var_os("DISPLAY").and_then(|v| match v.into_string() {
        Ok(s) => Some(s),
        Err(_) => None,
    }) else {
        return X11BindOutcome::Unavailable;
    };
    let Some(display_num) = parse_x11_display_number(&display) else {
        return X11BindOutcome::Unavailable;
    };
    let Some(mut stream) = connect_x11_socket(display_num).await else {
        return X11BindOutcome::Unavailable;
    };
    let Some(setup) = x11_handshake(&mut stream, display_num).await else {
        return X11BindOutcome::Unavailable;
    };
    let Some(keycode) = x11_find_keycode(&mut stream, &setup, spec.x11_keysym()).await else {
        return X11BindOutcome::Unavailable;
    };
    let mods = spec.x11_modifiers();
    match x11_grab_key_variants(&mut stream, setup.root_window, keycode, mods).await {
        GrabResult::Ok => {}
        GrabResult::Conflict => return X11BindOutcome::Conflict,
        GrabResult::IoError => return X11BindOutcome::Unavailable,
    }
    let handle = tokio::spawn(async move {
        run_x11_event_loop(stream, keycode, mods, stop, on_trigger).await;
    });
    X11BindOutcome::Bound(handle)
}

#[cfg(target_os = "linux")]
struct X11Setup {
    root_window: u32,
    min_keycode: u8,
    max_keycode: u8,
}

#[cfg(target_os = "linux")]
enum GrabResult {
    Ok,
    Conflict,
    IoError,
}

#[cfg(target_os = "linux")]
async fn connect_x11_socket(display_num: u32) -> Option<UnixStream> {
    let path = format!("/tmp/.X11-unix/X{display_num}");
    match UnixStream::connect(&path).await {
        Ok(s) => Some(s),
        Err(_) => None,
    }
}

#[cfg(target_os = "linux")]
fn read_xauthority_cookie(display_num: u32) -> Option<(Vec<u8>, Vec<u8>)> {
    let path = std::env::var_os("XAUTHORITY")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".Xauthority")))?;
    let Ok(bytes) = std::fs::read(path) else {
        return None;
    };
    let target_disp = display_num.to_string();
    parse_xauthority_bytes(&bytes, &target_disp)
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
async fn x11_handshake(stream: &mut UnixStream, display_num: u32) -> Option<X11Setup> {
    let (auth_name, auth_data) = read_xauthority_cookie(display_num).unwrap_or_default();
    let pad = |len: usize| (4 - (len % 4)) % 4;
    let name_len = u16::try_from(auth_name.len()).unwrap_or(0);
    let data_len = u16::try_from(auth_data.len()).unwrap_or(0);
    let mut req = Vec::with_capacity(12 + auth_name.len() + auth_data.len() + 8);
    req.extend_from_slice(&[b'l', 0]);
    req.extend_from_slice(&11_u16.to_le_bytes());
    req.extend_from_slice(&0_u16.to_le_bytes());
    req.extend_from_slice(&name_len.to_le_bytes());
    req.extend_from_slice(&data_len.to_le_bytes());
    req.extend_from_slice(&0_u16.to_le_bytes());
    req.extend_from_slice(&auth_name);
    req.resize(req.len() + pad(auth_name.len()), 0);
    req.extend_from_slice(&auth_data);
    req.resize(req.len() + pad(auth_data.len()), 0);
    if stream.write_all(&req).await.is_err() {
        return None;
    }
    let mut header = [0_u8; 8];
    if stream.read_exact(&mut header).await.is_err() || *header.first()? != 1 {
        return None;
    }
    let extra_words = usize::from(u16::from_le_bytes([*header.get(6)?, *header.get(7)?]));
    let extra_bytes = extra_words.checked_mul(4)?;
    if extra_bytes > 256 * 1024 {
        return None;
    }
    let mut body = vec![0_u8; extra_bytes];
    if stream.read_exact(&mut body).await.is_err() {
        return None;
    }
    parse_x11_setup_body(&body)
}

#[cfg(target_os = "linux")]
fn parse_x11_setup_body(body: &[u8]) -> Option<X11Setup> {
    let vendor_len = usize::from(u16::from_le_bytes([*body.get(16)?, *body.get(17)?]));
    let num_formats = usize::from(*body.get(21)?);
    let min_keycode = *body.get(26)?;
    let max_keycode = *body.get(27)?;
    let vendor_padded = (vendor_len + 3) & !3;
    let screen_offset = 32_usize
        .checked_add(vendor_padded)?
        .checked_add(num_formats.checked_mul(8)?)?;
    let root_bytes = body.get(screen_offset..screen_offset.checked_add(4)?)?;
    let root_window = u32::from_le_bytes([
        *root_bytes.first()?,
        *root_bytes.get(1)?,
        *root_bytes.get(2)?,
        *root_bytes.get(3)?,
    ]);
    Some(X11Setup {
        root_window,
        min_keycode,
        max_keycode,
    })
}

#[cfg(target_os = "linux")]
async fn x11_find_keycode(
    stream: &mut UnixStream,
    setup: &X11Setup,
    target_keysym: u32,
) -> Option<u8> {
    let count = setup
        .max_keycode
        .saturating_sub(setup.min_keycode)
        .saturating_add(1);
    let req = [
        101_u8, // GetKeyboardMapping
        0,
        2,
        0, // length = 2 (8 bytes)
        setup.min_keycode,
        count,
        0,
        0,
    ];
    if stream.write_all(&req).await.is_err() {
        return None;
    }
    let mut hdr = [0_u8; 32];
    if stream.read_exact(&mut hdr).await.is_err() || *hdr.first()? != 1 {
        return None;
    }
    let keysyms_per_kc = usize::from(*hdr.get(1)?);
    let reply_words = u32::from_le_bytes([*hdr.get(4)?, *hdr.get(5)?, *hdr.get(6)?, *hdr.get(7)?]);
    let reply_bytes = usize::try_from(reply_words).unwrap_or(0).checked_mul(4)?;
    if keysyms_per_kc == 0 || reply_bytes > 256 * 1024 {
        return None;
    }
    let mut data = vec![0_u8; reply_bytes];
    if stream.read_exact(&mut data).await.is_err() {
        return None;
    }
    for kc_idx in 0..usize::from(count) {
        for sym_idx in 0..keysyms_per_kc.min(2) {
            let off = (kc_idx * keysyms_per_kc + sym_idx).checked_mul(4)?;
            let b = data.get(off..off.checked_add(4)?)?;
            let ks = u32::from_le_bytes([*b.first()?, *b.get(1)?, *b.get(2)?, *b.get(3)?]);
            if ks == target_keysym {
                let offset_u8 = u8::try_from(kc_idx).unwrap_or(0);
                return setup.min_keycode.checked_add(offset_u8);
            }
        }
    }
    None
}

#[cfg(target_os = "linux")]
async fn x11_grab_key_variants(
    stream: &mut UnixStream,
    root_window: u32,
    keycode: u8,
    mods: u16,
) -> GrabResult {
    let variants = [
        mods,
        mods | X11_LOCK_MASK,
        mods | X11_MOD2_MASK,
        mods | X11_LOCK_MASK | X11_MOD2_MASK,
    ];
    for mask in variants {
        let mut req = [0_u8; 16];
        req[0] = 33; // GrabKey
        req[1] = 0; // owner_events = false
        req[2..4].copy_from_slice(&4_u16.to_le_bytes());
        req[4..8].copy_from_slice(&root_window.to_le_bytes());
        req[8..10].copy_from_slice(&mask.to_le_bytes());
        req[10] = keycode;
        req[11] = 1; // pointer_mode = Async
        req[12] = 1; // keyboard_mode = Async
        if stream.write_all(&req).await.is_err() {
            return GrabResult::IoError;
        }
    }
    // Send GetInputFocus (opcode 43) as a round-trip barrier so any GrabKey BadAccess arrives first.
    if stream.write_all(&[43, 0, 1, 0]).await.is_err() {
        return GrabResult::IoError;
    }
    let mut conflict = false;
    loop {
        let mut pkt = [0_u8; 32];
        if stream.read_exact(&mut pkt).await.is_err() {
            return GrabResult::IoError;
        }
        match pkt.first().copied().unwrap_or(0) {
            0 => {
                if pkt.get(1).copied() == Some(X11_BAD_ACCESS) {
                    conflict = true;
                }
            }
            1 => {
                return if conflict {
                    GrabResult::Conflict
                } else {
                    GrabResult::Ok
                };
            }
            _ => {}
        }
    }
}

#[cfg(target_os = "linux")]
async fn run_x11_event_loop<F>(
    mut stream: UnixStream,
    keycode: u8,
    mods: u16,
    stop: Arc<Notify>,
    on_trigger: F,
) where
    F: Fn() + Send + Sync + 'static,
{
    let ignore_mask = !(X11_LOCK_MASK | X11_MOD2_MASK);
    let mut pkt = [0_u8; 32];
    loop {
        tokio::select! {
            () = stop.notified() => break,
            res = stream.read_exact(&mut pkt) => {
                if res.is_err() {
                    break;
                }
                let ev_type = pkt.first().copied().unwrap_or(0) & 0x7F;
                let detail = pkt.get(1).copied().unwrap_or(0);
                let state = u16::from_le_bytes([
                    pkt.get(28).copied().unwrap_or(0),
                    pkt.get(29).copied().unwrap_or(0),
                ]);
                if ev_type == 2 && detail == keycode && (state & ignore_mask) == mods {
                    on_trigger();
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_x11_display_and_xauthority_cookie() {
        assert_eq!(parse_x11_display_number(":0"), Some(0));
        assert_eq!(parse_x11_display_number(":1.0"), Some(1));
        assert_eq!(parse_x11_display_number("unix:2"), Some(2));
        assert_eq!(parse_x11_display_number("remote:0"), None);

        let mut raw = Vec::new();
        raw.extend_from_slice(&256_u16.to_be_bytes()); // FamilyLocal
        raw.extend_from_slice(&4_u16.to_be_bytes());
        raw.extend_from_slice(b"host");
        raw.extend_from_slice(&1_u16.to_be_bytes());
        raw.extend_from_slice(b"0");
        raw.extend_from_slice(&18_u16.to_be_bytes());
        raw.extend_from_slice(b"MIT-MAGIC-COOKIE-1");
        raw.extend_from_slice(&4_u16.to_be_bytes());
        raw.extend_from_slice(&[1, 2, 3, 4]);
        let cookie = parse_xauthority_bytes(&raw, "0");
        assert_eq!(
            cookie,
            Some((b"MIT-MAGIC-COOKIE-1".to_vec(), vec![1, 2, 3, 4]))
        );
    }
}

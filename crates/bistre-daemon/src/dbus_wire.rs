//! Minimal D-Bus v1 binary wire encoder, decoder, and Unix address parser.
//!
//! Covers the exact subset required by `bistre-daemon` on Linux (`StatusNotifierItem`,
//! `com.canonical.dbusmenu`, and `org.freedesktop.login1.Manager`) with zero external D-Bus crates.

#![cfg(any(target_os = "linux", test))]

#[cfg(target_os = "linux")]
use std::os::fd::OwnedFd;
use std::path::PathBuf;

pub(crate) const MSG_METHOD_CALL: u8 = 1;
pub(crate) const MSG_METHOD_RETURN: u8 = 2;
pub(crate) const MSG_ERROR: u8 = 3;
pub(crate) const MSG_SIGNAL: u8 = 4;

pub(crate) const FLAG_NO_REPLY_EXPECTED: u8 = 1;

const HDR_PATH: u8 = 1;
const HDR_INTERFACE: u8 = 2;
const HDR_MEMBER: u8 = 3;
const HDR_ERROR_NAME: u8 = 4;
const HDR_REPLY_SERIAL: u8 = 5;
const HDR_DESTINATION: u8 = 6;
const HDR_SENDER: u8 = 7;
const HDR_SIGNATURE: u8 = 8;
const HDR_UNIX_FDS: u8 = 9;

pub(crate) const MAX_DBUS_HEADER_BYTES: usize = 64 * 1024;
pub(crate) const MAX_DBUS_BODY_BYTES: usize = 2 * 1024 * 1024;
pub(crate) const MAX_DBUS_FDS: usize = 16;

/// Parsed Unix-socket D-Bus transport endpoint.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum DbusUnixAddr {
    Path(PathBuf),
    Abstract(Vec<u8>),
}

/// Decoded D-Bus v1 message with header metadata, raw body bytes, and any received fds.
#[derive(Debug)]
pub(crate) struct DbusMsg {
    pub(crate) little_endian: bool,
    pub(crate) msg_type: u8,
    pub(crate) flags: u8,
    pub(crate) serial: u32,
    pub(crate) path: String,
    pub(crate) interface: String,
    pub(crate) member: String,
    pub(crate) error_name: String,
    pub(crate) reply_serial: u32,
    pub(crate) sender: String,
    pub(crate) signature: String,
    pub(crate) unix_fds: u32,
    pub(crate) body: Vec<u8>,
    #[cfg(target_os = "linux")]
    pub(crate) fds: Vec<OwnedFd>,
}

impl DbusMsg {
    pub(crate) fn reader(&self) -> MsgReader<'_> {
        MsgReader {
            buf: &self.body,
            pos: 0,
            le: self.little_endian,
        }
    }
}

/// Little-endian D-Bus v1 payload writer with strict D-Bus alignment padding.
#[derive(Debug, Default)]
pub(crate) struct MsgWriter {
    buf: Vec<u8>,
}

impl MsgWriter {
    pub(crate) fn new() -> Self {
        Self { buf: Vec::new() }
    }

    pub(crate) fn into_bytes(self) -> Vec<u8> {
        self.buf
    }

    pub(crate) fn align(&mut self, boundary: usize) {
        let rem = self.buf.len() % boundary;
        if rem != 0 {
            self.buf.resize(self.buf.len() + (boundary - rem), 0);
        }
    }

    pub(crate) fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    pub(crate) fn write_bool(&mut self, v: bool) {
        self.write_u32(u32::from(v));
    }

    pub(crate) fn write_i32(&mut self, v: i32) {
        self.align(4);
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub(crate) fn write_u32(&mut self, v: u32) {
        self.align(4);
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub(crate) fn write_str(&mut self, s: &str) {
        let len = u32::try_from(s.len()).unwrap_or(u32::MAX);
        self.write_u32(len);
        self.buf.extend_from_slice(s.as_bytes());
        self.buf.push(0);
    }

    pub(crate) fn write_object_path(&mut self, path: &str) {
        self.write_str(path);
    }

    pub(crate) fn write_signature(&mut self, sig: &str) {
        let len = u8::try_from(sig.len()).unwrap_or(u8::MAX);
        self.buf.push(len);
        self.buf.extend_from_slice(sig.as_bytes());
        self.buf.push(0);
    }

    pub(crate) fn write_variant_str(&mut self, v: &str) {
        self.write_signature("s");
        self.write_str(v);
    }

    pub(crate) fn write_variant_bool(&mut self, v: bool) {
        self.write_signature("b");
        self.write_bool(v);
    }

    pub(crate) fn write_variant_i32(&mut self, v: i32) {
        self.write_signature("i");
        self.write_i32(v);
    }

    pub(crate) fn write_variant_u32(&mut self, v: u32) {
        self.write_signature("u");
        self.write_u32(v);
    }

    pub(crate) fn write_variant_object_path(&mut self, v: &str) {
        self.write_signature("o");
        self.write_object_path(v);
    }

    pub(crate) fn write_byte_array(&mut self, bytes: &[u8]) {
        let len = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
        self.write_u32(len);
        self.buf.extend_from_slice(bytes);
    }

    pub(crate) fn write_array<F>(&mut self, elem_align: usize, f: F)
    where
        F: FnOnce(&mut Self),
    {
        self.align(4);
        let len_pos = self.buf.len();
        self.buf.extend_from_slice(&0_u32.to_le_bytes());
        self.align(elem_align);
        let start = self.buf.len();
        f(self);
        let byte_len = u32::try_from(self.buf.len().saturating_sub(start)).unwrap_or(u32::MAX);
        if let Some(slot) = self.buf.get_mut(len_pos..len_pos + 4) {
            slot.copy_from_slice(&byte_len.to_le_bytes());
        }
    }

    pub(crate) fn write_struct<F>(&mut self, f: F)
    where
        F: FnOnce(&mut Self),
    {
        self.align(8);
        f(self);
    }

    pub(crate) fn write_dict_entry<F>(&mut self, key: &str, f: F)
    where
        F: FnOnce(&mut Self),
    {
        self.align(8);
        self.write_str(key);
        f(self);
    }
}

/// D-Bus v1 binary payload reader supporting both little- and big-endian peers.
#[derive(Debug)]
pub(crate) struct MsgReader<'a> {
    buf: &'a [u8],
    pos: usize,
    le: bool,
}

impl<'a> MsgReader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        let end = self
            .pos
            .checked_add(n)
            .ok_or_else(|| "dbus wire offset overflow".to_owned())?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or_else(|| "dbus wire truncated".to_owned())?;
        self.pos = end;
        Ok(slice)
    }

    pub(crate) fn align(&mut self, boundary: usize) -> Result<(), String> {
        let rem = self.pos % boundary;
        if rem != 0 {
            let _ = self.take(boundary - rem)?;
        }
        Ok(())
    }

    pub(crate) fn read_u8(&mut self) -> Result<u8, String> {
        self.take(1)?
            .first()
            .copied()
            .ok_or_else(|| "dbus wire truncated u8".to_owned())
    }

    pub(crate) fn read_u32(&mut self) -> Result<u32, String> {
        self.align(4)?;
        let bytes: [u8; 4] = self
            .take(4)?
            .try_into()
            .map_err(|_| "dbus wire truncated u32".to_owned())?;
        Ok(if self.le {
            u32::from_le_bytes(bytes)
        } else {
            u32::from_be_bytes(bytes)
        })
    }

    pub(crate) fn read_i32(&mut self) -> Result<i32, String> {
        self.align(4)?;
        let bytes: [u8; 4] = self
            .take(4)?
            .try_into()
            .map_err(|_| "dbus wire truncated i32".to_owned())?;
        Ok(if self.le {
            i32::from_le_bytes(bytes)
        } else {
            i32::from_be_bytes(bytes)
        })
    }

    pub(crate) fn read_bool(&mut self) -> Result<bool, String> {
        match self.read_u32()? {
            0 => Ok(false),
            1 => Ok(true),
            other => Err(format!("invalid dbus bool value {other}")),
        }
    }

    pub(crate) fn read_str(&mut self) -> Result<String, String> {
        let len = usize::try_from(self.read_u32()?)
            .map_err(|_| "dbus string length overflow".to_owned())?;
        let raw = self.take(len)?;
        let nul = self.read_u8()?;
        if nul != 0 {
            return Err("dbus string missing NUL terminator".to_owned());
        }
        String::from_utf8(raw.to_vec()).map_err(|_| "dbus string invalid UTF-8".to_owned())
    }

    pub(crate) fn read_signature(&mut self) -> Result<String, String> {
        let len = usize::from(self.read_u8()?);
        let raw = self.take(len)?;
        let nul = self.read_u8()?;
        if nul != 0 {
            return Err("dbus signature missing NUL terminator".to_owned());
        }
        String::from_utf8(raw.to_vec()).map_err(|_| "dbus signature invalid UTF-8".to_owned())
    }

    pub(crate) fn read_i32_array(&mut self) -> Result<Vec<i32>, String> {
        let byte_len = usize::try_from(self.read_u32()?)
            .map_err(|_| "dbus array length overflow".to_owned())?;
        self.align(4)?;
        if !byte_len.is_multiple_of(4) {
            return Err("dbus i32 array byte length not multiple of 4".to_owned());
        }
        let end = self
            .pos
            .checked_add(byte_len)
            .ok_or_else(|| "dbus array offset overflow".to_owned())?;
        if end > self.buf.len() {
            return Err("dbus i32 array truncated".to_owned());
        }
        let mut out = Vec::with_capacity(byte_len / 4);
        while self.pos < end {
            out.push(self.read_i32()?);
        }
        Ok(out)
    }

    pub(crate) fn skip_variant(&mut self) -> Result<(), String> {
        let sig = self.read_signature()?;
        self.skip_value(&sig)
    }

    fn skip_value(&mut self, sig: &str) -> Result<(), String> {
        match sig {
            "y" => {
                let _ = self.read_u8()?;
            }
            "b" | "i" | "u" | "h" => {
                let _ = self.read_u32()?;
            }
            "n" | "q" => {
                self.align(2)?;
                let _ = self.take(2)?;
            }
            "x" | "t" | "d" => {
                self.align(8)?;
                let _ = self.take(8)?;
            }
            "s" | "o" => {
                let _ = self.read_str()?;
            }
            "g" => {
                let _ = self.read_signature()?;
            }
            "v" => self.skip_variant()?,
            other if other.starts_with('a') => {
                let byte_len = usize::try_from(self.read_u32()?)
                    .map_err(|_| "dbus array len overflow".to_owned())?;
                let elem_align = sig_alignment(other.as_bytes().get(1).copied().unwrap_or(b'y'));
                self.align(elem_align)?;
                let _ = self.take(byte_len)?;
            }
            _ => return Err(format!("unsupported dbus variant signature `{sig}`")),
        }
        Ok(())
    }
}

const fn sig_alignment(first: u8) -> usize {
    match first {
        b'n' | b'q' => 2,
        b'b' | b'i' | b'u' | b'h' | b's' | b'o' | b'a' => 4,
        b'x' | b't' | b'd' | b'(' | b'{' => 8,
        _ => 1,
    }
}

/// Parameters for encoding a D-Bus v1 message header.
pub(crate) struct HeaderSpec<'a> {
    pub(crate) msg_type: u8,
    pub(crate) flags: u8,
    pub(crate) serial: u32,
    pub(crate) destination: Option<&'a str>,
    pub(crate) path: Option<&'a str>,
    pub(crate) interface: Option<&'a str>,
    pub(crate) member: Option<&'a str>,
    pub(crate) error_name: Option<&'a str>,
    pub(crate) reply_serial: Option<u32>,
    pub(crate) signature: Option<&'a str>,
}

fn write_hdr_str(w: &mut MsgWriter, code: u8, sig: &str, val: &str) {
    w.write_struct(|w| {
        w.write_u8(code);
        w.write_signature(sig);
        w.write_str(val);
    });
}

fn write_hdr_sig(w: &mut MsgWriter, code: u8, val: &str) {
    w.write_struct(|w| {
        w.write_u8(code);
        w.write_signature("g");
        w.write_signature(val);
    });
}

fn write_hdr_u32(w: &mut MsgWriter, code: u8, val: u32) {
    w.write_struct(|w| {
        w.write_u8(code);
        w.write_signature("u");
        w.write_u32(val);
    });
}

/// Encodes a complete D-Bus v1 message (fixed header, header fields, 8-byte pad, body).
pub(crate) fn encode_message(spec: &HeaderSpec<'_>, body: &[u8]) -> Vec<u8> {
    let mut w = MsgWriter::new();
    w.write_u8(b'l');
    w.write_u8(spec.msg_type);
    w.write_u8(spec.flags);
    w.write_u8(1);
    w.write_u32(u32::try_from(body.len()).unwrap_or(u32::MAX));
    w.write_u32(spec.serial);
    w.write_array(8, |w| {
        if let Some(p) = spec.path {
            write_hdr_str(w, HDR_PATH, "o", p);
        }
        if let Some(i) = spec.interface {
            write_hdr_str(w, HDR_INTERFACE, "s", i);
        }
        if let Some(m) = spec.member {
            write_hdr_str(w, HDR_MEMBER, "s", m);
        }
        if let Some(e) = spec.error_name {
            write_hdr_str(w, HDR_ERROR_NAME, "s", e);
        }
        if let Some(r) = spec.reply_serial {
            write_hdr_u32(w, HDR_REPLY_SERIAL, r);
        }
        if let Some(d) = spec.destination {
            write_hdr_str(w, HDR_DESTINATION, "s", d);
        }
        if let Some(s) = spec.signature.filter(|s| !s.is_empty()) {
            write_hdr_sig(w, HDR_SIGNATURE, s);
        }
    });
    w.align(8);
    let mut out = w.into_bytes();
    out.extend_from_slice(body);
    out
}

/// Computes `(header_total_len, body_len)` once at least 16 bytes are buffered.
pub(crate) fn peek_message_lengths(buf: &[u8]) -> Result<Option<(usize, usize)>, String> {
    let Some(prefix) = buf.get(..16) else {
        return Ok(None);
    };
    let le = match prefix.first().copied() {
        Some(b'l') => true,
        Some(b'B') => false,
        other => return Err(format!("invalid dbus endianness byte {other:?}")),
    };
    if prefix.get(3).copied() != Some(1) {
        return Err("unsupported dbus protocol version".to_owned());
    }
    let read_u32 = |off: usize| -> Result<usize, String> {
        let raw: [u8; 4] = prefix
            .get(off..off + 4)
            .ok_or_else(|| "dbus prefix short".to_owned())?
            .try_into()
            .map_err(|_| "dbus prefix u32".to_owned())?;
        let val = if le {
            u32::from_le_bytes(raw)
        } else {
            u32::from_be_bytes(raw)
        };
        usize::try_from(val).map_err(|_| "dbus length overflow".to_owned())
    };
    let body_len = read_u32(4)?;
    let fields_len = read_u32(12)?;
    if fields_len > MAX_DBUS_HEADER_BYTES || body_len > MAX_DBUS_BODY_BYTES {
        return Err(format!(
            "dbus message exceeds limits (fields={fields_len}, body={body_len})"
        ));
    }
    let header_unpadded = 16_usize
        .checked_add(fields_len)
        .ok_or_else(|| "dbus header overflow".to_owned())?;
    let header_len = (header_unpadded + 7) & !7;
    Ok(Some((header_len, body_len)))
}

/// Decodes a complete D-Bus v1 message frame (`raw.len() == header_len + body_len`).
pub(crate) fn decode_message(
    raw: &[u8],
    header_len: usize,
    #[cfg(target_os = "linux")] fds: Vec<OwnedFd>,
) -> Result<DbusMsg, String> {
    let le = raw.first().copied() == Some(b'l');
    let msg_type = raw.get(1).copied().unwrap_or(0);
    let flags = raw.get(2).copied().unwrap_or(0);
    let mut r = MsgReader {
        buf: raw,
        pos: 8,
        le,
    };
    let serial = r.read_u32()?;
    let fields_len = usize::try_from(r.read_u32()?)
        .map_err(|_| "dbus header fields length overflow".to_owned())?;
    let fields_end = 16_usize
        .checked_add(fields_len)
        .ok_or_else(|| "dbus header fields end overflow".to_owned())?;
    if fields_end > header_len || header_len > raw.len() {
        return Err("dbus header bounds invalid".to_owned());
    }
    let mut msg = DbusMsg {
        little_endian: le,
        msg_type,
        flags,
        serial,
        path: String::new(),
        interface: String::new(),
        member: String::new(),
        error_name: String::new(),
        reply_serial: 0,
        sender: String::new(),
        signature: String::new(),
        unix_fds: 0,
        body: raw.get(header_len..).unwrap_or(&[]).to_vec(),
        #[cfg(target_os = "linux")]
        fds,
    };
    while r.pos < fields_end {
        r.align(8)?;
        if r.pos >= fields_end {
            break;
        }
        let code = r.read_u8()?;
        let sig = r.read_signature()?;
        match (code, sig.as_str()) {
            (HDR_PATH, "o") => msg.path = r.read_str()?,
            (HDR_INTERFACE, "s") => msg.interface = r.read_str()?,
            (HDR_MEMBER, "s") => msg.member = r.read_str()?,
            (HDR_ERROR_NAME, "s") => msg.error_name = r.read_str()?,
            (HDR_REPLY_SERIAL, "u") => msg.reply_serial = r.read_u32()?,
            (HDR_SENDER, "s") => msg.sender = r.read_str()?,
            (HDR_SIGNATURE, "g") => msg.signature = r.read_signature()?,
            (HDR_UNIX_FDS, "u") => msg.unix_fds = r.read_u32()?,
            _ => r.skip_value(&sig)?,
        }
    }
    Ok(msg)
}

fn percent_unescape(raw: &str) -> Result<Vec<u8>, String> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'%' {
            let hi = bytes
                .get(i + 1)
                .copied()
                .ok_or_else(|| "truncated percent escape in dbus address".to_owned())?;
            let lo = bytes
                .get(i + 2)
                .copied()
                .ok_or_else(|| "truncated percent escape in dbus address".to_owned())?;
            let hex = [hi, lo];
            let s = std::str::from_utf8(&hex)
                .map_err(|_| "non-ascii percent escape in dbus address".to_owned())?;
            let val = u8::from_str_radix(s, 16)
                .map_err(|_| "invalid hex escape in dbus address".to_owned())?;
            out.push(val);
            i += 3;
        } else {
            out.push(b);
            i += 1;
        }
    }
    Ok(out)
}

/// Parses a `DBUS_*_BUS_ADDRESS` string into candidate Unix socket endpoints.
pub(crate) fn parse_dbus_unix_addresses(raw: &str) -> Vec<DbusUnixAddr> {
    let mut out = Vec::new();
    for entry in raw.split(';') {
        let Some(rest) = entry.trim().strip_prefix("unix:") else {
            continue;
        };
        for kv in rest.split(',') {
            if let Some(val) = kv.strip_prefix("path=")
                && let Ok(bytes) = percent_unescape(val)
                && let Ok(path) = String::from_utf8(bytes)
            {
                out.push(DbusUnixAddr::Path(PathBuf::from(path)));
            } else if let Some(val) = kv.strip_prefix("abstract=")
                && let Ok(bytes) = percent_unescape(val)
            {
                out.push(DbusUnixAddr::Abstract(bytes));
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_method_call_and_body() -> Result<(), Box<dyn std::error::Error>> {
        let mut bw = MsgWriter::new();
        bw.write_str("sleep:idle");
        bw.write_bool(true);
        bw.write_i32(-42);
        let body = bw.into_bytes();
        let encoded = encode_message(
            &HeaderSpec {
                msg_type: MSG_METHOD_CALL,
                flags: 0,
                serial: 7,
                destination: Some("org.freedesktop.login1"),
                path: Some("/org/freedesktop/login1"),
                interface: Some("org.freedesktop.login1.Manager"),
                member: Some("Inhibit"),
                error_name: None,
                reply_serial: None,
                signature: Some("sbi"),
            },
            &body,
        );
        let (hdr_len, body_len) = peek_message_lengths(&encoded)?.ok_or("missing prefix")?;
        assert_eq!(hdr_len + body_len, encoded.len());
        #[cfg(target_os = "linux")]
        let msg = decode_message(&encoded, hdr_len, Vec::new())?;
        #[cfg(not(target_os = "linux"))]
        let msg = decode_message(&encoded, hdr_len)?;
        assert_eq!(
            (
                msg.msg_type,
                msg.serial,
                msg.member.as_str(),
                msg.signature.as_str()
            ),
            (MSG_METHOD_CALL, 7, "Inhibit", "sbi")
        );
        let mut r = msg.reader();
        assert_eq!(r.read_str()?, "sleep:idle");
        assert!(r.read_bool()?);
        assert_eq!(r.read_i32()?, -42);
        Ok(())
    }

    #[test]
    fn parses_unix_path_and_abstract_addresses() {
        let addrs = parse_dbus_unix_addresses(
            "unix:path=/run/user/1000/bus,guid=abc;unix:abstract=/tmp/dbus%2Dtest;tcp:host=127.0.0.1",
        );
        assert_eq!(
            addrs,
            vec![
                DbusUnixAddr::Path(PathBuf::from("/run/user/1000/bus")),
                DbusUnixAddr::Abstract(b"/tmp/dbus-test".to_vec()),
            ]
        );
    }
}

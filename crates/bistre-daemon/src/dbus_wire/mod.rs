//! Minimal D-Bus v1 binary wire encoder, decoder, and Unix address parser.
//!
//! Covers the exact subset required by `bistre-daemon` on Linux (`StatusNotifierItem`,
//! `com.canonical.dbusmenu`, and `org.freedesktop.login1.Manager`) with zero external D-Bus crates.

#![cfg(any(target_os = "linux", test))]

mod reader;
mod writer;

#[cfg(target_os = "linux")]
use std::os::fd::OwnedFd;
use std::path::PathBuf;

pub(crate) use reader::{MsgReader, decode_message, peek_message_lengths};
pub(crate) use writer::{HeaderSpec, MsgWriter, encode_message};

pub(crate) const MSG_METHOD_CALL: u8 = 1;
pub(crate) const MSG_METHOD_RETURN: u8 = 2;
pub(crate) const MSG_ERROR: u8 = 3;
pub(crate) const MSG_SIGNAL: u8 = 4;

pub(crate) const FLAG_NO_REPLY_EXPECTED: u8 = 1;

pub(super) const HDR_PATH: u8 = 1;
pub(super) const HDR_INTERFACE: u8 = 2;
pub(super) const HDR_MEMBER: u8 = 3;
pub(super) const HDR_ERROR_NAME: u8 = 4;
pub(super) const HDR_REPLY_SERIAL: u8 = 5;
pub(super) const HDR_DESTINATION: u8 = 6;
pub(super) const HDR_SENDER: u8 = 7;
pub(super) const HDR_SIGNATURE: u8 = 8;
pub(super) const HDR_UNIX_FDS: u8 = 9;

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
        MsgReader::new(&self.body, self.little_endian)
    }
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

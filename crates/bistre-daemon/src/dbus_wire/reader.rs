//! Endian-aware D-Bus v1 binary payload reader and message frame decoder.

#[cfg(target_os = "linux")]
use std::os::fd::OwnedFd;

use super::{
    DbusMsg, HDR_ERROR_NAME, HDR_INTERFACE, HDR_MEMBER, HDR_PATH, HDR_REPLY_SERIAL, HDR_SENDER,
    HDR_SIGNATURE, HDR_UNIX_FDS,
};

const MAX_DBUS_HEADER_BYTES: usize = 64 * 1024;
const MAX_DBUS_BODY_BYTES: usize = 2 * 1024 * 1024;

/// D-Bus v1 binary payload reader supporting both little- and big-endian peers.
#[derive(Debug)]
pub(crate) struct MsgReader<'a> {
    buf: &'a [u8],
    pos: usize,
    le: bool,
}

impl<'a> MsgReader<'a> {
    pub(super) const fn new(buf: &'a [u8], le: bool) -> Self {
        Self { buf, pos: 0, le }
    }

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
            self.take(boundary - rem)?;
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
                self.read_u8()?;
            }
            "b" | "i" | "u" | "h" => {
                self.read_u32()?;
            }
            "n" | "q" => {
                self.align(2)?;
                self.take(2)?;
            }
            "x" | "t" | "d" => {
                self.align(8)?;
                self.take(8)?;
            }
            "s" | "o" => {
                self.read_str()?;
            }
            "g" => {
                self.read_signature()?;
            }
            "v" => self.skip_variant()?,
            other if other.starts_with('a') => {
                let byte_len = usize::try_from(self.read_u32()?)
                    .map_err(|_| "dbus array len overflow".to_owned())?;
                let elem_align = sig_alignment(other.as_bytes().get(1).copied().unwrap_or(b'y'));
                self.align(elem_align)?;
                self.take(byte_len)?;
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

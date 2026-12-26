//! Little-endian D-Bus v1 payload writer and message frame encoder.

use super::{
    HDR_DESTINATION, HDR_ERROR_NAME, HDR_INTERFACE, HDR_MEMBER, HDR_PATH, HDR_REPLY_SERIAL,
    HDR_SIGNATURE,
};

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
        self.write_str(v);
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

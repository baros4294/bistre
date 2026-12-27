//! Low-level bounds-checked little-endian binary reader and writer primitives
//! shared across IPC frames and binary projection wire codecs.

use crate::{BistreError, BistreResult, DiagnosticKey};

/// Maximum logical element count accepted for any binary array field to fail closed on corrupt frames.
pub(crate) const MAX_BINARY_ARRAY_ITEMS: usize = 1_000_000;

pub(crate) fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode")
}

/// Safe, bounds-checked little-endian binary writer appending into a reusable `Vec<u8>`.
#[derive(Debug)]
pub struct BinWriter<'a> {
    buf: &'a mut Vec<u8>,
}

impl<'a> BinWriter<'a> {
    pub const fn new(buf: &'a mut Vec<u8>) -> Self {
        Self { buf }
    }

    pub fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    pub fn write_bool(&mut self, v: bool) {
        self.buf.push(u8::from(v));
    }

    pub fn write_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_u64(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_len(&mut self, len: usize) -> BistreResult<()> {
        let n = u32::try_from(len)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
        self.write_u32(n);
        Ok(())
    }

    pub fn write_usize_u32(&mut self, v: usize) -> BistreResult<()> {
        self.write_len(v)
    }

    pub fn write_bytes(&mut self, bytes: &[u8]) -> BistreResult<()> {
        self.write_len(bytes.len())?;
        self.buf.extend_from_slice(bytes);
        Ok(())
    }

    pub fn write_str(&mut self, s: &str) -> BistreResult<()> {
        self.write_bytes(s.as_bytes())
    }

    pub fn write_opt_str(&mut self, opt: Option<&str>) -> BistreResult<()> {
        if let Some(s) = opt {
            self.write_u8(1);
            self.write_str(s)
        } else {
            self.write_u8(0);
            Ok(())
        }
    }

    pub fn write_opt_u32(&mut self, opt: Option<u32>) {
        match opt {
            Some(v) => {
                self.write_u8(1);
                self.write_u32(v);
            }
            None => self.write_u8(0),
        }
    }

    pub fn write_opt_i32(&mut self, opt: Option<i32>) {
        match opt {
            Some(v) => {
                self.write_u8(1);
                self.write_i32(v);
            }
            None => self.write_u8(0),
        }
    }

    pub fn write_opt_u64(&mut self, opt: Option<u64>) {
        match opt {
            Some(v) => {
                self.write_u8(1);
                self.write_u64(v);
            }
            None => self.write_u8(0),
        }
    }

    pub fn write_opt_i64(&mut self, opt: Option<i64>) {
        match opt {
            Some(v) => {
                self.write_u8(1);
                self.write_i64(v);
            }
            None => self.write_u8(0),
        }
    }

    pub fn write_opt_bool(&mut self, opt: Option<bool>) {
        match opt {
            None => self.write_u8(0),
            Some(false) => self.write_u8(1),
            Some(true) => self.write_u8(2),
        }
    }

    pub fn write_opt_usize_u32(&mut self, opt: Option<usize>) -> BistreResult<()> {
        match opt {
            Some(v) => {
                let n = u32::try_from(v).map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len")
                })?;
                self.write_opt_u32(Some(n));
            }
            None => self.write_opt_u32(None),
        }
        Ok(())
    }

    pub fn write_strings(&mut self, items: &[String]) -> BistreResult<()> {
        self.write_len(items.len())?;
        for s in items {
            self.write_str(s)?;
        }
        Ok(())
    }

    pub fn write_slice<T>(
        &mut self,
        items: &[T],
        mut write_item: impl FnMut(&mut Self, &T) -> BistreResult<()>,
    ) -> BistreResult<()> {
        self.write_len(items.len())?;
        for item in items {
            write_item(self, item)?;
        }
        Ok(())
    }

    pub fn write_opt<T: ?Sized>(
        &mut self,
        opt: Option<&T>,
        write_item: impl FnOnce(&mut Self, &T) -> BistreResult<()>,
    ) -> BistreResult<()> {
        if let Some(item) = opt {
            self.write_u8(1);
            write_item(self, item)
        } else {
            self.write_u8(0);
            Ok(())
        }
    }
}

/// Safe, zero-copy little-endian binary reader advancing across a borrowed `&[u8]` slice.
#[derive(Debug)]
pub(crate) struct BinReader<'a> {
    rem: &'a [u8],
}

impl<'a> BinReader<'a> {
    pub(crate) const fn new(bytes: &'a [u8]) -> Self {
        Self { rem: bytes }
    }

    pub(crate) fn finish(self) -> BistreResult<()> {
        if self.rem.is_empty() {
            Ok(())
        } else {
            Err(decode_err())
        }
    }

    fn take(&mut self, n: usize) -> BistreResult<&'a [u8]> {
        let Some((head, tail)) = self.rem.split_at_checked(n) else {
            return Err(decode_err());
        };
        self.rem = tail;
        Ok(head)
    }

    pub(crate) fn read_u8(&mut self) -> BistreResult<u8> {
        let bytes = self.take(1)?;
        bytes.first().copied().ok_or_else(decode_err)
    }

    pub(crate) fn read_bool(&mut self) -> BistreResult<bool> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_u32(&mut self) -> BistreResult<u32> {
        let raw: [u8; 4] = self.take(4)?.try_into().map_err(|_| decode_err())?;
        Ok(u32::from_le_bytes(raw))
    }

    pub(crate) fn read_i32(&mut self) -> BistreResult<i32> {
        let raw: [u8; 4] = self.take(4)?.try_into().map_err(|_| decode_err())?;
        Ok(i32::from_le_bytes(raw))
    }

    pub(crate) fn read_u64(&mut self) -> BistreResult<u64> {
        let raw: [u8; 8] = self.take(8)?.try_into().map_err(|_| decode_err())?;
        Ok(u64::from_le_bytes(raw))
    }

    pub(crate) fn read_i64(&mut self) -> BistreResult<i64> {
        let raw: [u8; 8] = self.take(8)?.try_into().map_err(|_| decode_err())?;
        Ok(i64::from_le_bytes(raw))
    }

    pub(crate) fn read_usize_u32(&mut self) -> BistreResult<usize> {
        usize::try_from(self.read_u32()?).map_err(|_| decode_err())
    }

    pub(crate) fn read_bytes(&mut self) -> BistreResult<&'a [u8]> {
        let len = self.read_usize_u32()?;
        self.take(len)
    }

    pub(crate) fn read_str(&mut self) -> BistreResult<&'a str> {
        let bytes = self.read_bytes()?;
        std::str::from_utf8(bytes).map_err(|_| decode_err())
    }

    pub(crate) fn read_string(&mut self) -> BistreResult<String> {
        self.read_str().map(str::to_owned)
    }

    pub(crate) fn read_opt_string(&mut self) -> BistreResult<Option<String>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => self.read_string().map(Some),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_opt_u32(&mut self) -> BistreResult<Option<u32>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => self.read_u32().map(Some),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_opt_i32(&mut self) -> BistreResult<Option<i32>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => self.read_i32().map(Some),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_opt_i64(&mut self) -> BistreResult<Option<i64>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => self.read_i64().map(Some),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_opt_bool(&mut self) -> BistreResult<Option<bool>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => Ok(Some(false)),
            2 => Ok(Some(true)),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_opt_usize_u32(&mut self) -> BistreResult<Option<usize>> {
        match self.read_opt_u32()? {
            Some(n) => usize::try_from(n).map(Some).map_err(|_| decode_err()),
            None => Ok(None),
        }
    }

    pub(crate) fn read_count(&mut self) -> BistreResult<usize> {
        let count = self.read_usize_u32()?;
        if count > MAX_BINARY_ARRAY_ITEMS {
            return Err(decode_err());
        }
        Ok(count)
    }

    pub(crate) fn read_strings(&mut self) -> BistreResult<Vec<String>> {
        let count = self.read_count()?;
        let mut out = Vec::with_capacity(count.min(64));
        for _ in 0..count {
            out.push(self.read_string()?);
        }
        Ok(out)
    }

    pub(crate) fn read_vec_capped<T>(
        &mut self,
        prealloc_cap: usize,
        mut read_item: impl FnMut(&mut Self) -> BistreResult<T>,
    ) -> BistreResult<Vec<T>> {
        let count = self.read_count()?;
        let mut out = Vec::with_capacity(count.min(prealloc_cap));
        for _ in 0..count {
            out.push(read_item(self)?);
        }
        Ok(out)
    }

    pub(crate) fn read_opt<T>(
        &mut self,
        read_item: impl FnOnce(&mut Self) -> BistreResult<T>,
    ) -> BistreResult<Option<T>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => read_item(self).map(Some),
            _ => Err(decode_err()),
        }
    }
}

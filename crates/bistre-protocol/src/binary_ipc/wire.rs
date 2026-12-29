//! Low-level bounds-checked little-endian binary reader and writer primitives
//! shared across IPC frames and binary projection wire codecs.

use crate::{BistreError, BistreResult, DiagnosticKey};

/// Maximum logical element count accepted for any binary array field to fail closed on corrupt frames.
const MAX_BINARY_ARRAY_ITEMS: usize = 1_000_000;

/// Zero-sized internal wire error for compact binary codecs; mapped once to [`BistreError`] at public boundaries.
#[derive(Debug, Clone, Copy)]
pub(crate) struct WireErr;

pub(crate) type WireResult<T> = Result<T, WireErr>;

#[cold]
#[inline(never)]
pub(crate) fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode")
}

#[cold]
#[inline(never)]
pub(crate) fn frame_len_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len")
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

    pub(crate) fn reserve(&mut self, additional: usize) {
        self.buf.reserve(additional);
    }

    pub(crate) fn as_mut_vec(&mut self) -> &mut Vec<u8> {
        self.buf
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

    pub(crate) fn len(&mut self, len: usize) -> WireResult<()> {
        let n = u32::try_from(len).map_err(|_| WireErr)?;
        self.write_u32(n);
        Ok(())
    }

    #[inline(never)]
    pub(crate) fn bytes(&mut self, bytes: &[u8]) -> WireResult<()> {
        self.len(bytes.len())?;
        self.buf.extend_from_slice(bytes);
        Ok(())
    }

    pub(crate) fn str(&mut self, s: &str) -> WireResult<()> {
        self.bytes(s.as_bytes())
    }

    #[inline(never)]
    pub(crate) fn opt_str(&mut self, opt: Option<&str>) -> WireResult<()> {
        if let Some(s) = opt {
            self.write_u8(1);
            self.bytes(s.as_bytes())
        } else {
            self.write_u8(0);
            Ok(())
        }
    }

    pub(crate) fn opt_usize_u32(&mut self, opt: Option<usize>) -> WireResult<()> {
        match opt {
            Some(v) => {
                let n = u32::try_from(v).map_err(|_| WireErr)?;
                self.write_opt_u32(Some(n));
            }
            None => self.write_opt_u32(None),
        }
        Ok(())
    }

    #[inline(never)]
    pub(crate) fn strings(&mut self, items: &[String]) -> WireResult<()> {
        self.len(items.len())?;
        for s in items {
            self.bytes(s.as_bytes())?;
        }
        Ok(())
    }

    pub(crate) fn write_len_prefixed(
        &mut self,
        write_body: impl FnOnce(&mut Self) -> WireResult<()>,
    ) -> WireResult<()> {
        let len_pos = self.buf.len();
        self.write_u32(0);
        write_body(self)?;
        let body_len = self.buf.len().saturating_sub(len_pos + 4);
        let n = u32::try_from(body_len).map_err(|_| WireErr)?;
        let Some(slot) = self.buf.get_mut(len_pos..len_pos + 4) else {
            return Err(WireErr);
        };
        slot.copy_from_slice(&n.to_le_bytes());
        Ok(())
    }

    pub(crate) fn slice<T>(
        &mut self,
        items: &[T],
        mut write_item: impl FnMut(&mut Self, &T) -> WireResult<()>,
    ) -> WireResult<()> {
        self.len(items.len())?;
        for item in items {
            write_item(self, item)?;
        }
        Ok(())
    }

    pub(crate) fn opt<T: ?Sized>(
        &mut self,
        opt: Option<&T>,
        write_item: impl FnOnce(&mut Self, &T) -> WireResult<()>,
    ) -> WireResult<()> {
        if let Some(item) = opt {
            self.write_u8(1);
            write_item(self, item)
        } else {
            self.write_u8(0);
            Ok(())
        }
    }

    #[inline(never)]
    pub fn write_len(&mut self, len: usize) -> BistreResult<()> {
        self.len(len).map_err(|_| frame_len_err())
    }

    pub fn write_usize_u32(&mut self, v: usize) -> BistreResult<()> {
        self.write_len(v)
    }

    #[inline(never)]
    pub fn write_bytes(&mut self, bytes: &[u8]) -> BistreResult<()> {
        self.bytes(bytes).map_err(|_| frame_len_err())
    }

    pub fn write_str(&mut self, s: &str) -> BistreResult<()> {
        self.write_bytes(s.as_bytes())
    }

    #[inline(never)]
    pub fn write_opt_str(&mut self, opt: Option<&str>) -> BistreResult<()> {
        self.opt_str(opt).map_err(|_| frame_len_err())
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
        self.opt_usize_u32(opt).map_err(|_| frame_len_err())
    }

    #[inline(never)]
    pub fn write_strings(&mut self, items: &[String]) -> BistreResult<()> {
        self.strings(items).map_err(|_| frame_len_err())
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
pub struct BinReader<'a> {
    rem: &'a [u8],
}

impl<'a> BinReader<'a> {
    #[must_use]
    pub const fn new(bytes: &'a [u8]) -> Self {
        Self { rem: bytes }
    }

    pub(crate) fn finish_ok(self) -> WireResult<()> {
        if self.rem.is_empty() {
            Ok(())
        } else {
            Err(WireErr)
        }
    }

    pub fn finish(self) -> BistreResult<()> {
        self.finish_ok().map_err(|_| decode_err())
    }

    fn take_raw(&mut self, n: usize) -> WireResult<&'a [u8]> {
        let Some((head, tail)) = self.rem.split_at_checked(n) else {
            return Err(WireErr);
        };
        self.rem = tail;
        Ok(head)
    }

    pub(crate) fn u8(&mut self) -> WireResult<u8> {
        let bytes = self.take_raw(1)?;
        bytes.first().copied().ok_or(WireErr)
    }

    #[inline(never)]
    pub(crate) fn bool(&mut self) -> WireResult<bool> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(WireErr),
        }
    }

    pub(crate) fn u32(&mut self) -> WireResult<u32> {
        let raw: [u8; 4] = self.take_raw(4)?.try_into().map_err(|_| WireErr)?;
        Ok(u32::from_le_bytes(raw))
    }

    pub(crate) fn i32(&mut self) -> WireResult<i32> {
        let raw: [u8; 4] = self.take_raw(4)?.try_into().map_err(|_| WireErr)?;
        Ok(i32::from_le_bytes(raw))
    }

    pub(crate) fn u64(&mut self) -> WireResult<u64> {
        let raw: [u8; 8] = self.take_raw(8)?.try_into().map_err(|_| WireErr)?;
        Ok(u64::from_le_bytes(raw))
    }

    pub(crate) fn i64(&mut self) -> WireResult<i64> {
        let raw: [u8; 8] = self.take_raw(8)?.try_into().map_err(|_| WireErr)?;
        Ok(i64::from_le_bytes(raw))
    }

    pub(crate) fn usize_u32(&mut self) -> WireResult<usize> {
        usize::try_from(self.u32()?).map_err(|_| WireErr)
    }

    #[inline(never)]
    pub(crate) fn bytes(&mut self) -> WireResult<&'a [u8]> {
        let len = self.usize_u32()?;
        self.take_raw(len)
    }

    #[inline(never)]
    pub(crate) fn str(&mut self) -> WireResult<&'a str> {
        let bytes = self.bytes()?;
        std::str::from_utf8(bytes).map_err(|_| WireErr)
    }

    #[inline(never)]
    pub(crate) fn string(&mut self) -> WireResult<String> {
        self.str().map(str::to_owned)
    }

    #[inline(never)]
    pub(crate) fn opt_string(&mut self) -> WireResult<Option<String>> {
        match self.u8()? {
            0 => Ok(None),
            1 => self.string().map(Some),
            _ => Err(WireErr),
        }
    }

    #[inline(never)]
    pub(crate) fn opt_u32(&mut self) -> WireResult<Option<u32>> {
        match self.u8()? {
            0 => Ok(None),
            1 => self.u32().map(Some),
            _ => Err(WireErr),
        }
    }

    #[inline(never)]
    pub(crate) fn opt_i32(&mut self) -> WireResult<Option<i32>> {
        match self.u8()? {
            0 => Ok(None),
            1 => self.i32().map(Some),
            _ => Err(WireErr),
        }
    }

    #[inline(never)]
    pub(crate) fn opt_i64(&mut self) -> WireResult<Option<i64>> {
        match self.u8()? {
            0 => Ok(None),
            1 => self.i64().map(Some),
            _ => Err(WireErr),
        }
    }

    #[inline(never)]
    pub(crate) fn opt_bool(&mut self) -> WireResult<Option<bool>> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(false)),
            2 => Ok(Some(true)),
            _ => Err(WireErr),
        }
    }

    pub(crate) fn opt_usize_u32(&mut self) -> WireResult<Option<usize>> {
        match self.opt_u32()? {
            Some(n) => usize::try_from(n).map(Some).map_err(|_| WireErr),
            None => Ok(None),
        }
    }

    #[inline(never)]
    pub(crate) fn count(&mut self) -> WireResult<usize> {
        let count = self.usize_u32()?;
        if count > MAX_BINARY_ARRAY_ITEMS {
            return Err(WireErr);
        }
        Ok(count)
    }

    #[inline(never)]
    pub(crate) fn strings(&mut self) -> WireResult<Vec<String>> {
        let count = self.count()?;
        let mut out = Vec::with_capacity(count.min(64));
        for _ in 0..count {
            out.push(self.string()?);
        }
        Ok(out)
    }

    pub(crate) fn vec_capped<T>(
        &mut self,
        prealloc_cap: usize,
        mut read_item: impl FnMut(&mut Self) -> WireResult<T>,
    ) -> WireResult<Vec<T>> {
        let count = self.count()?;
        let mut out = Vec::with_capacity(count.min(prealloc_cap));
        for _ in 0..count {
            out.push(read_item(self)?);
        }
        Ok(out)
    }

    pub(crate) fn opt<T>(
        &mut self,
        read_item: impl FnOnce(&mut Self) -> WireResult<T>,
    ) -> WireResult<Option<T>> {
        match self.u8()? {
            0 => Ok(None),
            1 => read_item(self).map(Some),
            _ => Err(WireErr),
        }
    }

    #[inline(never)]
    pub fn read_u8(&mut self) -> BistreResult<u8> {
        self.u8().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_bool(&mut self) -> BistreResult<bool> {
        self.bool().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_u32(&mut self) -> BistreResult<u32> {
        self.u32().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_i32(&mut self) -> BistreResult<i32> {
        self.i32().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_u64(&mut self) -> BistreResult<u64> {
        self.u64().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_i64(&mut self) -> BistreResult<i64> {
        self.i64().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_usize_u32(&mut self) -> BistreResult<usize> {
        self.usize_u32().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_bytes(&mut self) -> BistreResult<&'a [u8]> {
        self.bytes().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_str(&mut self) -> BistreResult<&'a str> {
        self.str().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_string(&mut self) -> BistreResult<String> {
        self.string().map_err(|_| decode_err())
    }

    #[inline(never)]
    pub fn read_opt_string(&mut self) -> BistreResult<Option<String>> {
        self.opt_string().map_err(|_| decode_err())
    }
}

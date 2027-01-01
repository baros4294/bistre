//! Minimal pure-Rust ZIP reader/writer built on `flate2` (Stored and Deflate).
//!
//! Replaces the `zip` crate inside `bistre-core` so both `bistre-daemon` and Android
//! `in-process-engine` `libbistre_ffi.so` avoid ZIP64/crypto/multi-codec bloat while preserving
//! bounded streaming decompression, CRC32 verification, Unix symlink detection, and path
//! confinement checks.

mod reader;
mod writer;

#[cfg(test)]
mod tests;

use std::io;

pub use reader::{MiniZipArchive, ZipEntryMeta};
pub use writer::MiniZipWriter;

pub(super) const SIG_LFH: u32 = 0x0403_4b50;
pub(super) const SIG_CDH: u32 = 0x0201_4b50;
pub(super) const SIG_EOCD: u32 = 0x0605_4b50;
pub(super) const SIG_ZIP64_EOCD_LOC: u32 = 0x0706_4b50;
pub(super) const SIG_ZIP64_EOCD: u32 = 0x0606_4b50;

pub(super) const METHOD_STORED: u16 = 0;
pub(super) const METHOD_DEFLATED: u16 = 8;

pub(super) fn bad_data(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

pub(super) fn read_u16_le(buf: &[u8], off: usize) -> io::Result<u16> {
    let slice = buf
        .get(off..off.saturating_add(2))
        .ok_or_else(|| bad_data("zip_truncated_u16"))?;
    let arr: [u8; 2] = slice.try_into().map_err(|_| bad_data("zip_u16"))?;
    Ok(u16::from_le_bytes(arr))
}

pub(super) fn read_u32_le(buf: &[u8], off: usize) -> io::Result<u32> {
    let slice = buf
        .get(off..off.saturating_add(4))
        .ok_or_else(|| bad_data("zip_truncated_u32"))?;
    let arr: [u8; 4] = slice.try_into().map_err(|_| bad_data("zip_u32"))?;
    Ok(u32::from_le_bytes(arr))
}

pub(super) fn read_u64_le(buf: &[u8], off: usize) -> io::Result<u64> {
    let slice = buf
        .get(off..off.saturating_add(8))
        .ok_or_else(|| bad_data("zip_truncated_u64"))?;
    let arr: [u8; 8] = slice.try_into().map_err(|_| bad_data("zip_u64"))?;
    Ok(u64::from_le_bytes(arr))
}

pub(super) fn write_u16_le(buf: &mut [u8], off: usize, val: u16) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(2)) {
        dst.copy_from_slice(&val.to_le_bytes());
    }
}

pub(super) fn write_u32_le(buf: &mut [u8], off: usize, val: u32) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(4)) {
        dst.copy_from_slice(&val.to_le_bytes());
    }
}

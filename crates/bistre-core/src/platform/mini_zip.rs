//! Minimal pure-Rust ZIP reader/writer built on `flate2` (Stored and Deflate).
//!
//! Replaces the `zip` crate inside `bistre-core` so both `bistre-daemon` and Android
//! `in-process-engine` `libbistre_ffi.so` avoid ZIP64/crypto/multi-codec bloat while preserving
//! bounded streaming decompression, CRC32 verification, Unix symlink detection, and path
//! confinement checks.

use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::PathBuf;

use flate2::read::DeflateDecoder;
use flate2::write::DeflateEncoder;
use flate2::{Compression, Crc};

const SIG_LFH: u32 = 0x0403_4b50;
const SIG_CDH: u32 = 0x0201_4b50;
const SIG_EOCD: u32 = 0x0605_4b50;
const SIG_ZIP64_EOCD_LOC: u32 = 0x0706_4b50;
const SIG_ZIP64_EOCD: u32 = 0x0606_4b50;

const METHOD_STORED: u16 = 0;
const METHOD_DEFLATED: u16 = 8;

const MAX_CD_BYTES: u64 = 64 * 1024 * 1024;
const MAX_CD_ENTRIES: usize = 65_536;
const EOCD_MIN_LEN: usize = 22;
const EOCD_MAX_SEARCH: u64 = 65_535 + 22;

fn bad_data(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

fn read_u16_le(buf: &[u8], off: usize) -> io::Result<u16> {
    let slice = buf
        .get(off..off.saturating_add(2))
        .ok_or_else(|| bad_data("zip_truncated_u16"))?;
    let arr: [u8; 2] = slice.try_into().map_err(|_| bad_data("zip_u16"))?;
    Ok(u16::from_le_bytes(arr))
}

fn read_u32_le(buf: &[u8], off: usize) -> io::Result<u32> {
    let slice = buf
        .get(off..off.saturating_add(4))
        .ok_or_else(|| bad_data("zip_truncated_u32"))?;
    let arr: [u8; 4] = slice.try_into().map_err(|_| bad_data("zip_u32"))?;
    Ok(u32::from_le_bytes(arr))
}

fn read_u64_le(buf: &[u8], off: usize) -> io::Result<u64> {
    let slice = buf
        .get(off..off.saturating_add(8))
        .ok_or_else(|| bad_data("zip_truncated_u64"))?;
    let arr: [u8; 8] = slice.try_into().map_err(|_| bad_data("zip_u64"))?;
    Ok(u64::from_le_bytes(arr))
}

/// Metadata for one entry in a [`MiniZipArchive`].
#[derive(Debug, Clone)]
pub struct ZipEntryMeta {
    pub name: String,
    method: u16,
    crc32: u32,
    comp_size: u64,
    uncomp_size: u64,
    local_header_offset: u64,
    is_symlink: bool,
}

impl ZipEntryMeta {
    /// Returns `true` when the Unix external file attributes mark this entry as a symlink.
    #[must_use]
    pub const fn is_symlink(&self) -> bool {
        self.is_symlink
    }

    /// Returns a confined relative path if the entry name has no traversal, NUL, drive, or root.
    #[must_use]
    pub fn enclosed_name(&self) -> Option<PathBuf> {
        if self.name.is_empty() || self.name.contains('\0') {
            return None;
        }
        let normalized = self.name.replace('\\', "/");
        if normalized.starts_with('/') {
            return None;
        }
        let mut out = PathBuf::new();
        for seg in normalized.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." || seg.contains(':') {
                return None;
            }
            out.push(seg);
        }
        (!out.as_os_str().is_empty()).then_some(out)
    }
}

/// Minimal ZIP archive reader supporting Stored (0) and Deflate (8) entries plus ZIP64 headers.
#[derive(Debug)]
pub struct MiniZipArchive<R> {
    reader: R,
    entries: Vec<ZipEntryMeta>,
}

impl<R: Read + Seek> MiniZipArchive<R> {
    /// Parses the Central Directory of a ZIP archive from `reader`.
    pub fn new(mut reader: R) -> io::Result<Self> {
        let file_len = reader.seek(SeekFrom::End(0))?;
        let (cd_offset, cd_size, entry_count) = locate_central_directory(&mut reader, file_len)?;
        if cd_size > MAX_CD_BYTES || entry_count > MAX_CD_ENTRIES {
            return Err(bad_data("zip_cd_too_large"));
        }
        let cd_len = usize::try_from(cd_size).map_err(|_| bad_data("zip_cd_overflow"))?;
        reader.seek(SeekFrom::Start(cd_offset))?;
        let mut cd_buf = vec![0_u8; cd_len];
        reader.read_exact(&mut cd_buf)?;
        let entries = parse_central_directory(&cd_buf, entry_count)?;
        Ok(Self { reader, entries })
    }

    /// Number of entries in the archive.
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Returns `true` when the archive contains zero entries.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Iterates over raw entry names in Central Directory order.
    pub fn file_names(&self) -> impl Iterator<Item = &str> {
        self.entries.iter().map(|e| e.name.as_str())
    }

    /// Returns entry metadata by index.
    #[must_use]
    pub fn entry_meta(&self, index: usize) -> Option<&ZipEntryMeta> {
        self.entries.get(index)
    }

    /// Finds the first entry index matching `name`.
    #[must_use]
    pub fn find_index(&self, name: &str) -> Option<usize> {
        self.entries.iter().position(|e| e.name == name)
    }

    /// Reads up to `max_bytes` of uncompressed data from entry `index`.
    /// Verifies exact uncompressed size and CRC32 when the entire entry fits within `max_bytes`,
    /// and rejects stored size mismatches or streams exceeding their declared uncompressed size.
    pub fn read_entry_bounded(&mut self, index: usize, max_bytes: usize) -> io::Result<Vec<u8>> {
        let entry = self
            .entries
            .get(index)
            .ok_or_else(|| bad_data("zip_index_oob"))?
            .clone();
        self.reader
            .seek(SeekFrom::Start(entry.local_header_offset))?;
        let mut lfh = [0_u8; 30];
        self.reader.read_exact(&mut lfh)?;
        if read_u32_le(&lfh, 0)? != SIG_LFH {
            return Err(bad_data("zip_bad_lfh"));
        }
        let name_len = u64::from(read_u16_le(&lfh, 26)?);
        let extra_len = u64::from(read_u16_le(&lfh, 28)?);
        let skip = i64::try_from(name_len.saturating_add(extra_len))
            .map_err(|_| bad_data("zip_lfh_skip"))?;
        self.reader.seek(SeekFrom::Current(skip))?;

        let cap = u64::try_from(max_bytes).unwrap_or(u64::MAX);
        let probe_cap = cap.saturating_add(1);
        let mut out = Vec::new();
        let compressed = (&mut self.reader).take(entry.comp_size);
        match entry.method {
            METHOD_STORED => {
                if entry.comp_size != entry.uncomp_size {
                    return Err(bad_data("zip_stored_size_mismatch"));
                }
                compressed.take(probe_cap).read_to_end(&mut out)?;
            }
            METHOD_DEFLATED => {
                DeflateDecoder::new(compressed)
                    .take(probe_cap)
                    .read_to_end(&mut out)?;
            }
            _ => return Err(bad_data("zip_unsupported_method")),
        }
        if out.len() > max_bytes {
            if entry.uncomp_size <= cap {
                return Err(bad_data("zip_size_mismatch"));
            }
            out.truncate(max_bytes);
            return Ok(out);
        }
        let actual_len = u64::try_from(out.len()).map_err(|_| bad_data("zip_size_overflow"))?;
        if actual_len != entry.uncomp_size {
            return Err(bad_data("zip_size_mismatch"));
        }
        let mut crc = Crc::new();
        crc.update(&out);
        if crc.sum() != entry.crc32 {
            return Err(bad_data("zip_crc_mismatch"));
        }
        Ok(out)
    }

    /// Reads up to `max_bytes` of uncompressed data from the named entry.
    pub fn read_by_name_bounded(&mut self, name: &str, max_bytes: usize) -> io::Result<Vec<u8>> {
        let idx = self
            .find_index(name)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "zip_entry_not_found"))?;
        self.read_entry_bounded(idx, max_bytes)
    }
}

fn locate_central_directory<R: Read + Seek>(
    reader: &mut R,
    file_len: u64,
) -> io::Result<(u64, u64, usize)> {
    if file_len < u64::try_from(EOCD_MIN_LEN).unwrap_or(22) {
        return Err(bad_data("zip_too_small"));
    }
    let search_len = file_len.min(EOCD_MAX_SEARCH);
    let search_start = file_len.saturating_sub(search_len);
    reader.seek(SeekFrom::Start(search_start))?;
    let buf_len = usize::try_from(search_len).map_err(|_| bad_data("zip_search_overflow"))?;
    let mut tail = vec![0_u8; buf_len];
    reader.read_exact(&mut tail)?;

    let mut pos = tail.len().saturating_sub(EOCD_MIN_LEN);
    let eocd_rel = loop {
        if read_u32_le(&tail, pos)? == SIG_EOCD {
            let comment_len = usize::from(read_u16_le(&tail, pos + 20)?);
            if pos + EOCD_MIN_LEN + comment_len == tail.len() {
                break pos;
            }
        }
        if pos == 0 {
            return Err(bad_data("zip_no_eocd"));
        }
        pos -= 1;
    };

    let entries16 = read_u16_le(&tail, eocd_rel + 10)?;
    let cd_size32 = read_u32_le(&tail, eocd_rel + 12)?;
    let cd_off32 = read_u32_le(&tail, eocd_rel + 16)?;
    let eocd_abs = search_start + u64::try_from(eocd_rel).unwrap_or(0);

    if entries16 == u16::MAX || cd_size32 == u32::MAX || cd_off32 == u32::MAX {
        return read_zip64_eocd(reader, eocd_abs);
    }
    Ok((
        u64::from(cd_off32),
        u64::from(cd_size32),
        usize::from(entries16),
    ))
}

fn read_zip64_eocd<R: Read + Seek>(reader: &mut R, eocd_abs: u64) -> io::Result<(u64, u64, usize)> {
    let loc_off = eocd_abs
        .checked_sub(20)
        .ok_or_else(|| bad_data("zip64_no_loc"))?;
    reader.seek(SeekFrom::Start(loc_off))?;
    let mut loc = [0_u8; 20];
    reader.read_exact(&mut loc)?;
    if read_u32_le(&loc, 0)? != SIG_ZIP64_EOCD_LOC {
        return Err(bad_data("zip64_bad_loc"));
    }
    let z64_off = read_u64_le(&loc, 8)?;
    reader.seek(SeekFrom::Start(z64_off))?;
    let mut z64 = [0_u8; 56];
    reader.read_exact(&mut z64)?;
    if read_u32_le(&z64, 0)? != SIG_ZIP64_EOCD {
        return Err(bad_data("zip64_bad_eocd"));
    }
    let entries = usize::try_from(read_u64_le(&z64, 32)?).map_err(|_| bad_data("zip64_entries"))?;
    let cd_size = read_u64_le(&z64, 40)?;
    let cd_off = read_u64_le(&z64, 48)?;
    Ok((cd_off, cd_size, entries))
}

fn parse_central_directory(cd: &[u8], expected: usize) -> io::Result<Vec<ZipEntryMeta>> {
    let mut entries = Vec::with_capacity(expected.min(1024));
    let mut off = 0_usize;
    while off < cd.len() && entries.len() < expected {
        if read_u32_le(cd, off)? != SIG_CDH {
            return Err(bad_data("zip_bad_cdh"));
        }
        let method = read_u16_le(cd, off + 10)?;
        let crc32 = read_u32_le(cd, off + 16)?;
        let mut comp_size = u64::from(read_u32_le(cd, off + 20)?);
        let mut uncomp_size = u64::from(read_u32_le(cd, off + 24)?);
        let name_len = usize::from(read_u16_le(cd, off + 28)?);
        let extra_len = usize::from(read_u16_le(cd, off + 30)?);
        let comment_len = usize::from(read_u16_le(cd, off + 32)?);
        let external_attr = read_u32_le(cd, off + 38)?;
        let mut local_header_offset = u64::from(read_u32_le(cd, off + 42)?);

        let name_start = off + 46;
        let name_end = name_start.saturating_add(name_len);
        let extra_end = name_end.saturating_add(extra_len);
        let next_off = extra_end.saturating_add(comment_len);
        let name_bytes = cd
            .get(name_start..name_end)
            .ok_or_else(|| bad_data("zip_cd_name_oob"))?;
        let extra_bytes = cd
            .get(name_end..extra_end)
            .ok_or_else(|| bad_data("zip_cd_extra_oob"))?;
        apply_zip64_extra(
            extra_bytes,
            &mut uncomp_size,
            &mut comp_size,
            &mut local_header_offset,
        )?;
        let name = String::from_utf8_lossy(name_bytes).into_owned();
        let is_symlink = ((external_attr >> 16) & 0o17_0000) == 0o12_0000;
        entries.push(ZipEntryMeta {
            name,
            method,
            crc32,
            comp_size,
            uncomp_size,
            local_header_offset,
            is_symlink,
        });
        off = next_off;
    }
    Ok(entries)
}

fn apply_zip64_extra(
    extra: &[u8],
    uncomp_size: &mut u64,
    comp_size: &mut u64,
    local_header_offset: &mut u64,
) -> io::Result<()> {
    if *uncomp_size != u64::from(u32::MAX)
        && *comp_size != u64::from(u32::MAX)
        && *local_header_offset != u64::from(u32::MAX)
    {
        return Ok(());
    }
    let mut pos = 0_usize;
    while pos + 4 <= extra.len() {
        let header_id = read_u16_le(extra, pos)?;
        let field_len = usize::from(read_u16_le(extra, pos + 2)?);
        let data_start = pos + 4;
        let data_end = data_start.saturating_add(field_len);
        if header_id == 0x0001 {
            let field = extra
                .get(data_start..data_end)
                .ok_or_else(|| bad_data("zip64_extra_oob"))?;
            let mut fpos = 0_usize;
            if *uncomp_size == u64::from(u32::MAX) {
                *uncomp_size = read_u64_le(field, fpos)?;
                fpos += 8;
            }
            if *comp_size == u64::from(u32::MAX) {
                *comp_size = read_u64_le(field, fpos)?;
                fpos += 8;
            }
            if *local_header_offset == u64::from(u32::MAX) {
                *local_header_offset = read_u64_le(field, fpos)?;
            }
            return Ok(());
        }
        pos = data_end;
    }
    Ok(())
}

struct WrittenEntry {
    name: Vec<u8>,
    method: u16,
    crc32: u32,
    comp_size: u32,
    uncomp_size: u32,
    lfh_offset: u32,
}

enum ActiveEntry<W: Write> {
    None(W),
    Stored {
        writer: W,
        meta: ActiveMeta,
    },
    Deflated {
        encoder: DeflateEncoder<W>,
        meta: ActiveMeta,
    },
    Poisoned,
}

struct ActiveMeta {
    name: Vec<u8>,
    lfh_offset: u64,
    data_offset: u64,
    crc: Crc,
    uncomp_size: u64,
}

/// Minimal streaming ZIP writer supporting Stored (0) and Deflate (8) entries.
pub struct MiniZipWriter<W: Write + Seek> {
    active: ActiveEntry<W>,
    entries: Vec<WrittenEntry>,
}

impl<W: Write + Seek> std::fmt::Debug for MiniZipWriter<W> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MiniZipWriter")
            .field("entries", &self.entries.len())
            .finish_non_exhaustive()
    }
}

impl<W: Write + Seek> MiniZipWriter<W> {
    /// Creates a new ZIP writer wrapping `writer`.
    pub const fn new(writer: W) -> Self {
        Self {
            active: ActiveEntry::None(writer),
            entries: Vec::new(),
        }
    }

    /// Starts a new archive entry, finishing any previously open entry.
    pub fn start_file(&mut self, name: impl AsRef<str>, deflate: bool) -> io::Result<()> {
        let mut writer = self.finish_active()?;
        let name_bytes = name.as_ref().as_bytes().to_vec();
        let name_len = u16::try_from(name_bytes.len()).map_err(|_| bad_data("zip_name_len"))?;
        let method = if deflate {
            METHOD_DEFLATED
        } else {
            METHOD_STORED
        };
        let lfh_offset = writer.stream_position()?;
        let mut lfh = [0_u8; 30];
        write_u32_le(&mut lfh, 0, SIG_LFH);
        write_u16_le(&mut lfh, 4, 20);
        write_u16_le(&mut lfh, 8, method);
        write_u16_le(&mut lfh, 26, name_len);
        writer.write_all(&lfh)?;
        writer.write_all(&name_bytes)?;
        let data_offset = writer.stream_position()?;
        let meta = ActiveMeta {
            name: name_bytes,
            lfh_offset,
            data_offset,
            crc: Crc::new(),
            uncomp_size: 0,
        };
        self.active = if deflate {
            ActiveEntry::Deflated {
                encoder: DeflateEncoder::new(writer, Compression::default()),
                meta,
            }
        } else {
            ActiveEntry::Stored { writer, meta }
        };
        Ok(())
    }

    fn finish_active(&mut self) -> io::Result<W> {
        let prev = std::mem::replace(&mut self.active, ActiveEntry::Poisoned);
        let (mut writer, meta, method) = match prev {
            ActiveEntry::None(w) => return Ok(w),
            ActiveEntry::Stored { writer, meta } => (writer, meta, METHOD_STORED),
            ActiveEntry::Deflated { encoder, meta } => (encoder.finish()?, meta, METHOD_DEFLATED),
            ActiveEntry::Poisoned => return Err(bad_data("zip_writer_poisoned")),
        };
        let end_offset = writer.stream_position()?;
        let comp_u64 = end_offset.saturating_sub(meta.data_offset);
        let comp_size = u32::try_from(comp_u64).map_err(|_| bad_data("zip_entry_too_large"))?;
        let uncomp_size =
            u32::try_from(meta.uncomp_size).map_err(|_| bad_data("zip_entry_too_large"))?;
        let lfh_offset =
            u32::try_from(meta.lfh_offset).map_err(|_| bad_data("zip_archive_too_large"))?;
        let crc32 = meta.crc.sum();

        let mut patch = [0_u8; 12];
        write_u32_le(&mut patch, 0, crc32);
        write_u32_le(&mut patch, 4, comp_size);
        write_u32_le(&mut patch, 8, uncomp_size);
        writer.seek(SeekFrom::Start(meta.lfh_offset + 14))?;
        writer.write_all(&patch)?;
        writer.seek(SeekFrom::Start(end_offset))?;

        self.entries.push(WrittenEntry {
            name: meta.name,
            method,
            crc32,
            comp_size,
            uncomp_size,
            lfh_offset,
        });
        Ok(writer)
    }

    /// Finalizes the Central Directory and EOCD record, returning the underlying writer.
    pub fn finish(mut self) -> io::Result<W> {
        let mut writer = self.finish_active()?;
        let cd_start = writer.stream_position()?;
        let cd_off32 = u32::try_from(cd_start).map_err(|_| bad_data("zip_cd_offset"))?;
        let count16 = u16::try_from(self.entries.len()).map_err(|_| bad_data("zip_entry_count"))?;

        for e in &self.entries {
            let name_len = u16::try_from(e.name.len()).map_err(|_| bad_data("zip_name_len"))?;
            let mut cdh = [0_u8; 46];
            write_u32_le(&mut cdh, 0, SIG_CDH);
            write_u16_le(&mut cdh, 4, 20);
            write_u16_le(&mut cdh, 6, 20);
            write_u16_le(&mut cdh, 10, e.method);
            write_u32_le(&mut cdh, 16, e.crc32);
            write_u32_le(&mut cdh, 20, e.comp_size);
            write_u32_le(&mut cdh, 24, e.uncomp_size);
            write_u16_le(&mut cdh, 28, name_len);
            write_u32_le(&mut cdh, 42, e.lfh_offset);
            writer.write_all(&cdh)?;
            writer.write_all(&e.name)?;
        }

        let cd_end = writer.stream_position()?;
        let cd_size32 =
            u32::try_from(cd_end.saturating_sub(cd_start)).map_err(|_| bad_data("zip_cd_size"))?;
        let mut eocd = [0_u8; 22];
        write_u32_le(&mut eocd, 0, SIG_EOCD);
        write_u16_le(&mut eocd, 8, count16);
        write_u16_le(&mut eocd, 10, count16);
        write_u32_le(&mut eocd, 12, cd_size32);
        write_u32_le(&mut eocd, 16, cd_off32);
        writer.write_all(&eocd)?;
        writer.flush()?;
        Ok(writer)
    }
}

impl<W: Write + Seek> Write for MiniZipWriter<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match &mut self.active {
            ActiveEntry::Stored { writer, meta } => {
                let n = writer.write(buf)?;
                if let Some(written) = buf.get(..n) {
                    meta.crc.update(written);
                }
                meta.uncomp_size = meta
                    .uncomp_size
                    .saturating_add(u64::try_from(n).unwrap_or(0));
                Ok(n)
            }
            ActiveEntry::Deflated { encoder, meta } => {
                let n = encoder.write(buf)?;
                if let Some(written) = buf.get(..n) {
                    meta.crc.update(written);
                }
                meta.uncomp_size = meta
                    .uncomp_size
                    .saturating_add(u64::try_from(n).unwrap_or(0));
                Ok(n)
            }
            ActiveEntry::None(_) | ActiveEntry::Poisoned => Err(bad_data("zip_no_active_entry")),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match &mut self.active {
            ActiveEntry::Stored { writer, .. } => writer.flush(),
            ActiveEntry::Deflated { encoder, .. } => encoder.flush(),
            ActiveEntry::None(w) => w.flush(),
            ActiveEntry::Poisoned => Err(bad_data("zip_writer_poisoned")),
        }
    }
}

fn write_u16_le(buf: &mut [u8], off: usize, val: u16) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(2)) {
        dst.copy_from_slice(&val.to_le_bytes());
    }
}

fn write_u32_le(buf: &mut [u8], off: usize, val: u32) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(4)) {
        dst.copy_from_slice(&val.to_le_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn roundtrips_stored_and_deflated_entries_and_checks_crc() -> TestResult {
        let mut buf = Vec::new();
        {
            let mut zw = MiniZipWriter::new(Cursor::new(&mut buf));
            zw.start_file("a.txt", false)?;
            zw.write_all(b"hello stored")?;
            zw.start_file("dir/b.txt", true)?;
            zw.write_all(b"hello deflated repeated repeated repeated")?;
            zw.finish()?;
        }
        let mut ar = MiniZipArchive::new(Cursor::new(&buf))?;
        assert_eq!(ar.len(), 2);
        assert_eq!(ar.read_by_name_bounded("a.txt", 64)?, b"hello stored");
        assert_eq!(
            ar.read_by_name_bounded("dir/b.txt", 128)?,
            b"hello deflated repeated repeated repeated"
        );
        // Corrupt a stored byte and verify CRC mismatch fails closed.
        let pos = buf
            .windows(12)
            .position(|w| w == b"hello stored")
            .ok_or("stored payload missing")?;
        if let Some(b) = buf.get_mut(pos) {
            *b ^= 0xff;
        }
        let mut bad = MiniZipArchive::new(Cursor::new(&buf))?;
        assert!(bad.read_by_name_bounded("a.txt", 64).is_err());
        Ok(())
    }

    #[test]
    fn enclosed_name_rejects_traversal_and_absolute_paths() {
        let mk = |name: &str| ZipEntryMeta {
            name: name.to_owned(),
            method: 0,
            crc32: 0,
            comp_size: 0,
            uncomp_size: 0,
            local_header_offset: 0,
            is_symlink: false,
        };
        assert_eq!(
            mk("attachments/a.png").enclosed_name(),
            Some(PathBuf::from("attachments/a.png"))
        );
        assert!(mk("../escape").enclosed_name().is_none());
        assert!(mk("/etc/passwd").enclosed_name().is_none());
        assert!(mk("C:\\win\\file").enclosed_name().is_none());
        assert!(mk("a\0b").enclosed_name().is_none());
    }

    fn build_single_zip(name: &str, data: &[u8], deflate: bool) -> io::Result<Vec<u8>> {
        let mut buf = Vec::new();
        let mut zw = MiniZipWriter::new(Cursor::new(&mut buf));
        zw.start_file(name, deflate)?;
        zw.write_all(data)?;
        zw.finish()?;
        Ok(buf)
    }

    fn patch_first_cdh(
        buf: &mut [u8],
        crc32: Option<u32>,
        comp_size: Option<u32>,
        uncomp_size: Option<u32>,
    ) -> Result<(), &'static str> {
        let sig = SIG_CDH.to_le_bytes();
        let off = buf.windows(4).position(|w| w == sig).ok_or("cdh_missing")?;
        if let Some(v) = crc32 {
            write_u32_le(buf, off + 16, v);
        }
        if let Some(v) = comp_size {
            write_u32_le(buf, off + 20, v);
        }
        if let Some(v) = uncomp_size {
            write_u32_le(buf, off + 24, v);
        }
        Ok(())
    }

    #[test]
    fn rejects_stored_size_mismatch_and_truncated_stored_entry() -> TestResult {
        let base = build_single_zip("a.txt", b"hello stored world", false)?;

        let mut bad_comp = base.clone();
        patch_first_cdh(&mut bad_comp, None, Some(17), None)?;
        let mut ar = MiniZipArchive::new(Cursor::new(&bad_comp))?;
        assert!(ar.read_by_name_bounded("a.txt", 64).is_err());
        assert!(ar.read_by_name_bounded("a.txt", 5).is_err());

        let mut truncated = base;
        patch_first_cdh(&mut truncated, None, Some(512), Some(512))?;
        let mut ar_trunc = MiniZipArchive::new(Cursor::new(&truncated))?;
        assert!(ar_trunc.read_by_name_bounded("a.txt", 1024).is_err());
        let avail = truncated.len().saturating_sub(35);
        assert!(ar_trunc.read_by_name_bounded("a.txt", avail).is_err());
        Ok(())
    }

    #[test]
    fn enforces_crc32_at_exact_max_bytes_for_stored_and_deflated() -> TestResult {
        let s_payload = b"exact-len-12";
        let d_payload = b"deflated-exact-length-payload!";
        let mut s_zip = build_single_zip("s.txt", s_payload, false)?;
        let mut d_zip = build_single_zip("d.txt", d_payload, true)?;

        let mut s_ar = MiniZipArchive::new(Cursor::new(&s_zip))?;
        assert_eq!(
            s_ar.read_by_name_bounded("s.txt", s_payload.len())?,
            s_payload
        );
        let mut d_ar = MiniZipArchive::new(Cursor::new(&d_zip))?;
        assert_eq!(
            d_ar.read_by_name_bounded("d.txt", d_payload.len())?,
            d_payload
        );

        let s_crc = s_ar.entry_meta(0).ok_or("missing s")?.crc32;
        let d_crc = d_ar.entry_meta(0).ok_or("missing d")?.crc32;
        patch_first_cdh(&mut s_zip, Some(s_crc ^ 1), None, None)?;
        patch_first_cdh(&mut d_zip, Some(d_crc ^ 1), None, None)?;

        let mut s_bad = MiniZipArchive::new(Cursor::new(&s_zip))?;
        assert!(
            s_bad
                .read_by_name_bounded("s.txt", s_payload.len())
                .is_err()
        );
        let mut d_bad = MiniZipArchive::new(Cursor::new(&d_zip))?;
        assert!(
            d_bad
                .read_by_name_bounded("d.txt", d_payload.len())
                .is_err()
        );
        Ok(())
    }

    #[test]
    fn rejects_deflated_size_mismatch_and_stream_exceeding_uncomp_size() -> TestResult {
        let payload = b"deflated payload of 32 bytes!!!!";
        let base = build_single_zip("d.txt", payload, true)?;

        let mut declared_larger = base.clone();
        patch_first_cdh(&mut declared_larger, None, None, Some(64))?;
        let mut ar_larger = MiniZipArchive::new(Cursor::new(&declared_larger))?;
        assert!(ar_larger.read_by_name_bounded("d.txt", 128).is_err());
        assert!(
            ar_larger
                .read_by_name_bounded("d.txt", payload.len())
                .is_err()
        );

        let mut declared_smaller = base.clone();
        patch_first_cdh(&mut declared_smaller, None, None, Some(16))?;
        let mut ar_smaller = MiniZipArchive::new(Cursor::new(&declared_smaller))?;
        assert!(ar_smaller.read_by_name_bounded("d.txt", 16).is_err());
        assert!(ar_smaller.read_by_name_bounded("d.txt", 20).is_err());
        assert!(ar_smaller.read_by_name_bounded("d.txt", 64).is_err());

        let mut trunc_comp = base;
        patch_first_cdh(&mut trunc_comp, None, Some(2), None)?;
        let mut ar_trunc = MiniZipArchive::new(Cursor::new(&trunc_comp))?;
        assert!(ar_trunc.read_by_name_bounded("d.txt", 64).is_err());
        Ok(())
    }

    #[test]
    fn allows_valid_capped_prefix_reads_and_edge_cases() -> TestResult {
        let s_payload = b"0123456789abcdef";
        let d_payload = b"repeated prefix test repeated prefix test";
        let mut s_zip = build_single_zip("s.txt", s_payload, false)?;
        let d_zip = build_single_zip("d.txt", d_payload, true)?;

        let mut s_ar = MiniZipArchive::new(Cursor::new(&s_zip))?;
        assert_eq!(s_ar.read_by_name_bounded("s.txt", 8)?, b"01234567");
        assert_eq!(s_ar.read_by_name_bounded("s.txt", 0)?, b"");
        assert_eq!(s_ar.read_by_name_bounded("s.txt", usize::MAX)?, s_payload);

        let mut d_ar = MiniZipArchive::new(Cursor::new(&d_zip))?;
        assert_eq!(d_ar.read_by_name_bounded("d.txt", 10)?, b"repeated p");
        assert_eq!(d_ar.read_by_name_bounded("d.txt", 0)?, b"");
        assert_eq!(d_ar.read_by_name_bounded("d.txt", usize::MAX)?, d_payload);

        let s_crc = s_ar.entry_meta(0).ok_or("missing s")?.crc32;
        patch_first_cdh(&mut s_zip, Some(s_crc ^ 1), None, None)?;
        let mut s_bad = MiniZipArchive::new(Cursor::new(&s_zip))?;
        assert!(s_bad.read_by_name_bounded("s.txt", usize::MAX).is_err());

        let mut empty_stored = build_single_zip("e.txt", b"", false)?;
        let empty_deflated = build_single_zip("ed.txt", b"", true)?;
        let mut empty_stored_ar = MiniZipArchive::new(Cursor::new(&empty_stored))?;
        assert_eq!(empty_stored_ar.read_by_name_bounded("e.txt", 0)?, b"");
        assert_eq!(empty_stored_ar.read_by_name_bounded("e.txt", 16)?, b"");
        let mut empty_deflated_ar = MiniZipArchive::new(Cursor::new(&empty_deflated))?;
        assert_eq!(empty_deflated_ar.read_by_name_bounded("ed.txt", 0)?, b"");
        assert_eq!(empty_deflated_ar.read_by_name_bounded("ed.txt", 16)?, b"");

        patch_first_cdh(&mut empty_stored, Some(1), None, None)?;
        let mut empty_stored_bad = MiniZipArchive::new(Cursor::new(&empty_stored))?;
        assert!(empty_stored_bad.read_by_name_bounded("e.txt", 0).is_err());
        Ok(())
    }
}

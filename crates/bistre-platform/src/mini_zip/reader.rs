//! Bounded pure-Rust ZIP reader supporting Stored (0) and Deflate (8) plus ZIP64 headers.

use std::io::{self, Read, Seek, SeekFrom};
use std::path::PathBuf;

use flate2::Crc;
use flate2::read::DeflateDecoder;

use super::{
    METHOD_DEFLATED, METHOD_STORED, SIG_CDH, SIG_EOCD, SIG_LFH, SIG_ZIP64_EOCD, SIG_ZIP64_EOCD_LOC,
    bad_data, read_u16_le, read_u32_le, read_u64_le,
};

const MAX_CD_BYTES: u64 = 64 * 1024 * 1024;
const MAX_CD_ENTRIES: usize = 65_536;
const EOCD_MIN_LEN: usize = 22;
const EOCD_MAX_SEARCH: u64 = 65_535 + 22;
const LFH_FLAG_ENCRYPTED: u16 = 0x0001;
const MIN_RATIO_CHECK_BYTES: u64 = 1024 * 1024;
const MAX_DECOMPRESSION_RATIO: u64 = 100;

/// Metadata for one entry in a [`MiniZipArchive`].
#[derive(Debug, Clone)]
pub struct ZipEntryMeta {
    pub name: String,
    pub(super) method: u16,
    pub(super) crc32: u32,
    pub(super) comp_size: u64,
    pub(super) uncomp_size: u64,
    pub(super) local_header_offset: u64,
    pub(super) is_symlink: bool,
}

impl ZipEntryMeta {
    /// Returns `true` when the Unix external file attributes mark this entry as a symlink.
    #[must_use]
    pub const fn is_symlink(&self) -> bool {
        self.is_symlink
    }

    /// Returns the declared uncompressed byte length from the Central Directory header.
    #[must_use]
    pub const fn uncompressed_size(&self) -> u64 {
        self.uncomp_size
    }

    /// Returns a confined relative path if the entry name has no traversal, control bytes,
    /// drive prefix, or root.
    #[must_use]
    pub fn enclosed_name(&self) -> Option<PathBuf> {
        if self.name.is_empty() || self.name.bytes().any(|b| b < 0x20 || b == 0x7f) {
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
    file_len: u64,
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
        let cd_end = cd_offset
            .checked_add(cd_size)
            .ok_or_else(|| bad_data("zip_cd_overflow"))?;
        if cd_end > file_len {
            return Err(bad_data("zip_cd_oob"));
        }
        let cd_len = usize::try_from(cd_size).map_err(|_| bad_data("zip_cd_overflow"))?;
        reader.seek(SeekFrom::Start(cd_offset))?;
        let mut cd_buf = vec![0_u8; cd_len];
        reader.read_exact(&mut cd_buf)?;
        let entries = parse_central_directory(&cd_buf, entry_count)?;
        Ok(Self {
            reader,
            file_len,
            entries,
        })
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
    /// rejects decompression-ratio bombs, encrypted entries, stored size mismatches, and streams
    /// exceeding their declared uncompressed size.
    pub fn read_entry_bounded(&mut self, index: usize, max_bytes: usize) -> io::Result<Vec<u8>> {
        let entry = self
            .entries
            .get(index)
            .ok_or_else(|| bad_data("zip_index_oob"))?
            .clone();
        self.seek_to_entry_data(&entry)?;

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
                if entry.comp_size == 0 && entry.uncomp_size > 0 {
                    return Err(bad_data("zip_empty_deflate"));
                }
                let ratio_cap = max_allowed_deflate_bytes(entry.comp_size);
                let hard_cap = probe_cap.min(ratio_cap.saturating_add(1));
                DeflateDecoder::new(compressed)
                    .take(hard_cap)
                    .read_to_end(&mut out)?;
                let out_u64 =
                    u64::try_from(out.len()).map_err(|_| bad_data("zip_size_overflow"))?;
                if out_u64 > ratio_cap {
                    return Err(bad_data("zip_decompression_ratio_exceeded"));
                }
            }
            _ => return Err(bad_data("zip_unsupported_method")),
        }
        verify_entry_output(&entry, &mut out, max_bytes, cap)?;
        Ok(out)
    }

    fn seek_to_entry_data(&mut self, entry: &ZipEntryMeta) -> io::Result<()> {
        self.reader
            .seek(SeekFrom::Start(entry.local_header_offset))?;
        let mut lfh = [0_u8; 30];
        self.reader.read_exact(&mut lfh)?;
        if read_u32_le(&lfh, 0)? != SIG_LFH {
            return Err(bad_data("zip_bad_lfh"));
        }
        let flags = read_u16_le(&lfh, 6)?;
        if (flags & LFH_FLAG_ENCRYPTED) != 0 {
            return Err(bad_data("zip_encrypted_unsupported"));
        }
        let name_len = u64::from(read_u16_le(&lfh, 26)?);
        let extra_len = u64::from(read_u16_le(&lfh, 28)?);
        let data_start = entry
            .local_header_offset
            .checked_add(30)
            .and_then(|v| v.checked_add(name_len))
            .and_then(|v| v.checked_add(extra_len))
            .ok_or_else(|| bad_data("zip_lfh_skip"))?;
        if data_start > self.file_len {
            return Err(bad_data("zip_lfh_oob"));
        }
        self.reader.seek(SeekFrom::Start(data_start))?;
        Ok(())
    }

    /// Reads up to `max_bytes` of uncompressed data from the named entry.
    pub fn read_by_name_bounded(&mut self, name: &str, max_bytes: usize) -> io::Result<Vec<u8>> {
        let idx = self
            .find_index(name)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "zip_entry_not_found"))?;
        self.read_entry_bounded(idx, max_bytes)
    }
}

fn max_allowed_deflate_bytes(comp_size: u64) -> u64 {
    let ratio_limit = comp_size.max(1).saturating_mul(MAX_DECOMPRESSION_RATIO);
    MIN_RATIO_CHECK_BYTES.max(ratio_limit)
}

fn verify_entry_output(
    entry: &ZipEntryMeta,
    out: &mut Vec<u8>,
    max_bytes: usize,
    cap: u64,
) -> io::Result<()> {
    if out.len() > max_bytes {
        if entry.uncomp_size <= cap {
            return Err(bad_data("zip_size_mismatch"));
        }
        out.truncate(max_bytes);
        return Ok(());
    }
    let actual_len = u64::try_from(out.len()).map_err(|_| bad_data("zip_size_overflow"))?;
    if actual_len != entry.uncomp_size {
        return Err(bad_data("zip_size_mismatch"));
    }
    let mut crc = Crc::new();
    crc.update(out);
    if crc.sum() != entry.crc32 {
        return Err(bad_data("zip_crc_mismatch"));
    }
    Ok(())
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

        let name_start = off
            .checked_add(46)
            .ok_or_else(|| bad_data("zip_cd_name_oob"))?;
        let name_end = name_start
            .checked_add(name_len)
            .ok_or_else(|| bad_data("zip_cd_name_oob"))?;
        let extra_end = name_end
            .checked_add(extra_len)
            .ok_or_else(|| bad_data("zip_cd_extra_oob"))?;
        let next_off = extra_end
            .checked_add(comment_len)
            .ok_or_else(|| bad_data("zip_cd_comment_oob"))?;
        if next_off > cd.len() {
            return Err(bad_data("zip_cd_comment_oob"));
        }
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
        let name = std::str::from_utf8(name_bytes)
            .map_err(|_| bad_data("zip_name_non_utf8"))?
            .to_owned();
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
    if entries.len() != expected {
        return Err(bad_data("zip_cd_truncated"));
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
    Err(bad_data("zip64_extra_missing"))
}

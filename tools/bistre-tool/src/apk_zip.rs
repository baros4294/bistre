//! Minimal pure-Rust ZIP central-directory reader for APK ELF verification.
//!
//! Supports Stored (method 0), Deflate (method 8 via `flate2`), and ZIP64 headers/extra fields
//! with bounded reads and CRC32 verification.

use std::fs::File;
use std::io::{self, Read as _, Seek as _, SeekFrom};

use flate2::Crc;
use flate2::read::DeflateDecoder;

const SIG_LFH: u32 = 0x0403_4b50;
const SIG_CDH: u32 = 0x0201_4b50;
const SIG_EOCD: u32 = 0x0605_4b50;
const SIG_ZIP64_EOCD_LOC: u32 = 0x0706_4b50;
const SIG_ZIP64_EOCD: u32 = 0x0606_4b50;

const METHOD_STORED: u16 = 0;
const METHOD_DEFLATED: u16 = 8;

const EOCD_MIN_LEN: usize = 22;
const EOCD_MAX_SEARCH: u64 = 65_535 + 22;
const MAX_CD_BYTES: u64 = 64 * 1024 * 1024;
const MAX_CD_ENTRIES: usize = 65_536;
const MAX_ENTRY_BYTES: u64 = 256 * 1024 * 1024;

/// Central-directory metadata for one ZIP entry.
pub(crate) struct ZipEntry {
    pub(crate) name: String,
    method: u16,
    crc32: u32,
    comp_size: u64,
    pub(crate) uncomp_size: u64,
    local_header_offset: u64,
}

fn zip_err(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

fn read_u16_le(bytes: &[u8], off: usize) -> Option<u16> {
    let slice = bytes.get(off..off.checked_add(2)?)?;
    match <[u8; 2]>::try_from(slice) {
        Ok(arr) => Some(u16::from_le_bytes(arr)),
        Err(_) => None,
    }
}

fn read_u32_le(bytes: &[u8], off: usize) -> Option<u32> {
    let slice = bytes.get(off..off.checked_add(4)?)?;
    match <[u8; 4]>::try_from(slice) {
        Ok(arr) => Some(u32::from_le_bytes(arr)),
        Err(_) => None,
    }
}

fn read_u64_le(bytes: &[u8], off: usize) -> Option<u64> {
    let slice = bytes.get(off..off.checked_add(8)?)?;
    match <[u8; 8]>::try_from(slice) {
        Ok(arr) => Some(u64::from_le_bytes(arr)),
        Err(_) => None,
    }
}

fn locate_central_directory(file: &mut File, file_len: u64) -> io::Result<(u64, u64, usize)> {
    if file_len < EOCD_MIN_LEN as u64 {
        return Err(zip_err("archive too small for EOCD"));
    }
    let search_len = file_len.min(EOCD_MAX_SEARCH);
    let search_start = file_len.saturating_sub(search_len);
    file.seek(SeekFrom::Start(search_start))?;
    let buf_len = usize::try_from(search_len).map_err(|_| zip_err("EOCD search overflow"))?;
    let mut tail = vec![0_u8; buf_len];
    file.read_exact(&mut tail)?;

    let mut pos = tail.len().saturating_sub(EOCD_MIN_LEN);
    let eocd_rel = loop {
        if read_u32_le(&tail, pos) == Some(SIG_EOCD) {
            let comment_len = usize::from(read_u16_le(&tail, pos + 20).unwrap_or(u16::MAX));
            if pos
                .checked_add(EOCD_MIN_LEN)
                .and_then(|v| v.checked_add(comment_len))
                == Some(tail.len())
            {
                break pos;
            }
        }
        if pos == 0 {
            return Err(zip_err("EOCD signature not found"));
        }
        pos -= 1;
    };

    let entries16 = read_u16_le(&tail, eocd_rel + 10).ok_or_else(|| zip_err("truncated EOCD"))?;
    let cd_size32 = read_u32_le(&tail, eocd_rel + 12).ok_or_else(|| zip_err("truncated EOCD"))?;
    let cd_off32 = read_u32_le(&tail, eocd_rel + 16).ok_or_else(|| zip_err("truncated EOCD"))?;
    let eocd_abs = search_start
        .checked_add(u64::try_from(eocd_rel).map_err(|_| zip_err("EOCD offset overflow"))?)
        .ok_or_else(|| zip_err("EOCD offset overflow"))?;

    if entries16 == u16::MAX || cd_size32 == u32::MAX || cd_off32 == u32::MAX {
        return read_zip64_eocd(file, eocd_abs);
    }
    Ok((
        u64::from(cd_off32),
        u64::from(cd_size32),
        usize::from(entries16),
    ))
}

fn read_zip64_eocd(file: &mut File, eocd_abs: u64) -> io::Result<(u64, u64, usize)> {
    let loc_off = eocd_abs
        .checked_sub(20)
        .ok_or_else(|| zip_err("missing ZIP64 EOCD locator"))?;
    file.seek(SeekFrom::Start(loc_off))?;
    let mut loc = [0_u8; 20];
    file.read_exact(&mut loc)?;
    if read_u32_le(&loc, 0) != Some(SIG_ZIP64_EOCD_LOC) {
        return Err(zip_err("invalid ZIP64 EOCD locator"));
    }
    let z64_off = read_u64_le(&loc, 8).ok_or_else(|| zip_err("truncated ZIP64 locator"))?;
    file.seek(SeekFrom::Start(z64_off))?;
    let mut z64 = [0_u8; 56];
    file.read_exact(&mut z64)?;
    if read_u32_le(&z64, 0) != Some(SIG_ZIP64_EOCD) {
        return Err(zip_err("invalid ZIP64 EOCD record"));
    }
    let entries_u64 = read_u64_le(&z64, 32).ok_or_else(|| zip_err("truncated ZIP64 EOCD"))?;
    let entries =
        usize::try_from(entries_u64).map_err(|_| zip_err("ZIP64 entry count overflow"))?;
    let cd_size = read_u64_le(&z64, 40).ok_or_else(|| zip_err("truncated ZIP64 EOCD"))?;
    let cd_off = read_u64_le(&z64, 48).ok_or_else(|| zip_err("truncated ZIP64 EOCD"))?;
    Ok((cd_off, cd_size, entries))
}

fn apply_zip64_extra(
    extra: &[u8],
    uncomp_size: &mut u64,
    comp_size: &mut u64,
    local_header_offset: &mut u64,
) -> io::Result<()> {
    let sentinel = u64::from(u32::MAX);
    if *uncomp_size != sentinel && *comp_size != sentinel && *local_header_offset != sentinel {
        return Ok(());
    }
    let mut pos = 0_usize;
    while pos.checked_add(4).is_some_and(|end| end <= extra.len()) {
        let header_id = read_u16_le(extra, pos).ok_or_else(|| zip_err("truncated extra field"))?;
        let field_len = usize::from(
            read_u16_le(extra, pos + 2).ok_or_else(|| zip_err("truncated extra field"))?,
        );
        let data_start = pos + 4;
        let data_end = data_start
            .checked_add(field_len)
            .ok_or_else(|| zip_err("extra field length overflow"))?;
        if data_end > extra.len() {
            return Err(zip_err("extra field out of bounds"));
        }
        if header_id == 0x0001 {
            let field = extra
                .get(data_start..data_end)
                .ok_or_else(|| zip_err("ZIP64 extra field out of bounds"))?;
            let mut fpos = 0_usize;
            if *uncomp_size == sentinel {
                *uncomp_size =
                    read_u64_le(field, fpos).ok_or_else(|| zip_err("truncated ZIP64"))?;
                fpos += 8;
            }
            if *comp_size == sentinel {
                *comp_size = read_u64_le(field, fpos).ok_or_else(|| zip_err("truncated ZIP64"))?;
                fpos += 8;
            }
            if *local_header_offset == sentinel {
                *local_header_offset =
                    read_u64_le(field, fpos).ok_or_else(|| zip_err("truncated ZIP64"))?;
            }
            return Ok(());
        }
        pos = data_end;
    }
    Ok(())
}

fn parse_central_directory(cd: &[u8], expected: usize) -> io::Result<Vec<ZipEntry>> {
    let mut entries = Vec::with_capacity(expected.min(1024));
    let mut off = 0_usize;
    while off < cd.len() && entries.len() < expected {
        if read_u32_le(cd, off) != Some(SIG_CDH) {
            return Err(zip_err("invalid central directory header"));
        }
        let method = read_u16_le(cd, off + 10).ok_or_else(|| zip_err("truncated CDH"))?;
        let crc32 = read_u32_le(cd, off + 16).ok_or_else(|| zip_err("truncated CDH"))?;
        let mut comp_size =
            u64::from(read_u32_le(cd, off + 20).ok_or_else(|| zip_err("truncated CDH"))?);
        let mut uncomp_size =
            u64::from(read_u32_le(cd, off + 24).ok_or_else(|| zip_err("truncated CDH"))?);
        let name_len =
            usize::from(read_u16_le(cd, off + 28).ok_or_else(|| zip_err("truncated CDH"))?);
        let extra_len =
            usize::from(read_u16_le(cd, off + 30).ok_or_else(|| zip_err("truncated CDH"))?);
        let comment_len =
            usize::from(read_u16_le(cd, off + 32).ok_or_else(|| zip_err("truncated CDH"))?);
        let mut local_header_offset =
            u64::from(read_u32_le(cd, off + 42).ok_or_else(|| zip_err("truncated CDH"))?);

        let name_start = off
            .checked_add(46)
            .ok_or_else(|| zip_err("CDH offset overflow"))?;
        let name_end = name_start
            .checked_add(name_len)
            .ok_or_else(|| zip_err("CDH name overflow"))?;
        let extra_end = name_end
            .checked_add(extra_len)
            .ok_or_else(|| zip_err("CDH extra overflow"))?;
        let next_off = extra_end
            .checked_add(comment_len)
            .ok_or_else(|| zip_err("CDH comment overflow"))?;
        if next_off > cd.len() {
            return Err(zip_err("truncated central directory entry"));
        }
        let name_bytes = cd
            .get(name_start..name_end)
            .ok_or_else(|| zip_err("CDH name out of bounds"))?;
        let extra_bytes = cd
            .get(name_end..extra_end)
            .ok_or_else(|| zip_err("CDH extra out of bounds"))?;
        apply_zip64_extra(
            extra_bytes,
            &mut uncomp_size,
            &mut comp_size,
            &mut local_header_offset,
        )?;
        entries.push(ZipEntry {
            name: String::from_utf8_lossy(name_bytes).into_owned(),
            method,
            crc32,
            comp_size,
            uncomp_size,
            local_header_offset,
        });
        off = next_off;
    }
    if entries.len() != expected {
        return Err(zip_err("central directory truncated"));
    }
    Ok(entries)
}

/// Reads the ZIP Central Directory from `file`, returning `(file_len, entries)`.
pub(crate) fn read_entries(file: &mut File) -> io::Result<(u64, Vec<ZipEntry>)> {
    let file_len = file.seek(SeekFrom::End(0))?;
    let (cd_offset, cd_size, entry_count) = locate_central_directory(file, file_len)?;
    if cd_size > MAX_CD_BYTES || entry_count > MAX_CD_ENTRIES {
        return Err(zip_err("central directory exceeds safe limit"));
    }
    if cd_offset
        .checked_add(cd_size)
        .is_none_or(|end| end > file_len)
    {
        return Err(zip_err("central directory out of bounds"));
    }
    let cd_len = usize::try_from(cd_size).map_err(|_| zip_err("central directory overflow"))?;
    file.seek(SeekFrom::Start(cd_offset))?;
    let mut cd_buf = vec![0_u8; cd_len];
    file.read_exact(&mut cd_buf)?;
    let entries = parse_central_directory(&cd_buf, entry_count)?;
    Ok((file_len, entries))
}

/// Reads and decompresses one Stored or Deflated entry, verifying size and CRC32.
pub(crate) fn read_entry(file: &mut File, file_len: u64, entry: &ZipEntry) -> io::Result<Vec<u8>> {
    if entry
        .local_header_offset
        .checked_add(30)
        .is_none_or(|end| end > file_len)
    {
        return Err(zip_err("local file header out of bounds"));
    }
    file.seek(SeekFrom::Start(entry.local_header_offset))?;
    let mut lfh = [0_u8; 30];
    file.read_exact(&mut lfh)?;
    if read_u32_le(&lfh, 0) != Some(SIG_LFH) {
        return Err(zip_err("invalid local file header"));
    }
    let name_len = u64::from(read_u16_le(&lfh, 26).ok_or_else(|| zip_err("truncated LFH"))?);
    let extra_len = u64::from(read_u16_le(&lfh, 28).ok_or_else(|| zip_err("truncated LFH"))?);
    let data_start = entry
        .local_header_offset
        .checked_add(30)
        .and_then(|v| v.checked_add(name_len))
        .and_then(|v| v.checked_add(extra_len))
        .ok_or_else(|| zip_err("data offset overflow"))?;
    if data_start
        .checked_add(entry.comp_size)
        .is_none_or(|end| end > file_len)
    {
        return Err(zip_err("compressed payload out of bounds"));
    }
    if entry.uncomp_size > MAX_ENTRY_BYTES {
        return Err(zip_err("entry exceeds maximum size"));
    }
    file.seek(SeekFrom::Start(data_start))?;

    let mut out = Vec::new();
    match entry.method {
        METHOD_STORED => {
            if entry.comp_size != entry.uncomp_size {
                return Err(zip_err("stored entry size mismatch"));
            }
            let len = usize::try_from(entry.comp_size).map_err(|_| zip_err("size overflow"))?;
            out.resize(len, 0);
            file.read_exact(&mut out)?;
        }
        METHOD_DEFLATED => {
            let compressed = file.take(entry.comp_size);
            DeflateDecoder::new(compressed)
                .take(MAX_ENTRY_BYTES.saturating_add(1))
                .read_to_end(&mut out)?;
            if u64::try_from(out.len()).unwrap_or(u64::MAX) > MAX_ENTRY_BYTES {
                return Err(zip_err("decompressed entry exceeds maximum size"));
            }
        }
        _ => return Err(zip_err("unsupported compression method")),
    }
    if u64::try_from(out.len()).unwrap_or(u64::MAX) != entry.uncomp_size {
        return Err(zip_err("decompressed size mismatch"));
    }
    let mut crc = Crc::new();
    crc.update(&out);
    if crc.sum() != entry.crc32 {
        return Err(zip_err("CRC32 mismatch"));
    }
    Ok(out)
}

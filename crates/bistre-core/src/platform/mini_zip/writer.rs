//! Minimal streaming ZIP writer supporting Stored (0) and Deflate (8) entries.

use std::io::{self, Seek, SeekFrom, Write};

use flate2::write::DeflateEncoder;
use flate2::{Compression, Crc};

use super::{
    METHOD_DEFLATED, METHOD_STORED, SIG_CDH, SIG_EOCD, SIG_LFH, bad_data, write_u16_le,
    write_u32_le,
};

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

//! Plain text from Office (`.docx`/`.xlsx`/`.pptx`/`.odt`/`.ods`/`.odp`) and PDF documents.
//!
//! Stream-caps ZIP reads, XLSX `sharedStrings.xml` totals, PDF `/FlateDecode` inflation,
//! `ToUnicode` maps, and output bytes so expansion bombs never exhaust RAM (`D2-01`).

use std::{collections::HashMap, io::Read as _};

use bistre_protocol::{BistreError, BistreResult};

use crate::attachments::{
    MAX_EXTRACTED_TEXT_BYTES, MAX_OFFICE_ZIP_BYTES, MAX_OFFICE_ZIP_ENTRIES, decode_utf16be,
    finalize_extracted_text, inflate_zlib_bounded, parse_hex_bytes, push_bounded,
};
use crate::web_tools::decode_html_entities;

const MAX_OFFICE_PART_BYTES: usize = 2 * 1024 * 1024;
const MAX_SHARED_STRINGS_COUNT: usize = 65_536;
const MAX_SHARED_STRINGS_BYTES: usize = 2 * 1024 * 1024;
const MAX_SINGLE_SHARED_STRING_BYTES: usize = 64 * 1024;
const OUTPUT_STOP_BUDGET: usize = MAX_EXTRACTED_TEXT_BYTES + 1;
const MAX_PDF_CMAP_ENTRIES: usize = 4_096;

/// Pure-Rust ZIP+XML text extraction for Office & `OpenDocument` formats (`.docx`, `.dotx`,
/// `.xlsx`, `.pptx`, `.odt`, `.ods`, `.odp`). Zip-bomb and `sharedStrings` expansion bounded
/// (`<= 4 MiB` XML read, `<= 256` entries, output `<= MAX_EXTRACTED_TEXT_BYTES + 64`).
pub fn extract_office_text(bytes: &[u8], ext: &str) -> Option<String> {
    let Ok(mut archive) = zip::ZipArchive::new(std::io::Cursor::new(bytes)) else {
        tracing::warn!(ext, "office document is not a readable zip");
        return None;
    };
    let (mut total, mut out) = (0_usize, String::new());
    match ext {
        "docx" | "dotx" | "odt" | "ods" | "odp" => {
            let (part, tags): (&str, &[&str]) = if ext.starts_with('d') {
                ("word/document.xml", &["/w:p", "w:br", "/w:tr"])
            } else {
                (
                    "content.xml",
                    &["/text:p", "/table:table-row", "text:line-break"],
                )
            };
            if let Some(xml) = read_xml_part(&mut archive, part, &mut total) {
                append_xml_text(&xml, tags, &mut out, OUTPUT_STOP_BUDGET);
            }
        }
        "xlsx" => {
            let shared = read_xml_part(&mut archive, "xl/sharedStrings.xml", &mut total)
                .map_or_default(|xml| parse_xlsx_shared_strings(&xml));
            extract_zip_parts(
                &mut archive,
                ("xl/worksheets/sheet", "Sheet"),
                (&mut total, &mut out),
                |xml, dst| {
                    for part in xml.split("<row").skip(1) {
                        if let Some((r, _)) = part.split_once("</row>") {
                            append_xlsx_row(r, &shared, dst);
                        }
                    }
                },
            );
        }
        "pptx" => extract_zip_parts(
            &mut archive,
            ("ppt/slides/slide", "Slide"),
            (&mut total, &mut out),
            |xml, dst| append_xml_text(xml, &["/a:p", "/p:txBody"], dst, OUTPUT_STOP_BUDGET),
        ),
        _ => return None,
    }
    finalize_extracted_text(&out)
}

/// Pure-Rust bounded PDF text extraction handling uncompressed and `/FlateDecode` streams,
/// `BT ... ET` text operators (`Tj`, `TJ`, `'`, `"`, `T*`, `Td`, `TD`), literal escapes, hex
/// strings, and `ToUnicode` maps. Fails closed on encrypted, corrupt, or truncated PDFs.
pub fn extract_pdf_text(bytes: &[u8]) -> BistreResult<String> {
    let head = bytes.get(..bytes.len().min(1024)).unwrap_or(bytes);
    if find_bytes(head, b"%PDF-").is_none() {
        return Err(pdf_err("pdf_invalid_header"));
    }
    if find_bytes(bytes, b"%%EOF").is_none() {
        return Err(pdf_err("pdf_truncated"));
    }
    let (streams, had_corrupt) = scan_pdf_streams(bytes)?;
    let mut cmap = HashMap::new();
    for s in &streams {
        parse_pdf_cmap(s, &mut cmap);
    }
    let mut out = String::new();
    for s in &streams {
        if out.len() < OUTPUT_STOP_BUDGET && find_bytes(s, b"begincmap").is_none() {
            extract_pdf_stream_text(s, &cmap, &mut out);
        }
    }
    match finalize_extracted_text(&out) {
        Some(text) => Ok(text),
        None if had_corrupt => Err(pdf_err("pdf_corrupt_stream")),
        None => Err(pdf_err("pdf_no_text")),
    }
}

fn pdf_err(detail: &'static str) -> BistreError {
    crate::tool_spill::err_invalid(detail)
}

fn read_xml_part(
    archive: &mut zip::ZipArchive<std::io::Cursor<&[u8]>>,
    name: &str,
    total_read: &mut usize,
) -> Option<String> {
    let Ok(mut file) = archive.by_name(name) else {
        return None;
    };
    let rem = MAX_OFFICE_ZIP_BYTES
        .saturating_sub(*total_read)
        .min(MAX_OFFICE_PART_BYTES);
    let mut buf = Vec::new();
    let cap = u64::try_from(rem).unwrap_or(0);
    if cap == 0 || (&mut file).take(cap).read_to_end(&mut buf).is_err() {
        return None;
    }
    *total_read = total_read.saturating_add(buf.len());
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn extract_zip_parts(
    archive: &mut zip::ZipArchive<std::io::Cursor<&[u8]>>,
    (prefix, label): (&str, &str),
    (total_read, out): (&mut usize, &mut String),
    mut render: impl FnMut(&str, &mut String),
) {
    let mut parts: Vec<String> = archive
        .file_names()
        .take(MAX_OFFICE_ZIP_ENTRIES)
        .filter_map(|r| match r {
            Ok(n) if n.starts_with(prefix) && n.ends_with(".xml") => Some(n.into_owned()),
            _ => None,
        })
        .collect();
    bistre_protocol::sort_by_thin(&mut parts, &mut |a, b| {
        let parse_num = |s: &str| {
            s.trim_start_matches(prefix)
                .trim_end_matches(".xml")
                .parse::<u32>()
                .unwrap_or(u32::MAX)
        };
        (parse_num(a), a.as_str()).cmp(&(parse_num(b), b.as_str()))
    });
    for (idx, part) in parts.iter().enumerate() {
        if out.len() >= OUTPUT_STOP_BUDGET {
            break;
        }
        if let Some(xml) = read_xml_part(archive, part, total_read) {
            let sep = if idx > 0 { "\n\n" } else { "" };
            let hdr = format!("{sep}--- {label} {} ---\n", idx + 1);
            let _more = push_bounded(out, &hdr, OUTPUT_STOP_BUDGET);
            render(&xml, out);
        }
    }
}

fn append_xml_text(xml: &str, break_tags: &[&str], out: &mut String, max_bytes: usize) {
    let mut rest = xml;
    while out.len() < max_bytes
        && let Some((text, after_lt)) = rest.split_once('<')
        && let Some((tag, remaining)) = after_lt.split_once('>')
    {
        if !text.is_empty() && !push_bounded(out, &decode_html_entities(text), max_bytes) {
            break;
        }
        let is_br = break_tags.iter().any(|b| {
            if b.starts_with('/') {
                tag == *b
            } else {
                tag.starts_with(b)
            }
        });
        if is_br && !out.ends_with('\n') {
            let _more = push_bounded(out, "\n", max_bytes);
        } else if tag.starts_with("w:tab") || tag == "/w:tc" {
            let _more = push_bounded(out, "\t", max_bytes);
        }
        rest = remaining;
    }
}

fn parse_xlsx_shared_strings(xml: &str) -> Vec<String> {
    let (mut strings, mut total) = (Vec::new(), 0_usize);
    let items = xml
        .split("<si")
        .skip(1)
        .take(MAX_SHARED_STRINGS_COUNT)
        .filter_map(|a| Some(a.split_once('>')?.1.split_once("</si>")?.0));
    for chunk in items {
        if total >= MAX_SHARED_STRINGS_BYTES {
            break;
        }
        let cap = MAX_SHARED_STRINGS_BYTES
            .saturating_sub(total)
            .min(MAX_SINGLE_SHARED_STRING_BYTES);
        let mut entry = String::new();
        append_xml_text(chunk, &[], &mut entry, cap);
        let trimmed = entry.trim().to_owned();
        total = total.saturating_add(trimmed.len());
        strings.push(trimmed);
    }
    strings
}

fn append_xlsx_row(row_chunk: &str, shared: &[String], out: &mut String) {
    let mut wrote = false;
    let cells = row_chunk
        .split("<c")
        .skip(1)
        .filter(|a| a.starts_with([' ', '>', '/', '\t', '\n', '\r']))
        .filter_map(|a| a.split_once('>'));
    for (open_tag, body) in cells {
        if out.len() >= OUTPUT_STOP_BUDGET
            || (wrote && !push_bounded(out, ", ", OUTPUT_STOP_BUDGET))
        {
            break;
        }
        wrote = true;
        if !open_tag.ends_with('/')
            && let Some((cell_xml, _)) = body.split_once("</c>")
        {
            let rem = OUTPUT_STOP_BUDGET.saturating_sub(out.len());
            let cell = xlsx_cell_text(open_tag, cell_xml, shared, rem);
            let _more = push_bounded(out, &cell, OUTPUT_STOP_BUDGET);
        }
    }
    if wrote {
        let _more = push_bounded(out, "\n", OUTPUT_STOP_BUDGET);
    }
}

fn xlsx_cell_text(open_tag: &str, cell_xml: &str, shared: &[String], rem: usize) -> String {
    if let Some((_, av)) = cell_xml.split_once("<v>")
        && let Some((raw, _)) = av.split_once("</v>")
    {
        let val = raw.trim();
        if open_tag.contains("t=\"s\"") {
            return val.parse::<usize>().map_or_else(
                |_| String::new(),
                |i| shared.get(i).cloned().unwrap_or_default(),
            );
        }
        return decode_html_entities(val);
    }
    let mut inline = String::new();
    append_xml_text(cell_xml, &[], &mut inline, rem);
    inline.trim().to_owned()
}

fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

fn find_pdf_token(hay: &[u8], tok: &[u8]) -> Option<usize> {
    let mut off = 0;
    while let Some(rel) = hay.get(off..).and_then(|s| find_bytes(s, tok)) {
        let (start, end) = (off + rel, off + rel + tok.len());
        let left_ok = start == 0
            || tok.starts_with(b"/")
            || hay.get(start - 1).is_some_and(|b| is_pdf_delim(*b));
        if left_ok && hay.get(end).is_none_or(|b| is_pdf_delim(*b)) {
            return Some(start);
        }
        off = end;
    }
    None
}

fn scan_pdf_streams(bytes: &[u8]) -> BistreResult<(Vec<Vec<u8>>, bool)> {
    let (mut streams, mut total, mut corrupt, mut pos) = (Vec::new(), 0_usize, false, 0_usize);
    while let Some(rel) = bytes.get(pos..).and_then(|s| find_pdf_token(s, b"stream")) {
        let (kw, after) = (pos + rel, pos + rel + 6);
        if find_pdf_token(bytes.get(pos..kw).unwrap_or(&[]), b"/Encrypt").is_some() {
            return Err(pdf_err("pdf_encrypted"));
        }
        let Some(after_nl) = bytes
            .get(after..)
            .and_then(|s| s.strip_prefix(b"\r\n").or_else(|| s.strip_prefix(b"\n")))
        else {
            pos = after;
            continue;
        };
        let end_rel = find_bytes(after_nl, b"endstream").ok_or_else(|| pdf_err("pdf_truncated"))?;
        let raw = after_nl.get(..end_rel).unwrap_or(&[]);
        let dict = bytes
            .get(kw.saturating_sub(512).max(pos)..kw)
            .unwrap_or(&[]);
        pos = bytes.len() - after_nl.len() + end_rel + 9;
        let budget = MAX_OFFICE_ZIP_BYTES
            .saturating_sub(total)
            .min(MAX_OFFICE_PART_BYTES);
        if budget > 0 && streams.len() < MAX_OFFICE_ZIP_ENTRIES {
            match decode_pdf_stream(dict, raw, budget) {
                Ok(dec) if !dec.is_empty() => {
                    total = total.saturating_add(dec.len());
                    streams.push(dec);
                }
                Ok(_) => {}
                Err(()) => corrupt = true,
            }
        }
    }
    if find_pdf_token(bytes.get(pos..).unwrap_or(&[]), b"/Encrypt").is_some() {
        return Err(pdf_err("pdf_encrypted"));
    }
    Ok((streams, corrupt))
}

fn decode_pdf_stream(dict: &[u8], raw: &[u8], budget: usize) -> Result<Vec<u8>, ()> {
    if find_pdf_token(dict, b"/Image").is_none() {
        if find_pdf_token(dict, b"/FlateDecode").is_some() {
            return inflate_zlib_bounded(raw, budget).ok_or(());
        }
        if find_pdf_token(dict, b"/Filter").is_none() {
            return Ok(raw.get(..budget).unwrap_or(raw).to_vec());
        }
    }
    Ok(Vec::new())
}

// shortcut: bfchar ToUnicode maps, expand to bfrange when range-only glyph tables need extraction
fn parse_pdf_cmap(stream: &[u8], cmap: &mut HashMap<Vec<u8>, String>) {
    let mut pos = 0;
    while cmap.len() < MAX_PDF_CMAP_ENTRIES
        && let Some(r) = stream
            .get(pos..)
            .and_then(|s| find_bytes(s, b"beginbfchar"))
        && let Some(e) = stream
            .get(pos + r + 11..)
            .and_then(|s| find_bytes(s, b"endbfchar"))
    {
        let mut hexes = stream
            .get(pos + r + 11..pos + r + 11 + e)
            .unwrap_or(&[])
            .split(|&b| b == b'<')
            .skip(1)
            .filter_map(|p| {
                Some(parse_hex_bytes(
                    p.get(..p.iter().position(|&b| b == b'>')?)?,
                ))
            });
        while cmap.len() < MAX_PDF_CMAP_ENTRIES
            && let (Some(src), Some(dst)) = (hexes.next(), hexes.next())
        {
            cmap.insert(src, decode_utf16be(&dst));
        }
        pos += r + 11 + e + 9;
    }
}

fn extract_pdf_stream_text(stream: &[u8], cmap: &HashMap<Vec<u8>, String>, out: &mut String) {
    let mut pos = 0;
    while out.len() < OUTPUT_STOP_BUDGET
        && let Some(bt) = stream.get(pos..).and_then(|s| find_pdf_token(s, b"BT"))
    {
        let tail = stream.get(pos + bt + 2..).unwrap_or(&[]);
        let rel_end = find_pdf_token(tail, b"ET").unwrap_or(tail.len());
        parse_bt_block(tail.get(..rel_end).unwrap_or(&[]), cmap, out);
        emit_pdf_nl(out);
        pos = (pos + bt + 2 + rel_end + 2).min(stream.len());
    }
}

fn skip_until(data: &[u8], mut i: usize, stop: impl Fn(u8) -> bool) -> usize {
    while data.get(i).is_some_and(|&c| !stop(c)) {
        i += 1;
    }
    i
}

fn parse_bt_block(block: &[u8], cmap: &HashMap<Vec<u8>, String>, out: &mut String) {
    let (mut i, mut in_arr, mut pending, mut last_num) = (0_usize, false, String::new(), 0_i32);
    while out.len() < OUTPUT_STOP_BUDGET
        && let Some(&b) = block.get(i)
    {
        match b {
            b if b.is_ascii_whitespace() || matches!(b, b'>' | b')') => i += 1,
            b'%' => i = skip_until(block, i, |c| matches!(c, b'\n' | b'\r')),
            b'/' => i = skip_until(block, i + 1, is_pdf_delim),
            b'<' if block.get(i + 1) == Some(&b'<') => i += 2,
            b'(' | b'<' => {
                let raw = if b == b'(' {
                    read_pdf_literal(block, &mut i)
                } else {
                    let s = i + 1;
                    i = skip_until(block, s, |c| c == b'>');
                    let hex = parse_hex_bytes(block.get(s..i).unwrap_or(&[]));
                    i = (i + 1).min(block.len());
                    hex
                };
                if !in_arr {
                    pending.clear();
                }
                let text = decode_pdf_bytes(&raw, cmap);
                let _more = push_bounded(&mut pending, &text, OUTPUT_STOP_BUDGET);
            }
            b'[' | b']' => {
                i += 1;
                in_arr = b == b'[';
                if in_arr {
                    pending.clear();
                }
            }
            _ => {
                let s = i;
                i = skip_until(block, i, is_pdf_delim).max(s + 1);
                let tok = block.get(s..i).unwrap_or(&[]);
                apply_bt_word(tok, in_arr, &mut last_num, &mut pending, out);
            }
        }
    }
}

fn apply_bt_word(tok: &[u8], in_arr: bool, last: &mut i32, pending: &mut String, out: &mut String) {
    if let Ok(s) = std::str::from_utf8(tok)
        && let Ok(n) = s.split('.').next().unwrap_or(s).parse::<i32>()
    {
        if in_arr && n <= -120 && !pending.is_empty() && !pending.ends_with(char::is_whitespace) {
            let _more = push_bounded(pending, " ", OUTPUT_STOP_BUDGET);
        }
        *last = n;
        return;
    }
    match tok {
        b"Tj" | b"TJ" | b"'" | b"\"" => {
            if matches!(tok, b"'" | b"\"") {
                emit_pdf_nl(out);
            }
            let _more = push_bounded(out, pending, OUTPUT_STOP_BUDGET);
            pending.clear();
        }
        b"T*" => emit_pdf_nl(out),
        b"Td" | b"TD" if *last != 0 => emit_pdf_nl(out),
        _ => {}
    }
}

fn emit_pdf_nl(out: &mut String) {
    if !out.is_empty() && !out.ends_with('\n') {
        let _more = push_bounded(out, "\n", OUTPUT_STOP_BUDGET);
    }
}

fn read_pdf_literal(data: &[u8], pos: &mut usize) -> Vec<u8> {
    *pos += 1;
    let (mut out, mut depth) = (Vec::new(), 1_u32);
    while let Some(&b) = data.get(*pos) {
        *pos += 1;
        if b == b'\\' {
            out.extend(read_pdf_escape(data, pos));
        } else if b == b')' && depth == 1 {
            break;
        } else {
            depth = if b == b'(' {
                depth.saturating_add(1)
            } else {
                depth - u32::from(b == b')')
            };
            out.push(b);
        }
    }
    out
}

fn read_pdf_escape(data: &[u8], pos: &mut usize) -> Option<u8> {
    let &esc = data.get(*pos)?;
    *pos += 1;
    if let Some(idx) = b"nrtbf".iter().position(|&k| k == esc) {
        return b"\n\r\t\x08\x0c".get(idx).copied();
    }
    if matches!(esc, b'\r' | b'\n') {
        *pos += usize::from(esc == b'\r' && data.get(*pos) == Some(&b'\n'));
        return None;
    }
    if !(b'0'..=b'7').contains(&esc) {
        return Some(esc);
    }
    let oct = data.get(*pos..).unwrap_or(&[]);
    let extra = oct.iter().take(2).take_while(|d| (b'0'..=b'7').contains(d));
    Some(extra.fold(esc - b'0', |acc, &d| {
        *pos += 1;
        acc.wrapping_mul(8).wrapping_add(d - b'0')
    }))
}

fn decode_pdf_bytes(raw: &[u8], cmap: &HashMap<Vec<u8>, String>) -> String {
    if let Some(rest) = raw.strip_prefix(&[0xfe, 0xff]) {
        return decode_utf16be(rest);
    }
    if cmap.is_empty() {
        return std::str::from_utf8(raw).map_or_else(
            |_| raw.iter().map(|&b| char::from(b)).collect(),
            str::to_owned,
        );
    }
    let (mut out, mut i) = (String::new(), 0);
    while let Some(&b0) = raw.get(i) {
        if let Some(m) = raw.get(i..i + 2).and_then(|k| cmap.get(k)) {
            out.push_str(m);
            i += 2;
        } else {
            match raw.get(i..i + 1).and_then(|k| cmap.get(k)) {
                Some(m) => out.push_str(m),
                None => out.push(char::from(b0)),
            }
            i += 1;
        }
    }
    out
}

const fn is_pdf_delim(b: u8) -> bool {
    b.is_ascii_whitespace() || matches!(b, b'(' | b')' | b'<' | b'>' | b'[' | b']' | b'/' | b'%')
}

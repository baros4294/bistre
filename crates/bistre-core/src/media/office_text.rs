//! Plain text from Office documents (DOCX, XLSX, PPTX) read from their ZIP and XML parts (split out of `attachments.rs`).
//!
//! Stream-caps ZIP reads, XLSX `sharedStrings.xml` entry/byte totals, and sheet expansion so
//! small ZIP bombs never expand unboundedly in RAM (`D2-01`).

use std::io::Read as _;

use crate::attachments::{MAX_EXTRACTED_TEXT_BYTES, MAX_OFFICE_ZIP_BYTES, MAX_OFFICE_ZIP_ENTRIES};

const MAX_OFFICE_PART_BYTES: usize = 2 * 1024 * 1024;
const MAX_SHARED_STRINGS_COUNT: usize = 65_536;
const MAX_SHARED_STRINGS_BYTES: usize = 2 * 1024 * 1024;
const MAX_SINGLE_SHARED_STRING_BYTES: usize = 64 * 1024;
const OUTPUT_STOP_BUDGET: usize = MAX_EXTRACTED_TEXT_BYTES + 1;

/// Pure-Rust ZIP+XML text extraction for Office & `OpenDocument` formats (`.docx`, `.dotx`,
/// `.xlsx`, `.pptx`, `.odt`, `.ods`, `.odp`). Zip-bomb and `sharedStrings` expansion bounded
/// (`<= 4 MiB` XML read, `<= 256` entries, output `<= MAX_EXTRACTED_TEXT_BYTES + 64`).
pub fn extract_office_text(bytes: &[u8], ext: &str) -> Option<String> {
    let cursor = std::io::Cursor::new(bytes);
    let mut archive = match zip::ZipArchive::new(cursor) {
        Ok(a) => a,
        Err(err) => {
            tracing::warn!(%err, ext, "office document is not a readable zip");
            return None;
        }
    };
    let entry_count = archive.len().min(MAX_OFFICE_ZIP_ENTRIES);
    let mut total_read = 0_usize;
    let mut out = String::new();
    match ext {
        "docx" | "dotx" => {
            if let Some(xml) = read_xml_part(&mut archive, "word/document.xml", &mut total_read) {
                append_xml_text(
                    &xml,
                    &["</w:p>", "<w:br", "</w:tr>"],
                    &mut out,
                    OUTPUT_STOP_BUDGET,
                );
            }
        }
        "xlsx" => extract_xlsx(&mut archive, entry_count, &mut total_read, &mut out),
        "pptx" => extract_pptx(&mut archive, entry_count, &mut total_read, &mut out),
        "odt" | "ods" | "odp" => {
            if let Some(xml) = read_xml_part(&mut archive, "content.xml", &mut total_read) {
                append_xml_text(
                    &xml,
                    &["</text:p>", "</table:table-row>", "<text:line-break"],
                    &mut out,
                    OUTPUT_STOP_BUDGET,
                );
            }
        }
        _ => return None,
    }

    let trimmed = out.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.len() > MAX_EXTRACTED_TEXT_BYTES {
        let end = trimmed.floor_char_boundary(MAX_EXTRACTED_TEXT_BYTES);
        Some(format!(
            "{}\n[...truncated...]",
            trimmed.get(..end).unwrap_or(trimmed)
        ))
    } else {
        Some(trimmed.to_owned())
    }
}

fn read_xml_part(
    archive: &mut zip::ZipArchive<std::io::Cursor<&[u8]>>,
    name: &str,
    total_read: &mut usize,
) -> Option<String> {
    let Ok(mut file) = archive.by_name(name) else {
        return None;
    };
    let remaining = MAX_OFFICE_ZIP_BYTES
        .saturating_sub(*total_read)
        .min(MAX_OFFICE_PART_BYTES);
    if remaining == 0 {
        return None;
    }
    let mut buf = Vec::new();
    let mut limited = (&mut file).take(u64::try_from(remaining).unwrap_or(0));
    if let Err(err) = limited.read_to_end(&mut buf) {
        tracing::warn!(%err, name, "office document part not read");
        return None;
    }
    *total_read = total_read.saturating_add(buf.len());
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn extract_xlsx(
    archive: &mut zip::ZipArchive<std::io::Cursor<&[u8]>>,
    entry_count: usize,
    total_read: &mut usize,
    out: &mut String,
) {
    let shared_strings = read_xml_part(archive, "xl/sharedStrings.xml", total_read)
        .map_or_default(|xml| parse_xlsx_shared_strings(&xml));
    let mut sheet_names: Vec<String> = Vec::new();
    for i in 0..entry_count {
        if let Ok(entry) = archive.by_index(i)
            && let Ok(n) = entry.name()
            && n.starts_with("xl/worksheets/sheet")
            && n.ends_with(".xml")
        {
            sheet_names.push(n.into_owned());
        }
    }
    sheet_names.sort();
    for (idx, sheet) in sheet_names.iter().enumerate() {
        if out.len() >= OUTPUT_STOP_BUDGET {
            break;
        }
        if let Some(xml) = read_xml_part(archive, sheet, total_read) {
            if idx > 0 {
                push_bounded(out, "\n\n", OUTPUT_STOP_BUDGET);
            }
            push_bounded(
                out,
                &format!("--- Sheet {} ---\n", idx + 1),
                OUTPUT_STOP_BUDGET,
            );
            append_xlsx_sheet(&xml, &shared_strings, out, OUTPUT_STOP_BUDGET);
        }
    }
}

fn extract_pptx(
    archive: &mut zip::ZipArchive<std::io::Cursor<&[u8]>>,
    entry_count: usize,
    total_read: &mut usize,
    out: &mut String,
) {
    let mut slides: Vec<String> = Vec::new();
    for i in 0..entry_count {
        if let Ok(entry) = archive.by_index(i)
            && let Ok(n) = entry.name()
            && n.starts_with("ppt/slides/slide")
            && n.ends_with(".xml")
        {
            slides.push(n.into_owned());
        }
    }
    slides.sort_by_key(|name| {
        name.trim_start_matches("ppt/slides/slide")
            .trim_end_matches(".xml")
            .parse::<u32>()
            .unwrap_or(u32::MAX)
    });
    for (idx, slide) in slides.iter().enumerate() {
        if out.len() >= OUTPUT_STOP_BUDGET {
            break;
        }
        if let Some(xml) = read_xml_part(archive, slide, total_read) {
            if idx > 0 {
                push_bounded(out, "\n\n", OUTPUT_STOP_BUDGET);
            }
            push_bounded(
                out,
                &format!("--- Slide {} ---\n", idx + 1),
                OUTPUT_STOP_BUDGET,
            );
            append_xml_text(&xml, &["</a:p>", "</p:txBody>"], out, OUTPUT_STOP_BUDGET);
        }
    }
}

fn push_bounded(out: &mut String, text: &str, max_bytes: usize) -> bool {
    let rem = max_bytes.saturating_sub(out.len());
    if rem == 0 {
        return false;
    }
    if text.len() <= rem {
        out.push_str(text);
        out.len() < max_bytes
    } else {
        let cut = text.floor_char_boundary(rem);
        out.push_str(text.get(..cut).unwrap_or(""));
        false
    }
}

pub(crate) fn decode_xml_entities(input: &str) -> String {
    input
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

fn append_xml_text(xml: &str, break_tags: &[&str], out: &mut String, max_bytes: usize) {
    let mut rest = xml;
    while out.len() < max_bytes {
        let Some(lt) = rest.find('<') else {
            break;
        };
        let Some((text, after_lt)) = rest.split_at_checked(lt) else {
            break;
        };
        if !text.is_empty() {
            let decoded = decode_xml_entities(text);
            if !push_bounded(out, &decoded, max_bytes) {
                break;
            }
        }
        let Some(gt) = after_lt.find('>') else {
            break;
        };
        let Some((tag, remaining)) = after_lt.split_at_checked(gt + 1) else {
            break;
        };
        if break_tags.iter().any(|b| tag.starts_with(b)) && !out.ends_with('\n') {
            let _more = push_bounded(out, "\n", max_bytes);
        } else if tag.starts_with("<w:tab") || tag.starts_with("</w:tc>") {
            let _more = push_bounded(out, "\t", max_bytes);
        }
        rest = remaining;
    }
}

fn parse_xlsx_shared_strings(xml: &str) -> Vec<String> {
    let mut strings = Vec::new();
    let mut total_bytes = 0_usize;
    let mut rest = xml;
    while strings.len() < MAX_SHARED_STRINGS_COUNT && total_bytes < MAX_SHARED_STRINGS_BYTES {
        let Some(start) = rest.find("<si") else {
            break;
        };
        let Some(after) = rest.get(start..) else {
            break;
        };
        let Some((chunk, after_end)) = after.split_once("</si>") else {
            break;
        };
        let entry_cap = MAX_SHARED_STRINGS_BYTES
            .saturating_sub(total_bytes)
            .min(MAX_SINGLE_SHARED_STRING_BYTES);
        let mut entry = String::new();
        append_xml_text(chunk, &[], &mut entry, entry_cap);
        let trimmed = entry.trim().to_owned();
        total_bytes = total_bytes.saturating_add(trimmed.len());
        strings.push(trimmed);
        rest = after_end;
    }
    strings
}

fn append_xlsx_sheet(xml: &str, shared: &[String], out: &mut String, max_bytes: usize) {
    let mut rest = xml;
    while out.len() < max_bytes {
        let Some(row_start) = rest.find("<row") else {
            break;
        };
        let Some(after_row) = rest.get(row_start..) else {
            break;
        };
        let Some((row_chunk, next_row)) = after_row.split_once("</row>") else {
            break;
        };
        append_xlsx_row(row_chunk, shared, out, max_bytes);
        rest = next_row;
    }
}

fn append_xlsx_row(row_chunk: &str, shared: &[String], out: &mut String, max_bytes: usize) {
    let mut cell_rest = row_chunk;
    let mut cell_count = 0_usize;
    while out.len() < max_bytes {
        let Some(c_start) = find_xml_open_tag(cell_rest, "c") else {
            break;
        };
        let Some(after_c) = cell_rest.get(c_start..) else {
            break;
        };
        let Some((open_tag, after_open)) = after_c.split_once('>') else {
            break;
        };
        if cell_count > 0 && !push_bounded(out, ", ", max_bytes) {
            break;
        }
        cell_count = cell_count.saturating_add(1);
        if open_tag.ends_with('/') {
            cell_rest = after_open;
            continue;
        }
        let Some((cell_xml, after_close)) = after_c.split_once("</c>") else {
            break;
        };
        let is_shared = open_tag.contains("t=\"s\"");
        if let Some((_, after_v)) = cell_xml.split_once("<v>")
            && let Some((raw_val, _)) = after_v.split_once("</v>")
        {
            let raw = raw_val.trim();
            if is_shared {
                if let Ok(idx) = raw.parse::<usize>()
                    && let Some(val) = shared.get(idx)
                {
                    let _more = push_bounded(out, val, max_bytes);
                }
            } else {
                let decoded = decode_xml_entities(raw);
                let _more = push_bounded(out, &decoded, max_bytes);
            }
        } else {
            let rem = max_bytes.saturating_sub(out.len());
            let mut inline = String::new();
            append_xml_text(cell_xml, &[], &mut inline, rem);
            let _more = push_bounded(out, inline.trim(), max_bytes);
        }
        cell_rest = after_close;
    }
    if cell_count > 0 {
        let _more = push_bounded(out, "\n", max_bytes);
    }
}

pub(crate) fn find_xml_open_tag(haystack: &str, tag: &str) -> Option<usize> {
    let needle = format!("<{tag}");
    let mut offset = 0;
    while let Some(pos) = haystack.get(offset..)?.find(&needle) {
        let abs = offset + pos;
        let next_idx = abs + needle.len();
        if let Some(next_ch) = haystack.get(next_idx..)?.chars().next()
            && matches!(next_ch, ' ' | '>' | '/' | '\t' | '\n' | '\r')
        {
            return Some(abs);
        }
        offset = next_idx;
    }
    None
}

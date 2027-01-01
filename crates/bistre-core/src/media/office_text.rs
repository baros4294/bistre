//! Plain text from Office (`.docx`/`.xlsx`/`.pptx`/`.odt`/`.ods`/`.odp`) documents, plus
//! re-export of bounded PDF text extraction from `pdf_text`.
//!
//! Stream-caps ZIP reads, XLSX `sharedStrings.xml` totals, and output bytes so expansion bombs
//! never exhaust RAM (`D2-01`).

pub use super::pdf_text::extract_pdf_text;
use crate::attachments::{
    MAX_EXTRACTED_TEXT_BYTES, MAX_OFFICE_ZIP_BYTES, MAX_OFFICE_ZIP_ENTRIES,
    finalize_extracted_text, push_bounded,
};
use crate::web_tools::decode_html_entities;
use bistre_platform::mini_zip::MiniZipArchive;

const MAX_OFFICE_PART_BYTES: usize = 2 * 1024 * 1024;
const MAX_SHARED_STRINGS_COUNT: usize = 65_536;
const MAX_SHARED_STRINGS_BYTES: usize = 2 * 1024 * 1024;
const MAX_SINGLE_SHARED_STRING_BYTES: usize = 64 * 1024;
const OUTPUT_STOP_BUDGET: usize = MAX_EXTRACTED_TEXT_BYTES + 1;

/// Pure-Rust ZIP+XML text extraction for Office & `OpenDocument` formats (`.docx`, `.dotx`,
/// `.xlsx`, `.pptx`, `.odt`, `.ods`, `.odp`). Zip-bomb and `sharedStrings` expansion bounded
/// (`<= 4 MiB` XML read, `<= 256` entries, output `<= MAX_EXTRACTED_TEXT_BYTES + 64`).
pub fn extract_office_text(bytes: &[u8], ext: &str) -> Option<String> {
    let Ok(mut archive) = MiniZipArchive::new(std::io::Cursor::new(bytes)) else {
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

fn read_xml_part(
    archive: &mut MiniZipArchive<std::io::Cursor<&[u8]>>,
    name: &str,
    total_read: &mut usize,
) -> Option<String> {
    let rem = MAX_OFFICE_ZIP_BYTES
        .saturating_sub(*total_read)
        .min(MAX_OFFICE_PART_BYTES);
    if rem == 0 {
        return None;
    }
    let buf = match archive.read_by_name_bounded(name, rem) {
        Ok(buf) => buf,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::warn!(part = name, %err, "office zip part rejected or unreadable");
            }
            return None;
        }
    };
    *total_read = total_read.saturating_add(buf.len());
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn extract_zip_parts(
    archive: &mut MiniZipArchive<std::io::Cursor<&[u8]>>,
    (prefix, label): (&str, &str),
    (total_read, out): (&mut usize, &mut String),
    mut render: impl FnMut(&str, &mut String),
) {
    let mut parts: Vec<String> = archive
        .file_names()
        .take(MAX_OFFICE_ZIP_ENTRIES)
        .filter(|n| {
            n.starts_with(prefix)
                && std::path::Path::new(n)
                    .extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("xml"))
        })
        .map(str::to_owned)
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

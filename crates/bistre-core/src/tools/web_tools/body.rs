//! Pure MIME classification, binary magic-byte sniffing, and head+tail truncation for `web_fetch`.

use super::html_scan::extract_html_title;
use super::markdown::html_to_markdown;

const BINARY_MIME_PREFIXES: &[&str] = &["image/", "audio/", "video/", "font/"];
const BINARY_MIME_EXACT: &[&str] = &[
    "application/octet-stream",
    "application/zip",
    "application/gzip",
    "application/x-gzip",
    "application/x-tar",
    "application/x-bzip2",
    "application/x-xz",
    "application/zstd",
    "application/wasm",
    "application/x-executable",
    "application/x-sharedlib",
    "application/x-mach-binary",
    "application/vnd.ms-excel",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation",
];
const PLAIN_TEXT_MIMES: &[&str] = &[
    "text/markdown",
    "text/plain",
    "application/json",
    "text/csv",
    "application/xml",
    "text/xml",
];

const BINARY_SNIFF_PREFIX_BYTES: usize = 512;

/// Closed classification of a fetched HTTP response body after MIME parsing and magic sniffing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ResponseMediaClass {
    PlainText,
    Html,
    Pdf,
    Binary { mime: String },
}

impl ResponseMediaClass {
    /// Parses `content_type` and sniffs leading payload bytes fail-closed for binary formats.
    #[must_use]
    pub(crate) fn classify(content_type: &str, bytes: &[u8]) -> Self {
        let mime = normalize_mime(content_type);
        if mime == "application/pdf" || bytes.starts_with(b"%PDF-") {
            return Self::Pdf;
        }
        if is_binary_mime(&mime) {
            return Self::Binary { mime };
        }
        if let Some(sniffed) = sniff_binary_payload(bytes) {
            let reported = if mime.is_empty() {
                sniffed.to_owned()
            } else {
                format!("{mime} (detected {sniffed})")
            };
            return Self::Binary { mime: reported };
        }
        if PLAIN_TEXT_MIMES.contains(&mime.as_str()) {
            return Self::PlainText;
        }
        Self::Html
    }
}

fn normalize_mime(content_type: &str) -> String {
    content_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase()
}

fn is_binary_mime(mime: &str) -> bool {
    BINARY_MIME_EXACT.contains(&mime) || BINARY_MIME_PREFIXES.iter().any(|p| mime.starts_with(p))
}

fn sniff_binary_payload(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Some("image/png");
    }
    if bytes.starts_with(b"\xff\xd8\xff") {
        return Some("image/jpeg");
    }
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        return Some("image/gif");
    }
    if bytes.starts_with(b"PK\x03\x04") {
        return Some("application/zip");
    }
    if bytes.starts_with(b"\x1f\x8b\x08") {
        return Some("application/gzip");
    }
    if bytes.starts_with(b"\x7fELF") {
        return Some("application/x-executable");
    }
    if bytes.starts_with(b"\x00asm") {
        return Some("application/wasm");
    }
    let sample = bytes
        .get(..bytes.len().min(BINARY_SNIFF_PREFIX_BYTES))
        .unwrap_or(bytes);
    if sample.contains(&0) {
        return Some("application/octet-stream");
    }
    None
}

/// Formats a fetched response body using the default text byte cap.
#[cfg(test)]
#[must_use]
pub(crate) fn format_fetched_body(
    content_type: &str,
    final_url: &str,
    bytes: &[u8],
    net_truncated: bool,
) -> String {
    format_fetched_body_with_cap(
        content_type,
        final_url,
        bytes,
        net_truncated,
        super::MAX_WEB_FETCH_TEXT_BYTES,
    )
}

/// Formats a fetched response body into bounded text/Markdown or a fail-closed binary notice.
#[must_use]
pub(crate) fn format_fetched_body_with_cap(
    content_type: &str,
    final_url: &str,
    bytes: &[u8],
    net_truncated: bool,
    max_text_bytes: usize,
) -> String {
    let n = bytes.len();
    let rendered = match ResponseMediaClass::classify(content_type, bytes) {
        ResponseMediaClass::Binary { mime } => {
            return format!("[Binary response not rendered: {mime}, {n} bytes from {final_url}]");
        }
        ResponseMediaClass::Pdf => {
            return format!(
                "[PDF response ({n} bytes) from {final_url}: binary PDF not decoded inline]"
            );
        }
        ResponseMediaClass::PlainText => String::from_utf8_lossy(bytes).trim().to_owned(),
        ResponseMediaClass::Html => {
            let body = String::from_utf8_lossy(bytes);
            let md = html_to_markdown(&body, final_url);
            match extract_html_title(&body) {
                Some(t)
                    if !md
                        .strip_prefix("# ")
                        .is_some_and(|rest| rest.starts_with(&t))
                        && !md.starts_with(&t) =>
                {
                    format!("# {t}\n\n{md}")
                }
                _ => md,
            }
        }
    };
    truncate_head_tail(rendered, max_text_bytes, net_truncated)
}

/// Keeps 50% head + 50% tail when `text` exceeds `max_bytes` so endings and footers survive.
#[must_use]
pub(crate) fn truncate_head_tail(
    mut text: String,
    max_bytes: usize,
    net_truncated: bool,
) -> String {
    if text.len() <= max_bytes {
        if net_truncated {
            text.push_str("\n\n[response truncated at network byte cap]");
        }
        if text.capacity() > max_bytes.saturating_mul(2) {
            text.shrink_to_fit();
        }
        return text;
    }
    let half = max_bytes / 2;
    let head_end = text.floor_char_boundary(half);
    let tail_start = text.ceil_char_boundary(text.len().saturating_sub(half));
    let head = text.get(..head_end).unwrap_or(&text);
    let tail = if tail_start > head_end {
        text.get(tail_start..).unwrap_or("")
    } else {
        ""
    };
    let omitted = text
        .len()
        .saturating_sub(head.len().saturating_add(tail.len()));
    let suffix = if net_truncated {
        "\n\n[response truncated at network byte cap]"
    } else {
        ""
    };
    format!("{head}\n\n[... {omitted} bytes omitted ...]\n\n{tail}{suffix}")
}

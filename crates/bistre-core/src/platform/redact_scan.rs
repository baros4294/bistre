//! Single-pass O(N) byte scanner for secret, credential, home-path, and email redaction.
//!
//! Replaces 18 sequential `regex-lite` passes with one deterministic left-to-right byte pass.
//! When no sensitive span is present, [`redact_preserving_layout_cow`] borrows the input with
//! zero heap allocations; when redaction occurs, at most one output `String` is allocated.

use std::borrow::Cow;

const REDACTED: &str = "[REDACTED]";
const REDACTED_EMAIL: &str = "[REDACTED_EMAIL]";
const SHARE_CODE_PREFIX: &str = "ai-provider:v1:";

const KV_KEYWORDS: &[&[u8]] = &[
    b"api_key",
    b"api-key",
    b"apikey",
    b"x-api-key",
    b"x-goog-api-key",
    b"authorization",
    b"access_token",
    b"access-token",
    b"accesstoken",
    b"refresh_token",
    b"refresh-token",
    b"refreshtoken",
    b"id_token",
    b"id-token",
    b"idtoken",
    b"client_secret",
    b"client-secret",
    b"clientsecret",
    b"token",
    b"secret",
    b"password",
    b"passphrase",
];

struct ScanMatch {
    /// Bytes in `start..keep_end` are copied verbatim before `replacement`.
    keep_end: usize,
    /// Exclusive end byte offset of the matched span.
    end: usize,
    replacement: &'static str,
}

#[inline]
fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline]
fn is_word_boundary_before(bytes: &[u8], i: usize) -> bool {
    i == 0 || bytes.get(i - 1).is_none_or(|&b| !is_word_byte(b))
}

#[inline]
fn is_word_boundary_after(bytes: &[u8], end: usize) -> bool {
    bytes.get(end).is_none_or(|&b| !is_word_byte(b))
}

#[inline]
fn is_ascii_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | 0x0B | 0x0C)
}

#[inline]
fn is_token_dash(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

#[inline]
fn is_share_code_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'_' | b'-')
}

#[inline]
fn is_bearer_token_byte(b: u8) -> bool {
    is_share_code_byte(b) || b == b'.'
}

#[inline]
fn is_basic_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=')
}

#[inline]
fn is_kv_value_byte(b: u8) -> bool {
    !is_ascii_ws(b) && !matches!(b, b'&' | b';' | b',' | b'"' | b'\'' | b'}')
}

#[inline]
fn is_email_local_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-')
}

#[inline]
fn is_email_domain_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-')
}

#[inline]
fn count_while(bytes: &[u8], start: usize, pred: impl Fn(u8) -> bool) -> usize {
    bytes
        .get(start..)
        .map_or(0, |tail| tail.iter().take_while(|&&b| pred(b)).count())
}

#[inline]
fn starts_with_bytes(bytes: &[u8], start: usize, needle: &[u8]) -> bool {
    bytes
        .get(start..start.saturating_add(needle.len()))
        .is_some_and(|slice| slice == needle)
}

#[inline]
fn starts_with_ignore_ascii_case(bytes: &[u8], start: usize, needle: &[u8]) -> bool {
    bytes
        .get(start..start.saturating_add(needle.len()))
        .is_some_and(|slice| slice.eq_ignore_ascii_case(needle))
}

fn match_share_code_end(bytes: &[u8], i: usize) -> Option<usize> {
    let prefix = SHARE_CODE_PREFIX.as_bytes();
    if !starts_with_bytes(bytes, i, prefix) {
        return None;
    }
    let val_start = i + prefix.len();
    let len = count_while(bytes, val_start, is_share_code_byte);
    (len >= 1).then_some(val_start + len)
}

fn match_jwt_end(bytes: &[u8], i: usize) -> Option<usize> {
    if !is_word_boundary_before(bytes, i) || !starts_with_bytes(bytes, i, b"eyJ") {
        return None;
    }
    let p1 = i + 3;
    let l1 = count_while(bytes, p1, is_token_dash);
    if l1 < 8 || bytes.get(p1 + l1) != Some(&b'.') {
        return None;
    }
    let p2 = p1 + l1 + 1;
    let l2 = count_while(bytes, p2, is_token_dash);
    if l2 < 8 || bytes.get(p2 + l2) != Some(&b'.') {
        return None;
    }
    let p3 = p2 + l2 + 1;
    let l3 = count_while(bytes, p3, is_token_dash);
    let end = p3 + l3;
    (l3 >= 8 && is_word_boundary_after(bytes, end)).then_some(end)
}

fn match_prefix_token(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
    let end = match b {
        b's' if starts_with_bytes(bytes, i, b"sk-") => {
            let len = count_while(bytes, i + 3, is_token_dash);
            (len >= 12).then_some(i + 3 + len)
        }
        b'A' if starts_with_bytes(bytes, i, b"AIzaSy") => {
            let len = count_while(bytes, i + 6, is_token_dash);
            (len >= 20).then_some(i + 6 + len)
        }
        b'A' if is_word_boundary_before(bytes, i) && starts_with_bytes(bytes, i, b"AKIA") => {
            let len = count_while(bytes, i + 4, |c| {
                c.is_ascii_uppercase() || c.is_ascii_digit()
            });
            let end = i + 4 + len;
            (len == 16 && is_word_boundary_after(bytes, end)).then_some(end)
        }
        b'x' if starts_with_bytes(bytes, i, b"xai-") => {
            let len = count_while(bytes, i + 4, is_token_dash);
            (len >= 16).then_some(i + 4 + len)
        }
        b'g' if starts_with_bytes(bytes, i, b"gsk_") => {
            let len = count_while(bytes, i + 4, is_token_dash);
            (len >= 16).then_some(i + 4 + len)
        }
        b'g' if starts_with_bytes(bytes, i, b"ghp_") => {
            let len = count_while(bytes, i + 4, |c| c.is_ascii_alphanumeric());
            (len >= 20).then_some(i + 4 + len)
        }
        b'g' if starts_with_bytes(bytes, i, b"github_pat_") => {
            let len = count_while(bytes, i + 11, is_word_byte);
            (len >= 20).then_some(i + 11 + len)
        }
        b'g' if starts_with_bytes(bytes, i, b"glpat-") => {
            let len = count_while(bytes, i + 6, is_token_dash);
            (len >= 16).then_some(i + 6 + len)
        }
        b'e' => match_jwt_end(bytes, i),
        b'a' => match_share_code_end(bytes, i),
        _ => None,
    }?;
    Some(ScanMatch {
        keep_end: i,
        end,
        replacement: REDACTED,
    })
}

fn match_url_userinfo(bytes: &[u8], i: usize) -> Option<ScanMatch> {
    let scheme_len = if starts_with_ignore_ascii_case(bytes, i, b"https://") {
        8
    } else if starts_with_ignore_ascii_case(bytes, i, b"http://") {
        7
    } else {
        return None;
    };
    let user_start = i + scheme_len;
    let user_len = count_while(bytes, user_start, |c| {
        !is_ascii_ws(c) && !matches!(c, b'/' | b':' | b'@')
    });
    let colon = user_start + user_len;
    if user_len == 0 || bytes.get(colon) != Some(&b':') {
        return None;
    }
    let pass_start = colon + 1;
    let pass_len = count_while(bytes, pass_start, |c| {
        !is_ascii_ws(c) && !matches!(c, b'/' | b'@')
    });
    let at = pass_start + pass_len;
    if pass_len == 0 || bytes.get(at) != Some(&b'@') {
        return None;
    }
    Some(ScanMatch {
        keep_end: user_start,
        end: at,
        replacement: REDACTED,
    })
}

fn match_scheme_or_query(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
    match b {
        b'b' | b'B' => {
            if starts_with_ignore_ascii_case(bytes, i, b"bearer") {
                let ws_len = count_while(bytes, i + 6, is_ascii_ws);
                let val_start = i + 6 + ws_len;
                let tok_len = count_while(bytes, val_start, is_bearer_token_byte);
                if ws_len >= 1 && tok_len >= 8 {
                    return Some(ScanMatch {
                        keep_end: val_start,
                        end: val_start + tok_len,
                        replacement: REDACTED,
                    });
                }
            }
            if starts_with_ignore_ascii_case(bytes, i, b"basic") {
                let ws_len = count_while(bytes, i + 5, is_ascii_ws);
                let val_start = i + 5 + ws_len;
                let tok_len = count_while(bytes, val_start, is_basic_token_byte);
                if ws_len >= 1 && tok_len >= 12 {
                    return Some(ScanMatch {
                        keep_end: val_start,
                        end: val_start + tok_len,
                        replacement: REDACTED,
                    });
                }
            }
            None
        }
        b'h' | b'H' => match_url_userinfo(bytes, i),
        b'?' | b'&' if starts_with_ignore_ascii_case(bytes, i + 1, b"key=") => {
            let val_start = i + 5;
            let val_len = count_while(bytes, val_start, is_kv_value_byte);
            (val_len >= 1).then_some(ScanMatch {
                keep_end: val_start,
                end: val_start + val_len,
                replacement: REDACTED,
            })
        }
        _ => None,
    }
}

fn match_kv_secret(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
    if !matches!(
        b.to_ascii_lowercase(),
        b'a' | b'x' | b'r' | b'i' | b'c' | b't' | b's' | b'p'
    ) || !is_word_boundary_before(bytes, i)
    {
        return None;
    }
    let kw_len = KV_KEYWORDS.iter().find_map(|kw| {
        let end = i + kw.len();
        (starts_with_ignore_ascii_case(bytes, i, kw) && is_word_boundary_after(bytes, end))
            .then_some(kw.len())
    })?;
    let mut pos = i + kw_len;
    if matches!(bytes.get(pos), Some(b'"' | b'\'')) {
        pos += 1;
    }
    pos += count_while(bytes, pos, is_ascii_ws);
    if !matches!(bytes.get(pos), Some(b':' | b'=')) {
        return None;
    }
    pos += 1;
    pos += count_while(bytes, pos, is_ascii_ws);
    if matches!(bytes.get(pos), Some(b'"' | b'\'')) {
        pos += 1;
    }
    let val_start = pos;
    let val_len = count_while(bytes, val_start, is_kv_value_byte);
    if val_len == 0 {
        return None;
    }
    let mut val_end = val_start + val_len;
    let first_val = bytes.get(val_start..val_end)?;
    if first_val.eq_ignore_ascii_case(b"bearer") || first_val.eq_ignore_ascii_case(b"basic") {
        let hws = count_while(bytes, val_end, |c| c == b' ' || c == b'\t');
        if hws >= 1 {
            let tok_start = val_end + hws;
            let tok_len = count_while(bytes, tok_start, is_kv_value_byte);
            if tok_len >= 1 {
                val_end = tok_start + tok_len;
            }
        }
    }
    Some(ScanMatch {
        keep_end: val_start,
        end: val_end,
        replacement: REDACTED,
    })
}

fn match_home_path(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
    if b == b'/' {
        let prefix_len = if starts_with_bytes(bytes, i, b"/Users/") {
            7
        } else if starts_with_bytes(bytes, i, b"/home/") {
            6
        } else {
            return None;
        };
        let user_start = i + prefix_len;
        let user_len = count_while(bytes, user_start, |c| {
            !is_ascii_ws(c) && !matches!(c, b'/' | b'"' | b'\'')
        });
        return (user_len >= 1).then_some(ScanMatch {
            keep_end: i,
            end: user_start + user_len,
            replacement: "~",
        });
    }
    if b.is_ascii_alphabetic()
        && bytes.get(i + 1) == Some(&b':')
        && matches!(bytes.get(i + 2), Some(b'\\' | b'/'))
        && starts_with_bytes(bytes, i + 3, b"Users")
        && matches!(bytes.get(i + 8), Some(b'\\' | b'/'))
    {
        let user_start = i + 9;
        let spaced_len = count_while(bytes, user_start, |c| {
            !matches!(c, b'\\' | b'/' | b'\r' | b'\n' | b'"' | b'\'')
        });
        if spaced_len >= 1 {
            match bytes.get(user_start + spaced_len) {
                Some(&b'\\') => {
                    return Some(ScanMatch {
                        keep_end: i,
                        end: user_start + spaced_len + 1,
                        replacement: r"~\",
                    });
                }
                Some(&b'/') => {
                    return Some(ScanMatch {
                        keep_end: i,
                        end: user_start + spaced_len + 1,
                        replacement: "~/",
                    });
                }
                _ => {}
            }
        }
        let compact_len = count_while(bytes, user_start, |c| {
            !is_ascii_ws(c) && !matches!(c, b'\\' | b'/' | b'"' | b'\'')
        });
        if compact_len >= 1 {
            return Some(ScanMatch {
                keep_end: i,
                end: user_start + compact_len,
                replacement: "~",
            });
        }
    }
    None
}

fn email_domain_end(bytes: &[u8], dom_start: usize, dom_end: usize) -> Option<usize> {
    let mut pos = dom_end;
    while pos > dom_start {
        pos -= 1;
        if bytes.get(pos) == Some(&b'.') && pos > dom_start {
            let tld_start = pos + 1;
            let tld_len = count_while(bytes, tld_start, |c| c.is_ascii_alphabetic());
            let tld_end = tld_start + tld_len;
            if tld_len >= 2 && is_word_boundary_after(bytes, tld_end) {
                return Some(tld_end);
            }
        }
    }
    None
}

fn match_email(bytes: &[u8], i: usize, b: u8, no_email_before: &mut usize) -> Option<ScanMatch> {
    if i < *no_email_before || !is_word_byte(b) || !is_word_boundary_before(bytes, i) {
        return None;
    }
    let local_len = count_while(bytes, i, is_email_local_byte);
    let at = i + local_len;
    if bytes.get(at) != Some(&b'@') {
        *no_email_before = at;
        return None;
    }
    let dom_start = at + 1;
    let dom_len = count_while(bytes, dom_start, is_email_domain_byte);
    if let Some(end) = email_domain_end(bytes, dom_start, dom_start + dom_len) {
        return Some(ScanMatch {
            keep_end: i,
            end,
            replacement: REDACTED_EMAIL,
        });
    }
    *no_email_before = dom_start;
    None
}

fn try_match_at(bytes: &[u8], i: usize, b: u8, no_email_before: &mut usize) -> Option<ScanMatch> {
    if let Some(m) = match_prefix_token(bytes, i, b) {
        return Some(m);
    }
    if let Some(m) = match_scheme_or_query(bytes, i, b) {
        return Some(m);
    }
    if let Some(m) = match_kv_secret(bytes, i, b) {
        return Some(m);
    }
    if let Some(m) = match_home_path(bytes, i, b) {
        return Some(m);
    }
    match_email(bytes, i, b, no_email_before)
}

/// Applies all 18 redaction classes in one O(N) pass while preserving layout and whitespace.
/// Borrows `raw` with zero allocations when no sensitive span is detected.
#[must_use]
pub(crate) fn redact_preserving_layout_cow(raw: &str) -> Cow<'_, str> {
    let bytes = raw.as_bytes();
    let mut out: Option<String> = None;
    let mut copied = 0_usize;
    let mut i = 0_usize;
    let mut no_email_before = 0_usize;

    while let Some(&b) = bytes.get(i) {
        if b < 0x80
            && let Some(m) = try_match_at(bytes, i, b, &mut no_email_before)
        {
            let buf = out.get_or_insert_with(|| String::with_capacity(raw.len()));
            if let Some(prefix) = raw.get(copied..m.keep_end) {
                buf.push_str(prefix);
            }
            buf.push_str(m.replacement);
            copied = m.end;
            i = m.end;
            continue;
        }
        i += 1;
    }

    match out {
        Some(mut buf) => {
            if let Some(tail) = raw.get(copied..) {
                buf.push_str(tail);
            }
            Cow::Owned(buf)
        }
        None => Cow::Borrowed(raw),
    }
}

/// Applies all 18 redaction classes in one O(N) pass while preserving layout and whitespace.
#[cfg(any(test, feature = "replay-harness"))]
#[must_use]
pub(crate) fn redact_preserving_layout(raw: &str) -> String {
    redact_preserving_layout_cow(raw).into_owned()
}

/// Applies all 18 redaction classes and collapses control characters and whitespace runs to single spaces.
#[must_use]
pub(crate) fn redact_and_normalize(raw: &str) -> String {
    let scrubbed = redact_preserving_layout_cow(raw);
    let mut out = String::with_capacity(scrubbed.len());
    let mut pending_space = false;
    for ch in scrubbed.chars() {
        if ch.is_control() || ch.is_whitespace() {
            pending_space = !out.is_empty();
        } else {
            if pending_space {
                out.push(' ');
                pending_space = false;
            }
            out.push(ch);
        }
    }
    out
}

/// Scrubs `ai-provider:v1:<token>` share codes in one O(N) pass with zero `regex-lite` usage.
#[must_use]
pub(crate) fn scrub_share_codes(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out: Option<String> = None;
    let mut copied = 0_usize;
    let mut search_from = 0_usize;

    while let Some(rel) = raw
        .get(search_from..)
        .and_then(|s| s.find(SHARE_CODE_PREFIX))
    {
        let start = search_from + rel;
        if let Some(end) = match_share_code_end(bytes, start) {
            let buf = out.get_or_insert_with(|| String::with_capacity(raw.len()));
            if let Some(seg) = raw.get(copied..start) {
                buf.push_str(seg);
            }
            buf.push_str(REDACTED);
            copied = end;
            search_from = end;
        } else {
            search_from = start + SHARE_CODE_PREFIX.len();
        }
    }

    match out {
        Some(mut buf) => {
            if let Some(tail) = raw.get(copied..) {
                buf.push_str(tail);
            }
            buf
        }
        None => raw.to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn redacts_all_prefix_token_classes_and_respects_bounds() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c";
        let tokens = [
            "sk-abcdefghijkl",
            "sk-proj-abcdefghijkl",
            "sk-ant-abcdefghijkl",
            "sk-or-v1-abcdefghijkl",
            "AIzaSyABCDEFGHIJKLMNOPQRST",
            "xai-abcdefghijklmnop",
            "gsk_abcdefghijklmnop",
            "ghp_0123456789abcdefghij",
            "github_pat_0123456789abcdefghij",
            "glpat-abcdefghijklmnop",
            "AKIA0123456789ABCDEF",
            jwt,
            "ai-provider:v1:abc+/=_-123",
        ];
        for tok in tokens {
            let out = redact_preserving_layout(tok);
            assert_eq!(out, REDACTED, "failed to redact {tok}");
        }
        assert_eq!(redact_preserving_layout("sk-short"), "sk-short");
        assert_eq!(
            redact_preserving_layout("xAKIA0123456789ABCDEF"),
            "xAKIA0123456789ABCDEF"
        );
        assert_eq!(redact_preserving_layout("eyJshort.a.b"), "eyJshort.a.b");
    }

    #[test]
    fn redacts_schemes_headers_queries_and_kv_secrets() {
        assert_eq!(
            redact_preserving_layout("Bearer tok_12345678"),
            "Bearer [REDACTED]"
        );
        assert_eq!(
            redact_preserving_layout("BASIC dXNlcjpwYXNzMTIz"),
            "BASIC [REDACTED]"
        );
        assert_eq!(
            redact_preserving_layout("http://user:pass@host.test/v1?key=abc123&ok=1"),
            "http://[REDACTED]@host.test/v1?key=[REDACTED]&ok=1"
        );
        assert_eq!(
            redact_preserving_layout("https://alice:s3cr3t@example.com/api"),
            "https://[REDACTED]@example.com/api"
        );
        assert_eq!(
            redact_preserving_layout(r#"{"api_key":"k1","x-goog-api-key":"k2","passphrase":"p3"}"#),
            r#"{"api_key":"[REDACTED]","x-goog-api-key":"[REDACTED]","passphrase":"[REDACTED]"}"#
        );
        assert_eq!(
            redact_preserving_layout("Authorization: Bearer secret_token_12345"),
            "Authorization: [REDACTED]"
        );
        assert_eq!(
            redact_preserving_layout("Authorization: Basic dXNlcjpwYXNzMTIz"),
            "Authorization: [REDACTED]"
        );
        assert_eq!(
            redact_preserving_layout("my_token=safe key=diag.err failed_key=none"),
            "my_token=safe key=diag.err failed_key=none"
        );
    }

    #[test]
    fn redacts_home_paths_and_emails_and_borrows_clean_input() {
        assert_eq!(
            redact_preserving_layout(r"C:\Users\alice\repo\a.rs"),
            r"~\repo\a.rs"
        );
        assert_eq!(
            redact_preserving_layout("D:/Users/Jane Doe/docs/b.txt"),
            "~/docs/b.txt"
        );
        assert_eq!(redact_preserving_layout(r"C:\Users\bob"), "~");
        assert_eq!(
            redact_preserving_layout("/Users/alice/src /home/bob"),
            "~/src ~"
        );
        assert_eq!(
            redact_preserving_layout("Email alice.smith+tag@sub.example.co.uk."),
            "Email [REDACTED_EMAIL]."
        );
        assert_eq!(
            redact_preserving_layout("not-emails: foo@bar.c foo@bar.123 foo@bar.com1"),
            "not-emails: foo@bar.c foo@bar.123 foo@bar.com1"
        );
        let clean = "line1\n  line2\tindented";
        assert!(matches!(
            redact_preserving_layout_cow(clean),
            Cow::Borrowed(_)
        ));
        assert_eq!(redact_preserving_layout(clean), clean);
        assert_eq!(redact_and_normalize("a\n\t\x07  b  "), "a b");

        // O(N) guard on adversarial hyphen-separated input with no email.
        let adversarial = "a-".repeat(20_000);
        assert!(matches!(
            redact_preserving_layout_cow(&adversarial),
            Cow::Borrowed(_)
        ));
    }

    fn collect_rs_files(dir: &Path, out: &mut Vec<std::path::PathBuf>) -> std::io::Result<()> {
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            if entry.file_type()?.is_dir() {
                collect_rs_files(&path, out)?;
            } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
                out.push(path);
            }
        }
        Ok(())
    }

    #[test]
    fn structural_guard_zero_static_regexes_in_bistre_core_src() -> std::io::Result<()> {
        let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut files = Vec::new();
        collect_rs_files(&src_dir, &mut files)?;
        assert!(files.len() > 10);
        let banned_macro = ["compile_static_", "regex!"].concat();
        let lazy_needle = ["Lazy", "Lock"].concat();
        let regex_needle = ["Re", "gex"].concat();
        for path in files {
            let text = std::fs::read_to_string(&path)?;
            assert!(
                !text.contains(&banned_macro),
                "banned macro in {}",
                path.display()
            );
            for line in text.lines() {
                let has_lazy_regex = line.contains(&lazy_needle) && line.contains(&regex_needle);
                assert!(
                    !has_lazy_regex,
                    "static lazy regex found in {}: {line}",
                    path.display()
                );
            }
        }
        Ok(())
    }
}

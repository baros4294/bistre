//! Individual token, scheme, key-value, home-path, and email matchers for `redact_scan`.

use super::redact_scan::{
    REDACTED, REDACTED_EMAIL, SHARE_CODE_PREFIX, ScanMatch, count_while, is_ascii_ws,
    is_basic_token_byte, is_bearer_token_byte, is_email_domain_byte, is_email_local_byte,
    is_kv_value_byte, is_share_code_byte, is_token_dash, is_word_boundary_after,
    is_word_boundary_before, is_word_byte, starts_with_bytes, starts_with_ignore_ascii_case,
};

const MAX_EMAIL_LOCAL_LEN: usize = 256;
const MAX_EMAIL_DOMAIN_LEN: usize = 255;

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

pub(super) fn match_share_code_end(bytes: &[u8], i: usize) -> Option<usize> {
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

pub(super) fn match_prefix_token(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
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

pub(super) fn match_scheme_or_query(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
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

pub(super) fn match_kv_secret(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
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

pub(super) fn match_home_path(bytes: &[u8], i: usize, b: u8) -> Option<ScanMatch> {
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

pub(super) fn match_email(
    bytes: &[u8],
    i: usize,
    b: u8,
    no_email_before: &mut usize,
) -> Option<ScanMatch> {
    if i < *no_email_before || !is_word_byte(b) || !is_word_boundary_before(bytes, i) {
        return None;
    }
    let local_len = count_while(bytes, i, is_email_local_byte);
    let at = i + local_len;
    if local_len > MAX_EMAIL_LOCAL_LEN || bytes.get(at) != Some(&b'@') {
        *no_email_before = at;
        return None;
    }
    let dom_start = at + 1;
    let dom_len = count_while(bytes, dom_start, is_email_domain_byte);
    let dom_end = dom_start + dom_len.min(MAX_EMAIL_DOMAIN_LEN);
    if let Some(end) = email_domain_end(bytes, dom_start, dom_end) {
        return Some(ScanMatch {
            keep_end: i,
            end,
            replacement: REDACTED_EMAIL,
        });
    }
    // If the byte after the scanned domain is not `@`, no valid email can start inside it.
    let full_dom_end = dom_start + dom_len;
    *no_email_before = if bytes.get(full_dom_end) == Some(&b'@') {
        dom_start
    } else {
        full_dom_end
    };
    None
}

//! Pure-Rust AWS Signature Version 4 request signing for S3-compatible object storage.
//!
//! Uses `bistre_crypto::sha256_hex` and `bistre_crypto::snapshot_cipher::hmac_sha256` with zero
//! additional external dependencies.

use std::time::{SystemTime, UNIX_EPOCH};

use bistre_crypto::sha256_hex;
use bistre_crypto::snapshot_cipher::{hmac_sha256, hmac_sha256_hex};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::header::{AUTHORIZATION, HOST, HeaderMap, HeaderName, HeaderValue};

/// Signed AWS `SigV4` request headers (`host`, `x-amz-content-sha256`, `x-amz-date`, `authorization`).
pub(crate) fn sign_s3_headers(
    method: &str,
    url: &reqwest::Url,
    region: &str,
    access_key: &str,
    secret_key: &str,
    payload: &[u8],
) -> BistreResult<HeaderMap> {
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let (amz_date, date_stamp) = format_amz_timestamps(now_secs);
    sign_s3_headers_at(
        method,
        url,
        region,
        access_key,
        secret_key,
        payload,
        &amz_date,
        &date_stamp,
    )
}

#[expect(
    clippy::too_many_arguments,
    reason = "Deterministic timestamp parameters enable exact AWS SigV4 unit tests."
)]
pub(crate) fn sign_s3_headers_at(
    method: &str,
    url: &reqwest::Url,
    region: &str,
    access_key: &str,
    secret_key: &str,
    payload: &[u8],
    amz_date: &str,
    date_stamp: &str,
) -> BistreResult<HeaderMap> {
    let host = format_host_header(url)?;
    let payload_hash = sha256_hex(payload);
    let canonical_uri = encode_s3_path(url.path());
    let canonical_query = canonical_query_string(url.query().unwrap_or_default());

    let canonical_headers =
        format!("host:{host}\nx-amz-content-sha256:{payload_hash}\nx-amz-date:{amz_date}\n");
    let signed_headers = "host;x-amz-content-sha256;x-amz-date";
    let canonical_request = format!(
        "{method}\n{canonical_uri}\n{canonical_query}\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    );

    let credential_scope = format!("{date_stamp}/{region}/s3/aws4_request");
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n{}",
        sha256_hex(canonical_request.as_bytes())
    );

    let k_date = hmac_sha256(
        format!("AWS4{secret_key}").as_bytes(),
        date_stamp.as_bytes(),
    );
    let k_region = hmac_sha256(&k_date, region.as_bytes());
    let k_service = hmac_sha256(&k_region, b"s3");
    let k_signing = hmac_sha256(&k_service, b"aws4_request");
    let signature = hmac_sha256_hex(&k_signing, string_to_sign.as_bytes());

    let auth = format!(
        "AWS4-HMAC-SHA256 Credential={access_key}/{credential_scope}, SignedHeaders={signed_headers}, Signature={signature}"
    );

    let mut headers = HeaderMap::new();
    let header_err =
        || BistreError::with_detail(DiagnosticKey::InvalidInput, "s3_sigv4_header_invalid");
    headers.insert(
        HOST,
        HeaderValue::from_str(&host).map_err(|_| header_err())?,
    );
    headers.insert(
        HeaderName::from_static("x-amz-content-sha256"),
        HeaderValue::from_str(&payload_hash).map_err(|_| header_err())?,
    );
    headers.insert(
        HeaderName::from_static("x-amz-date"),
        HeaderValue::from_str(amz_date).map_err(|_| header_err())?,
    );
    headers.insert(
        AUTHORIZATION,
        HeaderValue::from_str(&auth).map_err(|_| header_err())?,
    );
    Ok(headers)
}

fn format_host_header(url: &reqwest::Url) -> BistreResult<String> {
    let host = url.host_str().ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_endpoint_invalid")
    })?;
    Ok(match url.port() {
        Some(port) => format!("{host}:{port}"),
        None => host.to_owned(),
    })
}

fn encode_s3_path(path: &str) -> String {
    if path.is_empty() {
        return "/".to_owned();
    }
    let mut out = String::with_capacity(path.len());
    for byte in path.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~' | b'/') {
            out.push(char::from(byte));
        } else {
            push_pct_encoded(&mut out, byte);
        }
    }
    out
}

fn canonical_query_string(raw_query: &str) -> String {
    if raw_query.is_empty() {
        return String::new();
    }
    let mut pairs: Vec<(String, String)> = raw_query
        .split('&')
        .filter(|p| !p.is_empty())
        .map(|part| match part.split_once('=') {
            Some((k, v)) => (encode_query_part(k), encode_query_part(v)),
            None => (encode_query_part(part), String::new()),
        })
        .collect();
    pairs.sort();
    pairs
        .into_iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("&")
}

fn encode_query_part(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(byte));
        } else {
            push_pct_encoded(&mut out, byte);
        }
    }
    out
}

fn push_pct_encoded(out: &mut String, byte: u8) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    out.push('%');
    out.push(char::from(
        HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0'),
    ));
    out.push(char::from(
        HEX.get(usize::from(byte & 0x0F)).copied().unwrap_or(b'0'),
    ));
}

/// Converts Unix seconds into `(YYYYMMDDTHHMMSSZ, YYYYMMDD)` using Howard Hinnant's civil algorithm.
pub(crate) fn format_amz_timestamps(unix_secs: u64) -> (String, String) {
    let days = i64::try_from(unix_secs / 86_400).unwrap_or(0);
    let secs_of_day = unix_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = u64::try_from(z - era * 146_097).unwrap_or(0);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = i64::try_from(yoe).unwrap_or(0) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);

    let date_stamp = format!("{year:04}{month:02}{day:02}");
    let amz_date = format!("{date_stamp}T{hour:02}{minute:02}{second:02}Z");
    (amz_date, date_stamp)
}

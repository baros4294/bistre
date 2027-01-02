//! Pure-Rust AWS Signature Version 4 request canonicalization and HMAC-SHA256 signing.
//!
//! Uses `crate::sha256_hex` and `crate::snapshot_cipher::{hmac_sha256, hmac_sha256_hex}` with
//! zero additional external dependencies.

use core::fmt;

use bistre_protocol::civil_date::civil_from_days;
use zeroize::Zeroizing;

use crate::sha256_hex;
use crate::snapshot_cipher::{hmac_sha256, hmac_sha256_hex};

/// Inputs required to compute deterministic AWS `SigV4` headers for an S3 request.
#[derive(Clone, Copy)]
pub struct S3SigV4Input<'a> {
    pub method: &'a str,
    pub host: &'a str,
    pub path: &'a str,
    pub raw_query: &'a str,
    pub region: &'a str,
    pub access_key: &'a str,
    pub secret_key: &'a str,
    pub payload: &'a [u8],
    pub amz_date: &'a str,
    pub date_stamp: &'a str,
    pub extra_headers: &'a [(&'a str, &'a str)],
}

impl fmt::Debug for S3SigV4Input<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("S3SigV4Input")
            .field("method", &self.method)
            .field("host", &self.host)
            .field("path", &self.path)
            .field("region", &self.region)
            .field("access_key", &"[REDACTED]")
            .field("secret_key", &"[REDACTED]")
            .field("amz_date", &self.amz_date)
            .field("date_stamp", &self.date_stamp)
            .finish_non_exhaustive()
    }
}

/// Canonical signed header pairs and computed `Authorization` header value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignedS3Headers {
    pub signed_pairs: Vec<(String, String)>,
    pub authorization: String,
}

/// Computes sorted canonical `SigV4` headers (`host`, `x-amz-content-sha256`, `x-amz-date`, plus
/// any caller-supplied `extra_headers`) and the `AWS4-HMAC-SHA256` `Authorization` value.
#[must_use]
pub fn sign_s3_request_at(input: &S3SigV4Input<'_>) -> SignedS3Headers {
    let payload_hash = sha256_hex(input.payload);
    let canonical_uri = encode_s3_path(input.path);
    let canonical_query = canonical_query_string(input.raw_query);

    let mut signed_pairs = Vec::with_capacity(3 + input.extra_headers.len());
    signed_pairs.push(("host".to_owned(), input.host.to_owned()));
    signed_pairs.push(("x-amz-content-sha256".to_owned(), payload_hash.clone()));
    signed_pairs.push(("x-amz-date".to_owned(), input.amz_date.to_owned()));
    for (name, value) in input.extra_headers {
        signed_pairs.push((name.trim().to_ascii_lowercase(), value.trim().to_owned()));
    }
    signed_pairs.sort_unstable();

    let mut canonical_headers = String::new();
    let mut signed_header_names = Vec::with_capacity(signed_pairs.len());
    for (name, value) in &signed_pairs {
        canonical_headers.push_str(name);
        canonical_headers.push(':');
        canonical_headers.push_str(value);
        canonical_headers.push('\n');
        signed_header_names.push(name.as_str());
    }
    let signed_headers = signed_header_names.join(";");
    let canonical_request = format!(
        "{}\n{canonical_uri}\n{canonical_query}\n{canonical_headers}\n{signed_headers}\n{payload_hash}",
        input.method
    );

    let credential_scope = format!("{}/{}/s3/aws4_request", input.date_stamp, input.region);
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{}\n{credential_scope}\n{}",
        input.amz_date,
        sha256_hex(canonical_request.as_bytes())
    );

    let aws4_secret = Zeroizing::new(format!("AWS4{}", input.secret_key));
    let k_date = Zeroizing::new(hmac_sha256(
        aws4_secret.as_bytes(),
        input.date_stamp.as_bytes(),
    ));
    let k_region = Zeroizing::new(hmac_sha256(k_date.as_slice(), input.region.as_bytes()));
    let k_service = Zeroizing::new(hmac_sha256(k_region.as_slice(), b"s3"));
    let k_signing = Zeroizing::new(hmac_sha256(k_service.as_slice(), b"aws4_request"));
    let signature = hmac_sha256_hex(k_signing.as_slice(), string_to_sign.as_bytes());

    let authorization = format!(
        "AWS4-HMAC-SHA256 Credential={}/{credential_scope}, SignedHeaders={signed_headers}, Signature={signature}",
        input.access_key
    );

    SignedS3Headers {
        signed_pairs,
        authorization,
    }
}

fn pct_encode(input: &str, allow_slash: bool) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        let unreserved = byte.is_ascii_alphanumeric()
            || matches!(byte, b'-' | b'_' | b'.' | b'~')
            || (allow_slash && byte == b'/');
        if unreserved {
            out.push(char::from(byte));
        } else {
            out.push('%');
            out.push(char::from(
                HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0'),
            ));
            out.push(char::from(
                HEX.get(usize::from(byte & 0x0F)).copied().unwrap_or(b'0'),
            ));
        }
    }
    out
}

fn encode_s3_path(path: &str) -> String {
    if path.is_empty() {
        "/".to_owned()
    } else {
        pct_encode(path, true)
    }
}

fn canonical_query_string(raw_query: &str) -> String {
    if raw_query.is_empty() {
        return String::new();
    }
    let mut pairs: Vec<(String, String)> = raw_query
        .split('&')
        .filter(|p| !p.is_empty())
        .map(|part| match part.split_once('=') {
            Some((k, v)) => (pct_encode(k, false), pct_encode(v, false)),
            None => (pct_encode(part, false), String::new()),
        })
        .collect();
    pairs.sort();
    pairs
        .into_iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("&")
}

/// Converts Unix seconds into `(YYYYMMDDTHHMMSSZ, YYYYMMDD)` using Howard Hinnant's civil algorithm.
#[must_use]
pub fn format_amz_timestamps(unix_secs: u64) -> (String, String) {
    let days = i64::try_from(unix_secs / 86_400).unwrap_or(0);
    let secs_of_day = unix_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;
    let (year, month, day) = civil_from_days(days);
    let date_stamp = format!("{year:04}{month:02}{day:02}");
    let amz_date = format!("{date_stamp}T{hour:02}{minute:02}{second:02}Z");
    (amz_date, date_stamp)
}

//! AWS Signature Version 4 `HeaderMap` adapter for S3-compatible object storage.

use std::time::{SystemTime, UNIX_EPOCH};

pub(crate) use bistre_crypto::s3_sigv4::format_amz_timestamps;
use bistre_crypto::s3_sigv4::{S3SigV4Input, sign_s3_request_at};
use bistre_protocol::BistreResult;
use reqwest::header::{AUTHORIZATION, HeaderMap, HeaderName, HeaderValue};

/// Signed AWS `SigV4` request headers (`host`, `x-amz-content-sha256`, `x-amz-date`, `authorization`,
/// plus any sorted conditional `extra_headers`).
pub(crate) fn sign_s3_headers(
    method: &str,
    url: &reqwest::Url,
    creds: (&str, &str, &str),
    payload: &[u8],
    extra_headers: &[(&str, &str)],
) -> BistreResult<HeaderMap> {
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let (amz_date, date_stamp) = format_amz_timestamps(now_secs);
    sign_s3_headers_at(
        method,
        url,
        creds.0,
        creds.1,
        creds.2,
        payload,
        &amz_date,
        &date_stamp,
        extra_headers,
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
    extra_headers: &[(&str, &str)],
) -> BistreResult<HeaderMap> {
    let host = format_host_header(url)?;
    let signed = sign_s3_request_at(&S3SigV4Input {
        method,
        host: &host,
        path: url.path(),
        raw_query: url.query().unwrap_or_default(),
        region,
        access_key,
        secret_key,
        payload,
        amz_date,
        date_stamp,
        extra_headers,
    });

    let mut headers = HeaderMap::new();
    let header_err = || crate::tool_spill::err_invalid("s3_sigv4_header_invalid");
    for (name, value) in &signed.signed_pairs {
        let header_name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| header_err())?;
        let header_value = HeaderValue::from_str(value).map_err(|_| header_err())?;
        headers.insert(header_name, header_value);
    }
    headers.insert(
        AUTHORIZATION,
        HeaderValue::from_str(&signed.authorization).map_err(|_| header_err())?,
    );
    Ok(headers)
}

fn format_host_header(url: &reqwest::Url) -> BistreResult<String> {
    let host = url
        .host_str()
        .ok_or_else(|| crate::tool_spill::err_invalid("sync_endpoint_invalid"))?;
    Ok(match url.port() {
        Some(port) => format!("{host}:{port}"),
        None => host.to_owned(),
    })
}

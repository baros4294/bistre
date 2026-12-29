//! Unit tests for `http_types` and `HeaderMap`.

use super::*;

#[test]
fn header_name_and_value_reject_injection_and_control_bytes() {
    assert!(HeaderName::from_bytes(b"").is_err());
    assert!(HeaderName::from_bytes(b"Bad Name").is_err());
    assert!(HeaderName::from_bytes(b"X-Test\r\n").is_err());
    assert!(HeaderName::from_bytes(b"X-Test:1").is_err());
    assert!(HeaderName::from_bytes(b"X-Test\0").is_err());
    let normalized = HeaderName::from_bytes(b"X-Custom-Header");
    assert!(normalized.is_ok_and(|n| n.as_str() == "x-custom-header"));

    assert!(HeaderValue::from_str("ok\r\nX-Injected: 1").is_err());
    assert!(HeaderValue::from_str("ok\nline").is_err());
    assert!(HeaderValue::from_str("ok\rline").is_err());
    assert!(HeaderValue::from_str("ok\0nul").is_err());
    assert!(HeaderValue::from_bytes(&[0x7f]).is_err());
    assert!(HeaderValue::from_bytes(&[0x01]).is_err());

    let obs = HeaderValue::from_bytes(&[0xff]);
    assert!(obs.is_ok());
    assert!(obs.is_ok_and(|v| v.to_str().is_err()));

    let ok_val = HeaderValue::from_str("text/plain; charset=utf-8\t1");
    assert!(ok_val.is_ok_and(|v| v.to_str() == Ok("text/plain; charset=utf-8\t1")));
}

#[test]
fn header_map_case_insensitive_insert_append_get_all_and_remove() {
    let mut map = HeaderMap::new();
    assert!(map.is_empty());

    assert!(!map.append(
        HeaderName::from_static("set-cookie"),
        HeaderValue::from_static("a=1")
    ));
    assert!(map.append(
        HeaderName::from_static("set-cookie"),
        HeaderValue::from_static("b=2")
    ));
    assert_eq!(map.len(), 2);
    assert!(map.contains_key("Set-Cookie"));
    let all: Vec<&str> = map
        .get_all("SET-COOKIE")
        .iter()
        .filter_map(|v| match v.to_str() {
            Ok(s) => Some(s),
            Err(_) => None,
        })
        .collect();
    assert_eq!(all, vec!["a=1", "b=2"]);

    let prev = map.insert("Set-Cookie", HeaderValue::from_static("c=3"));
    assert_eq!(
        prev.as_ref().and_then(|v| match v.to_str() {
            Ok(s) => Some(s),
            Err(_) => None,
        }),
        Some("a=1")
    );
    assert_eq!(map.len(), 1);
    assert_eq!(
        map.get("set-cookie").and_then(|v| match v.to_str() {
            Ok(s) => Some(s),
            Err(_) => None,
        }),
        Some("c=3")
    );

    assert!(map.remove("SET-COOKIE").is_some());
    assert!(map.is_empty());
}

#[test]
fn status_code_and_method_invariants() {
    assert!(StatusCode::from_u16(99).is_err());
    assert!(StatusCode::from_u16(1000).is_err());
    assert!(StatusCode::from_u16(100).is_ok_and(StatusCode::is_informational));
    assert!(StatusCode::OK.is_success());
    assert!(StatusCode::FOUND.is_redirection());
    assert!(StatusCode::TOO_MANY_REQUESTS.is_client_error());
    assert!(StatusCode::SERVICE_UNAVAILABLE.is_server_error());
    assert_eq!(StatusCode::CREATED.as_u16(), 201);
    assert_eq!(StatusCode::NOT_FOUND.to_string(), "404");

    assert_eq!(Method::GET.as_str(), "GET");
    assert_eq!(Method::POST.to_string(), "POST");
    assert_eq!(Method::PUT.as_str(), "PUT");
    assert_eq!(Method::DELETE.as_str(), "DELETE");
    assert_eq!(Method::PATCH.as_str(), "PATCH");
    assert_eq!(Method::HEAD.as_str(), "HEAD");
    assert_eq!(Method::OPTIONS.as_str(), "OPTIONS");
}

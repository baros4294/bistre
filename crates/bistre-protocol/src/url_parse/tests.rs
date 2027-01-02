use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn url_parse_norm_whatwg_ipv4_res() -> TestResult {
    assert_eq!(
        Url::parse("http://0x7f000001/")?.host_str(),
        Some("127.0.0.1")
    );
    assert_eq!(
        Url::parse("http://2130706433/")?.host_str(),
        Some("127.0.0.1")
    );
    assert_eq!(Url::parse("http://127.1/")?.host_str(), Some("127.0.0.1"));

    let base = Url::parse("https://example.com/a/b/page.html?x=1")?;
    assert_eq!(base.join("../c")?.as_str(), "https://example.com/a/c");
    assert_eq!(
        base.join("/root?k=v")?.as_str(),
        "https://example.com/root?k=v"
    );
    assert_eq!(
        base.join("//cdn.example.com/js")?.as_str(),
        "https://cdn.example.com/js"
    );

    let mut edited = Url::parse("https://example.com/api?a=1")?;
    edited.query_pairs_mut().append_pair("key", "a b&c");
    assert_eq!(edited.as_str(), "https://example.com/api?a=1&key=a+b%26c");
    let pairs: Vec<(String, String)> = edited
        .query_pairs()
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    assert_eq!(
        pairs,
        vec![
            ("a".to_owned(), "1".to_owned()),
            ("key".to_owned(), "a b&c".to_owned()),
        ]
    );
    Ok(())
}

#[test]
fn url_parse_removes_dot_segments() -> TestResult {
    assert_eq!(
        Url::parse("https://example.com/public/../admin/secret")?.path(),
        "/admin/secret"
    );
    assert_eq!(
        Url::parse("https://example.com/./public/../../admin")?.path(),
        "/admin"
    );
    assert_eq!(
        Url::parse("https://[0:0:0:0:0:0:0:1]:8443/mcp")?.host_str(),
        Some("[::1]")
    );
    assert_eq!(
        Url::parse("https://[2001:DB8::1]/search")?.host_str(),
        Some("[2001:db8::1]")
    );
    assert!(Url::parse("https://[[::1]]/mcp").is_err());
    Ok(())
}

#[test]
fn url_debug_redacts_password() -> TestResult {
    let url = Url::parse("https://alice:super-secret@example.com/path")?;
    let rendered = format!("{url:?}");
    assert!(rendered.contains("[REDACTED]"));
    assert!(!rendered.contains("super-secret"));
    Ok(())
}

#[test]
fn url_join_rej_control_chars_crlf() -> TestResult {
    let base = Url::parse("https://example.com/api/v1")?;
    assert!(base.join("/ok\r\nX-Injected: 1").is_err());
    assert!(base.join("next\nline").is_err());
    assert!(base.join("has\tcontrol").is_err());
    assert!(base.join("has space").is_err());
    Ok(())
}

//! Unit and adversarial O(N) regression tests for `redact_scan`.

use std::borrow::Cow;
use std::time::Instant;

use super::*;

#[test]
fn redacts_pfx_tok_classes_obey() {
    let jwt =
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c";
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
fn redacts_schemes_hdrs_queries_kv() {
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
fn redacts_home_paths_emails() {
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
    assert_eq!(redact_normalize("a\n\t\x07  b  "), "a b");
}

#[test]
fn linear_time_adversarial_non() {
    let cases = [
        "a-".repeat(25_000),
        format!("a@{}", "b1.".repeat(20_000)),
        format!("a@{}", "a.".repeat(20_000)),
        format!("token{}", " ".repeat(40_000)),
        format!("https://{}", "a:".repeat(20_000)),
        format!(r"C:\Users\{}", " ".repeat(40_000)),
    ];
    let started = Instant::now();
    for input in &cases {
        assert!(matches!(
            redact_preserving_layout_cow(input),
            Cow::Borrowed(_)
        ));
    }
    assert!(
        started.elapsed().as_secs() < 2,
        "adversarial scanner inputs must complete in linear time"
    );
}

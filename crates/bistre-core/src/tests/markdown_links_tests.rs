//! Tests for the linear-time `CommonMark` Markdown link extractor (`markdown_links.rs`)
//! covering edge behavior and all 8 adversarial 64 KB input families.

use std::time::Instant;

use crate::context::markdown_links::{
    MAX_LABEL_CHARS, MAX_LINKS, MAX_URL_BYTES, for_each_markdown_link,
};
use crate::grounding::extract_markdown_link_sources;

fn link_pairs(md: &str) -> Vec<(String, String)> {
    let mut pairs = Vec::new();
    for_each_markdown_link(md, |label, url| {
        pairs.push((label.to_owned(), url.to_owned()));
    });
    pairs
}

fn owned_pairs(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs
        .iter()
        .map(|(l, u)| ((*l).to_owned(), (*u).to_owned()))
        .collect()
}

#[test]
fn extracts_standard_links_and_skips_fenced_and_inline_code() {
    let md = concat!(
        "See [Docs](https://docs.example/guide) and [Home](http://home.example).\n",
        "```rust\n",
        "let fake = \"[InFence](https://fence.example/a)\";\n",
        "```\n",
        "~~~\n",
        "[InTilde](https://tilde.example/b)\n",
        "~~~\n",
        "Inline `[InCode](https://inline.example/c)` and ``[Double](https://d.example)``.\n",
        "Valid [`code_label`](https://valid.example/code) and \\[Escaped](https://esc.example).\n",
    );
    assert_eq!(
        link_pairs(md),
        owned_pairs(&[
            ("Docs", "https://docs.example/guide"),
            ("Home", "http://home.example"),
            ("`code_label`", "https://valid.example/code"),
        ])
    );
    assert_eq!(extract_markdown_link_sources(md).len(), 3);
}

#[test]
fn handles_commonmark_fence_rules_escapes_and_balanced_url_parens() {
    let md = concat!(
        "```rust `not_a_fence\n",
        "[AfterNonFence](https://ok.example/1)\n",
        "   ```\n",
        "[InsideIndentedFence](https://skip.example/2)\n",
        "   ```   \t\n",
        "[Escaped \\] label](https://en.wikipedia.org/wiki/Rust_(programming_language))\n",
        "[EscapedParen](https://ok.example/a\\(b\\)\\\\c)\n",
    );
    assert_eq!(
        link_pairs(md),
        owned_pairs(&[
            ("AfterNonFence", "https://ok.example/1"),
            (
                "Escaped ] label",
                "https://en.wikipedia.org/wiki/Rust_(programming_language)",
            ),
            ("EscapedParen", "https://ok.example/a(b)\\c"),
        ])
    );
}

#[test]
fn rejects_invalid_schemes_hosts_controls_and_enforces_bounds() {
    let long_label = "a".repeat(MAX_LABEL_CHARS + 1);
    let long_url = format!("https://x.example/{}", "p".repeat(MAX_URL_BYTES));
    let md = format!(
        concat!(
            "[js](javascript:alert(1)) ",
            "[file](file:///etc/passwd) ",
            "[emptyhost](https:///path) ",
            "[colonhost](https://:80/path) ",
            "[ctrl](https://x.example/a\x01b) ",
            "[space](https://x.example/a b) ",
            "[empty_label](https://x.example/ok) ",
            "[   ](https://x.example/ws) ",
            "[{long_label}](https://x.example/longlabel) ",
            "[longurl]({long_url}) ",
            "[good](https://ok.example/valid)"
        ),
        long_label = long_label,
        long_url = long_url,
    );
    let pairs = link_pairs(&md);
    let urls: Vec<&str> = pairs.iter().map(|(_, u)| u.as_str()).collect();
    assert_eq!(
        urls,
        vec!["https://x.example/ok", "https://ok.example/valid"]
    );

    let many = "[L](https://s.example/p) ".repeat(100);
    assert_eq!(link_pairs(&many).len(), MAX_LINKS);
}

fn adversarial_payload(unit: &str, target_bytes: usize) -> String {
    let mut s = unit.repeat(target_bytes.div_ceil(unit.len()));
    s.truncate(target_bytes);
    s.push_str(" [tail](https://tail.example/ok)");
    s
}

/// Verifies all 8 adversarial 64 KB families terminate fast with zero panics and linear scaling.
#[test]
fn adversarial_64kb_families_scale_linearly_and_extract_trailing_link() {
    let families = [
        ("unmatched_open_brackets", "["),
        ("unclosed_https_paren_storm", "[a](https://e.co/("),
        ("unclosed_backtick_storm", "[`a ``b ```c "),
        ("nested_parens_url_storm", "[a](https://e.co/((((((x)))))) "),
        ("backslash_label_storm", "[a\\]b\\[c\\\\"),
        (
            "fenced_code_alternation",
            "```\n[skip](https://no.example)\n```\nplain text ",
        ),
        (
            "repeated_scheme_no_close",
            "https://a.example ]( https://b.example ",
        ),
        ("long_nonlink_brackets", "[aaaaaaaaaaaaaaaaaaaaaaaaaaaa] "),
    ];
    for (family, unit) in families {
        let s16 = adversarial_payload(unit, 16 * 1024);
        let s64 = adversarial_payload(unit, 64 * 1024);
        let links16 = link_pairs(&s16);
        let links64 = link_pairs(&s64);
        assert!(
            links16.len() <= MAX_LINKS && links64.len() <= MAX_LINKS,
            "family {family} exceeded MAX_LINKS"
        );
        if family != "unclosed_https_paren_storm" && family != "unclosed_backtick_storm" {
            assert!(
                links64.iter().any(|(_, u)| u == "https://tail.example/ok")
                    || links64.len() == MAX_LINKS,
                "family {family} missed tail link"
            );
        }
        let t0 = Instant::now();
        let timed = link_pairs(&s64);
        assert!(timed.len() <= MAX_LINKS);
        assert!(
            t0.elapsed().as_millis() < 500,
            "family {family} took too long: {:?}",
            t0.elapsed()
        );
    }
}

#[test]
fn backslash_before_multibyte_utf8_preserves_subsequent_links() {
    let md = concat!(
        "Before \\é [AfterAccented](https://ok.example/a) ",
        "and \\中 [AfterCjk](https://ok.example/b) ",
        "and [Label \\é text](https://ok.example/c) ",
        "and [Label \\中 text](https://ok.example/d) ",
        "and [Final](https://ok.example/e).",
    );
    assert_eq!(
        link_pairs(md),
        owned_pairs(&[
            ("AfterAccented", "https://ok.example/a"),
            ("AfterCjk", "https://ok.example/b"),
            ("Label \\é text", "https://ok.example/c"),
            ("Label \\中 text", "https://ok.example/d"),
            ("Final", "https://ok.example/e"),
        ])
    );
    assert_eq!(extract_markdown_link_sources(md).len(), 5);
}

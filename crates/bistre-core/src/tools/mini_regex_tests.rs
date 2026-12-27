//! Unit and differential parity tests for `tools/mini_regex.rs`.

use super::{MiniRegex, MiniRegexScratch};

#[test]
fn matches_core_constructs_and_flags() -> Result<(), ()> {
    assert!(MiniRegex::new("needle")?.is_match("beta needle"));
    assert!(!MiniRegex::new("^needle$")?.is_match("beta needle"));
    assert!(MiniRegex::new("^beta.*needle$")?.is_match("beta 123 needle"));
    assert!(!MiniRegex::new("a.b")?.is_match("a\nb"));
    assert!(MiniRegex::new("err(or)?|warn+")?.is_match("warnnn"));
    assert!(MiniRegex::new("(?:foo|bar)_\\d+\\w*\\s+\\S+")?.is_match("bar_42x  ok"));
    assert!(MiniRegex::new("[^0-9a-z]+")?.is_match("ABC!"));
    assert!(!MiniRegex::new("^[a-z]+$")?.is_match("abc1"));
    assert!(MiniRegex::new("(?i)error:\\s+[a-z]+")?.is_match("ERROR: Timeout"));
    assert!(!MiniRegex::new("(?i)foo(?-i)BAR")?.is_match("FOObar"));
    assert!(MiniRegex::new("(?i:foo)BAR")?.is_match("FOOBAR"));
    assert!(!MiniRegex::new("(?i:foo)BAR")?.is_match("FOObar"));
    assert!(MiniRegex::new("\\[\\d+\\.\\d+\\]")?.is_match("[12.34]"));
    assert!(MiniRegex::new("[-a]+")?.is_match("-a-"));
    assert!(MiniRegex::new("[]a]+")?.is_match("]a"));
    Ok(())
}

#[test]
fn matches_bounded_repetitions_and_word_boundaries() -> Result<(), ()> {
    assert!(MiniRegex::new("^a{3}$")?.is_match("aaa"));
    assert!(!MiniRegex::new("^a{3}$")?.is_match("aa"));
    assert!(MiniRegex::new("^a{2,4}$")?.is_match("aaa"));
    assert!(!MiniRegex::new("^a{2,4}$")?.is_match("aaaaa"));
    assert!(MiniRegex::new("^a{2,}$")?.is_match("aaaaa"));
    assert!(!MiniRegex::new("^a{2,}$")?.is_match("a"));
    assert!(MiniRegex::new("^ab{0}c$")?.is_match("ac"));
    assert!(MiniRegex::new("^ab{0,2}c$")?.is_match("abc"));
    assert!(MiniRegex::new("^(ab|cd){2,3}?$")?.is_match("abcdab"));
    assert!(MiniRegex::new("fn main\\(\\) \\{")?.is_match("pub fn main() {"));
    assert!(MiniRegex::new("\\berr\\b")?.is_match("fatal err: boom"));
    assert!(!MiniRegex::new("\\berr\\b")?.is_match("error"));
    assert!(MiniRegex::new("\\Berr\\B")?.is_match("berry"));
    assert!(!MiniRegex::new("\\Berr\\B")?.is_match("err"));
    assert!(!MiniRegex::new("\\b")?.is_match(""));
    assert!(MiniRegex::new("\\B")?.is_match(""));
    Ok(())
}

#[test]
fn rejects_malformed_syntax_and_excessive_bounds() {
    let bad_patterns = [
        "(",
        ")",
        "(abc",
        "abc)",
        "[abc",
        "[]",
        "[^]",
        "[z-a]",
        "[\\d-a]",
        "*abc",
        "+abc",
        "?abc",
        "{2}abc",
        "a**",
        "a{}",
        "a{,2}",
        "a{foo}",
        "a{3,2}",
        "a{1,2}{3}",
        "a{3000}",
        "(?i)*",
        "(?i){2}",
        "(?=abc)",
        "(?-)",
        "abc\\",
        "\\q",
        "\\1",
    ];
    for pat in bad_patterns {
        assert!(MiniRegex::new(pat).is_err(), "expected Err for {pat:?}");
    }
    assert!(MiniRegex::new(&"a".repeat(1024)).is_ok());
    assert!(MiniRegex::new(&"a".repeat(1025)).is_err());
    assert!(MiniRegex::new(&format!("{}{}", "(".repeat(35), ")".repeat(35))).is_err());
}

#[test]
fn adversarial_linear_time_pattern_completes_fast() -> Result<(), ()> {
    let pattern = format!("{}{}", "a?".repeat(30), "a".repeat(30));
    let re = MiniRegex::new(&pattern)?;
    assert!(re.is_match(&"a".repeat(30)));
    assert!(!re.is_match(&"a".repeat(29)));
    assert!(MiniRegex::new("(a*)*b")?.is_match(&format!("{}b", "a".repeat(64))));
    assert!(!MiniRegex::new("(a*)*b")?.is_match(&"a".repeat(64)));
    Ok(())
}

#[test]
fn scratch_reuse_avoids_reallocation_across_lines() -> Result<(), ()> {
    let re = MiniRegex::new("\\b(error|warn)\\s+code=\\d{2,4}\\b")?;
    let mut scratch = MiniRegexScratch::new();
    assert!(re.is_match_with("error code=404", &mut scratch));
    let curr_cap = scratch.curr.capacity();
    let next_cap = scratch.next.capacity();
    let work_cap = scratch.sim.work.capacity();
    let visited_cap = scratch.sim.visited.capacity();
    let mut hits = 0_usize;
    for i in 0..2_000_usize {
        let line = if i % 10 == 0 {
            format!("line {i}: warn code={:03} ok", i % 1000)
        } else {
            format!("line {i}: info nothing to see here")
        };
        if re.is_match_with(&line, &mut scratch) {
            hits = hits.saturating_add(1);
        }
    }
    assert_eq!(hits, 200);
    assert_eq!(scratch.curr.capacity(), curr_cap);
    assert_eq!(scratch.next.capacity(), next_cap);
    assert_eq!(scratch.sim.work.capacity(), work_cap);
    assert_eq!(scratch.sim.visited.capacity(), visited_cap);
    Ok(())
}

#[test]
fn differential_parity_with_regex_lite() -> Result<(), String> {
    let patterns = [
        "",
        "abc",
        "^abc$",
        "a.b",
        "a*b+c?",
        "a*?b+?c??",
        "foo|bar|",
        "|foo",
        "(ab|cd)+",
        "(?:[a-z0-9_]+)-(\\d+)",
        "[^a-z]+",
        "\\d+\\D\\w+\\W\\s+\\S+",
        "(?i)hello\\s+world",
        "(?i)a|b",
        "((?i)a)b",
        "(?i:[^a])",
        "\\.[a-z-]+$",
        "[-a-z]+",
        "[a-z-]+",
        "[]a]+",
        "a{0}",
        "a{2}",
        "a{2,}",
        "a{2,4}",
        "a{0,2}?",
        "(ab|cd){2,3}",
        "\\bfoo\\b",
        "\\Bfoo\\B",
        "\\b\\w{3,5}\\b",
        "fn main\\(\\) \\{",
        "a\\{foo\\}",
    ];
    let haystacks = [
        "",
        "abc",
        "xabcy",
        "a\nb",
        "axb",
        "bb",
        "abbbbc",
        "foo",
        "bar",
        "foobar",
        "xfoox",
        "foo bar",
        "abcdab",
        "test_1-42",
        "123!@#",
        "12x_! \tZ",
        "HELLO   wOrLd",
        "A",
        "B",
        "Ab",
        "AB",
        "a",
        "aa",
        "aaaa",
        "aaaaa",
        ".foo-bar",
        "-z",
        "a-",
        "]a]",
        "fn main() {",
        "a{foo}",
    ];
    let mut scratch = MiniRegexScratch::new();
    for pat in patterns {
        let expected_re = regex_lite::Regex::new(pat)
            .map_err(|err| format!("regex_lite failed on {pat:?}: {err}"))?;
        let actual_re = MiniRegex::new(pat).map_err(|()| format!("MiniRegex failed on {pat:?}"))?;
        for text in haystacks {
            assert_eq!(
                actual_re.is_match_with(text, &mut scratch),
                expected_re.is_match(text),
                "mismatch for pattern {pat:?} on haystack {text:?}"
            );
        }
    }
    Ok(())
}

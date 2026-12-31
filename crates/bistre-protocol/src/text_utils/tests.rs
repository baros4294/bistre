use std::path::{Path, PathBuf};

use crate::search_filter::SearchHighlightRange;

use super::*;

#[test]
fn parse_rust_log_level_directives() {
    use tracing::level_filters::LevelFilter;
    assert_eq!(parse_rust_log_level(None), LevelFilter::ERROR);
    assert_eq!(parse_rust_log_level(Some("")), LevelFilter::ERROR);
    assert_eq!(parse_rust_log_level(Some("info")), LevelFilter::INFO);
    assert_eq!(parse_rust_log_level(Some("OFF")), LevelFilter::OFF);
    assert_eq!(
        parse_rust_log_level(Some("warn,bistre_core=debug")),
        LevelFilter::DEBUG
    );
    assert_eq!(
        parse_rust_log_level(Some("bistre_daemon=trace,unknown")),
        LevelFilter::TRACE
    );
}

#[test]
fn data_dir_relocation_roundtrips_internal_paths_rejects_traversal() {
    let base_a = Path::new("/tmp/bistre_reloc_a");
    let base_b = Path::new("/tmp/bistre_reloc_b");
    let internal = base_a.join("workspaces").join("notes");
    let stored = relativize_under_data_dir(base_a, &internal.to_string_lossy());
    assert_eq!(stored, "${DATA_DIR}/workspaces/notes");
    let relocated = resolve_under_data_dir(base_b, &stored);
    assert_eq!(
        PathBuf::from(&relocated),
        base_b.join("workspaces").join("notes")
    );

    let kv_stored = rewrite_relocatable_kv(
        "agent.workspace_root",
        internal.to_string_lossy().into_owned(),
        Some(base_a),
        true,
    );
    assert_eq!(kv_stored, "${DATA_DIR}/workspaces/notes");
    let kv_reloc = rewrite_relocatable_kv("agent.workspace_root", kv_stored, Some(base_b), false);
    assert_eq!(
        PathBuf::from(&kv_reloc),
        base_b.join("workspaces").join("notes")
    );

    let external = "/var/opt/external_repo";
    assert_eq!(relativize_under_data_dir(base_a, external), external);
    assert_eq!(resolve_under_data_dir(base_b, external), external);
    assert_eq!(resolve_under_data_dir(base_b, "${DATA_DIR}/../escape"), "");
}

#[test]
fn strip_markdown_snippet_strips_syntax_preserves_prose_snake() {
    let raw = concat!(
        "## Clean Single-Writer WAL Pattern\n\n",
        "Isolating **writes** with `PRAGMA wal_checkpoint` and ",
        "[SQLite docs](https://sqlite.org) keeps _fast_ reads.\n",
        "- **Writer**: `READ_WRITE` handle\n",
        "> Quoted ~~old~~ note with snake_case_id and İstanbul",
    );
    assert_eq!(
        strip_markdown_snippet(raw),
        concat!(
            "Clean Single-Writer WAL Pattern \u{00B7} ",
            "Isolating writes with PRAGMA wal_checkpoint and SQLite docs keeps fast reads. ",
            "Writer: READ_WRITE handle ",
            "Quoted old note with snake_case_id and İstanbul",
        )
    );
    assert_eq!(
        strip_markdown_snippet("```rust\nlet x = 1;\n```"),
        "let x = 1;"
    );
    assert_eq!(strip_markdown_snippet("~~~py\nprint(1)\n~~~"), "print(1)");
    assert_eq!(strip_markdown_snippet(""), "");
    assert_eq!(
        strip_markdown_snippet("### Title ###\n\n1. First *item*\n2) __Second__ ![logo](img.png)"),
        "Title \u{00B7} First item Second logo"
    );
    assert_eq!(
        strip_markdown_snippet("Sentence ends.\n\nNext paragraph."),
        "Sentence ends. Next paragraph."
    );
    assert_eq!(
        strip_markdown_snippet("## **設計**ガイド\n\n[API設計](https://example.com)と`code_id`"),
        "設計ガイド \u{00B7} API設計とcode_id"
    );
}

fn utf16_slice(s: &str, range: SearchHighlightRange) -> String {
    let units: Vec<u16> = s.encode_utf16().collect();
    let start = usize::try_from(range.start).unwrap_or(0);
    let end = usize::try_from(range.end).unwrap_or(0);
    String::from_utf16_lossy(units.get(start..end).unwrap_or_default())
}

#[test]
fn strip_markdown_snippet_normalizes_latex_preserves_currency() {
    let math = concat!(
        "Throughput $\\tau$ and $\\Delta t = 16\\text{ms}$:\n\n",
        "$$\nT_{\\text{frame}} = \\frac{C_{\\text{layout}} + C_{\\text{paint}}}{\\sqrt{N_{\\text{slivers}}}}\n$$\n\n",
        "Inline \\(\\alpha + \\mathrm{beta}\\) and \\[\\sqrt{x} \\le \\infty\\]. ",
        "Price is $10 to $20 for snake_case_id."
    );
    let stripped = strip_markdown_snippet(math);
    assert_eq!(
        stripped,
        concat!(
            "Throughput \u{03C4} and \u{0394} t = 16ms: ",
            "T_frame = C_layout + C_paint / sqrt(N_slivers) \u{00B7} ",
            "Inline \u{03B1} + beta and sqrt(x) \u{2264} \u{221E}. ",
            "Price is $10 to $20 for snake_case_id."
        )
    );
    assert!(!stripped.contains("\\text"));
    assert!(!stripped.contains("\\frac"));
    assert!(!stripped.contains("$$"));
}

#[test]
fn build_search_snippet_centers_multi_term_emits_utf16_ranges() {
    let md = "## Clean **WAL** Pattern\n\nUse `wal_checkpoint`.";
    let s1 = build_search_snippet(md, &["wal"]);
    assert_eq!(s1.text, "Clean WAL Pattern \u{00B7} Use wal_checkpoint.");
    assert!(!s1.text.contains('['));
    let matched1: Vec<String> = s1
        .highlight_ranges
        .iter()
        .map(|&r| utf16_slice(&s1.text, r))
        .collect();
    assert_eq!(matched1, vec!["WAL", "wal"]);

    let turkish = "## **İstanbul** Notes\n\nCheck `snake_case_id` target.";
    let s2 = build_search_snippet(turkish, &["target"]);
    assert_eq!(
        s2.text,
        "İstanbul Notes \u{00B7} Check snake_case_id target."
    );
    assert_eq!(
        s2.highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&s2.text, r))
            .collect::<Vec<_>>(),
        vec!["target"]
    );

    let emoji = "Prefix \u{1F525} \u{0130}stanbul \u{1F680} launch";
    let s3 = build_search_snippet(emoji, &["\u{1F680}", "\u{0130}stanbul"]);
    assert_eq!(
        s3.highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&s3.text, r))
            .collect::<Vec<_>>(),
        vec!["\u{0130}stanbul", "\u{1F680}"]
    );

    let long_doc = format!(
        "{}SQLite checkpoint tuning{}",
        "a ".repeat(40),
        " b".repeat(40)
    );
    let s4 = build_search_snippet(&long_doc, &["missing", "checkpoint"]);
    assert!(s4.text.starts_with("..."));
    assert!(s4.text.ends_with("..."));
    assert_eq!(
        s4.highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&s4.text, r))
            .collect::<Vec<_>>(),
        vec!["checkpoint"]
    );

    let cjk = build_search_snippet("## 設計メモ\n\n**API設計**の詳細", &["api設計"]);
    assert_eq!(cjk.text, "設計メモ \u{00B7} API設計の詳細");
    assert_eq!(
        cjk.highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&cjk.text, r))
            .collect::<Vec<_>>(),
        vec!["API設計"]
    );
    assert_eq!(build_search_snippet("```\n```", &["x"]).text, "");
    assert_eq!(build_search_snippet("", &["x"]).text, "");
}

#[test]
fn strip_markdown_snippet_strips_gfm_tables_thematic_breaks() {
    let report = concat!(
        "## Benchmarks\n\n",
        "| Layer | Engine | Target |\n",
        "| :--- | :---: | ---: |\n",
        "| Daemon | **Rust Tokio** | <= 30 MB |\n",
        "| Storage | `SQLite WAL` | p95 <= 15 ms |\n\n",
        "---\n\n",
        "Frame budget stays under 16ms."
    );
    let stripped = strip_markdown_snippet(report);
    assert_eq!(
        stripped,
        concat!(
            "Benchmarks \u{00B7} ",
            "Layer, Engine, Target \u{00B7} ",
            "Daemon, Rust Tokio, <= 30 MB \u{00B7} ",
            "Storage, SQLite WAL, p95 <= 15 ms \u{00B7} ",
            "Frame budget stays under 16ms."
        )
    );
    assert!(!stripped.contains('|'));
    assert!(!stripped.contains("---"));

    let s_ascii = build_search_snippet(report, &["wal"]);
    assert!(!s_ascii.text.contains('|'));
    assert_eq!(
        s_ascii
            .highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&s_ascii.text, r))
            .collect::<Vec<_>>(),
        vec!["WAL"]
    );

    let mixed = concat!(
        "***\n",
        "___\n",
        "| 地域 | Status | Note |\n",
        "| --- | --- | --- |\n",
        "| 東京 \u{1F680} | **İstanbul** | `a | b` and x\\|y |\n"
    );
    let s_uni = build_search_snippet(mixed, &["\u{1F680}", "İstanbul", "東京"]);
    assert_eq!(
        s_uni.text,
        "地域, Status, Note \u{00B7} 東京 \u{1F680}, İstanbul, a | b and x|y"
    );
    assert_eq!(
        s_uni
            .highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&s_uni.text, r))
            .collect::<Vec<_>>(),
        vec!["東京", "\u{1F680}", "İstanbul"]
    );

    // Rust closures and logical OR outside table syntax are preserved.
    let code = "conn.query_row(sql, [], |r| r.get(0)) || fallback";
    assert_eq!(strip_markdown_snippet(code), code);
}

#[test]
fn id_ref_rewriter_incremental_mixed_uuid_hex64_and_fallback() {
    let old_uuid = "01955555-aaaa-7bbb-8ccc-111111111111";
    let new_uuid = "01955555-aaaa-7bbb-8ccc-222222222222";
    let old_hex_a = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    let new_hex_a = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    let old_hex_b = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let new_hex_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    let mut rewriter = IdRefRewriter::new();
    assert!(rewriter.is_empty());
    rewriter.insert("", "ignored");
    rewriter.insert(old_uuid, old_uuid);
    assert!(rewriter.is_empty());

    rewriter.insert(old_uuid, new_uuid);
    rewriter.insert(old_hex_a, new_hex_a);
    let step1 = format!(r#"{{"thread":"{old_uuid}","node":"{old_hex_a}","later":"{old_hex_b}"}}"#);
    assert_eq!(
        rewriter.rewrite(step1),
        format!(r#"{{"thread":"{new_uuid}","node":"{new_hex_a}","later":"{old_hex_b}"}}"#)
    );

    // Incremental insertion adds old_hex_b and a non-standard fallback key to the same rewriter.
    rewriter.insert(old_hex_b, new_hex_b);
    rewriter.insert("legacy_key_1", "legacy_key_2");
    let step2 = format!(
        r#"{{"thread":"{old_uuid}","pair":"{old_hex_a}{old_hex_b}","ref":"x{old_hex_a}","k":"legacy_key_1"}}"#
    );
    assert_eq!(
        rewriter.rewrite(step2),
        format!(
            r#"{{"thread":"{new_uuid}","pair":"{new_hex_a}{new_hex_b}","ref":"x{new_hex_a}","k":"legacy_key_2"}}"#
        )
    );
}

#[test]
fn id_ref_rewriter_zero_alloc_on_miss_and_non_hex_boundary() {
    let old_uuid = "01955555-aaaa-7bbb-8ccc-333333333333";
    let new_uuid = "01955555-aaaa-7bbb-8ccc-444444444444";
    let old_hex = "1111111111111111111111111111111111111111111111111111111111111111";
    let new_hex = "2222222222222222222222222222222222222222222222222222222222222222";
    let other_hex = "3333333333333333333333333333333333333333333333333333333333333333";
    let other_uuid = "01955555-aaaa-7bbb-8ccc-999999999999";

    let mut rewriter = IdRefRewriter::new();
    rewriter.insert(old_uuid, new_uuid);
    rewriter.insert(old_hex, new_hex);

    let miss = format!(r#"{{"thread":"{other_uuid}","node":"{other_hex}","note":"no match"}}"#);
    let orig_ptr = miss.as_ptr();
    let orig_cap = miss.capacity();
    let out = rewriter.rewrite(miss);
    assert_eq!(out.as_ptr(), orig_ptr);
    assert_eq!(out.capacity(), orig_cap);

    // Uppercase 64-byte hex is not a lowercase BLAKE3 key and uses the fallback bucket.
    let upper_hex = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    let mut upper_rewriter = IdRefRewriter::new();
    upper_rewriter.insert(upper_hex, new_hex);
    assert_eq!(
        upper_rewriter.rewrite(format!("id={upper_hex}")),
        format!("id={new_hex}")
    );
    let miss2 = String::from("id=no_upper_match_here");
    let ptr2 = miss2.as_ptr();
    let out2 = upper_rewriter.rewrite(miss2);
    assert_eq!(out2.as_ptr(), ptr2);
}

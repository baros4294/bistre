//! Documentation link, reference, CLI flag, and minimal markdown guard tests.

use crate::Finding;

#[test]
fn doc_links_catches_broken_allows_valid_external_anchor_fenced() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-links-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs/sub")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("EXISTING.md"), "# Exists\n")?;
    crate::io_util::write_string(
        &root.join("README.md"),
        concat!(
            "[ok](EXISTING.md)\n",
            "[frag](EXISTING.md#section)\n",
            "[query](EXISTING.md?raw=1)\n",
            "[dir](docs/sub/)\n",
            "[ext1](https://example.com/a)\n",
            "[ext2](http://example.com/b)\n",
            "[mail](mailto:test@example.com)\n",
            "[anchor](#local-heading)\n",
            "```md\n",
            "[ignored-in-fence](MISSING_FENCED.md)\n",
            "```\n",
            "[broken](MISSING_ROOT.md)\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("docs/GUIDE.md"),
        "[parent](../EXISTING.md)\n[missing-doc](NO_SUCH.md#top)\n",
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::text_checks::check_doc_links(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings
            .iter()
            .any(|f| f.file == "README.md" && f.line == 12 && f.rule == "doc-link"),
        "expected broken link finding in README.md:12, got: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "docs/GUIDE.md" && f.line == 2 && f.rule == "doc-link"),
        "expected broken link finding in docs/GUIDE.md:2, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_links_checks_html_src_href_relative_paths() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-html-links-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("assets")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("assets/logo.png"), "png")?;
    crate::io_util::write_string(&root.join("LICENSE"), "MIT\n")?;
    crate::io_util::write_string(
        &root.join("README.md"),
        concat!(
            "<img src=\"assets/logo.png\" alt=\"ok\" />\n",
            "<a href=\"LICENSE\"><img src=\"https://example.com/badge.svg\" /></a>\n",
            "<a href='LICENSE#top'>single</a> <a href=\"http://example.com\">http</a>\n",
            "<a href=\"mailto:a@b.com\">mail</a> <a href=\"#anchor\">anchor</a>\n",
            "`<img src=\"assets/ignored-inline-code.png\" />`\n",
            "```html\n",
            "<img src=\"assets/ignored-fenced.png\" />\n",
            "<a href=\"MISSING_FENCED.md\">skip</a>\n",
            "```\n",
            "<img src=\"assets/missing.png\" alt=\"broken\" />\n",
            "<a href=\"MISSING_DOC.md#sec\">broken</a>\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::text_checks::check_doc_links(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "README.md"
                && f.line == 10
                && f.rule == "doc-link"
                && f.message.contains("assets/missing.png")
        }),
        "expected broken img src finding in README.md:10, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "README.md"
                && f.line == 11
                && f.rule == "doc-link"
                && f.message.contains("MISSING_DOC.md#sec")
        }),
        "expected broken a href finding in README.md:11, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_links_checks_agents_md_changelog_md() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-agents-links-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("docs/OK.md"), "# Ok\n")?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        "[ok](docs/OK.md)\n[broken](docs/GONE.md)\n",
    )?;
    crate::io_util::write_string(
        &root.join("CHANGELOG.md"),
        "[ok](docs/OK.md)\n[broken](docs/specs/00-architecture.md)\nHistorical `just removed-recipe` and `tools/bistre_guard/**`.\n",
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&idx, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut ref_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        link_findings.len(),
        2,
        "expected 2 findings, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/GONE.md")
        }),
        "expected broken link finding in AGENTS.md:2, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "CHANGELOG.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/specs/00-architecture.md")
        }),
        "expected broken link finding in CHANGELOG.md:2, got: {link_findings:?}"
    );
    assert!(
        ref_findings.is_empty(),
        "expected CHANGELOG.md historical refs to be skipped by check_doc_refs, got: {ref_findings:?}"
    );
    Ok(())
}

#[test]
fn doc_refs_catches_stale_just_recipes_allows_valid_ones() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-just-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("justfile"),
        concat!(
            "set shell := [\"bash\", \"-c\"]\n",
            "alias c := check\n",
            "check:\n",
            "    echo ok\n",
            "bump part:\n",
            "    echo {{part}}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        concat!(
            "Run `just check`, `just c`, `just bump minor`, `just --list`, `just <recipe>`.\n",
            "Install with `cargo install just`.\n",
            "Stale inline: `just codegen-frb` and `just policy-verify`.\n",
            "```bash\n",
            "# just ignored-comment\n",
            "just check\n",
            "just dead-code --strict\n",
            "```\n",
            "```text\n",
            "just ignored-in-text-fence\n",
            "```\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 3, "expected 3 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 3
                && f.rule == "doc-just-recipe"
                && f.message.contains("codegen-frb")
        }),
        "expected codegen-frb finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 3
                && f.rule == "doc-just-recipe"
                && f.message.contains("policy-verify")
        }),
        "expected policy-verify finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 7
                && f.rule == "doc-just-recipe"
                && f.message.contains("dead-code")
        }),
        "expected dead-code finding in bash fence, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_refs_catches_deleted_repo_paths_handles_globs() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-paths-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("tools/bistre-tool")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/plan")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("l10n/catalog")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("docs/GUIDE.md"), "# Guide\n")?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        concat!(
            "Valid: `tools/bistre-tool`, `.agents/skills/*/SKILL.md`, `l10n/catalog/<bcp47>.bistre-l10n.json`, `apps/bistre_app/build/`.\n",
            "Stale globs: `tools/bistre_guard/**` and `.guard/**`.\n",
            "Stale script: `python3 .github/scripts/mutants_manifest.py validate`.\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 3, "expected 3 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains("tools/bistre_guard/**")
        }),
        "expected tools/bistre_guard/** finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains(".guard/**")
        }),
        "expected .guard/** finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 3
                && f.rule == "doc-path"
                && f.message.contains(".github/scripts/mutants_manifest.py")
        }),
        "expected mutants_manifest.py finding, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_guard_soul_skill_markdown_files() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-skills-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/zeta")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/alpha")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/empty")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(&root.join("docs/OK.md"), "# Ok\n")?;
    crate::io_util::write_string(
        &root.join("SOUL.md"),
        "[ok](docs/OK.md)\n[broken](docs/MISSING.md)\n",
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/zeta/SKILL.md"),
        "Run `just check` and `just ui-gallery`.\n",
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/alpha/SKILL.md"),
        "See `docs/OK.md` and `tools/bistre_guard/**`.\n[broken](../../../docs/NO_SUCH.md)\n",
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let collected = crate::doc_checks::collect_doc_files(&idx);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&idx, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut ref_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let alpha_pos = collected
        .iter()
        .position(|p| p == ".agents/skills/alpha/SKILL.md");
    let zeta_pos = collected
        .iter()
        .position(|p| p == ".agents/skills/zeta/SKILL.md");
    assert!(
        collected.iter().any(|p| p == "SOUL.md"),
        "expected SOUL.md in collect_doc_files, got: {collected:?}"
    );
    assert!(
        matches!((alpha_pos, zeta_pos), (Some(a), Some(z)) if a < z),
        "expected sorted skill files in collect_doc_files, got: {collected:?}"
    );
    assert_eq!(
        link_findings.len(),
        2,
        "expected 2 broken link findings, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "SOUL.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/MISSING.md")
        }),
        "expected SOUL.md broken link finding, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == ".agents/skills/alpha/SKILL.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/NO_SUCH.md")
        }),
        "expected alpha SKILL.md broken link finding, got: {link_findings:?}"
    );
    assert_eq!(
        ref_findings.len(),
        2,
        "expected 2 doc ref findings, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == ".agents/skills/zeta/SKILL.md"
                && f.line == 1
                && f.rule == "doc-just-recipe"
                && f.message.contains("ui-gallery")
        }),
        "expected zeta SKILL.md doc-just-recipe finding, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == ".agents/skills/alpha/SKILL.md"
                && f.line == 1
                && f.rule == "doc-path"
                && f.message.contains("tools/bistre_guard/**")
        }),
        "expected alpha SKILL.md doc-path finding, got: {ref_findings:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_guard_notices_security_md() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_notices_security_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("docs/UI_DESIGN.md"), "# UI Design\n")?;
    crate::io_util::write_string(
        &root.join("THIRD_PARTY_NOTICES.md"),
        concat!(
            "Valid: `docs/UI_DESIGN.md` and [ui](docs/UI_DESIGN.md).\n",
            "Broken path: `docs/DESIGN.md`.\n",
            "Broken link: [old](docs/OLD_NOTICES.md).\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("SECURITY.md"),
        concat!(
            "Valid: `docs/UI_DESIGN.md` and [ui](docs/UI_DESIGN.md).\n",
            "Broken path: `crates/bistre-missing/src/lib.rs`.\n",
            "Broken link: [policy](docs/MISSING_POLICY.md).\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let collected = crate::doc_checks::collect_doc_files(&idx);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&idx, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut ref_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        collected.iter().any(|p| p == "THIRD_PARTY_NOTICES.md"),
        "expected THIRD_PARTY_NOTICES.md in collect_doc_files, got: {collected:?}"
    );
    assert!(
        collected.iter().any(|p| p == "SECURITY.md"),
        "expected SECURITY.md in collect_doc_files, got: {collected:?}"
    );
    assert_eq!(
        link_findings.len(),
        2,
        "expected 2 broken link findings, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "THIRD_PARTY_NOTICES.md"
                && f.line == 3
                && f.rule == "doc-link"
                && f.message.contains("docs/OLD_NOTICES.md")
        }),
        "expected THIRD_PARTY_NOTICES.md doc-link finding, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "SECURITY.md"
                && f.line == 3
                && f.rule == "doc-link"
                && f.message.contains("docs/MISSING_POLICY.md")
        }),
        "expected SECURITY.md doc-link finding, got: {link_findings:?}"
    );
    assert_eq!(
        ref_findings.len(),
        2,
        "expected 2 doc-path findings, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == "THIRD_PARTY_NOTICES.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains("docs/DESIGN.md")
        }),
        "expected THIRD_PARTY_NOTICES.md doc-path finding, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == "SECURITY.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains("crates/bistre-missing/src/lib.rs")
        }),
        "expected SECURITY.md doc-path finding, got: {ref_findings:?}"
    );
    Ok(())
}

#[test]
fn minimal_markdown_flags_all_forbidden_constructs_on_scoped_docs() {
    let em = '\u{2014}';
    let bad_doc = format!(
        concat!(
            "# Title\n",
            "Bold with **stars** here.\n",
            "Bold with __underscores__ here.\n",
            "Italic with *stars* here.\n",
            "Italic with _underscores_ here.\n",
            "| Col A | Col B |\n",
            "|---|---|\n",
            "> A blockquote line.\n",
            "#### Level 4 Heading\n",
            "##### Level 5 Heading\n",
            "Em dash {em} forbidden.\n",
            "Bold wrapping **`code`** here.\n",
        ),
        em = em
    );

    for rel in [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "README.md",
        "SOUL.md",
        "docs/ARCHITECTURE.md",
        "docs/UI_DESIGN.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, &bad_doc, &mut findings);
        let md_lines: Vec<usize> = findings
            .iter()
            .filter(|f| f.rule == "doc-minimal-markdown")
            .map(|f| f.line)
            .collect();
        assert_eq!(
            md_lines,
            vec![2, 3, 4, 5, 6, 7, 8, 9, 10, 12],
            "expected all forbidden markdown lines in {rel}, got: {findings:?}"
        );
        assert!(
            findings
                .iter()
                .any(|f| f.rule == "no-em-dash" && f.line == 11),
            "expected no-em-dash on line 11 in {rel}, got: {findings:?}"
        );
    }

    let out_of_scope = "CHANGELOG.md";
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file(out_of_scope, &bad_doc, &mut findings);
    assert!(
        !findings.iter().any(|f| f.rule == "doc-minimal-markdown"),
        "out-of-scope doc {out_of_scope} must not trigger doc-minimal-markdown: {findings:?}"
    );
}

#[test]
fn minimal_markdown_allows_valid_docs_inline_code_fences() {
    let valid_doc = concat!(
        "# Top Heading\n",
        "## Section Heading\n",
        "### Subsection Heading\n",
        "\n",
        "Plain paragraph with `snake_case_ident`, `*const u8`, `*mut c_void`, `a | b`, and `> quote`.\n",
        "Double backticks ``**bold** and _italic_`` stay ignored.\n",
        "Comparison >= 4.5:1 and intraword foo_bar_baz are allowed.\n",
        "\n",
        "- Dash bullet with `docs/*.md` and `cargo clippy`.\n",
        "* Star bullet with 2 * 3 = 6 and `*ptr`.\n",
        "  * Nested star bullet with `my_var_name`.\n",
        "1. Numbered item with `bistre_app`.\n",
        "\n",
        "```markdown\n",
        "#### Heading inside fence\n",
        "**bold** and *italic* and _italic_ and __bold__\n",
        "| Col A | Col B |\n",
        "> Blockquote inside fence\n",
        "```\n",
        "\n",
        "~~~\n",
        "**bold inside tilde fence**\n",
        "~~~\n",
    );

    for rel in [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "README.md",
        "SOUL.md",
        "docs/CI_RELEASE.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, valid_doc, &mut findings);
        assert!(
            findings.is_empty(),
            "expected valid minimal markdown in {rel} to pass, got: {findings:?}"
        );
    }
}

#[test]
fn agents_md_budget_enforces_60_lines_10_invariants() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_agents_budget_test")?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;

    let mut eleven_invariants = String::from("# AGENTS.md\n\n## Core Invariants\n\n");
    for i in 1..=11 {
        use std::fmt::Write as _;
        writeln!(eleven_invariants, "{i}. Invariant {i}.").map_err(|e| e.to_string())?;
    }
    crate::io_util::write_string(&root.join("AGENTS.md"), &eleven_invariants)?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut findings);
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.rule == "agents-md-budget"
                && f.message.contains("11 invariants")
        }),
        "expected 11 invariants to fail agents-md-budget: {findings:?}"
    );

    let sixty_one_lines = "# AGENTS.md\n".repeat(61);
    crate::io_util::write_string(&root.join("AGENTS.md"), &sixty_one_lines)?;
    findings.clear();
    let idx = crate::WorkspaceIndex::from_dir(&root);
    crate::doc_checks::check_doc_refs(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md" && f.rule == "agents-md-budget" && f.message.contains("61 lines")
        }),
        "expected 61 lines to fail agents-md-budget: {findings:?}"
    );
    Ok(())
}

#[test]
fn minimal_markdown_covers_skills_skips_yaml_frontmatter() {
    let skill_doc = concat!(
        "---\n",
        "name: demo_skill\n",
        "description: Handles _frontmatter_ and **yaml** safely\n",
        "---\n",
        "# Skill\n",
        "Valid paragraph with `inline_code` and `~~ignored~~`.\n",
        "Forbidden **bold** in skill body.\n",
        "#### Forbidden level 4 heading.\n",
        "---\n",
        "Forbidden ~~strikethrough~~ text.\n",
    );
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file(".agents/skills/demo/SKILL.md", skill_doc, &mut findings);
    let md_lines: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "doc-minimal-markdown")
        .map(|f| f.line)
        .collect();
    assert_eq!(
        md_lines,
        vec![7, 8, 9, 10],
        "expected YAML frontmatter skipped and bold/h4/hr/strikethrough flagged: {findings:?}"
    );
}

#[test]
fn doc_hygiene_flags_temporal_labels_buzzwords_duplicate_mp4_spec() {
    let mut temp_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "docs/ARCHITECTURE.md",
        concat!(
            "Clean prose about phase-locked loops and wave propagation.\n",
            "Bad: Wa",
            "ve 42 and Pha",
            "se 2 and Spr",
            "int 7.\n",
        ),
        &mut temp_findings,
    );
    let temp_hits: Vec<usize> = temp_findings
        .iter()
        .filter(|f| f.rule == "doc-temporal-label")
        .map(|f| f.line)
        .collect();
    assert_eq!(temp_hits, vec![2, 2, 2], "got: {temp_findings:?}");

    let mut write_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "docs/ARCHITECTURE.md",
        concat!(
            "Follow `SOUL.md` and keep `editorial` inline code exempt.\n",
            "A bespoke editorial masterpiece with seamless polish.\n",
            "```md\n",
            "Seamless bespoke masterpiece inside fence.\n",
            "```\n",
        ),
        &mut write_findings,
    );
    let write_hits: Vec<usize> = write_findings
        .iter()
        .filter(|f| f.rule == "doc-technical-writing")
        .map(|f| f.line)
        .collect();
    assert_eq!(write_hits, vec![2, 2, 2, 2, 2], "got: {write_findings:?}");

    let mut mp4_findings = Vec::new();
    let ffmpeg_line = "ffmpeg -c:v libx264 -profile:v high -pix_fmt yuv420p\n";
    crate::text_checks::scan_text_file("docs/CI_RELEASE.md", ffmpeg_line, &mut mp4_findings);
    assert!(
        mp4_findings
            .iter()
            .any(|f| f.rule == "doc-duplicate-mp4-spec"),
        "expected duplicate MP4 spec flagged outside UI_DESIGN.md: {mp4_findings:?}"
    );
    let mut canonical = Vec::new();
    crate::text_checks::scan_text_file(
        "docs/UI_DESIGN.md",
        &format!("## MP4 Walkthrough Verification\n{ffmpeg_line}"),
        &mut canonical,
    );
    assert!(
        canonical.iter().all(|f| f.rule != "doc-duplicate-mp4-spec"),
        "canonical MP4 section must be allowed: {canonical:?}"
    );
}

#[test]
fn doc_checks_validate_bistre_tool_subcommands_against_live_cli() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_tool_subcmd_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("docs/CI_RELEASE.md"),
        concat!(
            "# CI\n",
            "Run `bistre-tool check --with-fmt` and `./target/release/bistre-tool ffi-isolation`.\n",
            "Stale: `bistre-tool bogus-cmd`.\n",
            "```bash\n",
            "./target/release/bistre-tool ghost-check\n",
            "bistre-tool --help\n",
            "```\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let sub_findings: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-bistre-tool-subcommand")
        .collect();
    assert_eq!(
        sub_findings.len(),
        2,
        "expected 2 doc-bistre-tool-subcommand findings, got: {sub_findings:?}"
    );
    assert!(
        sub_findings
            .iter()
            .any(|f| f.line == 3 && f.message.contains("bogus-cmd"))
    );
    assert!(
        sub_findings
            .iter()
            .any(|f| f.line == 5 && f.message.contains("ghost-check"))
    );

    let main_rs = include_str!("../main.rs");
    for &sub in crate::CLI_SUBCOMMANDS {
        let needle = format!("\"{sub}\"");
        assert!(
            main_rs.contains(&needle),
            "CLI_SUBCOMMANDS entry `{sub}` missing from main.rs"
        );
    }
    Ok(())
}

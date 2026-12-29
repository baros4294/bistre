//! Documentation link, reference, CLI flag, and minimal markdown guard tests.

use crate::Finding;

#[test]
fn doc_links_catches_broken_and_allows_valid_external_anchor_and_fenced() -> Result<(), String> {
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

    let mut findings = Vec::new();
    crate::text_checks::check_doc_links(&root, &mut findings);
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
fn doc_links_checks_html_src_and_href_relative_paths() -> Result<(), String> {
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

    let mut findings = Vec::new();
    crate::text_checks::check_doc_links(&root, &mut findings);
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
fn doc_links_checks_agents_md_and_changelog_md() -> Result<(), String> {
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

    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&root, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut ref_findings);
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
fn doc_refs_catches_stale_just_recipes_and_allows_valid_ones() -> Result<(), String> {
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

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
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
fn doc_refs_catches_deleted_repo_paths_and_handles_globs() -> Result<(), String> {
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

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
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
fn doc_checks_guard_soul_and_skill_markdown_files() -> Result<(), String> {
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

    let collected = crate::doc_checks::collect_doc_files(&root);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&root, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut ref_findings);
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
fn doc_checks_guard_notices_and_security_md() -> Result<(), String> {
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

    let collected = crate::doc_checks::collect_doc_files(&root);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&root, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut ref_findings);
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
fn doc_checks_flag_deleted_spec_and_adr_citations() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_stale_spec_ref_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("SECURITY.md"),
        concat!(
            "Clean prose: canonical Schema v1, specification 2, address-10, docs/ARCHITECTURE.md.\n",
            "Containment shim (Spec 04 / ADR-0010).\n",
            "Legacy path in prose: see docs/specs/04-security.md for details.\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        concat!(
            "# Architecture\n",
            "```text\n",
            "See spec 12 and adr-0003 under docs/specs.\n",
            "```\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-spec-ref")
        .collect();
    assert_eq!(
        stale.len(),
        6,
        "expected 6 doc-stale-spec-ref findings, got: {stale:?}"
    );
    assert!(
        stale
            .iter()
            .any(|f| { f.file == "SECURITY.md" && f.line == 2 && f.message.contains("Spec 04") })
    );
    assert!(
        stale
            .iter()
            .any(|f| { f.file == "SECURITY.md" && f.line == 2 && f.message.contains("ADR-0010") })
    );
    assert!(
        stale.iter().any(|f| {
            f.file == "SECURITY.md" && f.line == 3 && f.message.contains("docs/specs")
        })
    );
    assert!(stale.iter().any(|f| {
        f.file == "docs/ARCHITECTURE.md" && f.line == 3 && f.message.contains("spec 12")
    }));
    assert!(stale.iter().any(|f| {
        f.file == "docs/ARCHITECTURE.md" && f.line == 3 && f.message.contains("adr-0003")
    }));
    assert!(stale.iter().any(|f| {
        f.file == "docs/ARCHITECTURE.md" && f.line == 3 && f.message.contains("docs/specs")
    }));
    assert!(
        !stale.iter().any(|f| f.file == "SECURITY.md" && f.line == 1),
        "expected clean prose line to produce no stale spec findings, got: {stale:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_flag_retired_legacy_refs_and_agents_md_budget() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_stale_legacy_ref_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/plan")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        concat!(
            "# UI\n",
            "Living Folio replaces message bubbles with a direct dart:ffi bridge.\n",
            "Retired: FRB, flutter_rust_bridge, layout_mode.\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/plan/SKILL.md"),
        "Run bistre-lint-ast and `just guard` before merge.\n",
    )?;
    let oversized_agents = format!("# AGENTS.md\n{}\n", "a".repeat(7100));
    crate::io_util::write_string(&root.join("AGENTS.md"), &oversized_agents)?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(
        stale.len(),
        4,
        "expected 4 high-signal doc-stale-ref findings, got: {stale:?}"
    );
    assert!(
        !stale
            .iter()
            .any(|f| f.file == "docs/UI_DESIGN.md" && f.line == 2),
        "explanatory prose must not trigger doc-stale-ref: {stale:?}"
    );
    assert!(
        stale
            .iter()
            .any(|f| f.message.contains("FRB") && f.fix_hint.contains("docs/ARCHITECTURE.md"))
    );
    assert!(
        stale
            .iter()
            .any(|f| f.message.contains("layout_mode") && f.fix_hint.contains("docs/UI_DESIGN.md"))
    );
    assert!(stale.iter().any(|f| {
        f.file == ".agents/skills/plan/SKILL.md"
            && f.message.contains("bistre-lint-ast")
            && f.fix_hint.contains("docs/CI_AND_RELEASE.md")
    }));
    assert!(findings.iter().any(|f| {
        f.file == ".agents/skills/plan/SKILL.md"
            && f.rule == "doc-just-recipe"
            && f.message.contains("just guard")
            && f.fix_hint.contains("docs/CI_AND_RELEASE.md")
    }));
    assert!(findings.iter().any(|f| {
        f.file == "AGENTS.md" && f.rule == "agents-md-budget" && f.fix_hint.contains("docs/*.md")
    }));
    Ok(())
}

#[test]
fn doc_checks_flag_retired_deleted_dependency_refs() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_deleted_dep_ref_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("docs/PROVIDERS_AND_AGENT.md"),
        concat!(
            "# Providers\n",
            "Built-in pure-Rust unified diff formatter and direct tracing log init.\n",
            "Retired deps: imara-diff, imara_diff, tracing-subscriber, tracing_subscriber.\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(
        stale.len(),
        4,
        "expected 4 retired deleted-dependency findings, got: {stale:?}"
    );
    assert!(
        !stale
            .iter()
            .any(|f| f.file == "docs/PROVIDERS_AND_AGENT.md" && f.line == 2),
        "clean prose must not trigger doc-stale-ref: {stale:?}"
    );
    assert!(stale.iter().any(|f| {
        f.message.contains("imara-diff") && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("imara_diff") && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("tracing-subscriber") && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("tracing_subscriber") && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    Ok(())
}

#[test]
fn doc_checks_flag_retired_markdown_fallback_and_wire_stream_refs() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_retired_fallback_wire_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        concat!(
            "# Architecture\n",
            "Streaming Markdown projection uses Rust StreamFrameProjector via StreamingMarkdownTracker.\n",
            "Retired: DartStreamFallback, streaming_markdown_fallback, stripMarkdownSnippet, wire_stream_blocks, wire_stream_gemini.\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(
        stale.len(),
        5,
        "expected 5 retired markdown-fallback / snippet / wire-stream findings, got: {stale:?}"
    );
    assert!(
        !stale
            .iter()
            .any(|f| f.file == "docs/ARCHITECTURE.md" && f.line == 2),
        "clean prose must not trigger doc-stale-ref: {stale:?}"
    );
    assert!(stale.iter().any(|f| {
        f.message.contains("DartStreamFallback") && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("streaming_markdown_fallback")
            && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("stripMarkdownSnippet") && f.fix_hint.contains("strip_markdown_snippet")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("wire_stream_blocks")
            && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("wire_stream_gemini")
            && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));

    let mut dart_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/shell/chrome/global_search_hit_card.dart",
        "String stripMarkdownSnippet(String raw) => raw;\n",
        &mut dart_findings,
    );
    assert!(
        dart_findings.iter().any(|f| {
            f.rule == "dart-retired-ref"
                && f.message.contains("stripMarkdownSnippet")
                && f.fix_hint.contains("strip_markdown_snippet")
        }),
        "expected dart-retired-ref for stripMarkdownSnippet, got: {dart_findings:?}"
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
fn minimal_markdown_allows_valid_docs_inline_code_and_fences() {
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
        "docs/CI_AND_RELEASE.md",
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
fn agents_md_budget_enforces_60_lines_and_10_invariants() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_agents_budget_test")?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;

    let mut eleven_invariants = String::from("# AGENTS.md\n\n## Core Invariants\n\n");
    for i in 1..=11 {
        use std::fmt::Write as _;
        writeln!(eleven_invariants, "{i}. Invariant {i}.").map_err(|e| e.to_string())?;
    }
    crate::io_util::write_string(&root.join("AGENTS.md"), &eleven_invariants)?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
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
    crate::doc_checks::check_doc_refs(&root, &mut findings);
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
fn minimal_markdown_covers_skills_and_skips_yaml_frontmatter() {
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
fn doc_checks_flag_retired_workflows_and_removed_max_bytes_in_docs_and_workflows()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_retired_wf_cli_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        "# AGENTS.md\nUse `-crf 1` with no 10 MiB cap.\nStale flag: `--max-bytes 0`.\n",
    )?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "# CI\nShared with `release.yml`.\nRetired: `mutants.yml` and `nightly-fuzz.yml`.\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "  cache-key: v4 # shared with release.yml\n",
            "  stale-key: v4 # shared with mutants.yml, nightly-fuzz.yml, and release.yml\n",
            "  run: python3 tools/assemble_demo_mp4.py --max-bytes 0\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(stale.len(), 6, "expected 6 stale findings, got: {stale:?}");
    assert!(
        stale
            .iter()
            .any(|f| { f.file == "AGENTS.md" && f.line == 3 && f.message.contains("--max-bytes") })
    );
    assert!(stale.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("mutants.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("nightly-fuzz.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == ".github/workflows/ci.yml" && f.line == 3 && f.message.contains("mutants.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == ".github/workflows/ci.yml"
            && f.line == 3
            && f.message.contains("nightly-fuzz.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == ".github/workflows/ci.yml" && f.line == 4 && f.message.contains("--max-bytes")
    }));
    assert!(
        !stale
            .iter()
            .any(|f| f.file == ".github/workflows/ci.yml" && f.line == 2),
        "clean workflow line must not trigger doc-stale-ref: {stale:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_validate_assemble_demo_mp4_cli_flags() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_demo_mp4_cli_flags_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("tools")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("tools/assemble_demo_mp4.py"),
        concat!(
            "def parse_args():\n",
            "    parser.add_argument('--all', action='store_true')\n",
            "    parser.add_argument(\n",
            "        \"--preset\",\n",
            "        help=\"Run preset (ignores --fake-in-help).\",\n",
            "    )\n",
            "    parser.add_argument('--audit-only', type=str)\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        concat!(
            "# AGENTS.md\n",
            "Run `tools/assemble_demo_mp4.py --all` or `tools/assemble_demo_mp4.py` (`--preset desktop`).\n",
            "Bad inline: `tools/assemble_demo_mp4.py --bogus-flag 1`.\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n",
            "Build via `cargo build --locked` then `tools/assemble_demo_mp4.py --all` and `tools/assemble_demo_mp4.py` (supporting `--preset desktop`, `--audit-only <file.mp4>`).\n",
            "Bad paren: `tools/assemble_demo_mp4.py` (`--ghost-opt 1` / `--fake-in-help`).\n",
            "```sh\n",
            "python3 tools/assemble_demo_mp4.py --preset desktop --bad-fence-flag\n",
            "```\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let cli_findings: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-cli-flag")
        .collect();
    assert_eq!(
        cli_findings.len(),
        4,
        "expected 4 doc-cli-flag findings, got: {cli_findings:?}"
    );
    assert!(
        cli_findings.iter().any(|f| {
            f.file == "AGENTS.md" && f.line == 3 && f.message.contains("--bogus-flag")
        })
    );
    assert!(cli_findings.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("--ghost-opt")
    }));
    assert!(cli_findings.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("--fake-in-help")
    }));
    assert!(cli_findings.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 5 && f.message.contains("--bad-fence-flag")
    }));
    assert!(
        !cli_findings.iter().any(|f| f.line == 2),
        "valid flags and unrelated cargo --locked must not trigger doc-cli-flag: {cli_findings:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_validate_bistre_tool_subcommands_against_live_cli() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_tool_subcmd_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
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

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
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

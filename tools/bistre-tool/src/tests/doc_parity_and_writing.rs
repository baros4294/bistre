//! Documentation mandate parity, technical writing, and perf budget sync tests.

#[test]
fn doc_mandate_parity_flags_missing_mandates_and_passes_complete_docs() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_mandate_parity_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/demo")).map_err(|e| e.to_string())?;

    let complete = concat!(
        "# Complete Doc\n",
        "Direct architectural replacement mandate: reject timid incremental patches, replace weak layers from scratch, beat ground-truth baselines, and never relax stretch targets.\n",
        "Maximizing User Experience grounded in objective human visual psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Original local-first design: analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette and reserve red strictly for critical or destructive actions.\n",
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Smooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\n",
        "KISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n",
        "Minimalist code and empirical code architecture: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
        "Rust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy layouts. Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n",
        "Show-don't-tell UI/UX: communicate visually and strip redundant prose.\n",
        "Unlimited-item scaling: use vertical lists or fuzzy-searchable dropdowns instead of horizontal chip rows.\n",
        "UI verification: 60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\n",
        "Strict technical writing: minimal markdown, zero U+2014 em dashes, and zero buzzwords.\n",
        "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n",
    );
    crate::io_util::write_string(&root.join("SOUL.md"), complete)?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        "# AGENTS.md\nReplace weak layers from scratch without rejecting timid patches; show-don't-tell; unlimited vertical fuzzy dropdowns over horizontal chips.\n",
    )?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        "# UI\nDirect architectural replacement from scratch rejecting timid tweaks against baselines; unlimited vertical fuzzy lists over horizontal chips.\n",
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/demo/SKILL.md"),
        "---\nname: demo\n---\n# Demo\nDirect architectural replacement from scratch rejecting timid tweaks against baselines, show-don't-tell, and unlimited vertical dropdowns over horizontal chips without search.\n",
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "SOUL.md"),
        "complete SOUL.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "AGENTS.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("direct architectural replacement")),
        "expected missing direct architectural replacement mandate in AGENTS.md: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("show-don't-tell")),
        "expected missing show-don't-tell finding in docs/UI_DESIGN.md: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == ".agents/skills/demo/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("unlimited-item")),
        "expected missing fuzzy search finding in skill: {findings:?}"
    );
    Ok(())
}

#[test]
fn unified_doc_scope_flags_root_doc_and_template_marketing_slop() {
    let hype = "Supercharge your workflow with seamless AI-powered tooling.\n";
    for path in [
        "README.md",
        "CONTRIBUTING.md",
        "AGENTS.md",
        "SOUL.md",
        "docs/ARCHITECTURE.md",
        ".agents/skills/plan/SKILL.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(path, hype, &mut findings);
        assert!(
            findings.iter().any(|f| f.rule == "no-ai-marketing-slop"),
            "expected no-ai-marketing-slop in {path}, got: {findings:?}"
        );
    }

    let mut non_doc = Vec::new();
    crate::text_checks::scan_text_file("CHANGELOG.md", hype, &mut non_doc);
    assert!(
        !non_doc.iter().any(|f| f.rule == "no-ai-marketing-slop"),
        "CHANGELOG.md should not be in scoped doc marketing guard: {non_doc:?}"
    );
}

#[test]
fn temporal_label_guard_flags_docs_and_exempts_technical_terms_and_code() {
    let bad_doc = concat!(
        "AudioWaveformScrubber and VoiceAcousticWaveform with phase-timestamp telemetry.\n",
        "Wave 67 flattened settings and Phase 2 updated the drawer.\n",
        "Sprint 14 shipped telemetry.\n",
    );
    for path in [
        "README.md",
        "docs/UI_DESIGN.md",
        "AGENTS.md",
        ".agents/skills/plan/SKILL.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(path, bad_doc, &mut findings);
        let temporal: Vec<(usize, &str)> = findings
            .iter()
            .filter(|f| f.rule == "doc-temporal-label")
            .map(|f| (f.line, f.message.as_str()))
            .collect();
        assert_eq!(
            temporal.len(),
            3,
            "expected 3 doc-temporal-label findings in {path}, got: {temporal:?}"
        );
        assert!(
            !temporal.iter().any(|(line, _)| *line == 1),
            "technical waveform/phase terms on line 1 must not trigger: {temporal:?}"
        );
    }

    let mut code_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "crates/bistre-core/src/lib.rs",
        bad_doc,
        &mut code_findings,
    );
    assert!(
        !code_findings.iter().any(|f| f.rule == "doc-temporal-label"),
        "code files must not trigger doc-temporal-label: {code_findings:?}"
    );
}

#[test]
fn mp4_ffmpeg_spec_duplication_is_blocked_outside_canonical_ui_design_section() {
    let ffmpeg_line = "Encode with `-c:v libx264 -profile:v high -level:v 4.2 -pix_fmt yuv420p -color_range pc -movflags +faststart`.\n";

    let canonical_doc = format!(
        "# UI Design\n\n## Motion\nSee MP4 Walkthrough Verification.\n\n## MP4 Walkthrough Verification\n- {ffmpeg_line}"
    );
    let mut ok = Vec::new();
    crate::text_checks::scan_text_file("docs/UI_DESIGN.md", &canonical_doc, &mut ok);
    assert!(
        !ok.iter().any(|f| f.rule == "doc-duplicate-mp4-spec"),
        "canonical MP4 section must be allowed: {ok:?}"
    );

    let wrong_section = format!("# UI Design\n\n## Chat Layout\n- {ffmpeg_line}");
    let mut ui_dup = Vec::new();
    crate::text_checks::scan_text_file("docs/UI_DESIGN.md", &wrong_section, &mut ui_dup);
    assert!(
        ui_dup.iter().any(|f| f.rule == "doc-duplicate-mp4-spec"),
        "ffmpeg block outside canonical section in UI_DESIGN.md must fail: {ui_dup:?}"
    );

    for other in [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "docs/CI_AND_RELEASE.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
        ".agents/skills/plan/SKILL.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(other, ffmpeg_line, &mut findings);
        assert!(
            findings.iter().any(|f| f.rule == "doc-duplicate-mp4-spec"),
            "duplicated ffmpeg block in {other} must fail: {findings:?}"
        );
    }
}

#[test]
fn doc_mandate_parity_enforces_psychology_and_bistre_pigment_critical_red() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_psych_pigment_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/fullstack-architect"))
        .map_err(|e| e.to_string())?;

    let base = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines and never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
    );
    let anti_me_too = "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n";
    let ui_verify = "UI verification: 60 fps MP4 walkthroughs at 16 ms VSYNC steps with PNG screenshots and Linux gallery goldens.\n";
    let tech_writing =
        "Strict technical writing: minimal markdown, zero U+2014 em dashes, and zero buzzwords.\n";
    let blockquote_ban = "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n";
    let full = format!(
        "{base}{anti_me_too}{ui_verify}{tech_writing}{blockquote_ban}Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\nPreserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\nUI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\nSmooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\nKISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\nMinimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\nRust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy layouts. Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n"
    );

    crate::io_util::write_string(&root.join("SOUL.md"), &full)?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        &format!(
            "{base}Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n"
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/fullstack-architect/SKILL.md"),
        &format!(
            "---\nname: fullstack-architect\n---\n{base}{anti_me_too}Maximizing User Experience grounded in objective human psychology (OKLCH, APCA).\n"
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "SOUL.md"),
        "complete SOUL.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("maximizing User Experience")),
        "missing maximizing User Experience/psychology in UI_DESIGN.md must fail: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("original local-first")),
        "missing original local-first design mandate in UI_DESIGN.md must fail: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/fullstack-architect/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("critical-only red")
        }),
        "missing pigment/critical-only red in fullstack-architect skill must fail: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_mandate_parity_enforces_empirical_code_architecture_and_rust_flutter_philosophy()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_code_arch_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/debug")).map_err(|e| e.to_string())?;

    let base = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
    );
    let empirical = concat!(
        "Minimalist code: Ousterhout deep modules, shallow control-flow nesting via early returns, ",
        "zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
    );
    let rust_flutter = concat!(
        "Rust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy.\n",
        "Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n",
    );

    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        &format!("{base}{empirical}{rust_flutter}"),
    )?;
    crate::io_util::write_string(&root.join("docs/PROVIDERS_AND_AGENT.md"), base)?;
    crate::io_util::write_string(
        &root.join(".agents/skills/debug/SKILL.md"),
        &format!("---\nname: debug\n---\n{base}{empirical}"),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    assert!(
        !findings.iter().any(|f| f.file == "docs/ARCHITECTURE.md"),
        "complete ARCHITECTURE.md must pass parity: {findings:?}"
    );
    assert!(
        !findings
            .iter()
            .any(|f| f.file == ".agents/skills/debug/SKILL.md"),
        "debug skill with empirical code architecture must pass parity: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "docs/PROVIDERS_AND_AGENT.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("empirical code-architecture")),
        "missing empirical code architecture in PROVIDERS_AND_AGENT.md must fail: {findings:?}"
    );

    // Strip Rust/Flutter philosophy from ARCHITECTURE.md and confirm failure.
    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        &format!("{base}{empirical}"),
    )?;
    let mut missing_lang = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut missing_lang);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        missing_lang.iter().any(|f| f.file == "docs/ARCHITECTURE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("Rust")
            && f.message.contains("Flutter/Dart")),
        "missing Rust/Flutter engineering philosophy in ARCHITECTURE.md must fail: {missing_lang:?}"
    );
    Ok(())
}

#[test]
fn doc_technical_writing_flags_buzzwords_and_allows_code_and_soul_filename() {
    let bad_doc = concat!(
        "# Title\n",
        "Build a masterpiece with breakthrough speed.\n",
        "Ship a world-class and extraordinary step-change.\n",
        "Keep crisp timeless magic and delightful polish.\n",
        "Avoid AI-slop, thin glass, carpet layouts, and pigment soul.\n",
    );

    for rel in [
        "SOUL.md",
        "AGENTS.md",
        "README.md",
        "CONTRIBUTING.md",
        "docs/UI_DESIGN.md",
        ".agents/skills/plan/SKILL.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, bad_doc, &mut findings);
        let tw_lines: Vec<usize> = findings
            .iter()
            .filter(|f| f.rule == "doc-technical-writing")
            .map(|f| f.line)
            .collect();
        assert_eq!(
            tw_lines,
            vec![2, 2, 3, 3, 3, 4, 4, 4, 4, 4, 5, 5, 5, 5],
            "expected all 14 banned terms flagged by doc-technical-writing in {rel}, got: {findings:?}"
        );
    }

    let valid_doc = concat!(
        "---\n",
        "name: demo\n",
        "description: Frontmatter skips masterpiece and soul.\n",
        "---\n",
        "# Clean Technical Spec\n",
        "Follow `SOUL.md` and SOUL.md filename references without buzzwords.\n",
        "Inline code like `bistre_forbid_ai_slop_chrome` and `masterpiece` stays allowed.\n",
        "```text\n",
        "Fenced code blocks allow masterpiece, world-class, and thin glass.\n",
        "```\n",
    );

    for rel in [
        "SOUL.md",
        "AGENTS.md",
        "README.md",
        "CONTRIBUTING.md",
        "docs/ARCHITECTURE.md",
        ".agents/skills/plan/SKILL.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, valid_doc, &mut findings);
        assert!(
            !findings.iter().any(|f| f.rule == "doc-technical-writing"),
            "clean technical doc {rel} must not trigger doc-technical-writing: {findings:?}"
        );
    }
}

#[test]
fn doc_mandate_parity_enforces_stretch_targets_ui_verification_and_technical_writing()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_7point_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/verify-test")).map_err(|e| e.to_string())?;

    let common = concat!(
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
        "Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n",
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Smooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\n",
        "KISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n",
        "Minimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
    );

    // Complete verify-test skill passes.
    crate::io_util::write_string(
        &root.join(".agents/skills/verify-test/SKILL.md"),
        &format!(
            "---\nname: verify-test\n---\nDirect architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n{common}60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\nStrict technical writing: minimal markdown, zero U+2014 em dashes, zero buzzwords.\n"
        ),
    )?;
    // Missing stretch-target ban, UI verification, and technical writing in CI_AND_RELEASE.md fails all 3.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        &format!(
            "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines.\n{common}"
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings
            .iter()
            .any(|f| f.file == ".agents/skills/verify-test/SKILL.md"),
        "complete verify-test SKILL.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/CI_AND_RELEASE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("stretch targets")),
        "missing stretch-target ban must fail parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/CI_AND_RELEASE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("UI verification")),
        "missing UI verification mandate must fail parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/CI_AND_RELEASE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("strict technical writing")),
        "missing strict technical writing mandate must fail parity: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_technical_writing_blocks_me_too_parity_editorial_polish_and_allows_code_identifiers() {
    let bad_cases = [
        ("# Me-Too Title\n", "me-too"),
        ("## Me Too Parity Heading\n", "me too"),
        ("Avoid me-too parity in product specs.\n", "me-too"),
        ("Avoid me-too parity in product specs.\n", "parity"),
        (
            "Ship a breakthrough editorial layout with polish.\n",
            "breakthrough",
        ),
        (
            "Ship a breakthrough editorial layout with polish.\n",
            "editorial",
        ),
        (
            "Ship a breakthrough editorial layout with polish.\n",
            "polish",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "elevate",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "craftsmanship",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "delight",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "seamless",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "soulful",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "cutting-edge",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "next-gen",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "game-changer",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "paradigm",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "synergy",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "holistic",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "leverage",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "empower",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "unlock",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "revolutionize",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "supercharge",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "turbocharge",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "skyrocket",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "unleash",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "north star",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "tapestry",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "symphony",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "beacon",
        ),
    ];

    for (doc, term) in bad_cases {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file("docs/UI_DESIGN.md", doc, &mut findings);
        assert!(
            findings.iter().any(|f| {
                f.rule == "doc-technical-writing"
                    && f.message
                        .to_ascii_lowercase()
                        .contains(&format!("`{term}`"))
            }),
            "expected `{term}` in {doc:?} to fail doc-technical-writing, got: {findings:?}"
        );
    }

    let valid_doc = concat!(
        "# Surface Elevation and Rule Alignment\n",
        "Check `doc-mandate-parity`, `settings-ui-parity`, `EditorialCitationBadge`, and `SettingsEditorialGrid`.\n",
        "Keep elevated surfaces and elevation steps aligned with 1:1 coverage checks.\n",
    );
    let mut clean = Vec::new();
    crate::text_checks::scan_text_file("docs/UI_DESIGN.md", valid_doc, &mut clean);
    assert!(
        !clean.iter().any(|f| f.rule == "doc-technical-writing"),
        "inline code identifiers and technical elevation terms must not false-positive: {clean:?}"
    );
}

#[test]
fn unified_buzzword_inflections_trigger_in_both_docs_and_code_comments() {
    for phrase in [
        "seamlessly",
        "polished",
        "delightful",
        "leveraging",
        "masterpiece",
        "breakthroughs",
        "supercharging",
        "effortlessly",
    ] {
        let doc = format!("This tool runs {phrase} on desktop.\n");
        let mut doc_findings = Vec::new();
        crate::text_checks::scan_text_file("docs/EXAMPLE.md", &doc, &mut doc_findings);
        assert!(
            doc_findings
                .iter()
                .any(|f| f.rule == "doc-technical-writing"),
            "expected `{phrase}` to fail doc-technical-writing: {doc_findings:?}"
        );

        let comment = format!("// Runs {phrase} on desktop.\n");
        let mut code_findings = Vec::new();
        crate::slop_checks::scan_slop_file(
            "crates/bistre-core/src/sample.rs",
            &comment,
            &mut code_findings,
        );
        assert!(
            code_findings
                .iter()
                .any(|f| f.rule == "no-buzzword-comment"),
            "expected `{phrase}` to fail no-buzzword-comment: {code_findings:?}"
        );
    }
}

#[test]
fn doc_mandate_parity_enforces_ui_design_spec_anchors() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_ui_spec_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/fullstack-architect"))
        .map_err(|e| e.to_string())?;

    let common = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
        "Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n",
        "Minimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
        "Rust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy. Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n",
        "60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\n",
        "Strict technical writing: minimal markdown, zero U+2014 em dashes, zero buzzwords.\n",
    );
    let ui_spec = concat!(
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Smooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\n",
        "KISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n",
        "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n",
    );

    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        &format!("{common}{ui_spec}"),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/fullstack-architect/SKILL.md"),
        &format!("---\nname: fullstack-architect\n---\n{common}"),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"),
        "complete UI_DESIGN.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/fullstack-architect/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("UI/UX Design Specification")
        }),
        "missing UI/UX Design Specification anchors must fail parity: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_mandate_parity_enforces_smooth_motion_scroll_and_four_provider_kiss() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_motion_kiss_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/plan")).map_err(|e| e.to_string())?;

    let common = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
        "Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n",
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Minimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
        "60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\n",
        "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n",
    );

    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        &format!(
            "{common}Smooth critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\nOnly OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n"
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/plan/SKILL.md"),
        &format!("---\nname: plan\n---\n{common}"),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"),
        "complete UI_DESIGN.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/plan/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("smooth critically damped")
        }),
        "missing smooth motion/scroll mandate must fail parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/plan/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("4-provider")
        }),
        "missing 4-provider KISS anti-hardcode mandate must fail parity: {findings:?}"
    );
    Ok(())
}

#[test]
fn perf_budget_doc_sync_passes_on_current_repo() {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut findings = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&repo_root, &mut findings);
    assert!(
        findings.is_empty(),
        "expected current repo docs/CI_AND_RELEASE.md to match perf/report.rs budgets: {findings:?}"
    );
}

#[test]
fn perf_budget_doc_sync_catches_stale_numbers_in_mutated_copy() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let original = std::fs::read_to_string(repo_root.join("docs/CI_AND_RELEASE.md"))
        .map_err(|err| format!("failed to read docs/CI_AND_RELEASE.md: {err}"))?;

    let stale_all = original
        .replacen(
            "`30 ms` budget reporting `OVER`, `60 ms` hard-fail",
            "`45 ms` budget reporting `OVER`, `90 ms` hard-fail",
            1,
        )
        .replacen(
            "`30 ms` budget reporting `OVER`, `180 ms` hard-fail",
            "`50 ms` budget reporting `OVER`, `220 ms` hard-fail",
            1,
        )
        .replacen("fallback at `75/110 MiB`", "fallback at `80/120 MiB`", 1)
        .replacen(
            "`desktop_idle_rss_mib` at `120/160 MiB`",
            "`desktop_idle_rss_mib` at `130/170 MiB`",
            1,
        )
        .replacen(
            "`desktop_idle_private_mib` at `75/110 MiB`",
            "`desktop_idle_private_mib` at `85/125 MiB`",
            1,
        );

    let root = crate::io_util::create_scratch_dir("bistre_perf_budget_doc_sync")?;
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &stale_all)?;

    let mut bad = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut bad);
    assert_eq!(
        bad.len(),
        5,
        "expected findings for all 5 mutated desktop perf metrics: {bad:?}"
    );
    assert!(
        bad.iter()
            .all(|f| f.rule == "perf-budget-doc-sync" && f.file == "docs/CI_AND_RELEASE.md")
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("desktop_first_frame_ms"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("desktop_chat_ready_ms"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Linux `desktop_idle_private_mib`"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Windows `desktop_idle_rss_mib`"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Windows `desktop_idle_private_mib`"))
    );

    // Mutate only Linux idle private MiB while Windows keeps the matching 75/110 MiB.
    let stale_linux_only =
        original.replacen("fallback at `75/110 MiB`", "fallback at `95/140 MiB`", 1);
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &stale_linux_only)?;
    let mut linux_only_findings = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut linux_only_findings);

    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        linux_only_findings.len(),
        1,
        "expected isolated Linux idle private drift finding: {linux_only_findings:?}"
    );
    assert!(
        linux_only_findings
            .first()
            .is_some_and(|f| f.message.contains("Linux `desktop_idle_private_mib`"))
    );
    Ok(())
}

#[test]
fn perf_budget_doc_sync_catches_desktop_size_and_daemon_memory_drift() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let original = std::fs::read_to_string(repo_root.join("docs/CI_AND_RELEASE.md"))
        .map_err(|err| format!("failed to read docs/CI_AND_RELEASE.md: {err}"))?;

    let stale = original
        .replacen(
            "`6.0/6.5 MiB` `bistre-daemon`",
            "`7.0/7.5 MiB` `bistre-daemon`",
            1,
        )
        .replacen(
            "`2.0/2.5 MiB` `bistre-ffi`",
            "`2.5/3.0 MiB` `bistre-ffi`",
            1,
        )
        .replacen("`8.0/8.5 MiB` `app.so`", "`9.0/9.5 MiB` `app.so`", 1)
        .replacen(
            "`33/38 MiB` release bundle",
            "`36/42 MiB` release bundle",
            1,
        )
        .replacen(
            "`daemon_idle_rss_mib` at `24/32 MiB`",
            "`daemon_idle_rss_mib` at `28/36 MiB`",
            1,
        )
        .replacen(
            "`daemon_idle_private_mib` at `12/24 MiB`",
            "`daemon_idle_private_mib` at `16/28 MiB`",
            1,
        );

    let root = crate::io_util::create_scratch_dir("bistre_size_daemon_doc_sync")?;
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &stale)?;

    let mut findings = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        findings.len(),
        6,
        "expected findings for all 4 size budgets and 2 daemon memory budgets: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .all(|f| f.rule == "perf-budget-doc-sync" && f.file == "docs/CI_AND_RELEASE.md")
    );
    for needle in [
        "`bistre-daemon`",
        "`bistre-ffi`",
        "`app.so`",
        "`release bundle`",
        "`daemon_idle_rss_mib`",
        "`daemon_idle_private_mib`",
    ] {
        assert!(
            findings.iter().any(|f| f.message.contains(needle)),
            "expected finding mentioning {needle}, got: {findings:?}"
        );
    }
    Ok(())
}

#[test]
fn perf_budget_doc_sync_catches_android_emulator_perf_drift() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let original_doc = std::fs::read_to_string(repo_root.join("docs/CI_AND_RELEASE.md"))
        .map_err(|err| format!("failed to read docs/CI_AND_RELEASE.md: {err}"))?;
    let original_script =
        std::fs::read_to_string(repo_root.join(".github/scripts/run-android-emulator-perf.sh"))
            .map_err(|err| format!("failed to read run-android-emulator-perf.sh: {err}"))?;

    let root = crate::io_util::create_scratch_dir("bistre_android_perf_doc_sync")?;
    let script_path = root.join(".github/scripts/run-android-emulator-perf.sh");
    crate::io_util::write_string(&script_path, &original_script)?;

    // Mutate one coloredbox_delta occurrence and the idle_pss budget/hard-fail in docs.
    let stale_doc = original_doc
        .replacen(
            "`coloredbox_delta_hard_fail_ms = 150`",
            "`coloredbox_delta_hard_fail_ms = 200`",
            1,
        )
        .replacen(
            "`idle_pss_hard_fail_mib = 80`, `65 MiB` budget",
            "`idle_pss_hard_fail_mib = 90`, `70 MiB` budget",
            1,
        );
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &stale_doc)?;

    let mut doc_drift = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut doc_drift);
    assert_eq!(
        doc_drift.len(),
        2,
        "expected Android delta and idle PSS drift findings: {doc_drift:?}"
    );
    assert!(
        doc_drift
            .iter()
            .any(|f| f.message.contains("coloredbox_delta_hard_fail_ms = 150"))
    );
    assert!(
        doc_drift
            .iter()
            .any(|f| f.message.contains("idle_pss_hard_fail_mib = 80")
                && f.message.contains("65 MiB budget"))
    );

    // Keep original doc, but drift the shell script defaults to verify script-side sync.
    let stale_script = original_script
        .replacen(
            "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-150",
            "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-175",
            1,
        )
        .replacen(
            "ANDROID_IDLE_PSS_BUDGET_MIB:-65",
            "ANDROID_IDLE_PSS_BUDGET_MIB:-70",
            1,
        );
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &original_doc)?;
    crate::io_util::write_string(&script_path, &stale_script)?;

    let mut script_drift = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut script_drift);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        script_drift.len(),
        2,
        "expected Android drift findings when shell script defaults change: {script_drift:?}"
    );
    assert!(
        script_drift
            .iter()
            .any(|f| f.message.contains("coloredbox_delta_hard_fail_ms = 175"))
    );
    assert!(
        script_drift
            .iter()
            .any(|f| f.message.contains("70 MiB budget"))
    );
    Ok(())
}

#[test]
fn dart_vm_idle_heap_doc_sync_catches_drift_and_enforces_clause_boundaries() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let original = std::fs::read_to_string(repo_root.join("docs/CI_AND_RELEASE.md"))
        .map_err(|err| format!("failed to read docs/CI_AND_RELEASE.md: {err}"))?;

    let run_on_doc = |doc_text: &str| -> Result<Vec<crate::Finding>, String> {
        let root = crate::io_util::create_scratch_dir("bistre_dart_vm_perf_budget_sync")?;
        crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), doc_text)?;
        let mut findings = Vec::new();
        crate::doc_checks::check_perf_budget_doc_sync(&root, &mut findings);
        let _cleanup = std::fs::remove_dir_all(&root);
        Ok(findings)
    };

    let stale_old_values = original.replacen(
        "`30 MiB` budget / `40 MiB` hard-fail",
        "`10 MiB` budget / `12 MiB` hard-fail",
        1,
    );
    let stale_findings = run_on_doc(&stale_old_values)?;
    assert_eq!(stale_findings.len(), 1);
    assert!(stale_findings.first().is_some_and(
        |f| f.rule == "perf-budget-doc-sync" && f.message.contains("dart_vm_idle_heap_mib")
    ));

    let token_collision = original.replacen(
        "`30 MiB` budget / `40 MiB` hard-fail",
        "`130 MiB` budget / `400 MiB` hard-fail",
        1,
    );
    let collision_findings = run_on_doc(&token_collision)?;
    assert_eq!(collision_findings.len(), 1);
    assert!(
        collision_findings
            .first()
            .is_some_and(|f| f.message.contains("dart_vm_idle_heap_mib"))
    );

    let cross_clause = original.replacen(
        "profile mode gates `dart_vm_idle_heap_mib` at `30 MiB` budget / `40 MiB` hard-fail",
        "profile mode gates `dart_vm_idle_heap_mib`; unrelated `30 MiB` budget / `40 MiB` hard-fail",
        1,
    );
    let cross_clause_findings = run_on_doc(&cross_clause)?;
    assert_eq!(cross_clause_findings.len(), 1);
    assert!(
        cross_clause_findings
            .first()
            .is_some_and(|f| f.message.contains("dart_vm_idle_heap_mib"))
    );

    Ok(())
}

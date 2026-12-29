//! Doc and skill mandate alignment checks for `bistre-tool`.
//!
//! Verifies that core engineering and UI/UX mandates (direct architectural
//! replacement over timid incremental patches, original local-first design
//! without cloning competitors, show-don't-tell UI/UX, and unlimited-item
//! scaling via vertical lists or fuzzy-searchable dropdowns) stay aligned
//! across `SOUL.md`, `AGENTS.md`, active `docs/*.md`, and all
//! `.agents/skills/*/SKILL.md` files.

use std::path::Path;

use super::collect_doc_files;
use crate::Finding;
use crate::io_util::read_string_opt;

const MANDATE_PARITY_RULE: &str = "doc-mandate-parity";

fn is_mandate_parity_doc(rel: &str) -> bool {
    matches!(rel, "SOUL.md" | "AGENTS.md")
        || rel.starts_with("docs/")
        || rel.starts_with(".agents/skills/")
}

fn is_ui_color_mandate_doc(rel: &str) -> bool {
    matches!(
        rel,
        "SOUL.md"
            | "AGENTS.md"
            | "docs/UI_DESIGN.md"
            | ".agents/skills/fullstack-architect/SKILL.md"
            | ".agents/skills/plan/SKILL.md"
            | ".agents/skills/verify-test/SKILL.md"
    )
}

fn has_direct_replacement_mandate(lower: &str) -> bool {
    let rejects_incremental = lower.contains("timid") || lower.contains("incremental");
    let has_replacement = lower.contains("from-scratch")
        || lower.contains("from scratch")
        || lower.contains("replace weak layers")
        || lower.contains("replace a weak")
        || lower.contains("direct architectural replacement");
    let has_baseline = lower.contains("baseline")
        || lower.contains("ground-truth")
        || lower.contains("ground truth");
    let forbids_relaxed_targets = lower.contains("stretch target")
        && (lower.contains("never relax")
            || lower.contains("forbid relaxing")
            || lower.contains("not relax"));
    rejects_incremental && has_replacement && has_baseline && forbids_relaxed_targets
}

fn has_original_competitor_research_mandate(lower: &str) -> bool {
    let has_reference = lower.contains("competitor");
    let has_friction = lower.contains("friction");
    let forbids_cloning = lower.contains("never clone")
        || lower.contains("never copy")
        || lower.contains("do not clone")
        || lower.contains("do not copy");
    let has_original_local_first =
        lower.contains("original") && lower.contains("local-first") && lower.contains("workflow");
    has_reference && has_friction && forbids_cloning && has_original_local_first
}

fn has_show_dont_tell_mandate(lower: &str) -> bool {
    lower.contains("show-don't-tell") || lower.contains("show, don't tell")
}

fn has_unlimited_scaling_mandate(lower: &str) -> bool {
    let has_unlimited = lower.contains("unlimited");
    let has_vertical = lower.contains("vertical");
    let has_fuzzy = lower.contains("fuzzy");
    let has_horizontal_rejection = lower.contains("horizontal") || lower.contains("chip");
    has_unlimited && has_vertical && has_fuzzy && has_horizontal_rejection
}

fn has_psychology_and_maximize_ux_mandate(lower: &str) -> bool {
    let has_psychology = lower.contains("psychology")
        && (lower.contains("oklch")
            || lower.contains("apca")
            || lower.contains("gestalt")
            || lower.contains("fitts"));
    let has_maximize_ux =
        lower.contains("maximizing user experience") || lower.contains("maximize user experience");
    has_psychology && has_maximize_ux
}

fn has_bistre_pigment_critical_red_mandate(lower: &str) -> bool {
    let has_pigment = lower.contains("pigment") || lower.contains("soot");
    let has_critical_red =
        lower.contains("red") && lower.contains("critical") && lower.contains("destructive");
    has_pigment && has_critical_red
}

fn has_ui_design_spec_mandate(lower: &str) -> bool {
    let has_apca_lc = lower.contains("apca") && lower.contains("lc");
    let has_rail_720 = lower.contains("720 dp");
    let has_tabular = lower.contains("tabularfigures");
    let has_alignment = lower.contains("1.5 dp");
    let has_ui_guards = lower.contains("test/ui_guards");
    has_apca_lc && has_rail_720 && has_tabular && has_alignment && has_ui_guards
}

fn has_smooth_motion_and_scroll_mandate(lower: &str) -> bool {
    let has_critically_damped = lower.contains("critically damped")
        && (lower.contains("smooth") || lower.contains("vsync"));
    let has_smooth_scroll =
        lower.contains("smooth scroll") || lower.contains("bistrescrollbehavior");
    has_critically_damped && has_smooth_scroll
}

fn has_anti_hardcode_four_providers_mandate(lower: &str) -> bool {
    let has_four_providers = lower.contains("openrouter")
        && lower.contains("openai")
        && lower.contains("anthropic")
        && lower.contains("google");
    let has_anti_hardcode = (lower.contains("preset") || lower.contains("template"))
        && (lower.contains("forbid")
            || lower.contains("ban")
            || lower.contains("only")
            || lower.contains("zero")
            || lower.contains("no extra"));
    has_four_providers && has_anti_hardcode
}

fn is_code_architecture_mandate_doc(rel: &str) -> bool {
    matches!(
        rel,
        "SOUL.md"
            | "AGENTS.md"
            | "docs/ARCHITECTURE.md"
            | "docs/PROVIDERS_AND_AGENT.md"
            | ".agents/skills/fullstack-architect/SKILL.md"
            | ".agents/skills/plan/SKILL.md"
            | ".agents/skills/verify-test/SKILL.md"
            | ".agents/skills/debug/SKILL.md"
    )
}

fn is_rust_flutter_philosophy_doc(rel: &str) -> bool {
    matches!(
        rel,
        "SOUL.md"
            | "AGENTS.md"
            | "docs/ARCHITECTURE.md"
            | ".agents/skills/fullstack-architect/SKILL.md"
    )
}

fn has_empirical_code_architecture_mandate(lower: &str) -> bool {
    let has_minimalist_code = lower.contains("minimalist code");
    let has_deep_modules = lower.contains("ousterhout") && lower.contains("deep modules");
    let has_shallow_nesting = lower.contains("nesting")
        && (lower.contains("early return") || lower.contains("guard clause"));
    let has_atoms = lower.contains("atoms of confusion");
    let has_locality_pure_core = lower.contains("locality of behavior")
        && lower.contains("pure-core")
        && lower.contains("effectful-shell");
    has_minimalist_code
        && has_deep_modules
        && has_shallow_nesting
        && has_atoms
        && has_locality_pure_core
}

fn has_rust_and_flutter_philosophy_mandate(lower: &str) -> bool {
    let has_rust_parse =
        lower.contains("parse, don't validate") || lower.contains("parse-don't-validate");
    let has_rust_types = lower.contains("typestate") && lower.contains("closed enum");
    let has_rust_data = lower.contains("zero-copy") && lower.contains("cache-friendly");
    let has_flutter = lower.contains("const")
        && lower.contains("sealed")
        && lower.contains("switch")
        && lower.contains("repaintboundary");
    has_rust_parse && has_rust_types && has_rust_data && has_flutter
}

fn is_ui_verification_mandate_doc(rel: &str) -> bool {
    matches!(
        rel,
        "SOUL.md"
            | "AGENTS.md"
            | "docs/UI_DESIGN.md"
            | "docs/CI_AND_RELEASE.md"
            | ".agents/skills/fullstack-architect/SKILL.md"
            | ".agents/skills/plan/SKILL.md"
            | ".agents/skills/verify-test/SKILL.md"
    )
}

fn has_ui_verification_mandate(lower: &str) -> bool {
    let has_mp4_60fps = lower.contains("60 fps") && lower.contains("mp4");
    let has_vsync_16ms = lower.contains("16 ms") && lower.contains("vsync");
    let has_screenshots = lower.contains("png") || lower.contains("screenshot");
    let has_goldens = lower.contains("golden");
    has_mp4_60fps && has_vsync_16ms && has_screenshots && has_goldens
}

fn is_technical_writing_mandate_doc(rel: &str) -> bool {
    matches!(
        rel,
        "SOUL.md"
            | "AGENTS.md"
            | "docs/CI_AND_RELEASE.md"
            | ".agents/skills/fullstack-architect/SKILL.md"
            | ".agents/skills/verify-test/SKILL.md"
    )
}

fn has_technical_writing_mandate(lower: &str) -> bool {
    let has_tech_writing = lower.contains("technical writing");
    let has_minimal_md = lower.contains("minimal markdown");
    let has_em_dash = lower.contains("u+2014") || lower.contains("em dash");
    let has_buzzword = lower.contains("buzzword") || lower.contains("doc-technical-writing");
    has_tech_writing && has_minimal_md && has_em_dash && has_buzzword
}

fn is_blockquote_ban_mandate_doc(rel: &str) -> bool {
    matches!(rel, "SOUL.md" | "AGENTS.md" | "docs/UI_DESIGN.md")
}

fn has_colorized_blockquote_ban_mandate(lower: &str) -> bool {
    let mentions_blockquote_or_callout = lower.contains("blockquote")
        && (lower.contains("left-border") || lower.contains("callout"));
    let mentions_ban = lower.contains("ban") || lower.contains("forbid");
    let mentions_rounded = lower.contains("rounded-rectangle") && lower.contains("hairline");
    mentions_blockquote_or_callout && mentions_ban && mentions_rounded
}

/// Checks a single doc or skill body for core mandate alignment.
pub(crate) fn scan_doc_mandate_parity(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_mandate_parity_doc(rel) {
        return;
    }
    let lower = text.to_ascii_lowercase();
    if !has_direct_replacement_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the direct architectural replacement mandate (rejecting timid incremental patches in favor of from-scratch replacement verified against ground-truth baselines and forbidding relaxing stretch targets).",
            "Align this document with the direct architectural replacement mandate in `SOUL.md` and `AGENTS.md` invariant 3.",
        ));
    }
    if !has_show_dont_tell_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the show-don't-tell UI/UX mandate.",
            "Align this document with the Show, Don't Tell standard in `SOUL.md`, `AGENTS.md` invariant 4, and `docs/UI_DESIGN.md`.",
        ));
    }
    if !has_unlimited_scaling_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the unlimited-item UI scaling mandate (vertical lists or fuzzy-searchable vertical dropdowns over horizontal item/chip rows).",
            "Align this document with the Unlimited-Item UI Scaling standard in `SOUL.md`, `AGENTS.md` invariant 4, and `docs/UI_DESIGN.md`.",
        ));
    }
    if is_ui_color_mandate_doc(rel) {
        if !has_psychology_and_maximize_ux_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the maximizing User Experience and objective human psychology (OKLCH/APCA/Gestalt/Fitts) mandate.",
                "Align this document with the maximizing User Experience and objective human psychology standard in `SOUL.md`, `AGENTS.md` invariant 3, and `docs/UI_DESIGN.md`.",
            ));
        }
        if !has_bistre_pigment_critical_red_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the dark brown soot-and-sepia pigment palette and critical-only red mandate.",
                "Align this document with the dark brown soot-and-sepia pigment palette and critical-only red standard in `SOUL.md`, `AGENTS.md` invariant 4, and `docs/UI_DESIGN.md`.",
            ));
        }
        if !has_original_competitor_research_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the original local-first design mandate (analyze user friction directly; never clone or copy competitor UI; design original local-first workflows).",
                "Align this document with the original local-first design standard in `SOUL.md`, `AGENTS.md` invariant 3, and `docs/UI_DESIGN.md`.",
            ));
        }
        if !has_ui_design_spec_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the UI/UX Design Specification anchors (APCA Lc contrast floors, 720 dp prose rail, tabularFigures, <= 1.5 dp action-bar alignment, and test/ui_guards/).",
                "Align this document with the UI/UX Design Specification in `docs/UI_DESIGN.md`, `SOUL.md`, and `AGENTS.md` invariant 4.",
            ));
        }
        if !has_smooth_motion_and_scroll_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the smooth critically damped transitions and smooth scrolling mandate.",
                "Align this document with `docs/UI_DESIGN.md` Section 6 (critically damped vsync transitions across popovers/menus/dialogs/subpages/panels/disclosures and smooth scrolling via `BistreScrollBehavior`).",
            ));
        }
        if !has_anti_hardcode_four_providers_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the KISS anti-hardcode 4-provider mandate (only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates).",
                "Align this document with `SOUL.md`, `AGENTS.md`, and `docs/UI_DESIGN.md` on the 4 built-in providers and ban on extra presets and canned prompt templates.",
            ));
        }
    }
    if is_code_architecture_mandate_doc(rel) && !has_empirical_code_architecture_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the minimalist code and empirical code-architecture mandate (minimalist code, Ousterhout deep modules, shallow nesting via early returns, atoms of confusion, locality of behavior, pure-core / effectful-shell).",
            "Align this document with the minimalist code and empirical code architecture standard in `SOUL.md`, `AGENTS.md` invariant 3, and `docs/ARCHITECTURE.md`.",
        ));
    }
    if is_rust_flutter_philosophy_doc(rel) && !has_rust_and_flutter_philosophy_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the Rust (parse-don't-validate, typestate/closed enums, cache-friendly zero-copy) and Flutter/Dart (`const`, sealed `switch`, `RepaintBoundary`) engineering philosophy mandate.",
            "Align this document with the Rust and Flutter/Dart engineering philosophy in `SOUL.md`, `AGENTS.md` invariants 3-4, and `docs/ARCHITECTURE.md`.",
        ));
    }
    if is_ui_verification_mandate_doc(rel) && !has_ui_verification_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the UI verification mandate (60 fps MP4 walkthroughs at 16 ms VSYNC steps alongside static PNG screenshots and Linux gallery goldens).",
            "Align this document with the UI and motion verification standard in `SOUL.md`, `AGENTS.md` invariant 6, and `docs/UI_DESIGN.md`.",
        ));
    }
    if is_blockquote_ban_mandate_doc(rel) && !has_colorized_blockquote_ban_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the standalone colorized left-border blockquote/callout ban (ban standalone colorized left-border bars without a rounded-rectangle container; allow colorized left-border accents paired with rounded-rectangle corners or uniform 1px hairline rounded-rectangle containers).",
            "Document the standalone colorized left-border blockquote/callout ban and rounded-rectangle pairing rule in `SOUL.md`, `AGENTS.md`, and `docs/UI_DESIGN.md`.",
        ));
    }
    if is_technical_writing_mandate_doc(rel) && !has_technical_writing_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the strict technical writing mandate (minimal markdown, zero U+2014 em dashes, and zero buzzwords).",
            "Align this document with the strict technical writing standard in `SOUL.md`, `AGENTS.md`, and `CONTRIBUTING.md`.",
        ));
    }
}

/// Verifies core mandate parity across `SOUL.md`, `AGENTS.md`, `docs/*.md`,
/// and `.agents/skills/*/SKILL.md`.
pub fn check_doc_mandate_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    for rel in collect_doc_files(repo_root) {
        if !is_mandate_parity_doc(&rel) {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        scan_doc_mandate_parity(&rel, &text, findings);
    }
}

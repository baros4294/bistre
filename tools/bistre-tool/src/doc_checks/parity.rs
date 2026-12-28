//! Doc and skill mandate parity checks for `bistre-tool`.
//!
//! Verifies that core engineering and UI/UX mandates (masterpiece craft over timid
//! incremental tweaks, show-don't-tell UI/UX, and unlimited-item scaling via vertical
//! lists or fuzzy-searchable dropdowns) stay aligned across `SOUL.md`, `AGENTS.md`,
//! active `docs/*.md`, and all `.agents/skills/*/SKILL.md` files.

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

fn has_masterpiece_mandate(lower: &str) -> bool {
    let has_masterpiece = lower.contains("masterpiece");
    let rejects_timid = lower.contains("timid");
    let has_bold_replacement = lower.contains("from-scratch")
        || lower.contains("from scratch")
        || lower.contains("replace weak layers")
        || lower.contains("replace a weak");
    has_masterpiece && rejects_timid && has_bold_replacement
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

fn has_psychology_and_restrained_creativity_mandate(lower: &str) -> bool {
    let has_psychology = lower.contains("psychology")
        && (lower.contains("oklch")
            || lower.contains("apca")
            || lower.contains("gestalt")
            || lower.contains("fitts"));
    let has_restrained = lower.contains("restrained creativity");
    has_psychology && has_restrained
}

fn has_bistre_pigment_critical_red_mandate(lower: &str) -> bool {
    let has_pigment = lower.contains("pigment") || lower.contains("soot");
    let has_critical_red =
        lower.contains("red") && lower.contains("critical") && lower.contains("destructive");
    has_pigment && has_critical_red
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
    let has_deep_modules = lower.contains("ousterhout") && lower.contains("deep modules");
    let has_shallow_nesting = lower.contains("nesting")
        && (lower.contains("early return") || lower.contains("guard clause"));
    let has_atoms = lower.contains("atoms of confusion");
    let has_locality_pure_core = lower.contains("locality of behavior")
        && lower.contains("pure-core")
        && lower.contains("effectful-shell");
    has_deep_modules && has_shallow_nesting && has_atoms && has_locality_pure_core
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

/// Checks a single doc or skill body for core mandate alignment.
pub(crate) fn scan_doc_mandate_parity(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_mandate_parity_doc(rel) {
        return;
    }
    let lower = text.to_ascii_lowercase();
    if !has_masterpiece_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the masterpiece craft mandate (rejecting timid incremental tweaks in favor of bold, from-scratch replacement).",
            "Align this document with the masterpiece mandate in `SOUL.md` and `AGENTS.md` invariant 3.",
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
        if !has_psychology_and_restrained_creativity_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the objective human psychology (OKLCH/APCA/Gestalt/Fitts) and restrained creativity mandate.",
                "Align this document with the objective human psychology and restrained creativity standard in `SOUL.md`, `AGENTS.md` invariant 3, and `docs/UI_DESIGN.md`.",
            ));
        }
        if !has_bistre_pigment_critical_red_mandate(&lower) {
            findings.push(Finding::error(
                rel,
                1,
                MANDATE_PARITY_RULE,
                "Document is missing the Bistre archival pigment soul and critical-only red mandate.",
                "Align this document with the Bistre pigment soul and critical-only red standard in `SOUL.md`, `AGENTS.md` invariant 4, and `docs/UI_DESIGN.md`.",
            ));
        }
    }
    if is_code_architecture_mandate_doc(rel) && !has_empirical_code_architecture_mandate(&lower) {
        findings.push(Finding::error(
            rel,
            1,
            MANDATE_PARITY_RULE,
            "Document is missing the empirical code-architecture mandate (Ousterhout deep modules, shallow nesting via early returns, atoms of confusion, locality of behavior, pure-core / effectful-shell).",
            "Align this document with the empirical code architecture standard in `SOUL.md`, `AGENTS.md` invariant 3, and `docs/ARCHITECTURE.md`.",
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

//! Single-pass native workspace scanner accelerating `bistre_guard`'s `runStaticGates`.
//! Handles file I/O, encoding/EOL hygiene, secret/artifact/font caps, and per-file code hygiene.

use std::path::Path;

use crate::workspace_text_rules::{
    TextPatterns, check_credentials, check_external_mentions, check_models_and_brands_text,
    check_prose_text, contains_substr_ci, is_prose_file, is_word_byte,
};
use crate::{AUDITED_UNSAFE_FILES, Finding};

pub(crate) const EXACT_GENERATED_FILES: &[&str] = &[
    "crates/bistre-ffi/src/frb_generated.rs",
    "apps/bistre_app/lib/bridge/api.dart",
    "apps/bistre_app/lib/bridge/frb_generated.dart",
    "apps/bistre_app/lib/bridge/frb_generated.io.dart",
    "apps/bistre_app/lib/bridge/frb_generated.web.dart",
    "apps/bistre_app/lib/l10n/l10n_keys.g.dart",
];

pub(crate) const BANNED_ARTIFACT_EXTS: &[&str] = &[
    ".exe", ".dll", ".so", ".dylib", ".apk", ".aab", ".pdb", ".rlib", ".rmeta", ".jar", ".aot",
    ".msi", ".o", ".a", ".lib", ".obj",
];

pub(crate) const BINARY_ASSET_EXTS: &[&str] = &[
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".icns", ".ttf", ".otf", ".woff", ".woff2",
    ".vec", ".zip", ".gz", ".tar", ".wav", ".mp3", ".mp4", ".pdf", ".sqlite", ".db",
];

const BANNED_SECRET_EXTS: &[&str] = &[".jks", ".keystore", ".p12", ".pfx", ".pem", ".key"];
const CRLF_EXTS: &[&str] = &[".bat", ".cmd", ".iss", ".rc"];
const LF_TEXT_EXTS: &[&str] = &[
    ".rs", ".dart", ".md", ".yml", ".yaml", ".toml", ".json", ".txt", ".sh", ".kt", ".kts",
    ".gradle", ".xml", ".cmake", ".cpp", ".cc", ".h", ".ps1", ".py",
];
const LF_EXACT_NAMES: &[&str] = &["justfile", ".gitignore", ".gitattributes", "LICENSE"];
const EXTERNAL_MENTION_ALLOWLIST: &[&str] = &[
    "THIRD_PARTY_NOTICES.md",
    "tools/bistre_guard/lib/writing_gates.dart",
    "tools/bistre_guard/test/writing_gates_test.dart",
    "tools/bistre-lint-ast/src/workspace_scan.rs",
    "tools/bistre-lint-ast/src/workspace_text_rules.rs",
    "tools/bistre-lint-ast/src/tests.rs",
];
const EXTERNAL_MENTION_EXTS: &[&str] = &[
    ".rs", ".dart", ".kt", ".cpp", ".cc", ".h", ".sh", ".md", ".json", ".toml", ".yaml", ".yml",
    ".txt",
];
const SLOP_CODE_EXTS: &[&str] = &[
    ".rs", ".dart", ".kt", ".kts", ".cpp", ".cc", ".h", ".sh", ".ps1", ".py", ".yml", ".yaml",
    ".iss", ".cmake",
];
const BANNED_DART_IGNORES: &[&str] = &[
    "type=lint",
    "all",
    "dead_code",
    "unused_element",
    "unused_field",
    "unused_import",
    "unused_local_variable",
    "unawaited_futures",
    "discarded_futures",
    "cancel_subscriptions",
    "close_sinks",
    "avoid_dynamic_calls",
    "avoid_print",
    "document_ignores",
    "unnecessary_ignore",
    "unreachable_from_main",
    "literal_only_boolean_expressions",
    "no_duplicate_case_values",
    "use_build_context_synchronously",
];

const MAX_TRACKED_FILE_BYTES: usize = 1024 * 1024;
const MAX_TOTAL_FONT_BYTES: usize = 2 * 1024 * 1024;
const APPROVED_FONT_DIR: &str = "apps/bistre_app/assets/fonts/";

/// Runs all hot full-workspace static text/encoding/prose/hygiene scans in one native pass.
pub fn scan_workspace_files(
    repo_root: &Path,
    rel_paths: &[String],
) -> Result<Vec<Finding>, String> {
    let patterns = TextPatterns::new();
    let mut findings = Vec::new();
    let mut total_font_bytes: usize = 0;

    for rel in rel_paths {
        let full = repo_root.join(rel);
        let ext = ext_lower(rel);
        let name = rel.rsplit('/').next().unwrap_or(rel.as_str());
        let is_binary = BANNED_ARTIFACT_EXTS.contains(&ext.as_str())
            || BINARY_ASSET_EXTS.contains(&ext.as_str());

        if is_binary {
            let Ok(meta) = std::fs::metadata(&full) else {
                continue;
            };
            let len = usize::try_from(meta.len()).unwrap_or(usize::MAX);
            check_secrets_and_artifacts(rel, name, &ext, len, &mut total_font_bytes, &mut findings);
            continue;
        }

        let Ok(bytes) = std::fs::read(&full) else {
            continue;
        };
        check_secrets_and_artifacts(
            rel,
            name,
            &ext,
            bytes.len(),
            &mut total_font_bytes,
            &mut findings,
        );
        check_encoding_and_eol(rel, name, &ext, &bytes, &mut findings);

        let Ok(text) = std::str::from_utf8(&bytes) else {
            continue;
        };
        let generated = EXACT_GENERATED_FILES.contains(&rel.as_str());
        if !generated && ext != ".lock" && !rel.contains("/test/") {
            check_credentials(rel, text, &patterns, &mut findings);
        }
        if is_prose_file(rel, &ext) {
            check_prose_text(rel, text, &mut findings);
        }
        if !generated
            && !EXTERNAL_MENTION_ALLOWLIST.contains(&rel.as_str())
            && EXTERNAL_MENTION_EXTS.contains(&ext.as_str())
        {
            check_external_mentions(rel, text, &patterns, &mut findings);
        }
        if !generated && (SLOP_CODE_EXTS.contains(&ext.as_str()) || rel == "justfile") {
            check_code_hygiene_text(rel, &ext, text, &patterns, &mut findings);
        }
        if !generated {
            check_models_and_brands_text(rel, &ext, text, &mut findings);
        }
    }

    if total_font_bytes > MAX_TOTAL_FONT_BYTES {
        findings.push(Finding::error(
            APPROVED_FONT_DIR,
            1,
            "font-budget",
            format!(
                "[font-budget] {APPROVED_FONT_DIR} totals {total_font_bytes} bytes (> {MAX_TOTAL_FONT_BYTES} cap)."
            ),
            "Keep bundled font files under the 2 MiB budget.",
        ));
    }

    Ok(findings)
}

fn ext_lower(rel: &str) -> String {
    let base = rel.rsplit('/').next().unwrap_or(rel);
    match base.rfind('.') {
        Some(idx) if idx > 0 => base.get(idx..).map_or_default(str::to_ascii_lowercase),
        _ => String::new(),
    }
}

fn check_encoding_and_eol(
    rel: &str,
    name: &str,
    ext: &str,
    bytes: &[u8],
    findings: &mut Vec<Finding>,
) {
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        findings.push(Finding::error(
            rel,
            1,
            "encoding",
            format!("[encoding] {rel} starts with a UTF-8 BOM; save as UTF-8 without BOM."),
            "Save the file as UTF-8 without BOM.",
        ));
    }
    if ext == ".ps1" && bytes.iter().any(|&b| b > 0x7F) {
        findings.push(Finding::error(
            rel,
            1,
            "encoding",
            format!(
                "[encoding] {rel} must be ASCII-only (Windows PowerShell 5.1 misreads UTF-8 without BOM)."
            ),
            "Replace non-ASCII characters in PowerShell scripts with ASCII.",
        ));
    }
    if CRLF_EXTS.contains(&ext) {
        for (i, &b) in bytes.iter().enumerate() {
            if b == b'\n' && (i == 0 || bytes.get(i - 1) != Some(&b'\r')) {
                findings.push(Finding::error(
                    rel,
                    1,
                    "eol-hygiene",
                    format!("[eol-hygiene] {rel} must use CRLF line endings (see .gitattributes)."),
                    "Convert line endings to CRLF.",
                ));
                break;
            }
        }
    } else if rel != "Cargo.lock"
        && rel != "pubspec.lock"
        && (LF_TEXT_EXTS.contains(&ext) || LF_EXACT_NAMES.contains(&name))
        && bytes.windows(2).any(|w| w == b"\r\n")
    {
        findings.push(Finding::error(
            rel,
            1,
            "eol-hygiene",
            format!(
                "[eol-hygiene] {rel} uses CRLF line endings; convert to LF per .gitattributes."
            ),
            "Convert line endings to LF.",
        ));
    }
}

fn check_secrets_and_artifacts(
    rel: &str,
    name: &str,
    ext: &str,
    byte_len: usize,
    total_font_bytes: &mut usize,
    findings: &mut Vec<Finding>,
) {
    if BANNED_SECRET_EXTS.contains(&ext)
        || matches!(name, "local.properties" | "key.properties" | ".env")
        || name.starts_with(".env.")
    {
        findings.push(Finding::error(
            rel,
            1,
            "secrets",
            format!("[secrets] {rel} is a secret-bearing file and must never be committed."),
            "Remove the secret file and add it to .gitignore.",
        ));
    }
    if BANNED_ARTIFACT_EXTS.contains(&ext) {
        findings.push(Finding::error(
            rel,
            1,
            "artifact",
            format!("[artifact] {rel} is a compiled/binary artifact and must not be tracked."),
            "Remove the compiled artifact from git.",
        ));
    }
    if matches!(ext, ".ttf" | ".otf" | ".woff" | ".woff2") {
        if rel.starts_with(APPROVED_FONT_DIR) {
            *total_font_bytes = total_font_bytes.saturating_add(byte_len);
        } else {
            findings.push(Finding::error(
                rel,
                1,
                "font-budget",
                format!("[font-budget] {rel} is outside {APPROVED_FONT_DIR}."),
                "Move bundled fonts into apps/bistre_app/assets/fonts/.",
            ));
        }
    }
    if byte_len > MAX_TRACKED_FILE_BYTES && !rel.starts_with(APPROVED_FONT_DIR) {
        findings.push(Finding::error(
            rel,
            1,
            "size-cap",
            format!("[size-cap] {rel} is {byte_len} bytes (> {MAX_TRACKED_FILE_BYTES} cap)."),
            "Keep tracked files under 1 MiB.",
        ));
    }
}

fn check_code_hygiene_text(
    rel: &str,
    ext: &str,
    text: &str,
    patterns: &TextPatterns,
    findings: &mut Vec<Finding>,
) {
    let is_self = matches!(
        rel,
        "tools/bistre_guard/lib/bistre_guard.dart"
            | "tools/bistre-lint-ast/src/workspace_scan.rs"
            | "tools/bistre-lint-ast/src/workspace_text_rules.rs"
    ) || rel.starts_with("tools/bistre_guard/test/");

    if !is_self && text.contains(patterns.forbidden_env.as_str()) {
        findings.push(Finding::error(
            rel,
            1,
            "policy-lock",
            format!(
                "[policy-lock] {rel}:1 reintroduces permanently banned env-var gate bypass `{}`.",
                patterns.forbidden_env
            ),
            "Remove the forbidden gate bypass variable.",
        ));
    }
    if !is_self
        && patterns
            .slop_markers
            .iter()
            .any(|m| text.contains(m.as_str()))
    {
        for (idx, line) in text.lines().enumerate() {
            if has_slop_marker_comment(line, &patterns.slop_markers) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "code-slop",
                    format!(
                        "[code-slop] {rel}:{} contains unresolved marker comment (resolve it before merging).",
                        idx + 1
                    ),
                    "Resolve the marker comment before merging.",
                ));
            }
        }
    }
    if ext == ".dart"
        && (rel.starts_with("apps/bistre_app/") || rel.starts_with("tools/"))
        && !rel.starts_with("tools/bistre_guard/test/")
        && !rel.starts_with("tools/bistre_lints/test/")
        && text.contains("ignore")
        && has_dart_lint_bypass(text)
    {
        findings.push(Finding::error(
            rel,
            1,
            "lint-bypass",
            format!(
                "[lint-bypass] {rel} suppresses a mandatory bistre_* or safety/dead-code Dart analyzer rule (or broad type=lint/all)."
            ),
            "Fix the underlying analyzer diagnostic instead of suppressing it.",
        ));
    }
    if ext == ".rs"
        && !is_self
        && rel != "tools/bistre-lint-ast/src/tests.rs"
        && text.contains("unsafe_code")
    {
        check_rust_unsafe_text(rel, text, findings);
    }
    if (ext == ".rs" || ext == ".dart") && (rel.starts_with("crates/") || rel.starts_with("apps/"))
    {
        for tok in &patterns.icon_refs {
            if contains_substr_ci(text.as_bytes(), tok.as_bytes()) {
                findings.push(Finding::error(
                    rel,
                    1,
                    "external-ref",
                    format!(
                        "[external-ref] {rel} contains hardcoded external icon reference \"{tok}\" (keep strictly in docs/)."
                    ),
                    "Remove external icon catalog references from runtime code.",
                ));
            }
        }
    }
}

fn check_rust_unsafe_text(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let mut reported_allow = false;
    let mut reported_expect = false;
    let lines: Vec<&str> = text.lines().collect();
    for (idx, line) in lines.iter().enumerate() {
        let t = line.trim();
        if !(t.starts_with("#[") || t.starts_with("#![")) {
            continue;
        }
        if rel == "crates/bistre-ffi/src/lib.rs"
            && lines
                .get(idx + 1)
                .is_some_and(|next| next.trim() == "pub mod frb_generated;")
        {
            continue;
        }
        if !reported_allow && t.contains("allow(") && t.contains("unsafe_code") {
            reported_allow = true;
            findings.push(Finding::error(
                rel,
                1,
                "lint-bypass",
                format!(
                    "[lint-bypass] {rel} uses #[allow(unsafe_code)]; only audited shims may use #[expect(unsafe_code, reason = ...)]."
                ),
                "Use audited #[expect(unsafe_code, reason = ...)] in allowlisted shims only.",
            ));
        }
        if !reported_expect
            && !AUDITED_UNSAFE_FILES.contains(&rel)
            && t.contains("expect(")
            && t.contains("unsafe_code")
        {
            reported_expect = true;
            findings.push(Finding::error(
                rel,
                1,
                "lint-bypass",
                format!(
                    "[lint-bypass] {rel} uses #[expect(unsafe_code)] outside the audited unsafe shim allowlist."
                ),
                "Move audited unsafe FFI code into an allowlisted shim crate.",
            ));
        }
    }
}

fn has_slop_marker_comment(line: &str, markers: &[String; 4]) -> bool {
    let bytes = line.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        let after = if b == b'#' {
            Some(i + 1)
        } else if b == b'/' && matches!(bytes.get(i + 1), Some(b'/' | b'*')) {
            Some(i + 2)
        } else {
            None
        };
        let Some(mut pos) = after else { continue };
        while bytes.get(pos).is_some_and(u8::is_ascii_whitespace) {
            pos += 1;
        }
        let Some(rest) = line.get(pos..) else {
            continue;
        };
        for m in markers {
            if let Some(tail) = rest.strip_prefix(m.as_str())
                && !tail.as_bytes().first().is_some_and(|&c| is_word_byte(c))
            {
                return true;
            }
        }
    }
    false
}

fn has_dart_lint_bypass(text: &str) -> bool {
    for line in text.lines() {
        let Some(pos) = line.find("//") else { continue };
        let after = line.get(pos + 2..).unwrap_or("").trim_start();
        let rest = if let Some(r) = after.strip_prefix("ignore_for_file:") {
            r
        } else if let Some(r) = after.strip_prefix("ignore:") {
            r
        } else {
            continue;
        };
        for raw_item in rest.split(',') {
            let item = raw_item.trim().replace(' ', "");
            if item.starts_with("bistre_") || BANNED_DART_IGNORES.contains(&item.as_str()) {
                return true;
            }
        }
    }
    false
}

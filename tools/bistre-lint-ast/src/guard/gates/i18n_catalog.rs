//! In-process ICU localization catalog validation (`l10n/catalog/*.bistre-l10n.json`).

use std::fs;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::Finding;
use crate::guard::fs_util::{path_is_dir, read_string_opt};
use crate::guard::gates::i18n_icu::{validate_icu_placeholders, validate_plain_words};
use crate::guard::gates::i18n_sync::{validate_generated_sync, validate_rust_diagnostic_keys};

pub(crate) struct ParsedCatalog {
    pub(crate) rel: String,
    pub(crate) file_name: String,
    pub(crate) locale: String,
    pub(crate) direction: String,
    pub(crate) entries: serde_json::Map<String, Value>,
}

/// Validates `l10n/catalog/*.bistre-l10n.json`, Rust `DiagnosticKey`, `l10n_keys.g.dart`,
/// and `apps/bistre_app/assets/l10n/` in-process.
pub(crate) fn check_i18n_in_guard(repo_root: &Path, findings: &mut Vec<Finding>) {
    let catalog_dir = repo_root.join("l10n/catalog");
    if !path_is_dir(&catalog_dir) {
        return;
    }
    let start_len = findings.len();
    let master_path = catalog_dir.join("en.bistre-l10n.json");
    let Some(master) =
        parse_catalog_file(&master_path, "l10n/catalog/en.bistre-l10n.json", findings)
    else {
        return;
    };
    let mut parsed_catalogs = Vec::new();
    for path in list_catalog_files(&catalog_dir) {
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_owned();
        let rel = format!("l10n/catalog/{name}");
        let Some(cat) = parse_catalog_file(&path, &rel, findings) else {
            continue;
        };
        let expected_name = format!("{}.bistre-l10n.json", cat.locale);
        if cat.file_name != expected_name {
            findings.push(Finding::error(
                &cat.rel,
                1,
                "i18n",
                format!("[{}] Filename \"{}\" does not match locale \"{}\" (expected \"{expected_name}\")", cat.locale, cat.file_name, cat.locale),
                "Rename catalog file to `<locale>.bistre-l10n.json`.",
            ));
        }
        validate_catalog_against_master(&master, &cat, findings);
        parsed_catalogs.push(cat);
    }
    validate_rust_diagnostic_keys(repo_root, &master.entries, findings);
    if findings.len() == start_len {
        validate_generated_sync(repo_root, &master.entries, &parsed_catalogs, findings);
    }
}

fn list_catalog_files(catalog_dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(catalog_dir) else {
        return Vec::new();
    };
    let mut out: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|n| n.ends_with(".bistre-l10n.json"))
        })
        .collect();
    out.sort();
    out
}

fn parse_catalog_file(
    path: &Path,
    rel: &str,
    findings: &mut Vec<Finding>,
) -> Option<ParsedCatalog> {
    let Some(raw) = read_string_opt(path) else {
        findings.push(Finding::error(
            rel,
            1,
            "i18n",
            format!("Missing or unreadable catalog: {rel}"),
            "Restore the localization catalog file.",
        ));
        return None;
    };
    let val: Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(err) => {
            findings.push(Finding::error(
                rel,
                1,
                "i18n",
                format!("{rel}: JSON parse error: {err}"),
                "Fix invalid JSON syntax in the localization catalog.",
            ));
            return None;
        }
    };
    extract_catalog_fields(path, rel, &val, findings)
}

fn extract_catalog_fields(
    path: &Path,
    rel: &str,
    val: &Value,
    findings: &mut Vec<Finding>,
) -> Option<ParsedCatalog> {
    let Some(obj) = val.as_object() else {
        findings.push(Finding::error(
            rel,
            1,
            "i18n",
            format!("{rel}: root must be a JSON object"),
            "Ensure catalog root is a JSON object.",
        ));
        return None;
    };
    let locale = match obj.get("locale").and_then(Value::as_str) {
        Some(s) if s.len() >= 2 => s.to_owned(),
        _ => {
            findings.push(Finding::error(
                rel,
                1,
                "i18n",
                format!("{rel}: invalid \"locale\" field"),
                "Set a valid BCP-47 locale string.",
            ));
            return None;
        }
    };
    let direction = if let Some(s @ ("ltr" | "rtl")) = obj.get("direction").and_then(Value::as_str)
    {
        s.to_owned()
    } else {
        findings.push(Finding::error(
            rel,
            1,
            "i18n",
            format!("{rel}: \"direction\" must be \"ltr\" or \"rtl\""),
            "Set \"direction\" to \"ltr\" or \"rtl\".",
        ));
        return None;
    };
    let Some(entries) = obj
        .get("entries")
        .and_then(Value::as_object)
        .filter(|m| !m.is_empty())
    else {
        findings.push(Finding::error(
            rel,
            1,
            "i18n",
            format!("{rel}: \"entries\" must be a non-empty object"),
            "Populate \"entries\" with catalog translations.",
        ));
        return None;
    };
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_owned();
    Some(ParsedCatalog {
        rel: rel.to_owned(),
        file_name,
        locale,
        direction,
        entries: entries.clone(),
    })
}

pub(crate) struct EntryRef<'a> {
    pub(crate) rel: &'a str,
    pub(crate) locale: &'a str,
    pub(crate) key: &'a str,
}

fn validate_catalog_against_master(
    master: &ParsedCatalog,
    cat: &ParsedCatalog,
    findings: &mut Vec<Finding>,
) {
    for (key, master_val) in &master.entries {
        let Some(entry_val) = cat.entries.get(key) else {
            findings.push(Finding::error(
                &cat.rel,
                1,
                "i18n",
                format!("[{}] Missing translation key: {key}", cat.locale),
                "Add the missing translation key and run `just i18n-gen`.",
            ));
            continue;
        };
        if let (Some(m_obj), Some(e_obj)) = (master_val.as_object(), entry_val.as_object()) {
            let ctx = EntryRef {
                rel: &cat.rel,
                locale: &cat.locale,
                key,
            };
            validate_entry(&ctx, m_obj, e_obj, findings);
        }
    }
    for extra_key in cat.entries.keys() {
        if !master.entries.contains_key(extra_key) {
            findings.push(Finding::error(
                &cat.rel,
                1,
                "i18n",
                format!(
                    "[{}] Extra key not present in en master: {extra_key}",
                    cat.locale
                ),
                "Remove orphan keys or add them to en.bistre-l10n.json first.",
            ));
        }
    }
}

fn validate_entry(
    ctx: &EntryRef<'_>,
    master_entry: &serde_json::Map<String, Value>,
    entry: &serde_json::Map<String, Value>,
    findings: &mut Vec<Finding>,
) {
    let Some(message) = entry
        .get("message")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
    else {
        findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!(
                "[{}][{}] \"message\" must be a non-empty string",
                ctx.locale, ctx.key
            ),
            "Provide a non-empty message string.",
        ));
        return;
    };
    if entry
        .get("context")
        .and_then(Value::as_str)
        .is_none_or(|s| s.trim().encode_utf16().count() < 4)
    {
        findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!(
                "[{}][{}] \"context\" must be >= 4 chars",
                ctx.locale, ctx.key
            ),
            "Provide a clear translator context string (>= 4 chars).",
        ));
    }
    validate_plain_words(ctx, message, findings);
    let tone = entry.get("tone").and_then(Value::as_str).unwrap_or("");
    if !matches!(tone, "calm_editorial" | "concise_action" | "diagnostic") {
        findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!("[{}][{}] invalid \"tone\": {tone}", ctx.locale, ctx.key),
            "Use one of calm_editorial, concise_action, or diagnostic.",
        ));
    }
    match entry.get("max_chars").and_then(Value::as_u64) {
        Some(max_chars) if max_chars >= 4 => {
            let msg_len = u64::try_from(message.encode_utf16().count()).unwrap_or(u64::MAX);
            if !message.contains(", plural,")
                && !message.contains(", select,")
                && msg_len > max_chars
            {
                findings.push(Finding::error(
                    ctx.rel,
                    1,
                    "i18n",
                    format!(
                        "[{}][{}] message length ({msg_len}) exceeds max_chars ({max_chars})",
                        ctx.locale, ctx.key
                    ),
                    "Shorten the translation or adjust max_chars in the catalog.",
                ));
            }
        }
        _ => findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!("[{}][{}] invalid \"max_chars\"", ctx.locale, ctx.key),
            "Set integer `max_chars` >= 4.",
        )),
    }
    validate_icu_placeholders(ctx, message, master_entry, entry, findings);
}

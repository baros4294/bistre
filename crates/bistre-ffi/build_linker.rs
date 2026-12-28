//! Shared linker detection for `bistre-daemon` and `bistre-ffi` build scripts.
//!
//! `mold` rejects `SECTIONS` / `INSERT AFTER` linker scripts such as `discard-eh-frame.ld`.
//! Legacy `lld` (< 12, such as Ubuntu 20.04 `lld-10`) rejects `INSERT AFTER .text;` when no
//! prior `SECTIONS` block defines `.text`, and omitting `INSERT AFTER .text;` causes `lld` to
//! treat the script as a full replacement and leave every `-ffunction-sections` / `-fdata-sections`
//! input section unmerged (bloating `.shstrtab` and `Elf64_Shdr` by megabytes and breaking
//! Android's 4.0 MiB `libbistre_ffi.so` budget). Modern `lld` (>= 12, including Android NDK `lld`
//! and Ubuntu 24.04 `lld-18`) and GNU `ld` both support `INSERT AFTER .text;` so `-T` augments
//! the default linker script, discards `.eh_frame`, and preserves section merging and 16 KiB
//! `PT_LOAD` page layout.

use std::process::Command;

/// Minimum `lld` major version that supports `INSERT AFTER .text;` without a prior `SECTIONS`.
const MIN_LLD_INSERT_AFTER_MAJOR: u32 = 12;

/// Linker family detected from Cargo build environment variables.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LinkerKind {
    Mold,
    LldLegacy,
    Lld,
    Other,
}

const DISCARD_EH_FRAME_LD: &str = "SECTIONS { /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) *(.gcc_except_table) *(.gcc_except_table.*) } }\nINSERT AFTER .text;\n";

/// Returns the Cargo target linker environment variable name for `target`
/// (for example, `CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER`).
pub(crate) fn target_linker_env_var(target: &str) -> String {
    let normalized: String = target
        .chars()
        .map(|ch| match ch {
            '-' | '.' => '_',
            other => other.to_ascii_uppercase(),
        })
        .collect();
    format!("CARGO_TARGET_{normalized}_LINKER")
}

/// Returns the `.eh_frame` discard linker script body for `linker`, or `None` for `mold` and
/// legacy `lld` (< 12) where `-T` cannot safely augment the default linker script.
pub(crate) const fn discard_eh_frame_script(linker: LinkerKind) -> Option<&'static str> {
    match linker {
        LinkerKind::Mold | LinkerKind::LldLegacy => None,
        LinkerKind::Lld | LinkerKind::Other => Some(DISCARD_EH_FRAME_LD),
    }
}

/// Detects the active linker family from `CARGO_ENCODED_RUSTFLAGS`, `RUSTFLAGS`,
/// `CARGO_TARGET_<TRIPLE>_LINKER`, and whether the target OS is Android (which links with modern
/// NDK `lld`).
pub(crate) fn detect_linker_kind(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
    is_android: bool,
) -> LinkerKind {
    detect_linker_kind_with_probe(
        encoded_rustflags,
        rustflags,
        target_linker,
        is_android,
        probe_lld_major_version,
    )
}

pub(crate) fn detect_linker_kind_with_probe(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
    is_android: bool,
    probe_major: impl FnOnce(&str) -> Option<u32>,
) -> LinkerKind {
    if find_linker_spec(encoded_rustflags, rustflags, target_linker, is_mold_binary).is_some() {
        return LinkerKind::Mold;
    }
    if is_android {
        return LinkerKind::Lld;
    }
    if let Some(spec) = find_linker_spec(encoded_rustflags, rustflags, target_linker, is_lld_binary)
    {
        let major = parse_lld_binary_major(spec).or_else(|| probe_major(spec));
        return match major {
            Some(ver) if ver >= MIN_LLD_INSERT_AFTER_MAJOR => LinkerKind::Lld,
            _ => LinkerKind::LldLegacy,
        };
    }
    LinkerKind::Other
}

/// Parses the major version from `ld.lld --version` output (for example,
/// `"LLD 10.0.0 (compatible with GNU linkers)"` -> `Some(10)`).
pub(crate) fn parse_lld_major_version(version_output: &str) -> Option<u32> {
    let after = version_output.split_once("LLD ")?.1;
    let digits: String = after.chars().take_while(char::is_ascii_digit).collect();
    match digits.parse::<u32>() {
        Ok(ver) => Some(ver),
        Err(_) => None,
    }
}

/// Returns `true` when `mold` is configured as the linker via `CARGO_ENCODED_RUSTFLAGS`,
/// `RUSTFLAGS`, or `CARGO_TARGET_<TRIPLE>_LINKER`.
#[cfg(test)]
pub(crate) fn uses_mold_linker(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
) -> bool {
    detect_linker_kind_with_probe(encoded_rustflags, rustflags, target_linker, false, |_| None)
        == LinkerKind::Mold
}

fn probe_lld_major_version(spec: &str) -> Option<u32> {
    let trimmed = spec.trim().trim_matches(['"', '\'']);
    let program = if trimmed.contains(['/', '\\']) {
        trimmed
    } else if trimmed == "lld" {
        "ld.lld"
    } else {
        trimmed
    };
    #[expect(
        clippy::disallowed_methods,
        reason = "Cargo build scripts cannot depend on bistre_core::process_util and probe `ld.lld --version` directly."
    )]
    let Ok(output) = Command::new(program).arg("--version").output() else {
        return None;
    };
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_lld_major_version(&stdout)
}

fn find_linker_spec<'a>(
    encoded_rustflags: Option<&'a str>,
    rustflags: Option<&'a str>,
    target_linker: Option<&'a str>,
    matches_binary: fn(&str) -> bool,
) -> Option<&'a str> {
    if let Some(linker) = target_linker
        && matches_binary(linker)
    {
        return Some(linker);
    }
    if let Some(flags) = encoded_rustflags
        && let Some(found) = flags
            .split('\x1f')
            .find_map(|tok| flag_selects(tok, matches_binary))
    {
        return Some(found);
    }
    rustflags.and_then(|flags| {
        flags
            .split_ascii_whitespace()
            .find_map(|tok| flag_selects(tok, matches_binary))
    })
}

fn flag_selects(token: &str, matches_binary: fn(&str) -> bool) -> Option<&str> {
    let trimmed = token.trim();
    if let Some(found) = link_arg_selects(trimmed, matches_binary) {
        return Some(found);
    }
    let inner = trimmed.strip_prefix("-C").unwrap_or(trimmed);
    if let Some(arg) = inner.strip_prefix("link-arg=") {
        return link_arg_selects(arg, matches_binary);
    }
    if let Some(args) = inner.strip_prefix("link-args=") {
        return args
            .split_ascii_whitespace()
            .find_map(|arg| link_arg_selects(arg, matches_binary));
    }
    if let Some(linker) = inner.strip_prefix("linker=")
        && matches_binary(linker)
    {
        return Some(linker);
    }
    None
}

fn link_arg_selects(arg: &str, matches_binary: fn(&str) -> bool) -> Option<&str> {
    let trimmed = arg.trim();
    if let Some(ld) = trimmed.strip_prefix("-fuse-ld=")
        && matches_binary(ld)
    {
        return Some(ld);
    }
    if let Some(ld) = trimmed.strip_prefix("--ld-path=")
        && matches_binary(ld)
    {
        return Some(ld);
    }
    None
}

fn binary_basename(value: &str) -> Option<&str> {
    value
        .trim()
        .trim_matches(['"', '\''])
        .rsplit(['/', '\\'])
        .next()
}

fn parse_lld_binary_major(value: &str) -> Option<u32> {
    let name = binary_basename(value)?;
    let suffix = name
        .strip_prefix("ld.lld-")
        .or_else(|| name.strip_prefix("lld-"))?;
    let digits: String = suffix.chars().take_while(char::is_ascii_digit).collect();
    match digits.parse::<u32>() {
        Ok(ver) => Some(ver),
        Err(_) => None,
    }
}

fn is_mold_binary(value: &str) -> bool {
    matches!(binary_basename(value), Some("mold" | "ld.mold"))
}

fn is_lld_binary(value: &str) -> bool {
    let Some(name) = binary_basename(value) else {
        return false;
    };
    name == "lld"
        || name == "ld.lld"
        || name.starts_with("lld-")
        || name.starts_with("ld.lld-")
        || name == "lld.exe"
        || name == "ld.lld.exe"
}

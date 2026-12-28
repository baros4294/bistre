//! Shared linker detection for `bistre-daemon` and `bistre-ffi` build scripts.
//!
//! `mold` rejects `SECTIONS` / `INSERT AFTER` linker scripts such as `discard-eh-frame.ld`.
//! `lld-10` (Ubuntu 20.04) rejects `INSERT AFTER .text;` when no prior `SECTIONS` block defines
//! `.text`, whereas `SECTIONS { /DISCARD/ : { ... } }` works across `lld-10` through modern `lld`
//! while preserving `.eh_frame` stripping and default orphan placement. GNU `ld` requires
//! `INSERT AFTER .text;` so `-T` augments rather than replaces its built-in linker script.

/// Linker family detected from Cargo build environment variables.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LinkerKind {
    Mold,
    Lld,
    Other,
}

const DISCARD_EH_FRAME_LLD_LD: &str = "SECTIONS { /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) *(.gcc_except_table) *(.gcc_except_table.*) } }\n";

const DISCARD_EH_FRAME_GNU_LD: &str = "SECTIONS { /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) *(.gcc_except_table) *(.gcc_except_table.*) } }\nINSERT AFTER .text;\n";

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

/// Returns the `.eh_frame` discard linker script body for `linker`, or `None` for `mold`.
pub(crate) const fn discard_eh_frame_script(linker: LinkerKind) -> Option<&'static str> {
    match linker {
        LinkerKind::Mold => None,
        LinkerKind::Lld => Some(DISCARD_EH_FRAME_LLD_LD),
        LinkerKind::Other => Some(DISCARD_EH_FRAME_GNU_LD),
    }
}

/// Detects the active linker family from `CARGO_ENCODED_RUSTFLAGS`, `RUSTFLAGS`,
/// `CARGO_TARGET_<TRIPLE>_LINKER`, and whether the target OS is Android (which links with NDK lld).
pub(crate) fn detect_linker_kind(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
    is_android: bool,
) -> LinkerKind {
    if uses_linker_predicate(encoded_rustflags, rustflags, target_linker, is_mold_binary) {
        return LinkerKind::Mold;
    }
    if is_android
        || uses_linker_predicate(encoded_rustflags, rustflags, target_linker, is_lld_binary)
    {
        return LinkerKind::Lld;
    }
    LinkerKind::Other
}

/// Returns `true` when `mold` is configured as the linker via `CARGO_ENCODED_RUSTFLAGS`,
/// `RUSTFLAGS`, or `CARGO_TARGET_<TRIPLE>_LINKER`.
#[cfg(test)]
pub(crate) fn uses_mold_linker(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
) -> bool {
    detect_linker_kind(encoded_rustflags, rustflags, target_linker, false) == LinkerKind::Mold
}

fn uses_linker_predicate(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
    matches_binary: fn(&str) -> bool,
) -> bool {
    if target_linker.is_some_and(matches_binary) {
        return true;
    }
    if encoded_rustflags.is_some_and(|flags| {
        flags
            .split('\x1f')
            .any(|tok| flag_selects(tok, matches_binary))
    }) {
        return true;
    }
    rustflags.is_some_and(|flags| {
        flags
            .split_ascii_whitespace()
            .any(|tok| flag_selects(tok, matches_binary))
    })
}

fn flag_selects(token: &str, matches_binary: fn(&str) -> bool) -> bool {
    let trimmed = token.trim();
    if link_arg_selects(trimmed, matches_binary) {
        return true;
    }
    let inner = trimmed.strip_prefix("-C").unwrap_or(trimmed);
    if let Some(arg) = inner.strip_prefix("link-arg=") {
        return link_arg_selects(arg, matches_binary);
    }
    if let Some(args) = inner.strip_prefix("link-args=") {
        return args
            .split_ascii_whitespace()
            .any(|arg| link_arg_selects(arg, matches_binary));
    }
    if let Some(linker) = inner.strip_prefix("linker=") {
        return matches_binary(linker);
    }
    false
}

fn link_arg_selects(arg: &str, matches_binary: fn(&str) -> bool) -> bool {
    let trimmed = arg.trim();
    if let Some(ld) = trimmed.strip_prefix("-fuse-ld=") {
        return matches_binary(ld);
    }
    if let Some(ld) = trimmed.strip_prefix("--ld-path=") {
        return matches_binary(ld);
    }
    false
}

fn binary_basename(value: &str) -> Option<&str> {
    value
        .trim()
        .trim_matches(['"', '\''])
        .rsplit(['/', '\\'])
        .next()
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

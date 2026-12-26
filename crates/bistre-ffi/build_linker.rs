//! Shared linker detection for `bistre-daemon` and `bistre-ffi` build scripts.
//!
//! `mold` rejects `SECTIONS` / `INSERT AFTER` linker scripts such as `discard-eh-frame.ld`,
//! while `lld` and GNU `ld` accept them. Both build scripts check this guard before emitting
//! `-Wl,-T,<OUT_DIR>/discard-eh-frame.ld`.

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

/// Returns `true` when `mold` is configured as the linker via `CARGO_ENCODED_RUSTFLAGS`,
/// `RUSTFLAGS`, or `CARGO_TARGET_<TRIPLE>_LINKER`.
pub(crate) fn uses_mold_linker(
    encoded_rustflags: Option<&str>,
    rustflags: Option<&str>,
    target_linker: Option<&str>,
) -> bool {
    if target_linker.is_some_and(is_mold_binary) {
        return true;
    }
    if encoded_rustflags.is_some_and(|flags| flags.split('\x1f').any(flag_selects_mold)) {
        return true;
    }
    rustflags.is_some_and(|flags| flags.split_ascii_whitespace().any(flag_selects_mold))
}

fn flag_selects_mold(token: &str) -> bool {
    let trimmed = token.trim();
    if link_arg_selects_mold(trimmed) {
        return true;
    }
    let inner = trimmed.strip_prefix("-C").unwrap_or(trimmed);
    if let Some(arg) = inner.strip_prefix("link-arg=") {
        return link_arg_selects_mold(arg);
    }
    if let Some(args) = inner.strip_prefix("link-args=") {
        return args.split_ascii_whitespace().any(link_arg_selects_mold);
    }
    if let Some(linker) = inner.strip_prefix("linker=") {
        return is_mold_binary(linker);
    }
    false
}

fn link_arg_selects_mold(arg: &str) -> bool {
    let trimmed = arg.trim();
    if let Some(ld) = trimmed.strip_prefix("-fuse-ld=") {
        return is_mold_binary(ld);
    }
    if let Some(ld) = trimmed.strip_prefix("--ld-path=") {
        return is_mold_binary(ld);
    }
    false
}

fn is_mold_binary(value: &str) -> bool {
    let trimmed = value.trim().trim_matches(['"', '\'']);
    let Some(name) = trimmed.rsplit(['/', '\\']).next() else {
        return false;
    };
    matches!(name, "mold" | "ld.mold")
}

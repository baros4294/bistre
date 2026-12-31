//! Dart `MethodChannel` invocation parser for `host-channel-method-parity`.

use std::collections::BTreeMap;
use std::path::Path;

use crate::allowlist_checks::AllowlistHits;
use crate::host_guards::{CH_DESKTOP_HOST, CH_PHONE_USE, CH_POWER_GUARD, MONITORED_CHANNELS};
use crate::host_guards_native::{
    Tok, TokKind, extract_str_or_const, split_top_level_args, tok_ident, tok_is_punct,
    tokenize_code,
};

pub(crate) const DEFAULT_DESKTOP_HOST_FILES: &[&str] = &[
    "host_bridge.dart",
    "desktop_host.dart",
    "desktop_host_helpers.dart",
    "desktop_host_notifications.dart",
    "file_transfer_host.dart",
    "android_host_contract.dart",
];

#[derive(Debug, Clone)]
pub(crate) struct DartInvocation {
    pub(crate) file: String,
    pub(crate) line: usize,
    pub(crate) channel: String,
    pub(crate) method: String,
}

struct DartParseCtx<'a> {
    rel: &'a str,
    file_name: Option<&'a str>,
    toks: &'a [Tok],
    vars: &'a BTreeMap<String, String>,
    consts: &'a BTreeMap<String, String>,
    default_desktop: bool,
}

fn parse_channel_var_bindings(
    toks: &[Tok],
    consts: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let mut vars = BTreeMap::new();
    let mut i = 0;
    while i + 4 < toks.len() {
        if let Some(var) = tok_ident(toks, i)
            && tok_is_punct(toks, i + 1, '=')
        {
            let mut j = i + 2;
            while j + 2 < toks.len() {
                if tok_is_punct(toks, j, ';')
                    || tok_is_punct(toks, j, '{')
                    || tok_is_punct(toks, j, '}')
                {
                    break;
                }
                if tok_ident(toks, j) == Some("MethodChannel")
                    && tok_is_punct(toks, j + 1, '(')
                    && let Some(ch) = extract_str_or_const(toks, j + 2, consts)
                    && MONITORED_CHANNELS.contains(&ch.as_str())
                {
                    vars.insert(var.to_owned(), ch);
                    break;
                }
                j += 1;
            }
        }
        i += 1;
    }
    vars
}

fn skip_generic_args(toks: &[Tok], mut i: usize) -> usize {
    if !tok_is_punct(toks, i, '<') {
        return i;
    }
    let mut depth = 0usize;
    while let Some(tok) = toks.get(i) {
        match tok.kind {
            TokKind::Punct('<') => depth += 1,
            TokKind::Punct('>') => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return i + 1;
                }
            }
            _ => {}
        }
        i += 1;
    }
    i
}

fn resolve_channel_expr(
    toks: &[Tok],
    start: usize,
    end: usize,
    vars: &BTreeMap<String, String>,
    consts: &BTreeMap<String, String>,
    default_desktop: bool,
    used_default_desktop: &mut bool,
) -> Option<String> {
    let slice = toks.get(start..end)?;
    for (idx, tok) in slice.iter().enumerate() {
        if let TokKind::Str(s) = &tok.kind
            && MONITORED_CHANNELS.contains(&s.as_str())
        {
            return Some(s.clone());
        }
        if let TokKind::Ident(id) = &tok.kind {
            if let Some(ch) = vars.get(id) {
                return Some(ch.clone());
            }
            if default_desktop && matches!(id.as_str(), "desktopChannel" | "channel" | "_channel") {
                *used_default_desktop = true;
                return Some(CH_DESKTOP_HOST.to_owned());
            }
            if matches!(
                id.as_str(),
                "phoneUseChannel" | "_kPhoneUseChannel" | "_phoneUseChannel"
            ) {
                return Some(CH_PHONE_USE.to_owned());
            }
            if id == "MethodChannel"
                && tok_is_punct(toks, start + idx + 1, '(')
                && let Some(ch) = extract_str_or_const(toks, start + idx + 2, consts)
                && MONITORED_CHANNELS.contains(&ch.as_str())
            {
                return Some(ch);
            }
        }
    }
    None
}

fn push_invocation(
    rel: &str,
    toks: &[Tok],
    method_idx: usize,
    channel: String,
    method: String,
    out: &mut Vec<DartInvocation>,
) {
    let line = toks.get(method_idx).map_or(1, |t| t.line);
    out.push(DartInvocation {
        file: rel.to_owned(),
        line,
        channel,
        method,
    });
}

pub(crate) fn parse_dart_platform_invocations(
    rel: &str,
    src: &str,
    consts: &BTreeMap<String, String>,
    out: &mut Vec<DartInvocation>,
    hits: &mut AllowlistHits,
) {
    let toks = tokenize_code(src, true);
    parse_dart_platform_invocations_from_tokens(rel, &toks, consts, out, hits);
}

pub(crate) fn parse_dart_platform_invocations_from_tokens(
    rel: &str,
    toks: &[Tok],
    consts: &BTreeMap<String, String>,
    out: &mut Vec<DartInvocation>,
    hits: &mut AllowlistHits,
) {
    let vars = parse_channel_var_bindings(toks, consts);
    let file_name = Path::new(rel).file_name().and_then(|n| n.to_str());
    let default_desktop = rel.starts_with("apps/bistre_app/lib/platform/")
        && file_name.is_some_and(|name| DEFAULT_DESKTOP_HOST_FILES.contains(&name));
    let ctx = DartParseCtx {
        rel,
        file_name,
        toks,
        vars: &vars,
        consts,
        default_desktop,
    };

    for i in 0..toks.len() {
        let Some(name) = tok_ident(toks, i) else {
            continue;
        };
        let open = skip_generic_args(toks, i + 1);
        let Some(args) = split_top_level_args(toks, open) else {
            continue;
        };
        let Some(&first_arg) = args.first() else {
            continue;
        };
        classify_dart_call(&ctx, i, name, first_arg, args.get(1).copied(), out, hits);
    }
}

fn classify_dart_call(
    ctx: &DartParseCtx<'_>,
    call_idx: usize,
    name: &str,
    first_arg: (usize, usize),
    second_arg: Option<(usize, usize)>,
    out: &mut Vec<DartInvocation>,
    hits: &mut AllowlistHits,
) {
    if name == "invokeMethod" {
        handle_direct_invoke_method(ctx, call_idx, first_arg, out, hits);
        return;
    }
    if matches!(
        name,
        "invokeHostChannel" | "invokeChannelBool" | "_invokeMap" | "_invokeBool" | "_invoke"
    ) && let Some(sec) = second_arg
    {
        let allow_default_channel =
            ctx.default_desktop && matches!(name, "invokeHostChannel" | "invokeChannelBool");
        let mut resolved_via_default = false;
        if let Some(ch) = resolve_channel_expr(
            ctx.toks,
            first_arg.0,
            first_arg.1,
            ctx.vars,
            ctx.consts,
            allow_default_channel,
            &mut resolved_via_default,
        ) && let Some(method) = extract_str_or_const(ctx.toks, sec.0, ctx.consts)
        {
            if resolved_via_default && let Some(fname) = ctx.file_name {
                hits.record_default_desktop_host(fname);
            }
            push_invocation(ctx.rel, ctx.toks, sec.0, ch, method, out);
            return;
        }
    }
    let implied_channel = if ctx.default_desktop
        && matches!(
            name,
            "invoke"
                | "invokeBool"
                | "_invoke"
                | "_invokeBool"
                | "invokeHostOrLinux"
                | "_invokeHostOrLinux"
                | "_fileDialog"
                | "_invokeSaf"
        ) {
        Some((CH_DESKTOP_HOST, true))
    } else if name == "_invokePowerState" {
        Some((CH_POWER_GUARD, false))
    } else {
        None
    };
    if let Some((ch, used_default)) = implied_channel
        && let Some(method) = extract_str_or_const(ctx.toks, first_arg.0, ctx.consts)
    {
        if used_default && let Some(fname) = ctx.file_name {
            hits.record_default_desktop_host(fname);
        }
        push_invocation(ctx.rel, ctx.toks, first_arg.0, ch.to_owned(), method, out);
    }
}

fn handle_direct_invoke_method(
    ctx: &DartParseCtx<'_>,
    call_idx: usize,
    method_arg: (usize, usize),
    out: &mut Vec<DartInvocation>,
    hits: &mut AllowlistHits,
) {
    if call_idx < 2 || !tok_is_punct(ctx.toks, call_idx - 1, '.') {
        return;
    }
    let recv_end = call_idx - 1;
    let recv_start = find_receiver_start(ctx.toks, recv_end);

    if let (Some((r_true, r_false)), Some((m_true, m_false))) = (
        split_ternary(ctx.toks, recv_start, recv_end),
        split_ternary(ctx.toks, method_arg.0, method_arg.1),
    ) {
        for ((rs, re), (ms, _)) in [(r_true, m_true), (r_false, m_false)] {
            let mut used_default = false;
            if let Some(ch) = resolve_channel_expr(
                ctx.toks,
                rs,
                re,
                ctx.vars,
                ctx.consts,
                ctx.default_desktop,
                &mut used_default,
            ) && let Some(method) = extract_str_or_const(ctx.toks, ms, ctx.consts)
            {
                if used_default && let Some(fname) = ctx.file_name {
                    hits.record_default_desktop_host(fname);
                }
                push_invocation(ctx.rel, ctx.toks, ms, ch, method, out);
            }
        }
        return;
    }

    let mut used_default = false;
    if let Some(ch) = resolve_channel_expr(
        ctx.toks,
        recv_start,
        recv_end,
        ctx.vars,
        ctx.consts,
        ctx.default_desktop,
        &mut used_default,
    ) && let Some(method) = extract_str_or_const(ctx.toks, method_arg.0, ctx.consts)
    {
        if used_default && let Some(fname) = ctx.file_name {
            hits.record_default_desktop_host(fname);
        }
        push_invocation(ctx.rel, ctx.toks, method_arg.0, ch, method, out);
    }
}

fn find_receiver_start(toks: &[Tok], recv_end: usize) -> usize {
    let Some(mut i) = recv_end.checked_sub(1) else {
        return 0;
    };
    if !tok_is_punct(toks, i, ')') {
        return i;
    }
    let mut depth = 0usize;
    loop {
        match toks.get(i).map(|t| &t.kind) {
            Some(TokKind::Punct(')')) => depth += 1,
            Some(TokKind::Punct('(')) => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    if i > 0 && tok_ident(toks, i - 1) == Some("MethodChannel") {
                        return i - 1;
                    }
                    return i;
                }
            }
            _ => {}
        }
        if i == 0 {
            return 0;
        }
        i -= 1;
    }
}

fn split_ternary(
    toks: &[Tok],
    mut start: usize,
    mut end: usize,
) -> Option<((usize, usize), (usize, usize))> {
    if end > start + 1 && tok_is_punct(toks, start, '(') && tok_is_punct(toks, end - 1, ')') {
        start += 1;
        end -= 1;
    }
    let (mut q_idx, mut colon_idx, mut depth) = (None, None, 0usize);
    for (idx, tok) in toks.iter().enumerate().take(end).skip(start) {
        match tok.kind {
            TokKind::Punct('(') => depth += 1,
            TokKind::Punct(')') => depth = depth.saturating_sub(1),
            TokKind::Punct('?') if depth == 0 && q_idx.is_none() => q_idx = Some(idx),
            TokKind::Punct(':') if depth == 0 && q_idx.is_some() => {
                colon_idx = Some(idx);
                break;
            }
            _ => {}
        }
    }
    let (q, c) = (q_idx?, colon_idx?);
    Some(((q + 1, c), (c + 1, end)))
}

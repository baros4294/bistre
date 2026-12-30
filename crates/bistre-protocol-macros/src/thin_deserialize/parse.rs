//! Pure `proc_macro` token parser for `#[derive(ThinDeserialize)]`.

use proc_macro::{Delimiter, Group, Spacing, TokenTree};

use super::{BorrowKind, DefaultKind, FieldAttrs, FieldSpec, RenameRule, StructAttrs, StructSpec};

pub(super) fn parse_struct(tokens: &[TokenTree]) -> Result<StructSpec, String> {
    let mut i = 0;
    let mut attrs = StructAttrs::default();

    while let Some(tok) = tokens.get(i) {
        if is_punct(tok, '#') {
            i += 1;
            if let Some(TokenTree::Group(g)) = tokens.get(i)
                && g.delimiter() == Delimiter::Bracket
            {
                parse_struct_attr(g, &mut attrs)?;
                i += 1;
                continue;
            }
            return Err("ThinDeserialize: malformed attribute on struct".to_owned());
        }
        break;
    }

    skip_visibility(tokens, &mut i);

    match tokens.get(i) {
        Some(TokenTree::Ident(id)) if id.to_string() == "struct" => i += 1,
        _ => return Err("ThinDeserialize only supports `struct` items".to_owned()),
    }

    let name = match tokens.get(i) {
        Some(TokenTree::Ident(id)) => {
            i += 1;
            id.to_string()
        }
        _ => return Err("ThinDeserialize: expected struct identifier".to_owned()),
    };

    let lifetimes = parse_generics(tokens, &mut i)?;
    skip_where_clause(tokens, &mut i);

    let body = match tokens.get(i) {
        Some(TokenTree::Group(g)) if g.delimiter() == Delimiter::Brace => g,
        _ => {
            return Err(format!(
                "ThinDeserialize only supports named structs with `{{ ... }}` fields (got `{name}`)"
            ));
        }
    };

    let body_tokens: Vec<TokenTree> = body.stream().into_iter().collect();
    let fields = parse_fields(&body_tokens)?;

    Ok(StructSpec {
        name,
        lifetimes,
        attrs,
        fields,
    })
}

fn skip_visibility(tokens: &[TokenTree], i: &mut usize) {
    if let Some(TokenTree::Ident(id)) = tokens.get(*i)
        && id.to_string() == "pub"
    {
        *i += 1;
        if let Some(TokenTree::Group(g)) = tokens.get(*i)
            && g.delimiter() == Delimiter::Parenthesis
        {
            *i += 1;
        }
    }
}

fn parse_generics(tokens: &[TokenTree], i: &mut usize) -> Result<Vec<String>, String> {
    let mut lifetimes = Vec::new();
    if !tokens.get(*i).is_some_and(|t| is_punct(t, '<')) {
        return Ok(lifetimes);
    }
    *i += 1;
    let mut depth = 1_usize;
    while let Some(tok) = tokens.get(*i) {
        if is_punct(tok, '<') {
            depth += 1;
            *i += 1;
        } else if is_punct(tok, '>') {
            depth -= 1;
            *i += 1;
            if depth == 0 {
                break;
            }
        } else if depth == 1 && is_punct(tok, '\'') {
            *i += 1;
            if let Some(TokenTree::Ident(lt)) = tokens.get(*i) {
                lifetimes.push(format!("'{lt}"));
                *i += 1;
            } else {
                return Err("ThinDeserialize: expected lifetime identifier".to_owned());
            }
        } else if depth == 1 && is_punct(tok, ',') {
            *i += 1;
        } else {
            return Err("ThinDeserialize currently supports lifetime generics only".to_owned());
        }
    }
    Ok(lifetimes)
}

fn skip_where_clause(tokens: &[TokenTree], i: &mut usize) {
    if let Some(TokenTree::Ident(id)) = tokens.get(*i)
        && id.to_string() == "where"
    {
        *i += 1;
        while let Some(tok) = tokens.get(*i) {
            if matches!(tok, TokenTree::Group(g) if g.delimiter() == Delimiter::Brace) {
                break;
            }
            *i += 1;
        }
    }
}

fn parse_fields(tokens: &[TokenTree]) -> Result<Vec<FieldSpec>, String> {
    let mut fields = Vec::new();
    let mut i = 0;

    while i < tokens.len() {
        let mut attrs = FieldAttrs::default();
        while let Some(tok) = tokens.get(i) {
            if is_punct(tok, '#') {
                i += 1;
                if let Some(TokenTree::Group(g)) = tokens.get(i)
                    && g.delimiter() == Delimiter::Bracket
                {
                    parse_field_attr(g, &mut attrs)?;
                    i += 1;
                    continue;
                }
                return Err("ThinDeserialize: malformed field attribute".to_owned());
            }
            break;
        }
        if i >= tokens.len() {
            break;
        }

        skip_visibility(tokens, &mut i);

        let ident = match tokens.get(i) {
            Some(TokenTree::Ident(id)) => {
                i += 1;
                id.to_string()
            }
            _ => return Err("ThinDeserialize: expected field identifier".to_owned()),
        };

        if !tokens.get(i).is_some_and(|t| is_punct(t, ':')) {
            return Err(format!(
                "ThinDeserialize: expected `:` after field `{ident}`"
            ));
        }
        i += 1;

        let ty_start = i;
        let mut angle_depth = 0_usize;
        while let Some(tok) = tokens.get(i) {
            if is_punct(tok, '<') {
                angle_depth += 1;
            } else if is_punct(tok, '>') && angle_depth > 0 {
                angle_depth -= 1;
            } else if angle_depth == 0 && is_punct(tok, ',') {
                break;
            }
            i += 1;
        }

        let ty_slice = tokens.get(ty_start..i).unwrap_or(&[]);
        let ty = tokens_to_string(ty_slice);
        let is_option = is_option_type(ty_slice);
        let borrow_kind = if attrs.borrow && attrs.deserialize_with.is_none() {
            classify_cow_borrow(&ty)
        } else {
            BorrowKind::None
        };

        if tokens.get(i).is_some_and(|t| is_punct(t, ',')) {
            i += 1;
        }

        fields.push(FieldSpec {
            ident,
            ty,
            is_option,
            borrow_kind,
            attrs,
        });
    }

    Ok(fields)
}

fn classify_cow_borrow(ty: &str) -> BorrowKind {
    let compact: String = ty.chars().filter(|c| !c.is_whitespace()).collect();
    if is_cow_str_compact(&compact) {
        return BorrowKind::CowStr;
    }
    for prefix in ["Option<", "core::option::Option<", "std::option::Option<"] {
        if let Some(inner) = compact
            .strip_prefix(prefix)
            .and_then(|s| s.strip_suffix('>'))
            && is_cow_str_compact(inner)
        {
            return BorrowKind::OptCowStr;
        }
    }
    BorrowKind::None
}

fn is_cow_str_compact(s: &str) -> bool {
    for prefix in ["Cow<", "std::borrow::Cow<", "alloc::borrow::Cow<"] {
        if let Some(inner) = s.strip_prefix(prefix).and_then(|r| r.strip_suffix('>'))
            && inner.ends_with(",str")
        {
            return true;
        }
    }
    false
}

fn is_option_type(tokens: &[TokenTree]) -> bool {
    let mut prev_ident: Option<String> = None;
    for tok in tokens {
        match tok {
            TokenTree::Ident(id) => prev_ident = Some(id.to_string()),
            TokenTree::Punct(p) if p.as_char() == '<' => {
                return prev_ident.as_deref() == Some("Option");
            }
            TokenTree::Punct(p) if p.as_char() == ':' => {}
            _ => return false,
        }
    }
    false
}

fn parse_struct_attr(group: &Group, out: &mut StructAttrs) -> Result<(), String> {
    let Some(inner) = attr_meta_tokens(group) else {
        return Ok(());
    };
    let mut i = 0;
    while let Some(tok) = inner.get(i) {
        let TokenTree::Ident(key) = tok else {
            return Err("ThinDeserialize: expected attribute key on struct".to_owned());
        };
        let key_str = key.to_string();
        i += 1;
        match key_str.as_str() {
            "default" => out.default = true,
            "deny_unknown_fields" => out.deny_unknown_fields = true,
            "rename_all" => {
                let val = expect_eq_string(&inner, &mut i, "rename_all")?;
                out.rename_all = Some(match val.as_str() {
                    "snake_case" => RenameRule::SnakeCase,
                    "camelCase" => RenameRule::CamelCase,
                    other => {
                        return Err(format!(
                            "ThinDeserialize: unsupported rename_all `{other}` (supported: snake_case, camelCase)"
                        ));
                    }
                });
            }
            "bound" => parse_bound_attr(&inner, &mut i, out)?,
            other => {
                return Err(format!(
                    "ThinDeserialize: unsupported struct attribute `{other}`"
                ));
            }
        }
        if inner.get(i).is_some_and(|t| is_punct(t, ',')) {
            i += 1;
        }
    }
    Ok(())
}

fn parse_bound_attr(
    inner: &[TokenTree],
    i: &mut usize,
    out: &mut StructAttrs,
) -> Result<(), String> {
    if let Some(TokenTree::Group(g)) = inner.get(*i)
        && g.delimiter() == Delimiter::Parenthesis
    {
        *i += 1;
        let bound_tokens: Vec<TokenTree> = g.stream().into_iter().collect();
        let mut bi = 0;
        while let Some(bt) = bound_tokens.get(bi) {
            if let TokenTree::Ident(bk) = bt {
                let bk_str = bk.to_string();
                bi += 1;
                if bk_str == "deserialize" {
                    let val = expect_eq_string(&bound_tokens, &mut bi, "deserialize")?;
                    out.bound_deserialize = Some(val);
                } else if bound_tokens.get(bi).is_some_and(|t| is_punct(t, '=')) {
                    let _ignored_bound = expect_eq_string(&bound_tokens, &mut bi, &bk_str)?;
                }
            } else {
                bi += 1;
            }
            if bound_tokens.get(bi).is_some_and(|t| is_punct(t, ',')) {
                bi += 1;
            }
        }
        Ok(())
    } else if inner.get(*i).is_some_and(|t| is_punct(t, '=')) {
        let val = expect_eq_string(inner, i, "bound")?;
        out.bound_deserialize = Some(val);
        Ok(())
    } else {
        Err("ThinDeserialize: malformed `bound` attribute".to_owned())
    }
}

fn parse_field_attr(group: &Group, out: &mut FieldAttrs) -> Result<(), String> {
    let Some(inner) = attr_meta_tokens(group) else {
        return Ok(());
    };
    let mut i = 0;
    while let Some(tok) = inner.get(i) {
        let TokenTree::Ident(key) = tok else {
            return Err("ThinDeserialize: expected attribute key on field".to_owned());
        };
        let key_str = key.to_string();
        i += 1;
        match key_str.as_str() {
            "rename" => out.rename = Some(expect_eq_string(&inner, &mut i, "rename")?),
            "alias" => out.aliases.push(expect_eq_string(&inner, &mut i, "alias")?),
            "default" => {
                if inner.get(i).is_some_and(|t| is_punct(t, '=')) {
                    let path = expect_eq_string(&inner, &mut i, "default")?;
                    out.default = DefaultKind::Path(path);
                } else if matches!(out.default, DefaultKind::None) {
                    out.default = DefaultKind::Trait;
                }
            }
            "borrow" => {
                out.borrow = true;
                if inner.get(i).is_some_and(|t| is_punct(t, '=')) {
                    let _ignored_borrow = expect_eq_string(&inner, &mut i, "borrow")?;
                }
            }
            "deserialize_with" => {
                out.deserialize_with = Some(expect_eq_string(&inner, &mut i, "deserialize_with")?);
            }
            "with" => {
                let module = expect_eq_string(&inner, &mut i, "with")?;
                out.deserialize_with = Some(format!("{module}::deserialize"));
            }
            "skip" | "skip_deserializing" => out.skip_deserializing = true,
            "skip_serializing" => {}
            "skip_serializing_if" | "serialize_with" => {
                let _ignored_ser = expect_eq_string(&inner, &mut i, &key_str)?;
            }
            other => {
                return Err(format!(
                    "ThinDeserialize: unsupported field attribute `{other}`"
                ));
            }
        }
        if inner.get(i).is_some_and(|t| is_punct(t, ',')) {
            i += 1;
        }
    }
    Ok(())
}

fn attr_meta_tokens(group: &Group) -> Option<Vec<TokenTree>> {
    let tokens: Vec<TokenTree> = group.stream().into_iter().collect();
    let TokenTree::Ident(name) = tokens.first()? else {
        return None;
    };
    let attr_name = name.to_string();
    if attr_name != "thin_serde" && attr_name != "serde" {
        return None;
    }
    let TokenTree::Group(args) = tokens.get(1)? else {
        return None;
    };
    if args.delimiter() != Delimiter::Parenthesis {
        return None;
    }
    Some(args.stream().into_iter().collect())
}

fn expect_eq_string(tokens: &[TokenTree], i: &mut usize, key: &str) -> Result<String, String> {
    if !tokens.get(*i).is_some_and(|t| is_punct(t, '=')) {
        return Err(format!("ThinDeserialize: expected `=` after `{key}`"));
    }
    *i += 1;
    let Some(TokenTree::Literal(lit)) = tokens.get(*i) else {
        return Err(format!(
            "ThinDeserialize: expected string literal for `{key}`"
        ));
    };
    *i += 1;
    parse_string_literal(&lit.to_string())
        .ok_or_else(|| format!("ThinDeserialize: invalid string literal for `{key}`"))
}

fn parse_string_literal(raw: &str) -> Option<String> {
    let stripped = raw.strip_prefix('"')?.strip_suffix('"')?;
    let mut out = String::with_capacity(stripped.len());
    let mut chars = stripped.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            match chars.next()? {
                '\\' => out.push('\\'),
                '"' => out.push('"'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                other => {
                    out.push('\\');
                    out.push(other);
                }
            }
        } else {
            out.push(ch);
        }
    }
    Some(out)
}

fn is_punct(tok: &TokenTree, ch: char) -> bool {
    matches!(tok, TokenTree::Punct(p) if p.as_char() == ch)
}

fn tokens_to_string(tokens: &[TokenTree]) -> String {
    let mut out = String::new();
    for (idx, tok) in tokens.iter().enumerate() {
        if idx > 0 {
            let prev_joint = matches!(
                tokens.get(idx - 1),
                Some(TokenTree::Punct(p)) if p.spacing() == Spacing::Joint
            );
            if !prev_joint {
                out.push(' ');
            }
        }
        out.push_str(&tok.to_string());
    }
    out
}

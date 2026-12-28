//! Zero-dependency `#[derive(MapDeserialize)]` parser for named structs and unit enums.
//!
//! Emits a compact map-only / string-only `serde::Deserialize` implementation (`#[inline(never)]`)
//! without `serde_derive`'s unused `visit_seq`, `Field` enum, `FieldVisitor`, or `EnumAccess`.

use proc_macro::{Delimiter, Group, Spacing, TokenStream, TokenTree};

use crate::map_de_emit::{generate_enum_impl, generate_struct_impl};

#[derive(Default)]
pub(crate) struct StructAttrs {
    pub(crate) has_default: bool,
    pub(crate) rename_all: Option<String>,
    pub(crate) deny_unknown_fields: bool,
    pub(crate) deserialize_bound: Option<String>,
}

#[derive(Default)]
pub(crate) struct FieldAttrs {
    pub(crate) rename: Option<String>,
    pub(crate) aliases: Vec<String>,
    pub(crate) default_none: bool,
    pub(crate) default_fn: Option<String>,
    pub(crate) skip_de: bool,
    pub(crate) deserialize_with: Option<String>,
}

pub(crate) struct FieldSpec {
    pub(crate) ident: String,
    pub(crate) ty: String,
    pub(crate) attrs: FieldAttrs,
}

pub(crate) struct StructSpec {
    pub(crate) name: String,
    pub(crate) lifetimes: Vec<String>,
    pub(crate) attrs: StructAttrs,
    pub(crate) fields: Vec<FieldSpec>,
}

pub(crate) struct VariantSpec {
    pub(crate) ident: String,
    pub(crate) rename: Option<String>,
    pub(crate) aliases: Vec<String>,
    pub(crate) is_other: bool,
}

pub(crate) struct EnumSpec {
    pub(crate) name: String,
    pub(crate) rename_all: Option<String>,
    pub(crate) variants: Vec<VariantSpec>,
}

enum ItemSpec {
    Struct(StructSpec),
    Enum(EnumSpec),
}

pub(crate) fn derive_map_deserialize(input: TokenStream) -> TokenStream {
    let generated = match parse_item(input) {
        Ok(ItemSpec::Struct(spec)) => generate_struct_impl(&spec),
        Ok(ItemSpec::Enum(spec)) => generate_enum_impl(&spec),
        Err(msg) => return compile_err(&msg),
    };
    match generated.parse::<TokenStream>() {
        Ok(ts) => ts,
        Err(err) => compile_err(&format!("MapDeserialize codegen parse error: {err}")),
    }
}

fn compile_err(msg: &str) -> TokenStream {
    let escaped = msg.replace('\\', "\\\\").replace('"', "\\\"");
    match format!("compile_error!(\"{escaped}\");").parse::<TokenStream>() {
        Ok(ts) => ts,
        Err(_) => TokenStream::new(),
    }
}

fn parse_item(input: TokenStream) -> Result<ItemSpec, String> {
    let tokens: Vec<TokenTree> = input.into_iter().collect();
    let mut idx = 0;
    let mut attrs = StructAttrs::default();
    let mut is_enum = false;

    while idx < tokens.len() {
        if matches!(tokens.get(idx), Some(TokenTree::Punct(p)) if p.as_char() == '#')
            && let Some(TokenTree::Group(g)) = tokens.get(idx + 1)
            && g.delimiter() == Delimiter::Bracket
        {
            parse_container_attr(g, &mut attrs);
            idx += 2;
            continue;
        }
        if let Some(TokenTree::Ident(id)) = tokens.get(idx) {
            let kw = id.to_string();
            if kw == "struct" {
                idx += 1;
                break;
            }
            if kw == "enum" {
                is_enum = true;
                idx += 1;
                break;
            }
        }
        idx += 1;
    }

    let Some(TokenTree::Ident(name_id)) = tokens.get(idx) else {
        return Err("MapDeserialize expects a named struct or unit enum".to_owned());
    };
    let name = name_id.to_string();
    idx += 1;

    if is_enum {
        let brace = find_brace(&tokens, idx)?;
        let variants = parse_variants(brace)?;
        return Ok(ItemSpec::Enum(EnumSpec {
            name,
            rename_all: attrs.rename_all,
            variants,
        }));
    }

    let lifetimes = parse_lifetimes(&tokens, &mut idx)?;
    let brace = find_brace(&tokens, idx)?;
    let fields = parse_fields(brace)?;
    Ok(ItemSpec::Struct(StructSpec {
        name,
        lifetimes,
        attrs,
        fields,
    }))
}

fn find_brace(tokens: &[TokenTree], mut idx: usize) -> Result<&Group, String> {
    while idx < tokens.len() {
        if let Some(TokenTree::Group(g)) = tokens.get(idx)
            && g.delimiter() == Delimiter::Brace
        {
            return Ok(g);
        }
        idx += 1;
    }
    Err("MapDeserialize expects a braced body".to_owned())
}

fn parse_lifetimes(tokens: &[TokenTree], idx: &mut usize) -> Result<Vec<String>, String> {
    let mut lifetimes = Vec::new();
    if !matches!(tokens.get(*idx), Some(TokenTree::Punct(p)) if p.as_char() == '<') {
        return Ok(lifetimes);
    }
    *idx += 1;
    while *idx < tokens.len() {
        if matches!(tokens.get(*idx), Some(TokenTree::Punct(p)) if p.as_char() == '>') {
            *idx += 1;
            break;
        }
        if matches!(tokens.get(*idx), Some(TokenTree::Punct(p)) if p.as_char() == '\'')
            && let Some(TokenTree::Ident(lt)) = tokens.get(*idx + 1)
        {
            lifetimes.push(format!("'{lt}"));
            *idx += 2;
            continue;
        }
        if matches!(tokens.get(*idx), Some(TokenTree::Punct(p)) if p.as_char() == ',') {
            *idx += 1;
            continue;
        }
        return Err("MapDeserialize only supports lifetime generic parameters".to_owned());
    }
    Ok(lifetimes)
}

fn parse_container_attr(bracket: &Group, out: &mut StructAttrs) {
    let Some(paren) = serde_attr_paren(bracket) else {
        return;
    };
    for item in split_top_level_commas(paren.stream()) {
        let Some(TokenTree::Ident(key)) = item.first() else {
            continue;
        };
        match key.to_string().as_str() {
            "default" => out.has_default = true,
            "deny_unknown_fields" => out.deny_unknown_fields = true,
            "rename_all" => {
                if let Some(val) = extract_eq_str(&item) {
                    out.rename_all = Some(val);
                }
            }
            "bound" => {
                if let Some(TokenTree::Group(bg)) = item.get(1)
                    && bg.delimiter() == Delimiter::Parenthesis
                {
                    for sub in split_top_level_commas(bg.stream()) {
                        if matches!(sub.first(), Some(TokenTree::Ident(id)) if id.to_string() == "deserialize")
                            && let Some(val) = extract_eq_str(&sub)
                        {
                            out.deserialize_bound = Some(val);
                        }
                    }
                }
            }
            _ => {}
        }
    }
}

fn parse_variants(brace: &Group) -> Result<Vec<VariantSpec>, String> {
    let mut variants = Vec::new();
    for part in split_top_level_commas(brace.stream()) {
        if part.is_empty() {
            continue;
        }
        let mut idx = 0;
        let mut rename = None;
        let mut aliases = Vec::new();
        let mut is_other = false;
        while idx < part.len() {
            if matches!(part.get(idx), Some(TokenTree::Punct(p)) if p.as_char() == '#')
                && let Some(TokenTree::Group(g)) = part.get(idx + 1)
                && g.delimiter() == Delimiter::Bracket
            {
                parse_variant_attr(g, &mut rename, &mut aliases, &mut is_other);
                idx += 2;
                continue;
            }
            break;
        }
        let Some(TokenTree::Ident(var_id)) = part.get(idx) else {
            return Err("MapDeserialize expected enum variant identifier".to_owned());
        };
        let ident = var_id.to_string();
        if let Some(TokenTree::Group(g)) = part.get(idx + 1)
            && matches!(g.delimiter(), Delimiter::Parenthesis | Delimiter::Brace)
        {
            return Err(format!(
                "MapDeserialize only supports unit enum variants (found `{ident}`)"
            ));
        }
        variants.push(VariantSpec {
            ident,
            rename,
            aliases,
            is_other,
        });
    }
    Ok(variants)
}

fn parse_variant_attr(
    bracket: &Group,
    rename: &mut Option<String>,
    aliases: &mut Vec<String>,
    is_other: &mut bool,
) {
    let Some(paren) = serde_attr_paren(bracket) else {
        return;
    };
    for item in split_top_level_commas(paren.stream()) {
        let Some(TokenTree::Ident(key)) = item.first() else {
            continue;
        };
        match key.to_string().as_str() {
            "rename" => {
                if let Some(val) = extract_eq_str(&item) {
                    *rename = Some(val);
                }
            }
            "alias" => {
                if let Some(val) = extract_eq_str(&item) {
                    aliases.push(val);
                }
            }
            "other" => *is_other = true,
            _ => {}
        }
    }
}

fn parse_fields(brace: &Group) -> Result<Vec<FieldSpec>, String> {
    let mut fields = Vec::new();
    for part in split_top_level_commas(brace.stream()) {
        if part.is_empty() {
            continue;
        }
        let mut idx = 0;
        let mut attrs = FieldAttrs::default();
        while idx < part.len() {
            if matches!(part.get(idx), Some(TokenTree::Punct(p)) if p.as_char() == '#')
                && let Some(TokenTree::Group(g)) = part.get(idx + 1)
                && g.delimiter() == Delimiter::Bracket
            {
                parse_field_attr(g, &mut attrs);
                idx += 2;
                continue;
            }
            break;
        }
        if matches!(part.get(idx), Some(TokenTree::Ident(id)) if id.to_string() == "pub") {
            idx += 1;
            if matches!(part.get(idx), Some(TokenTree::Group(g)) if g.delimiter() == Delimiter::Parenthesis)
            {
                idx += 1;
            }
        }
        let Some(TokenTree::Ident(field_id)) = part.get(idx) else {
            return Err("MapDeserialize expected field identifier".to_owned());
        };
        let ident = field_id.to_string();
        idx += 1;
        if !matches!(part.get(idx), Some(TokenTree::Punct(p)) if p.as_char() == ':') {
            return Err(format!("MapDeserialize expected `:` after field `{ident}`"));
        }
        idx += 1;
        let ty = tokens_to_string(part.get(idx..).unwrap_or_default());
        fields.push(FieldSpec { ident, ty, attrs });
    }
    Ok(fields)
}

fn parse_field_attr(bracket: &Group, out: &mut FieldAttrs) {
    let Some(paren) = serde_attr_paren(bracket) else {
        return;
    };
    for item in split_top_level_commas(paren.stream()) {
        let Some(TokenTree::Ident(key)) = item.first() else {
            continue;
        };
        match key.to_string().as_str() {
            "rename" => {
                if let Some(val) = extract_eq_str(&item) {
                    out.rename = Some(val);
                }
            }
            "alias" => {
                if let Some(val) = extract_eq_str(&item) {
                    out.aliases.push(val);
                }
            }
            "default" => {
                if let Some(val) = extract_eq_str(&item) {
                    out.default_fn = Some(val);
                } else {
                    out.default_none = true;
                }
            }
            "skip" | "skip_deserializing" => out.skip_de = true,
            "deserialize_with" => {
                if let Some(val) = extract_eq_str(&item) {
                    out.deserialize_with = Some(val);
                }
            }
            _ => {}
        }
    }
}

fn serde_attr_paren(bracket: &Group) -> Option<Group> {
    let inner: Vec<TokenTree> = bracket.stream().into_iter().collect();
    if !matches!(inner.first(), Some(TokenTree::Ident(id)) if id.to_string() == "serde") {
        return None;
    }
    match inner.get(1) {
        Some(TokenTree::Group(paren)) if paren.delimiter() == Delimiter::Parenthesis => {
            Some(paren.clone())
        }
        _ => None,
    }
}

fn split_top_level_commas(stream: TokenStream) -> Vec<Vec<TokenTree>> {
    let mut out = Vec::new();
    let mut cur = Vec::new();
    let mut angle_depth: usize = 0;
    for tt in stream {
        match &tt {
            TokenTree::Punct(p) if p.as_char() == '<' => {
                angle_depth += 1;
                cur.push(tt);
            }
            TokenTree::Punct(p) if p.as_char() == '>' => {
                angle_depth = angle_depth.saturating_sub(1);
                cur.push(tt);
            }
            TokenTree::Punct(p) if p.as_char() == ',' && angle_depth == 0 => {
                out.push(cur);
                cur = Vec::new();
            }
            _ => cur.push(tt),
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn extract_eq_str(tokens: &[TokenTree]) -> Option<String> {
    if !matches!(tokens.get(1), Some(TokenTree::Punct(p)) if p.as_char() == '=') {
        return None;
    }
    let TokenTree::Literal(lit) = tokens.get(2)? else {
        return None;
    };
    let raw = lit.to_string();
    let inner = raw.strip_prefix('"')?.strip_suffix('"')?;
    Some(inner.to_owned())
}

fn tokens_to_string(tokens: &[TokenTree]) -> String {
    let mut out = String::new();
    let mut prev_joint = false;
    for tt in tokens {
        if !out.is_empty() && !prev_joint {
            out.push(' ');
        }
        out.push_str(&tt.to_string());
        prev_joint = matches!(tt, TokenTree::Punct(p) if p.spacing() == Spacing::Joint);
    }
    out
}

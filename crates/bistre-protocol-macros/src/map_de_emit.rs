//! Code generation for `#[derive(MapDeserialize)]` on named structs and unit enums.

use core::fmt::{self, Write as _};

use crate::map_de::{EnumSpec, FieldAttrs, FieldSpec, StructSpec, VariantSpec};

fn append_fmt(buf: &mut String, args: fmt::Arguments<'_>) {
    if buf.write_fmt(args).is_err() {
        // String::write_fmt is infallible.
    }
}

fn wire_name(ident: &str, rename: Option<&str>, rename_all: Option<&str>) -> String {
    if let Some(renamed) = rename {
        return renamed.to_owned();
    }
    let raw = ident.strip_prefix("r#").unwrap_or(ident);
    match rename_all {
        Some("lowercase") => raw.to_ascii_lowercase(),
        Some("UPPERCASE") => raw.to_ascii_uppercase(),
        Some("snake_case") => to_snake_case(raw),
        Some("camelCase") => to_camel_case(raw, false),
        Some("PascalCase") => to_camel_case(raw, true),
        Some("kebab-case") => to_snake_case(raw).replace('_', "-"),
        Some("SCREAMING_SNAKE_CASE") => to_snake_case(raw).to_ascii_uppercase(),
        Some("SCREAMING-KEBAB-CASE") => to_snake_case(raw).replace('_', "-").to_ascii_uppercase(),
        _ => raw.to_owned(),
    }
}

fn to_snake_case(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 4);
    for (i, ch) in s.chars().enumerate() {
        if ch.is_ascii_uppercase() {
            if i > 0 && !out.ends_with('_') {
                out.push('_');
            }
            out.push(ch.to_ascii_lowercase());
        } else {
            out.push(ch);
        }
    }
    out
}

fn to_camel_case(s: &str, capitalize_first: bool) -> String {
    let mut out = String::with_capacity(s.len());
    let mut upper = capitalize_first;
    for (i, ch) in s.chars().enumerate() {
        if ch == '_' {
            upper = true;
        } else if upper {
            out.push(ch.to_ascii_uppercase());
            upper = false;
        } else if i == 0 && !capitalize_first {
            out.push(ch.to_ascii_lowercase());
        } else {
            out.push(ch);
        }
    }
    out
}

fn is_option_type(ty: &str) -> bool {
    let compact: String = ty.chars().filter(|c| !c.is_whitespace()).collect();
    compact.starts_with("Option<")
        || compact.starts_with("core::option::Option<")
        || compact.starts_with("::core::option::Option<")
        || compact.starts_with("std::option::Option<")
        || compact.starts_with("::std::option::Option<")
}

struct GenericsCode {
    ty_args: String,
    impl_generics: String,
    where_clause: String,
    phantom_fields: String,
    phantom_ctor: &'static str,
}

fn build_generics(spec: &StructSpec) -> GenericsCode {
    let has_lt = !spec.lifetimes.is_empty();
    let lt_params = spec.lifetimes.join(", ");
    let ty_args = if has_lt {
        format!("<{lt_params}>")
    } else {
        String::new()
    };
    let impl_generics = if spec.attrs.deserialize_bound.is_some() {
        if has_lt {
            format!("<'de, {lt_params}>")
        } else {
            "<'de>".to_owned()
        }
    } else if has_lt {
        let bounds = spec.lifetimes.join(" + ");
        format!("<'de: {bounds}, {lt_params}>")
    } else {
        "<'de>".to_owned()
    };
    let where_clause = match spec.attrs.deserialize_bound {
        Some(ref custom) if !custom.is_empty() => format!(" where {custom}"),
        _ => String::new(),
    };
    let phantom_fields = if has_lt {
        let tuple_lts: Vec<String> = spec
            .lifetimes
            .iter()
            .map(|lt| format!("&{lt} ()"))
            .collect();
        format!("(::core::marker::PhantomData<({},)>)", tuple_lts.join(", "))
    } else {
        String::new()
    };
    let phantom_ctor = if has_lt {
        "(::core::marker::PhantomData)"
    } else {
        ""
    };
    GenericsCode {
        ty_args,
        impl_generics,
        where_clause,
        phantom_fields,
        phantom_ctor,
    }
}

fn build_field_read(f: &FieldSpec, g: &GenericsCode) -> String {
    let Some(ref de_fn) = f.attrs.deserialize_with else {
        return "__map.next_value()?".to_owned();
    };
    format!(
        "{{ struct __Seed{ty_args}{phantom}; impl{ig} ::serde::de::DeserializeSeed<'de> for __Seed{ty_args}{wc} {{ type Value = {ty}; fn deserialize<__D: ::serde::Deserializer<'de>>(self, __d: __D) -> ::core::result::Result<Self::Value, __D::Error> {{ {de_fn}(__d) }} }} __map.next_value_seed(__Seed{ctor})? }}",
        ty_args = g.ty_args,
        phantom = g.phantom_fields,
        ig = g.impl_generics,
        wc = g.where_clause,
        ty = f.ty,
        ctor = g.phantom_ctor,
    )
}

fn field_wire_name(f: &FieldSpec, rename_all: Option<&str>) -> String {
    wire_name(&f.ident, f.attrs.rename.as_deref(), rename_all)
}

fn field_default_init(attrs: &FieldAttrs) -> String {
    attrs.default_fn.as_deref().map_or_else(
        || "::core::default::Default::default()".to_owned(),
        |d| format!("{d}()"),
    )
}

pub(crate) fn generate_struct_impl(spec: &StructSpec) -> String {
    let g = build_generics(spec);
    let use_direct_default =
        spec.attrs.has_default && spec.fields.iter().all(|f| f.attrs.default_fn.is_none());

    let mut body = String::new();
    let mut arms = String::new();
    let mut finish_fields = String::new();

    if use_direct_default {
        append_fmt(
            &mut body,
            format_args!(
                "let mut __out = <{}{} as ::core::default::Default>::default();\n",
                spec.name, g.ty_args
            ),
        );
    } else {
        for (i, f) in spec.fields.iter().enumerate() {
            if !f.attrs.skip_de {
                append_fmt(
                    &mut body,
                    format_args!(
                        "let mut __f{i}: ::core::option::Option<{}> = ::core::option::Option::None;\n",
                        f.ty
                    ),
                );
            }
        }
    }

    for (i, f) in spec.fields.iter().enumerate() {
        if f.attrs.skip_de {
            if !use_direct_default {
                let init = field_default_init(&f.attrs);
                append_fmt(&mut finish_fields, format_args!("{}: {init},\n", f.ident));
            }
            continue;
        }
        let primary = field_wire_name(f, spec.attrs.rename_all.as_deref());
        let mut pat = format!("\"{primary}\"");
        for alias in &f.attrs.aliases {
            append_fmt(&mut pat, format_args!(" | \"{alias}\""));
        }
        let read_expr = build_field_read(f, &g);
        if use_direct_default {
            append_fmt(
                &mut arms,
                format_args!("{pat} => {{ __out.{} = {read_expr}; }}\n", f.ident),
            );
        } else {
            append_fmt(
                &mut arms,
                format_args!(
                    "{pat} => {{ __f{i} = ::core::option::Option::Some({read_expr}); }}\n"
                ),
            );
            let finish_expr = if let Some(ref dfn) = f.attrs.default_fn {
                format!("__f{i}.unwrap_or_else({dfn})")
            } else if f.attrs.default_none || spec.attrs.has_default || is_option_type(&f.ty) {
                format!("__f{i}.unwrap_or_default()")
            } else {
                format!(
                    "match __f{i} {{ ::core::option::Option::Some(__v) => __v, ::core::option::Option::None => return ::core::result::Result::Err(::serde::de::Error::missing_field(\"{primary}\")) }}"
                )
            };
            append_fmt(
                &mut finish_fields,
                format_args!("{}: {finish_expr},\n", f.ident),
            );
        }
    }

    let unknown_arm = if spec.attrs.deny_unknown_fields {
        "_ => return ::core::result::Result::Err(::serde::de::Error::unknown_field(__key.as_ref(), &[])),"
    } else {
        "_ => { __map.next_value::<::serde::de::IgnoredAny>()?; }"
    };
    let ret_expr = if use_direct_default {
        "::core::result::Result::Ok(__out)".to_owned()
    } else {
        format!(
            "::core::result::Result::Ok({} {{\n{finish_fields}}})",
            spec.name
        )
    };

    format!(
        "impl{ig} ::serde::Deserialize<'de> for {name}{ty_args}{wc} {{
    #[inline(never)]
    fn deserialize<__D: ::serde::Deserializer<'de>>(__deserializer: __D) -> ::core::result::Result<Self, __D::Error> {{
        struct __MapVisitor{ty_args}{phantom};
        impl{ig} ::serde::de::Visitor<'de> for __MapVisitor{ty_args}{wc} {{
            type Value = {name}{ty_args};
            fn expecting(&self, __f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {{
                __f.write_str(\"object\")
            }}
            fn visit_map<__A: ::serde::de::MapAccess<'de>>(self, mut __map: __A) -> ::core::result::Result<Self::Value, __A::Error> {{
                {body}
                while let ::core::option::Option::Some(__key) = __map.next_key::<::std::borrow::Cow<'de, str>>()? {{
                    match __key.as_ref() {{
                        {arms}
                        {unknown_arm}
                    }}
                }}
                {ret_expr}
            }}
        }}
        __deserializer.deserialize_map(__MapVisitor{ctor})
    }}
}}",
        ig = g.impl_generics,
        name = spec.name,
        ty_args = g.ty_args,
        wc = g.where_clause,
        phantom = g.phantom_fields,
        ctor = g.phantom_ctor,
    )
}

pub(crate) fn generate_enum_impl(spec: &EnumSpec) -> String {
    let mut arms = String::new();
    let mut other_variant: Option<&str> = None;

    for v in &spec.variants {
        if v.is_other {
            other_variant = Some(v.ident.as_str());
        }
        emit_variant_arm(v, spec.rename_all.as_deref(), &spec.name, &mut arms);
    }

    let fallback = match other_variant {
        Some(ident) => format!("_ => ::core::result::Result::Ok({}::{ident}),", spec.name),
        None => "_ => ::core::result::Result::Err(::serde::de::Error::unknown_variant(__s, &[])),"
            .to_owned(),
    };

    format!(
        "impl<'de> ::serde::Deserialize<'de> for {name} {{
    #[inline(never)]
    fn deserialize<__D: ::serde::Deserializer<'de>>(__deserializer: __D) -> ::core::result::Result<Self, __D::Error> {{
        struct __EnumVisitor;
        impl<'de> ::serde::de::Visitor<'de> for __EnumVisitor {{
            type Value = {name};
            fn expecting(&self, __f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {{
                __f.write_str(\"string\")
            }}
            fn visit_str<__E: ::serde::de::Error>(self, __s: &str) -> ::core::result::Result<Self::Value, __E> {{
                match __s {{
                    {arms}
                    {fallback}
                }}
            }}
        }}
        __deserializer.deserialize_str(__EnumVisitor)
    }}
}}",
        name = spec.name,
    )
}

fn emit_variant_arm(v: &VariantSpec, rename_all: Option<&str>, enum_name: &str, arms: &mut String) {
    let primary = wire_name(&v.ident, v.rename.as_deref(), rename_all);
    let mut pat = format!("\"{primary}\"");
    for alias in &v.aliases {
        append_fmt(&mut pat, format_args!(" | \"{alias}\""));
    }
    append_fmt(
        arms,
        format_args!(
            "{pat} => ::core::result::Result::Ok({enum_name}::{}),\n",
            v.ident
        ),
    );
}

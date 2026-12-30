//! Code emitter for `#[derive(ThinDeserialize)]`.

use std::fmt::Write as _;

use proc_macro::Literal;

use super::{BorrowKind, DefaultKind, FieldSpec, RenameRule, StructSpec};

pub(super) fn emit_impl(spec: &StructSpec) -> String {
    let mut out = String::with_capacity(1024);

    let (impl_generics, struct_generics, visitor_decl, visitor_ctor, where_clause) =
        build_generics(spec);

    let _ = writeln!(
        out,
        "impl<{impl_generics}> serde::Deserialize<'de> for {name}{struct_generics}{where_clause} {{",
        name = spec.name,
    );
    let _ = writeln!(
        out,
        "    fn deserialize<__D: serde::Deserializer<'de>>(deserializer: __D) -> Result<Self, __D::Error> {{"
    );
    let _ = writeln!(out, "        {visitor_decl}");
    let _ = writeln!(
        out,
        "        impl<{impl_generics}> serde::de::Visitor<'de> for __ThinVisitor{struct_generics}{where_clause} {{"
    );
    let _ = writeln!(
        out,
        "            type Value = {name}{struct_generics};",
        name = spec.name
    );
    let _ = writeln!(
        out,
        "            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {{"
    );
    let _ = writeln!(out, "                f.write_str(\"a JSON object\")");
    let _ = writeln!(out, "            }}");
    let _ = writeln!(
        out,
        "            fn visit_map<__A: serde::de::MapAccess<'de>>(self, mut __thin_map: __A) -> Result<Self::Value, __A::Error> {{"
    );

    emit_field_locals(&mut out, spec);
    emit_map_loop(
        &mut out,
        spec,
        &impl_generics,
        &struct_generics,
        &where_clause,
    );
    emit_struct_init(&mut out, spec);

    let _ = writeln!(out, "            }}");
    let _ = writeln!(out, "        }}");
    let _ = writeln!(out, "        deserializer.deserialize_map({visitor_ctor})");
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");

    out
}

fn build_generics(spec: &StructSpec) -> (String, String, String, String, String) {
    if spec.lifetimes.is_empty() {
        let where_clause = spec
            .attrs
            .bound_deserialize
            .as_ref()
            .map_or_else(String::new, |b| format!(" where {b}"));
        return (
            "'de".to_owned(),
            String::new(),
            "struct __ThinVisitor;".to_owned(),
            "__ThinVisitor".to_owned(),
            where_clause,
        );
    }

    let lt_list = spec.lifetimes.join(", ");
    let impl_generics = format!("'de, {lt_list}");
    let struct_generics = format!("<{lt_list}>");
    let phantom_tuple = spec
        .lifetimes
        .iter()
        .map(|lt| format!("&{lt} ()"))
        .collect::<Vec<_>>()
        .join(", ");
    let visitor_decl =
        format!("struct __ThinVisitor<{lt_list}>(core::marker::PhantomData<({phantom_tuple},)>);");
    let visitor_ctor = "__ThinVisitor(core::marker::PhantomData)".to_owned();

    let where_clause = if let Some(ref explicit) = spec.attrs.bound_deserialize {
        format!(" where {explicit}")
    } else {
        let bounds = spec
            .lifetimes
            .iter()
            .map(|lt| format!("'de: {lt}"))
            .collect::<Vec<_>>()
            .join(", ");
        format!(" where {bounds}")
    };

    (
        impl_generics,
        struct_generics,
        visitor_decl,
        visitor_ctor,
        where_clause,
    )
}

fn emit_field_locals(out: &mut String, spec: &StructSpec) {
    for field in &spec.fields {
        if field.attrs.skip_deserializing {
            continue;
        }
        let local = local_var_name(&field.ident);
        let _ = writeln!(
            out,
            "                let mut {local}: Option<{}> = None;",
            field.ty
        );
    }
}

fn emit_map_loop(
    out: &mut String,
    spec: &StructSpec,
    impl_generics: &str,
    struct_generics: &str,
    where_clause: &str,
) {
    let active: Vec<(&FieldSpec, String)> = spec
        .fields
        .iter()
        .filter(|f| !f.attrs.skip_deserializing)
        .map(|f| (f, wire_field_name(f, spec.attrs.rename_all)))
        .collect();

    let _ = writeln!(
        out,
        "                while let Some(__thin_key) = bistre_protocol::thin_serde::next_key(&mut __thin_map)? {{"
    );

    if active.is_empty() {
        emit_unknown_arm(
            out,
            spec.attrs.deny_unknown_fields,
            &active,
            "                    ",
        );
        let _ = writeln!(out, "                }}");
        return;
    }

    let _ = writeln!(out, "                    match __thin_key.as_str() {{");
    for (field, wire) in &active {
        let local = local_var_name(&field.ident);
        let wire_lit = Literal::string(wire).to_string();
        let mut pat = wire_lit.clone();
        for alias in &field.attrs.aliases {
            let alias_lit = Literal::string(alias).to_string();
            let _ = write!(pat, " | {alias_lit}");
        }
        let _ = writeln!(out, "                        {pat} => {{");
        let _ = writeln!(
            out,
            "                            if {local}.is_some() {{ return Err(bistre_protocol::thin_serde::duplicate_field({wire_lit})); }}"
        );
        if let Some(ref de_fn) = field.attrs.deserialize_with {
            emit_deserialize_with(
                out,
                spec,
                &local,
                &field.ty,
                de_fn,
                impl_generics,
                struct_generics,
                where_clause,
            );
        } else {
            match field.borrow_kind {
                BorrowKind::CowStr => {
                    let _ = writeln!(
                        out,
                        "                            {local} = Some(__thin_map.next_value::<bistre_protocol::thin_serde::CowStr<'de>>()?.0);"
                    );
                }
                BorrowKind::OptCowStr => {
                    let _ = writeln!(
                        out,
                        "                            {local} = Some(__thin_map.next_value::<Option<bistre_protocol::thin_serde::CowStr<'de>>>()?.map(|__c| __c.0));"
                    );
                }
                BorrowKind::None => {
                    let _ = writeln!(
                        out,
                        "                            {local} = Some(__thin_map.next_value()?);"
                    );
                }
            }
        }
        let _ = writeln!(out, "                        }}");
    }
    let _ = writeln!(out, "                        _ => {{");
    emit_unknown_arm(
        out,
        spec.attrs.deny_unknown_fields,
        &active,
        "                            ",
    );
    let _ = writeln!(out, "                        }}");
    let _ = writeln!(out, "                    }}");
    let _ = writeln!(out, "                }}");
}

fn emit_unknown_arm(
    out: &mut String,
    deny_unknown: bool,
    active: &[(&FieldSpec, String)],
    indent: &str,
) {
    if deny_unknown {
        let expected = active
            .iter()
            .map(|(_, w)| Literal::string(w).to_string())
            .collect::<Vec<_>>()
            .join(", ");
        let _ = writeln!(
            out,
            "{indent}return Err(bistre_protocol::thin_serde::unknown_field(__thin_key.as_str(), &[{expected}]));"
        );
    } else {
        let _ = writeln!(
            out,
            "{indent}bistre_protocol::thin_serde::skip_value(&mut __thin_map)?;"
        );
    }
}

fn emit_deserialize_with(
    out: &mut String,
    spec: &StructSpec,
    local: &str,
    field_ty: &str,
    de_fn: &str,
    impl_generics: &str,
    struct_generics: &str,
    where_clause: &str,
) {
    let (seed_decl, seed_ctor) = if spec.lifetimes.is_empty() {
        ("struct __ThinSeed;".to_owned(), "__ThinSeed".to_owned())
    } else {
        let lt_list = spec.lifetimes.join(", ");
        let phantom_tuple = spec
            .lifetimes
            .iter()
            .map(|lt| format!("&{lt} ()"))
            .collect::<Vec<_>>()
            .join(", ");
        (
            format!("struct __ThinSeed<{lt_list}>(core::marker::PhantomData<({phantom_tuple},)>);"),
            "__ThinSeed(core::marker::PhantomData)".to_owned(),
        )
    };
    let _ = writeln!(out, "                            {seed_decl}");
    let _ = writeln!(
        out,
        "                            impl<{impl_generics}> serde::de::DeserializeSeed<'de> for __ThinSeed{struct_generics}{where_clause} {{"
    );
    let _ = writeln!(
        out,
        "                                type Value = {field_ty};"
    );
    let _ = writeln!(
        out,
        "                                fn deserialize<__FD: serde::Deserializer<'de>>(self, deserializer: __FD) -> Result<Self::Value, __FD::Error> {{"
    );
    let _ = writeln!(
        out,
        "                                    {de_fn}(deserializer)"
    );
    let _ = writeln!(out, "                                }}");
    let _ = writeln!(out, "                            }}");
    let _ = writeln!(
        out,
        "                            {local} = Some(__thin_map.next_value_seed({seed_ctor})?);"
    );
}

fn emit_struct_init(out: &mut String, spec: &StructSpec) {
    let _ = writeln!(out, "                Ok({} {{", spec.name);
    for field in &spec.fields {
        let wire = wire_field_name(field, spec.attrs.rename_all);
        let wire_lit = Literal::string(&wire).to_string();
        if field.attrs.skip_deserializing {
            match &field.attrs.default {
                DefaultKind::Path(path) => {
                    let _ = writeln!(out, "                    {}: {path}(),", field.ident);
                }
                DefaultKind::None | DefaultKind::Trait => {
                    let _ = writeln!(
                        out,
                        "                    {}: Default::default(),",
                        field.ident
                    );
                }
            }
            continue;
        }
        let local = local_var_name(&field.ident);
        match &field.attrs.default {
            DefaultKind::Path(path) => {
                let _ = writeln!(
                    out,
                    "                    {}: match {local} {{ Some(__v) => __v, None => {path}() }},",
                    field.ident
                );
            }
            DefaultKind::Trait => {
                let _ = writeln!(
                    out,
                    "                    {}: {local}.unwrap_or_default(),",
                    field.ident
                );
            }
            DefaultKind::None => {
                if spec.attrs.default || field.is_option {
                    let _ = writeln!(
                        out,
                        "                    {}: {local}.unwrap_or_default(),",
                        field.ident
                    );
                } else {
                    let _ = writeln!(
                        out,
                        "                    {}: match {local} {{ Some(__v) => __v, None => return Err(bistre_protocol::thin_serde::missing_field({wire_lit})) }},",
                        field.ident
                    );
                }
            }
        }
    }
    let _ = writeln!(out, "                }})");
}

fn wire_field_name(field: &FieldSpec, rule: Option<RenameRule>) -> String {
    if let Some(ref renamed) = field.attrs.rename {
        return renamed.clone();
    }
    let clean = field.ident.strip_prefix("r#").unwrap_or(&field.ident);
    match rule {
        None | Some(RenameRule::SnakeCase) => clean.to_owned(),
        Some(RenameRule::CamelCase) => to_camel_case(clean),
    }
}

fn to_camel_case(snake: &str) -> String {
    let mut out = String::with_capacity(snake.len());
    let mut upper_next = false;
    for ch in snake.chars() {
        if ch == '_' {
            upper_next = true;
        } else if upper_next {
            out.extend(ch.to_uppercase());
            upper_next = false;
        } else {
            out.push(ch);
        }
    }
    out
}

fn local_var_name(ident: &str) -> String {
    let clean = ident.strip_prefix("r#").unwrap_or(ident);
    format!("__f_{clean}")
}

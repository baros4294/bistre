//! Zero-dependency map-only `serde::Deserialize` code generator for named structs.
//!
//! Emits a direct `deserializer.deserialize_map(...)` visitor dispatching keys through
//! `bistre_protocol::thin_serde::CowStr<'de>` with shared cold error helpers, avoiding
//! `serde_derive`'s per-struct `Field` enum, `FieldVisitor`, `visit_seq`, and `deserialize_struct`.

mod emit;
mod parse;

use proc_macro::{Literal, TokenStream, TokenTree};

#[derive(Default)]
pub(super) struct StructAttrs {
    pub(super) rename_all: Option<RenameRule>,
    pub(super) default: bool,
    pub(super) deny_unknown_fields: bool,
    pub(super) bound_deserialize: Option<String>,
}

#[derive(Clone, Copy)]
pub(super) enum RenameRule {
    SnakeCase,
    CamelCase,
}

#[derive(Default)]
pub(super) struct FieldAttrs {
    pub(super) rename: Option<String>,
    pub(super) aliases: Vec<String>,
    pub(super) default: DefaultKind,
    pub(super) borrow: bool,
    pub(super) deserialize_with: Option<String>,
    pub(super) skip_deserializing: bool,
}

#[derive(Default)]
pub(super) enum DefaultKind {
    #[default]
    None,
    Trait,
    Path(String),
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum BorrowKind {
    None,
    CowStr,
    OptCowStr,
}

pub(super) struct FieldSpec {
    pub(super) ident: String,
    pub(super) ty: String,
    pub(super) is_option: bool,
    pub(super) borrow_kind: BorrowKind,
    pub(super) attrs: FieldAttrs,
}

pub(super) struct StructSpec {
    pub(super) name: String,
    pub(super) lifetimes: Vec<String>,
    pub(super) attrs: StructAttrs,
    pub(super) fields: Vec<FieldSpec>,
}

pub(crate) fn expand(input: TokenStream) -> TokenStream {
    let tokens: Vec<TokenTree> = input.into_iter().collect();
    match parse::parse_struct(&tokens) {
        Ok(spec) => {
            let code = emit::emit_impl(&spec);
            match code.parse() {
                Ok(stream) => stream,
                Err(err) => compile_error(&format!("ThinDeserialize codegen error: {err}")),
            }
        }
        Err(msg) => compile_error(&msg),
    }
}

fn compile_error(msg: &str) -> TokenStream {
    let escaped = Literal::string(msg).to_string();
    match format!("compile_error!({escaped});").parse() {
        Ok(stream) => stream,
        Err(_) => TokenStream::new(),
    }
}

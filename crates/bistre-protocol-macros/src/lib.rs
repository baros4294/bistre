//! Zero-dependency proc-macro helpers for `bistre-protocol`.

mod thin_deserialize;

use proc_macro::TokenStream;

/// Registers `#[setting(ui_key = "...")]` and `#[setting(internal = "...")]` as valid
/// inert field attributes on settings structs verified by `bistre-tool` (`settings-ui-parity`).
#[proc_macro_derive(SettingSchema, attributes(setting))]
pub fn derive_setting_schema(_input: TokenStream) -> TokenStream {
    TokenStream::new()
}

/// Generates a compact map-only `serde::Deserialize` implementation for named JSON structs.
///
/// Emits `deserializer.deserialize_map(...)` dispatching keys through
/// `bistre_protocol::thin_serde::CowStr<'de>` with shared cold error helpers and no
/// per-struct `Field` enum, `FieldVisitor`, `visit_seq`, or `deserialize_struct`.
#[proc_macro_derive(ThinDeserialize, attributes(thin_serde))]
pub fn derive_thin_deserialize(input: TokenStream) -> TokenStream {
    thin_deserialize::expand(input)
}

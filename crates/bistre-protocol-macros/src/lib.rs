//! Zero-dependency proc-macro helpers for `bistre-protocol`.

mod map_de;
mod map_de_emit;

use proc_macro::TokenStream;

/// Registers `#[setting(ui_key = "...")]` and `#[setting(internal = "...")]` as valid
/// inert field attributes on settings structs verified by `bistre-tool` (`settings-ui-parity`).
#[proc_macro_derive(SettingSchema, attributes(setting))]
pub fn derive_setting_schema(_input: TokenStream) -> TokenStream {
    TokenStream::new()
}

/// Generates a compact map-only `serde::Deserialize` implementation (`#[inline(never)]`)
/// without `serde_derive`'s unused `visit_seq`, `Field` enum, or duplicate-field cold paths.
#[proc_macro_derive(MapDeserialize, attributes(serde))]
pub fn derive_map_deserialize(input: TokenStream) -> TokenStream {
    map_de::derive_map_deserialize(input)
}

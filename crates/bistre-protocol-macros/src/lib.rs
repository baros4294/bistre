//! Zero-dependency proc-macro helpers for `bistre-protocol`.

use proc_macro::TokenStream;

/// Registers `#[setting(ui_key = "...")]` and `#[setting(internal = "...")]` as valid
/// inert field attributes on settings structs verified by `bistre-tool` (`settings-ui-parity`).
#[proc_macro_derive(SettingSchema, attributes(setting))]
pub fn derive_setting_schema(_input: TokenStream) -> TokenStream {
    TokenStream::new()
}

//! Zero-dependency derive macro registering the `#[setting(...)]` field classification attribute
//! validated by `bistre-tool` (`settings-ui-parity`).

use proc_macro::TokenStream;

/// Registers the inert `#[setting(ui_key = "...")]` / `#[setting(internal = "...")]` helper
/// attribute on canonical Rust settings structs so `bistre-tool` can enforce Settings UI parity.
#[proc_macro_derive(SettingsMeta, attributes(setting))]
pub fn derive_settings_meta(_input: TokenStream) -> TokenStream {
    TokenStream::new()
}

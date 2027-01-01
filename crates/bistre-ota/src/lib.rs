//! Zero-telemetry signed OTA manifest, verification, staging, and installation crate.
//!
//! Standalone leaf domain crate with zero dependency on `bistre-core`.

pub mod linux_pkg;
pub mod ota_install;
pub mod ota_manifest;
pub mod ota_stage;
pub mod ota_verify;
#[cfg(feature = "release-cli")]
pub mod release_cli;
#[cfg(feature = "release-cli")]
pub mod release_notes;
#[cfg(feature = "release-cli")]
pub mod release_verify;
pub mod semver_util;
pub mod transport;
pub mod updater;

#[cfg(feature = "release-cli")]
pub use release_cli::run_ota_manifest_cli;
pub use transport::{OtaByteStream, OtaHttpTransport, OtaProcessHost, StagedInstall};
pub use updater::*;

/// Workspace package version embedded in built OTA manifests.
#[cfg(feature = "release-cli")]
pub const OTA_VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
pub(crate) mod test_fixtures {
    pub(crate) const FIXTURE_PK: &str = "RWRCGXoOUYgzzWh3DDTJbylIc1cT1uW62bore9haZ2yjNKPtNzmQLMkX";
    pub(crate) const FIXTURE_MANIFEST: &str = r#"{"format":2,"semver":"99.0.0","track":"track_b","release_notes":"Faster startup","expires_at_unix_ms":4102444800000,"targets":{"android-arm64":{"url":"https://example.invalid/bistre-v99.0.0-android-arm64.apk","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"linux-x64":{"url":"https://example.invalid/bistre-v99.0.0-linux-x64.AppImage","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"linux-x64-deb":{"url":"https://example.invalid/bistre-v99.0.0-linux-x64.deb","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"linux-x64-rpm":{"url":"https://example.invalid/bistre-v99.0.0-linux-x64.rpm","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"windows-x64":{"url":"https://example.invalid/bistre-v99.0.0-windows-x64-setup.exe","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024}}}"#;
    pub(crate) const FIXTURE_SIG: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzWVaiNSfnQYJ7n9bdO7Qz/r6ZF342RSApfZ1xYxfUX1H3enmv6bW7ww2TNbf+CTmKwo13GA/gxKOw2w/i+9jTg8=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
niIcQopEhyurblO2pm8nPAFe7uDwJ0HpK+rhehNivZwrSHJAPb84aM2qodCkHfwYaQnpa+6N4SSDWx7xIY7qDg==\n";
}

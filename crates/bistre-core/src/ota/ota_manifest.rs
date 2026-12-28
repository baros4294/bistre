//! OTA manifest v2 (Spec 10): one typed shape, written by the release builder
//! (`src/bin/ota_manifest.rs`) and read by the app with the same types, so the two can never
//! drift. Unknown fields are refused, every digest is 64 hex characters, every size is
//! non-zero, and each platform names exactly the file it can install.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::num::NonZeroU64;
use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

/// The only manifest format this build reads and writes.
pub(crate) const MANIFEST_FORMAT: u32 = 2;
/// Default signed manifest validity window (`90` days) emitted by release builds.
pub(crate) const DEFAULT_MANIFEST_TTL_MS: i64 = 90 * 86_400_000;

/// A platform build that can update itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum OtaTarget {
    WindowsX64,
    /// The `AppImage`.
    LinuxX64,
    LinuxX64Deb,
    LinuxX64Rpm,
    AndroidArm64,
}

/// Where the Linux `.deb` and `.rpm` install the app.
pub(crate) const LINUX_PACKAGE_DIR: &str = "/opt/bistre";
/// Directory where Debian/Ubuntu dpkg stores installed package file lists.
const DPKG_INFO_DIR: &str = "/var/lib/dpkg/info";
/// Inno Setup uninstaller written alongside `bistre_app.exe` in per-user installs.
const WINDOWS_UNINSTALLER_NAME: &str = "unins000.exe";

impl OtaTarget {
    pub(crate) const ALL: [Self; 5] = [
        Self::WindowsX64,
        Self::LinuxX64,
        Self::LinuxX64Deb,
        Self::LinuxX64Rpm,
        Self::AndroidArm64,
    ];

    /// The target of the running build; `None` where updates are not offered (another OS, a
    /// Flatpak or Snap, or a portable archive). On Windows an Inno Setup installation is
    /// detected by a regular `unins000.exe` alongside the running executable. On Linux the
    /// install decides: `$APPIMAGE` is the `AppImage`, and a build in [`LINUX_PACKAGE_DIR`]
    /// is the `.deb` when dpkg lists it, else the `.rpm`.
    pub(crate) fn current() -> Option<Self> {
        if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
            Self::windows_install()
        } else if cfg!(all(target_os = "android", target_arch = "aarch64")) {
            Some(Self::AndroidArm64)
        } else if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
            Self::linux_install()
        } else {
            None
        }
    }

    fn windows_install() -> Option<Self> {
        // An unreadable executable path means the install cannot be verified: fail closed.
        let Ok(exe) = std::env::current_exe() else {
            return None;
        };
        Self::windows_install_in(exe.parent()?, crate::ota::detect_ownership_mode())
    }

    /// Detects an Inno Setup Windows installation from the running executable's directory
    /// and ownership mode. Returns `Some(Self::WindowsX64)` only when `ownership_mode` is
    /// `"self_managed"` and `unins000.exe` is a regular non-symlink file.
    pub(crate) fn windows_install_in(exe_dir: &Path, ownership_mode: &str) -> Option<Self> {
        if ownership_mode != "self_managed" {
            return None;
        }
        std::fs::symlink_metadata(exe_dir.join(WINDOWS_UNINSTALLER_NAME))
            .is_ok_and(|meta| meta.is_file())
            .then_some(Self::WindowsX64)
    }

    fn linux_install() -> Option<Self> {
        if crate::ota::detect_ownership_mode() != "self_managed" {
            return None;
        }
        if std::env::var_os("APPIMAGE").is_some_and(|p| !p.is_empty()) {
            return Some(Self::LinuxX64);
        }
        // An unreadable path means the install cannot be told apart: no update is offered.
        let in_package_dir =
            std::env::current_exe().is_ok_and(|exe| exe.starts_with(LINUX_PACKAGE_DIR));
        if !in_package_dir {
            return None;
        }
        Some(
            if crate::ota::linux_pkg::detect_dpkg_installed_in(Path::new(DPKG_INFO_DIR)) {
                Self::LinuxX64Deb
            } else {
                Self::LinuxX64Rpm
            },
        )
    }

    /// The target a manifest names (`linux-x64-deb`); `None` for a name this build does not know.
    pub(crate) fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|t| t.name() == name)
    }

    /// The manifest's name for this target.
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::WindowsX64 => "windows-x64",
            Self::LinuxX64 => "linux-x64",
            Self::LinuxX64Deb => "linux-x64-deb",
            Self::LinuxX64Rpm => "linux-x64-rpm",
            Self::AndroidArm64 => "android-arm64",
        }
    }

    /// The release file this target installs: the Windows installer, the `AppImage`, the
    /// `.deb`, the `.rpm`, and the APK.
    pub(crate) fn asset_file_name(self, tag: &str) -> String {
        match self {
            Self::WindowsX64 => format!("bistre-{tag}-windows-x64-setup.exe"),
            Self::LinuxX64 => format!("bistre-{tag}-linux-x64.AppImage"),
            Self::LinuxX64Deb => format!("bistre-{tag}-linux-x64.deb"),
            Self::LinuxX64Rpm => format!("bistre-{tag}-linux-x64.rpm"),
            Self::AndroidArm64 => format!("bistre-{tag}-android-arm64.apk"),
        }
    }
}

#[cfg(test)]
impl Serialize for OtaTarget {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.name())
    }
}

/// A SHA-256 digest: exactly 64 lowercase hex characters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Sha256Hex(String);

impl Sha256Hex {
    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for Sha256Hex {
    type Error = &'static str;
    fn try_from(raw: String) -> Result<Self, Self::Error> {
        if raw.len() == 64 && raw.bytes().all(|b| b.is_ascii_hexdigit()) {
            Ok(Self(raw.to_ascii_lowercase()))
        } else {
            Err("sha256 must be 64 hex characters")
        }
    }
}

impl From<Sha256Hex> for String {
    fn from(value: Sha256Hex) -> Self {
        value.0
    }
}

/// One installable file of a release. Unknown additive fields from newer releases are ignored.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OtaAsset {
    pub(crate) url: String,
    pub(crate) sha256: Sha256Hex,
    pub(crate) size_bytes: NonZeroU64,
}

/// The signed release manifest. Unknown additive fields from newer releases are ignored while
/// explicit `format`, strict semver, and signed expiry checks remain fail-closed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OtaManifestV2 {
    pub(crate) format: u32,
    pub(crate) semver: String,
    pub(crate) track: String,
    pub(crate) release_notes: String,
    /// Signed expiry timestamp (Unix milliseconds, or RFC 3339 UTC via `expires_at` alias).
    pub(crate) expires_at_unix_ms: Option<i64>,
    /// A target this build does not know is skipped, so a later release may add one.
    pub(crate) targets: BTreeMap<OtaTarget, OtaAsset>,
}

#[derive(Serialize)]
struct SerializedOtaAsset<'a> {
    url: &'a str,
    sha256: &'a str,
    size_bytes: u64,
}

#[derive(Serialize)]
struct SerializedOtaManifest<'a> {
    format: u32,
    semver: &'a str,
    track: &'a str,
    release_notes: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at_unix_ms: Option<i64>,
    targets: BTreeMap<&'static str, SerializedOtaAsset<'a>>,
}

impl Serialize for OtaManifestV2 {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let targets = self
            .targets
            .iter()
            .map(|(target, asset)| {
                (
                    target.name(),
                    SerializedOtaAsset {
                        url: &asset.url,
                        sha256: asset.sha256.as_str(),
                        size_bytes: asset.size_bytes.get(),
                    },
                )
            })
            .collect();
        SerializedOtaManifest {
            format: self.format,
            semver: &self.semver,
            track: &self.track,
            release_notes: &self.release_notes,
            expires_at_unix_ms: self.expires_at_unix_ms,
            targets,
        }
        .serialize(serializer)
    }
}

fn deserialize_some_raw<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<&'de RawValue>, D::Error> {
    <&'de RawValue>::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
struct FormatProbe<'a> {
    #[serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    format: Option<&'a RawValue>,
}

enum ExpiryValue<'a> {
    Int(i64),
    Str(Cow<'a, str>),
}

impl<'de: 'a, 'a> Deserialize<'de> for ExpiryValue<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ExpiryValueVisitor;

        impl<'de> serde::de::Visitor<'de> for ExpiryValueVisitor {
            type Value = ExpiryValue<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a Unix millisecond integer or RFC 3339 timestamp string")
            }

            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Int(v))
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                i64::try_from(v)
                    .map(ExpiryValue::Int)
                    .map_err(|_| E::invalid_value(serde::de::Unexpected::Unsigned(v), &self))
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Str(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Str(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Str(Cow::Owned(v)))
            }
        }

        deserializer.deserialize_any(ExpiryValueVisitor)
    }
}

#[derive(Deserialize)]
struct RawOtaAsset {
    url: String,
    sha256: String,
    size_bytes: NonZeroU64,
}

#[derive(Deserialize)]
struct RawManifestV2<'a> {
    semver: String,
    track: String,
    #[serde(default)]
    release_notes: String,
    #[serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    expires_at_unix_ms: Option<&'a RawValue>,
    #[serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    expires_at: Option<&'a RawValue>,
    targets: BTreeMap<String, RawOtaAsset>,
}

fn parse_optional_expiry_ms(
    unix_ms: Option<&RawValue>,
    rfc3339: Option<&RawValue>,
) -> Result<Option<i64>, ()> {
    let raw = match (unix_ms, rfc3339) {
        (Some(_), Some(_)) => return Err(()),
        (Some(v), None) | (None, Some(v)) => v,
        (None, None) => return Ok(None),
    };
    let s = raw.get().trim();
    if s == "null" {
        return Ok(None);
    }
    match serde_json::from_str::<ExpiryValue<'_>>(s) {
        Ok(ExpiryValue::Int(n)) => Ok(Some(n)),
        Ok(ExpiryValue::Str(ts)) => super::semver_util::parse_rfc3339_utc_ms(&ts)
            .map(Some)
            .ok_or(()),
        Err(_) => Err(()),
    }
}

fn parse_manifest_fields(raw_json: &str) -> Option<OtaManifestV2> {
    let Ok(raw) = serde_json::from_str::<RawManifestV2<'_>>(raw_json) else {
        return None;
    };
    let Ok(expires_at_unix_ms) = parse_optional_expiry_ms(raw.expires_at_unix_ms, raw.expires_at)
    else {
        return None;
    };
    let mut targets = BTreeMap::new();
    for (name, asset) in raw.targets {
        let Ok(sha256) = Sha256Hex::try_from(asset.sha256) else {
            return None;
        };
        if let Some(target) = OtaTarget::from_name(&name) {
            targets.insert(
                target,
                OtaAsset {
                    url: asset.url,
                    sha256,
                    size_bytes: asset.size_bytes,
                },
            );
        }
    }
    Some(OtaManifestV2 {
        format: MANIFEST_FORMAT,
        semver: raw.semver,
        track: raw.track,
        release_notes: raw.release_notes,
        expires_at_unix_ms,
        targets,
    })
}

impl OtaManifestV2 {
    /// Parses manifest bytes (after their signature verified). Another `format` is
    /// `diag.ota.manifest_unsupported`; anything malformed is `diag.ota.check_failed`.
    pub(crate) fn parse(bytes: &[u8]) -> BistreResult<Self> {
        let text = std::str::from_utf8(bytes).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "manifest_json")
        })?;
        let root = serde_json::from_str::<&RawValue>(text).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "manifest_json")
        })?;
        let trimmed = root.get().trim();
        let format = if trimmed.starts_with('{') {
            match serde_json::from_str::<FormatProbe<'_>>(trimmed) {
                Ok(probe) => probe.format.and_then(|raw_fmt| {
                    match serde_json::from_str::<u64>(raw_fmt.get().trim()) {
                        Ok(n) => Some(n),
                        Err(_) => None,
                    }
                }),
                Err(_) => None,
            }
        } else {
            None
        };
        if format != Some(u64::from(MANIFEST_FORMAT)) {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaManifestUnsupported,
                format.map_or_else(|| "format_missing".to_owned(), |f| format!("format_{f}")),
            ));
        }
        let manifest = parse_manifest_fields(trimmed).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "manifest_fields")
        })?;
        if crate::ota::semver_util::parse_semver_strict(&manifest.semver).is_none() {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaCheckFailed,
                "manifest_semver",
            ));
        }
        Ok(manifest)
    }

    /// Fails closed when the signed manifest has expired (or omits expiry when `require_expiry`
    /// is true).
    pub(crate) fn validate_freshness(
        &self,
        now_unix_ms: i64,
        require_expiry: bool,
    ) -> BistreResult<()> {
        if now_unix_ms <= 0 {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_clock_invalid",
            ));
        }
        match self.expires_at_unix_ms {
            Some(exp) if exp <= 0 || now_unix_ms >= exp => Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_manifest_expired",
            )),
            None if require_expiry => Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_manifest_expiry_missing",
            )),
            Some(_) | None => Ok(()),
        }
    }

    /// The asset for `target`, or `diag.ota.no_asset_for_platform`.
    pub(crate) fn asset_for(&self, target: Option<OtaTarget>) -> BistreResult<&OtaAsset> {
        target
            .and_then(|t| self.targets.get(&t))
            .ok_or_else(|| BistreError::new(DiagnosticKey::OtaNoAssetForPlatform))
    }
}

/// Hashes a file in 64 KiB chunks: `(sha256 hex, size)`.
fn hash_file(path: &Path) -> BistreResult<(String, u64)> {
    bistre_crypto::sha256_file(path).map_err(|err| {
        let detail = if err.kind() == std::io::ErrorKind::NotFound {
            "asset_missing"
        } else {
            "asset_read"
        };
        BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail)
    })
}

/// Release side (`src/bin/ota_manifest.rs build`): the manifest for the files in `dist`,
/// with URLs pinned to `https://github.com/<repo>/releases/download/<tag>/<file>`. Only
/// installable files are listed (the SBOM and system packages are not). Every target must be
/// present, so a release can never silently drop a platform.
///
/// `built_version` is the version the released binaries report (`CORE_VERSION` from
/// `Cargo.toml`). A tag that differs is refused: the installed app would still report the
/// old version and offer the same update again after every install.
pub(crate) fn build_release_manifest(
    dist: &Path,
    tag: &str,
    built_version: &str,
    repo: &str,
    release_notes: &str,
) -> BistreResult<OtaManifestV2> {
    let semver = tag.strip_prefix('v').unwrap_or(tag).to_owned();
    if semver != built_version || crate::ota::semver_util::parse_semver_strict(&semver).is_none() {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaCheckFailed,
            "tag_version_mismatch",
        ));
    }
    let mut targets = BTreeMap::new();
    for target in OtaTarget::ALL {
        let name = target.asset_file_name(tag);
        let (sha256, size) = hash_file(&dist.join(&name))?;
        let size_bytes = NonZeroU64::new(size).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "asset_empty")
        })?;
        targets.insert(
            target,
            OtaAsset {
                url: format!("https://github.com/{repo}/releases/download/{tag}/{name}"),
                sha256: Sha256Hex::try_from(sha256)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?,
                size_bytes,
            },
        );
    }
    let expires_at_unix_ms =
        Some(crate::turn_context::utc_now_unix_ms().saturating_add(DEFAULT_MANIFEST_TTL_MS));
    Ok(OtaManifestV2 {
        format: MANIFEST_FORMAT,
        semver,
        track: "track_b".to_owned(),
        release_notes: release_notes.to_owned(),
        expires_at_unix_ms,
        targets,
    })
}

#[cfg(test)]
#[path = "ota_manifest_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "ota_manifest_proptest.rs"]
mod ota_manifest_proptest;

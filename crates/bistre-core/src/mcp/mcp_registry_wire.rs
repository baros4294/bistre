//! Serde wire types and strict ASCII package/version grammar validators for the MCP Registry.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::fmt;
use std::marker::PhantomData;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};

/// Longest package identifier accepted (`npm` spec ceiling).
pub(super) const MAX_PACKAGE_LEN: usize = 214;
/// Longest package version accepted.
pub(super) const MAX_VERSION_LEN: usize = 64;

#[inline]
fn is_npm_head(b: u8) -> bool {
    b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'~'
}

#[inline]
fn is_npm_tail(b: u8) -> bool {
    is_npm_head(b) || matches!(b, b'.' | b'_' | b'-')
}

#[inline]
fn is_npm_ident(part: &str) -> bool {
    let bytes = part.as_bytes();
    bytes.first().is_some_and(|&b| is_npm_head(b))
        && bytes
            .get(1..)
            .is_some_and(|t| t.iter().copied().all(is_npm_tail))
}

#[inline]
fn is_version_tail(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'+' | b'-')
}

/// Exact ASCII grammar for `^(?:@[a-z0-9~][a-z0-9._~-]*/)?[a-z0-9~][a-z0-9._~-]*(?:@[a-zA-Z0-9._+-]+)?$`.
fn matches_npm_package_grammar(raw: &str) -> bool {
    let rest = if let Some(after_at) = raw.strip_prefix('@') {
        let Some((scope, tail)) = after_at.split_once('/') else {
            return false;
        };
        if !is_npm_ident(scope) {
            return false;
        }
        tail
    } else {
        raw
    };
    let name = if let Some((pkg, ver)) = rest.split_once('@') {
        if ver.is_empty() || !ver.bytes().all(is_version_tail) {
            return false;
        }
        pkg
    } else {
        rest
    };
    is_npm_ident(name)
}

/// Exact ASCII grammar for `^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$`.
fn matches_pypi_package_grammar(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    let (Some(&first), Some(&last)) = (bytes.first(), bytes.last()) else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && last.is_ascii_alphanumeric()
        && bytes
            .iter()
            .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// Exact ASCII grammar for `^[A-Za-z0-9][A-Za-z0-9._+-]*$`.
fn matches_version_grammar(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    bytes.first().is_some_and(u8::is_ascii_alphanumeric)
        && bytes.iter().copied().all(is_version_tail)
}

/// Validates a scoped or unscoped npm package name, rejecting leading dots, `..`, and non-scoped
/// slashes (`owner/repo`, `./evil`, `../evil`, `@scope/..`).
pub(crate) fn is_safe_npm_package(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= MAX_PACKAGE_LEN
        && !raw.starts_with('-')
        && !raw.starts_with('.')
        && !raw.contains("..")
        && !raw.contains("/.")
        && matches_npm_package_grammar(raw)
}

/// Validates a PEP 508 `PyPI` package name, rejecting path traversal and slashes.
pub(crate) fn is_safe_pypi_package(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= MAX_PACKAGE_LEN
        && !raw.contains("..")
        && matches_pypi_package_grammar(raw)
}

/// Validates a package version string.
pub(super) fn is_safe_version(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= MAX_VERSION_LEN
        && !raw.contains("..")
        && matches_version_grammar(raw)
}

#[derive(ThinDeserialize)]
pub(super) struct RawRegistryPage<'a> {
    #[thin_serde(borrow)]
    pub(super) servers: Vec<RawServerWrapper<'a>>,
    #[thin_serde(default, borrow)]
    pub(super) metadata: Option<RawMetadata<'a>>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawMetadata<'a> {
    #[thin_serde(default, borrow, rename = "nextCursor")]
    pub(super) next_cursor: Option<Cow<'a, str>>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawServerWrapper<'a> {
    #[thin_serde(default, borrow)]
    pub(super) server: Option<RawServer<'a>>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawServer<'a> {
    #[thin_serde(default, borrow)]
    pub(super) name: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) description: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) version: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) title: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow, deserialize_with = "deserialize_lenient_vec")]
    pub(super) remotes: Vec<RawRemote<'a>>,
    #[thin_serde(default, borrow, deserialize_with = "deserialize_lenient_vec")]
    pub(super) packages: Vec<RawPackage<'a>>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawRemote<'a> {
    #[thin_serde(default, borrow, rename = "type")]
    pub(super) kind: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) url: Option<Cow<'a, str>>,
    #[thin_serde(default, deserialize_with = "deserialize_lenient_vec")]
    pub(super) headers: Vec<RawInputField>,
    #[thin_serde(default, deserialize_with = "deserialize_lenient_vec")]
    pub(super) variables: Vec<RawInputField>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawPackage<'a> {
    #[thin_serde(default, borrow, rename = "registryType")]
    pub(super) registry_type: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) identifier: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) version: Option<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    pub(super) transport: Option<RawTransport<'a>>,
    #[thin_serde(
        default,
        rename = "environmentVariables",
        deserialize_with = "deserialize_lenient_vec"
    )]
    pub(super) environment_variables: Vec<RawInputField>,
    #[thin_serde(
        default,
        rename = "packageArguments",
        deserialize_with = "deserialize_lenient_vec"
    )]
    pub(super) package_arguments: Vec<RawInputField>,
    #[thin_serde(
        default,
        rename = "runtimeArguments",
        deserialize_with = "deserialize_lenient_vec"
    )]
    pub(super) runtime_arguments: Vec<RawInputField>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawTransport<'a> {
    #[thin_serde(default, borrow, rename = "type")]
    pub(super) kind: Option<Cow<'a, str>>,
}

#[derive(ThinDeserialize)]
pub(super) struct RawInputField {
    #[thin_serde(default, rename = "isRequired")]
    pub(super) is_required: Option<bool>,
    #[thin_serde(default)]
    pub(super) value: Option<IgnoredAny>,
    #[thin_serde(default)]
    pub(super) default: Option<IgnoredAny>,
}

fn deserialize_lenient_vec<'de, D, T>(deserializer: D) -> Result<Vec<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    struct LenientVecVisitor<T>(PhantomData<T>);

    impl<'de, T: Deserialize<'de>> Visitor<'de> for LenientVecVisitor<T> {
        type Value = Vec<T>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a sequence or ignorable value")
        }

        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            let mut out = Vec::new();
            while let Some(elem) = seq.next_element()? {
                out.push(elem);
            }
            Ok(out)
        }

        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_bool<E>(self, _v: bool) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_i64<E>(self, _v: i64) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_u64<E>(self, _v: u64) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_f64<E>(self, _v: f64) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_str<E>(self, _v: &str) -> Result<Self::Value, E> {
            Ok(Vec::new())
        }

        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok(Vec::new())
        }
    }

    deserializer.deserialize_any(LenientVecVisitor(PhantomData))
}

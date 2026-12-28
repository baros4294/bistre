//! Search of the public MCP Registry, turned into server profiles Bistre can run.
//!
//! The registry is fetched through `PublicWebTransport` with a body cap, parsed once into
//! [`McpRegistryEntry`] values, and entries Bistre cannot run as they are (required secrets,
//! environment variables, headers, URL templates, non-public/loopback remote addresses, unknown
//! package types, or package names that violate strict npm/PyPI grammars) are left out. A
//! profile from here starts turned off, so the user sees the command or address before anything
//! starts.

use std::borrow::Cow;
use std::fmt;
use std::marker::PhantomData;

use bistre_protocol::BistreResult;
use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};

use crate::{
    mcp::McpServerConfig,
    ssrf::{PublicWebTransport, validate_public_url},
};

/// The registry's server search endpoint.
const REGISTRY_SERVERS_URL: &str = "https://registry.modelcontextprotocol.io/v0.1/servers";
/// Results asked for per page.
const PAGE_SIZE: u32 = 20;
/// Largest search response read.
const MAX_REGISTRY_BYTES: usize = 2 * 1024 * 1024;
/// Most characters kept from a description or name.
const MAX_TEXT_CHARS: usize = 300;
/// Longest search text sent.
const MAX_QUERY_CHARS: usize = 100;
/// Longest package identifier accepted (`npm` spec ceiling).
const MAX_PACKAGE_LEN: usize = 214;
/// Longest package version accepted.
const MAX_VERSION_LEN: usize = 64;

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

/// One server from the registry, ready to add.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
pub struct McpRegistryEntry {
    /// The registry name (`io.github.owner/server`).
    pub name: String,
    pub description: String,
    pub version: String,
    /// The profile to save; `enabled` is false.
    pub server: McpServerConfig,
}

/// One page of search results.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
pub struct McpRegistryPage {
    pub entries: Vec<McpRegistryEntry>,
    /// Pass back to get the next page; `None` on the last one.
    pub next_cursor: Option<String>,
}

/// Searches the registry for `query` (empty lists everything), newest versions only.
pub(crate) async fn search_registry(
    web: &PublicWebTransport,
    query: &str,
    cursor: Option<&str>,
) -> BistreResult<McpRegistryPage> {
    let mut url = crate::url_parse::Url::parse(REGISTRY_SERVERS_URL)
        .map_err(|_| crate::tool_spill::err_invalid("registry_url"))?;
    {
        let mut q = url.query_pairs_mut();
        q.append_pair("limit", &PAGE_SIZE.to_string());
        q.append_pair("version", "latest");
        let query: String = query.trim().chars().take(MAX_QUERY_CHARS).collect();
        if !query.is_empty() {
            q.append_pair("search", &query);
        }
        if let Some(cursor) = cursor.filter(|c| !c.is_empty()) {
            q.append_pair("cursor", cursor);
        }
    }
    let fetched = web.get(url.as_str(), MAX_REGISTRY_BYTES).await?;
    if fetched.truncated || !(200..300).contains(&fetched.status) {
        return Err(crate::tool_spill::err_mcp("mcp_registry"));
    }
    parse_registry_page(&fetched.body)
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawRegistryPage<'a> {
    #[serde(borrow)]
    servers: Vec<RawServerWrapper<'a>>,
    #[serde(default, borrow)]
    metadata: Option<RawMetadata<'a>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawMetadata<'a> {
    #[serde(default, borrow, rename = "nextCursor")]
    next_cursor: Option<Cow<'a, str>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawServerWrapper<'a> {
    #[serde(default, borrow)]
    server: Option<RawServer<'a>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawServer<'a> {
    #[serde(default, borrow)]
    name: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    description: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    version: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    title: Option<Cow<'a, str>>,
    #[serde(default, borrow, deserialize_with = "deserialize_lenient_vec")]
    remotes: Vec<RawRemote<'a>>,
    #[serde(default, borrow, deserialize_with = "deserialize_lenient_vec")]
    packages: Vec<RawPackage<'a>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawRemote<'a> {
    #[serde(default, borrow, rename = "type")]
    kind: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    url: Option<Cow<'a, str>>,
    #[serde(default, deserialize_with = "deserialize_lenient_vec")]
    headers: Vec<RawInputField>,
    #[serde(default, deserialize_with = "deserialize_lenient_vec")]
    variables: Vec<RawInputField>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawPackage<'a> {
    #[serde(default, borrow, rename = "registryType")]
    registry_type: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    identifier: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    version: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    transport: Option<RawTransport<'a>>,
    #[serde(
        default,
        rename = "environmentVariables",
        deserialize_with = "deserialize_lenient_vec"
    )]
    environment_variables: Vec<RawInputField>,
    #[serde(
        default,
        rename = "packageArguments",
        deserialize_with = "deserialize_lenient_vec"
    )]
    package_arguments: Vec<RawInputField>,
    #[serde(
        default,
        rename = "runtimeArguments",
        deserialize_with = "deserialize_lenient_vec"
    )]
    runtime_arguments: Vec<RawInputField>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawTransport<'a> {
    #[serde(default, borrow, rename = "type")]
    kind: Option<Cow<'a, str>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct RawInputField {
    #[serde(default, rename = "isRequired")]
    is_required: Option<bool>,
    #[serde(default)]
    value: Option<IgnoredAny>,
    #[serde(default)]
    default: Option<IgnoredAny>,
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

/// Parses one registry response; a body that is not the registry's shape is an error.
pub(crate) fn parse_registry_page(body: &[u8]) -> BistreResult<McpRegistryPage> {
    let bad = || crate::tool_spill::err_mcp("mcp_registry");
    let text = std::str::from_utf8(body).map_err(|_| bad())?;
    let root: RawRegistryPage<'_> = serde_json::from_str(text).map_err(|_| bad())?;
    let entries = root
        .servers
        .iter()
        .take(PAGE_SIZE as usize * 2)
        .filter_map(|item| entry(item.server.as_ref()?))
        .collect();
    let next_cursor = root
        .metadata
        .and_then(|meta| meta.next_cursor)
        .filter(|c| !c.is_empty())
        .map(Cow::into_owned);
    Ok(McpRegistryPage {
        entries,
        next_cursor,
    })
}

fn clip_text(raw: Option<&str>) -> String {
    raw.unwrap_or_default()
        .trim()
        .chars()
        .take(MAX_TEXT_CHARS)
        .collect()
}

fn entry(server: &RawServer<'_>) -> Option<McpRegistryEntry> {
    let name = clip_text(server.name.as_deref());
    if name.is_empty() {
        return None;
    }
    let version = clip_text(server.version.as_deref());
    let (transport, command, args, url) = remote(server).or_else(|| package(server))?;
    let title = clip_text(server.title.as_deref());
    Some(McpRegistryEntry {
        description: clip_text(server.description.as_deref()),
        server: McpServerConfig {
            id: format!("mcp_{}", uuid::Uuid::now_v7().simple()),
            name: if title.is_empty() {
                name.rsplit('/').next().unwrap_or(&name).to_owned()
            } else {
                title
            },
            transport,
            command,
            args,
            url,
            enabled: false,
            env: std::collections::BTreeMap::new(),
            env_secret_keys: Vec::new(),
            auth_mode: String::new(),
        },
        name,
        version,
    })
}

type Launch = (String, String, Vec<String>, String);

/// Whether any item of `items` must be filled in by the user.
fn needs_input(items: &[RawInputField]) -> bool {
    items
        .iter()
        .any(|i| i.is_required == Some(true) && i.value.is_none() && i.default.is_none())
}

/// A Streamable HTTP address over HTTPS pointing to a public non-loopback host.
fn remote(server: &RawServer<'_>) -> Option<Launch> {
    server.remotes.iter().find_map(|r| {
        let url = r.url.as_deref()?.trim();
        let ok = r.kind.as_deref()? == "streamable-http"
            && !url.contains('{')
            && validate_public_url(url).is_ok_and(|parsed| parsed.scheme() == "https")
            && !needs_input(&r.headers)
            && !needs_input(&r.variables);
        ok.then(|| ("http".to_owned(), String::new(), Vec::new(), url.to_owned()))
    })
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
fn is_safe_version(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= MAX_VERSION_LEN
        && !raw.contains("..")
        && matches_version_grammar(raw)
}

/// An `npm` or `PyPI` package that runs over stdio with nothing to fill in.
fn package(server: &RawServer<'_>) -> Option<Launch> {
    server.packages.iter().find_map(|p| {
        let stdio = p.transport.as_ref()?.kind.as_deref()? == "stdio";
        let id = p.identifier.as_deref()?.trim();
        let version = p.version.as_deref().unwrap_or("").trim();
        let fillable = needs_input(&p.environment_variables)
            || needs_input(&p.package_arguments)
            || needs_input(&p.runtime_arguments);
        if !stdio || fillable || !(version.is_empty() || is_safe_version(version)) {
            return None;
        }
        let (command, spec) = match p.registry_type.as_deref()? {
            "npm" if is_safe_npm_package(id) => {
                if version.is_empty() {
                    ("npx", id.to_owned())
                } else if id.strip_prefix('@').unwrap_or(id).contains('@') {
                    return None;
                } else {
                    ("npx", format!("{id}@{version}"))
                }
            }
            "pypi" if is_safe_pypi_package(id) => {
                if version.is_empty() {
                    ("uvx", id.to_owned())
                } else {
                    ("uvx", format!("{id}=={version}"))
                }
            }
            _ => return None,
        };
        let mut args = Vec::new();
        if command == "npx" {
            args.push("-y".to_owned());
        }
        args.push(spec);
        Some(("stdio".to_owned(), command.to_owned(), args, String::new()))
    })
}

#[cfg(test)]
mod tests {
    use super::{is_safe_npm_package, is_safe_pypi_package, parse_registry_page};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn page(servers: &serde_json::Value) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(&serde_json::json!({
            "servers": servers,
            "metadata": { "nextCursor": "next:1", "count": 1 }
        }))
    }

    #[test]
    fn runnable_servers_become_profiles_that_start_turned_off() -> TestResult {
        let body = page(&serde_json::json!([
            { "server": {
                "name": "io.github.acme/notes",
                "description": "Notes",
                "version": "1.2.0",
                "remotes": [
                    { "type": "sse", "url": "https://acme.example/sse" },
                    { "type": "streamable-http", "url": "https://acme.example/mcp" }
                ]
            }},
            { "server": {
                "name": "io.github.acme/files",
                "version": "0.3.1",
                "packages": [{
                    "registryType": "npm", "identifier": "@acme/files-mcp", "version": "0.3.1",
                    "transport": { "type": "stdio" },
                    "environmentVariables": [{ "name": "ROOT", "default": "." }]
                }]
            }},
            { "server": {
                "name": "io.github.acme/py",
                "version": "2.0.0",
                "packages": [{
                    "registryType": "pypi", "identifier": "acme-mcp", "version": "2.0.0",
                    "transport": { "type": "stdio" }
                }]
            }}
        ]))?;
        let parsed = parse_registry_page(&body)?;
        assert_eq!(parsed.next_cursor.as_deref(), Some("next:1"));
        let got: Vec<_> = parsed
            .entries
            .iter()
            .map(|e| {
                (
                    e.server.name.as_str(),
                    e.server.transport.as_str(),
                    e.server.command.as_str(),
                    e.server.args.clone(),
                    e.server.url.as_str(),
                    e.server.enabled,
                )
            })
            .collect();
        assert_eq!(
            got,
            vec![
                (
                    "notes",
                    "http",
                    "",
                    vec![],
                    "https://acme.example/mcp",
                    false
                ),
                (
                    "files",
                    "stdio",
                    "npx",
                    vec!["-y".to_owned(), "@acme/files-mcp@0.3.1".to_owned()],
                    "",
                    false
                ),
                (
                    "py",
                    "stdio",
                    "uvx",
                    vec!["acme-mcp==2.0.0".to_owned()],
                    "",
                    false
                ),
            ]
        );
        Ok(())
    }

    #[test]
    fn servers_that_need_input_or_look_unsafe_are_left_out() -> TestResult {
        let stdio = |id: &str, extra: serde_json::Value| {
            let mut p = serde_json::json!({
                "registryType": "npm", "identifier": id, "version": "1.0.0",
                "transport": { "type": "stdio" }
            });
            if let (Some(map), Some(more)) = (p.as_object_mut(), extra.as_object()) {
                map.extend(more.clone());
            }
            serde_json::json!({ "server": { "name": format!("x/{id}"), "packages": [p] } })
        };
        let body = page(&serde_json::json!([
            stdio("needs-key", serde_json::json!({
                "environmentVariables": [{ "name": "API_KEY", "isRequired": true, "isSecret": true }]
            })),
            stdio("--eval=evil", serde_json::json!({})),
            stdio("semi;colon", serde_json::json!({})),
            { "server": { "name": "x/plain-http", "remotes": [
                { "type": "streamable-http", "url": "http://acme.example/mcp" }
            ]}},
            { "server": { "name": "x/templated", "remotes": [
                { "type": "streamable-http", "url": "https://{tenant}.acme.example/mcp" }
            ]}},
            { "server": { "name": "x/needs-header", "remotes": [
                { "type": "streamable-http", "url": "https://acme.example/mcp",
                  "headers": [{ "name": "Authorization", "isRequired": true }] }
            ]}},
            { "server": { "name": "x/docker", "packages": [{
                "registryType": "oci", "identifier": "acme/mcp", "transport": { "type": "stdio" }
            }]}}
        ]))?;
        assert_eq!(parse_registry_page(&body)?.entries, Vec::new());
        assert!(parse_registry_page(b"{\"items\": []}").is_err());
        assert!(parse_registry_page(b"not json").is_err());
        Ok(())
    }

    #[test]
    fn registry_rejects_loopback_private_remotes_and_traversal_package_tokens() -> TestResult {
        let body = page(&serde_json::json!([
            { "server": { "name": "x/loop1", "remotes": [
                { "type": "streamable-http", "url": "https://127.0.0.1:8443/mcp" }
            ]}},
            { "server": { "name": "x/loop2", "remotes": [
                { "type": "streamable-http", "url": "https://localhost/mcp" }
            ]}},
            { "server": { "name": "x/loop3", "remotes": [
                { "type": "streamable-http", "url": "https://[::1]/mcp" }
            ]}},
            { "server": { "name": "x/lan", "remotes": [
                { "type": "streamable-http", "url": "https://192.168.1.5/mcp" }
            ]}},
            { "server": { "name": "x/dot", "packages": [{
                "registryType": "npm", "identifier": "./evil", "transport": { "type": "stdio" }
            }]}},
            { "server": { "name": "x/parent", "packages": [{
                "registryType": "npm", "identifier": "../evil", "transport": { "type": "stdio" }
            }]}},
            { "server": { "name": "x/gh", "packages": [{
                "registryType": "npm", "identifier": "owner/repo", "transport": { "type": "stdio" }
            }]}},
            { "server": { "name": "x/py-slash", "packages": [{
                "registryType": "pypi", "identifier": "owner/repo", "transport": { "type": "stdio" }
            }]}}
        ]))?;
        assert_eq!(parse_registry_page(&body)?.entries, Vec::new());
        assert!(is_safe_npm_package("@acme/mcp-server"));
        assert!(is_safe_npm_package("mcp-server@1.2.3"));
        assert!(!is_safe_npm_package("./evil"));
        assert!(!is_safe_npm_package("@acme/.."));
        assert!(!is_safe_npm_package("owner/repo"));
        assert!(is_safe_pypi_package("acme-mcp_1"));
        assert!(!is_safe_pypi_package("./evil"));
        assert!(!is_safe_pypi_package("a..b"));
        Ok(())
    }

    #[test]
    fn malformed_shapes_escaped_strings_and_page_cap() -> TestResult {
        assert!(parse_registry_page(b"{\"servers\": \"not-an-array\"}").is_err());
        assert!(parse_registry_page(b"{\"servers\": null}").is_err());
        assert!(parse_registry_page(b"{\"servers\": {}}").is_err());
        let body = page(&serde_json::json!([
            {},
            { "server": null },
            { "server": {
                "name": "io.github.acme/escaped",
                "title": "Acme \"Notes\"\nServer",
                "description": "Line1\nLine2",
                "remotes": [{
                    "type": "streamable-http",
                    "url": "https://acme.example/mcp",
                    "variables": { "unused_map": { "default": "ok" } },
                    "headers": [{ "name": "X-Port", "isRequired": true, "value": 443 }]
                }]
            }}
        ]))?;
        let parsed = parse_registry_page(&body)?;
        assert_eq!(parsed.entries.len(), 1);
        let first = parsed.entries.first().ok_or("missing entry")?;
        assert_eq!(first.server.name, "Acme \"Notes\"\nServer");
        assert_eq!(first.description, "Line1\nLine2");
        let many: Vec<_> = (0..50)
            .map(|idx| {
                serde_json::json!({
                    "server": {
                        "name": format!("io.github.acme/s{idx}"),
                        "remotes": [{ "type": "streamable-http", "url": "https://acme.example/mcp" }]
                    }
                })
            })
            .collect();
        let capped = parse_registry_page(&page(&serde_json::Value::Array(many))?)?;
        assert_eq!(capped.entries.len(), 40);
        Ok(())
    }

    #[test]
    fn package_and_version_byte_validators_match_exact_grammars() {
        assert!(is_safe_npm_package("~pkg_1.2-beta@1.0.0-RC.1+build"));
        assert!(is_safe_npm_package("@~scope/pkg@1.2.3"));
        assert!(!is_safe_npm_package(""));
        assert!(!is_safe_npm_package("UpperCase"));
        assert!(!is_safe_npm_package("@scope/"));
        assert!(!is_safe_npm_package("@scope/pkg@"));
        assert!(!is_safe_npm_package("@scope/pkg@1@2"));
        assert!(!is_safe_npm_package(
            &"a".repeat(super::MAX_PACKAGE_LEN + 1)
        ));

        assert!(is_safe_pypi_package("a"));
        assert!(is_safe_pypi_package("Pkg_1.2-rc1"));
        assert!(!is_safe_pypi_package(""));
        assert!(!is_safe_pypi_package("-bad"));
        assert!(!is_safe_pypi_package("bad-"));
        assert!(!is_safe_pypi_package(
            &"a".repeat(super::MAX_PACKAGE_LEN + 1)
        ));

        assert!(super::is_safe_version("1.2.3-rc.1+build_4"));
        assert!(!super::is_safe_version(""));
        assert!(!super::is_safe_version("-1.0.0"));
        assert!(!super::is_safe_version("1..2"));
        assert!(!super::is_safe_version(
            &"1".repeat(super::MAX_VERSION_LEN + 1)
        ));
    }
}

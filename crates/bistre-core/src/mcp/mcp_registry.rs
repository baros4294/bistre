//! Search of the public MCP Registry, turned into server profiles Bistre can run.
//!
//! The registry is fetched through `PublicWebTransport` with a body cap, parsed once into
//! [`McpRegistryEntry`] values, and entries Bistre cannot run as they are (required secrets,
//! environment variables, headers, URL templates, non-public/loopback remote addresses, unknown
//! package types, or package names that violate strict npm/PyPI grammars) are left out. A
//! profile from here starts turned off, so the user sees the command or address before anything
//! starts.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use bistre_protocol::BistreResult;
use serde::Serialize;

use crate::mcp::McpServerConfig;
use crate::mcp::mcp_registry_wire::{self, RawInputField, RawRegistryPage, RawServer};
use bistre_platform::ssrf::{PublicWebTransport, validate_public_url};

pub(crate) use crate::mcp::mcp_registry_wire::{is_safe_npm_package, is_safe_pypi_package};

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

/// One server from the registry, ready to add.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct McpRegistryEntry {
    /// The registry name (`io.github.owner/server`).
    pub name: String,
    pub description: String,
    pub version: String,
    /// The profile to save; `enabled` is false.
    pub server: McpServerConfig,
}

/// One page of search results.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
    let mut url = bistre_protocol::url_parse::Url::parse(REGISTRY_SERVERS_URL)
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
    if fetched.truncated {
        tracing::warn!("mcp registry response exceeded byte cap");
        return Err(crate::tool_spill::err_mcp("mcp_registry_truncated"));
    }
    if !(200..300).contains(&fetched.status) {
        tracing::warn!(status = fetched.status, "mcp registry returned HTTP error");
        return Err(crate::tool_spill::err_mcp(format!(
            "mcp_registry_http_{}",
            fetched.status
        )));
    }
    parse_registry_page(&fetched.body)
}

/// Parses one registry response; a body that is not the registry's shape is an error.
pub(crate) fn parse_registry_page(body: &[u8]) -> BistreResult<McpRegistryPage> {
    let text = std::str::from_utf8(body).map_err(|err| {
        tracing::debug!(%err, "mcp registry body is not valid utf-8");
        crate::tool_spill::err_mcp("mcp_registry")
    })?;
    let root: RawRegistryPage<'_> = serde_json::from_str(text).map_err(|err| {
        tracing::debug!(%err, "mcp registry body failed json decode");
        crate::tool_spill::err_mcp("mcp_registry")
    })?;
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
        .filter(|c| !c.is_control() || *c == '\n' || *c == '\t')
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

/// An `npm` or `PyPI` package that runs over stdio with nothing to fill in.
fn package(server: &RawServer<'_>) -> Option<Launch> {
    server.packages.iter().find_map(|p| {
        let stdio = p.transport.as_ref()?.kind.as_deref()? == "stdio";
        let id = p.identifier.as_deref()?.trim();
        let version = p.version.as_deref().unwrap_or("").trim();
        let fillable = needs_input(&p.environment_variables)
            || needs_input(&p.package_arguments)
            || needs_input(&p.runtime_arguments);
        if !stdio
            || fillable
            || !(version.is_empty() || mcp_registry_wire::is_safe_version(version))
        {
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
#[path = "mcp_registry_tests.rs"]
mod tests;

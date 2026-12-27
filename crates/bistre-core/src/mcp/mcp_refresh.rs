//! A server's cached tool list is listed again once it is no longer fresh: past its `ttlMs`,
//! changed (a `notifications/tools/list_changed`, `mcp_listen`), or, for a `private` list,
//! listed with another token. A send starts the refresh in the background and the next run
//! sends the new list; a private list for another token is dropped before the run, so a run
//! never sees it. A list with no `ttlMs` and no change stays until the user discovers again.

use std::collections::HashSet;
use std::sync::{Arc, LazyLock, Mutex};

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreResult, lock_or_recover};
use bistre_storage::StorageHandle;

use crate::InProcessEngine;
use crate::mcp::{McpDiscoveredTool, McpHttpTransport, McpServerConfig};

/// The `kv_meta` key prefix of when a server's tools were listed (Unix ms); the id follows.
const FETCHED_KEY_PREFIX: &str = "mcp.tools_fetched_ms:";

/// The `kv_meta` key prefix of the token a list was listed with ([`auth_context`]); the id
/// follows.
const AUTH_KEY_PREFIX: &str = "mcp.tools_auth:";

/// Most servers remembered as changed (the server list holds at most this many in practice).
const MAX_CHANGED_SERVERS: usize = 64;

/// Servers whose background refresh is running (one at a time per server).
static REFRESHING: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(|| Mutex::new(HashSet::new()));

/// Servers that reported a changed tool list since they were last listed.
static CHANGED: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(|| Mutex::new(HashSet::new()));

/// Process-local 256-bit cryptographic salt keying [`auth_context`].
/// Fails closed if the OS CSPRNG is unavailable.
static AUTH_CONTEXT_KEY: LazyLock<BistreResult<zeroize::Zeroizing<[u8; 32]>>> =
    LazyLock::new(|| {
        bistre_crypto::VaultKey::generate().map(|key| zeroize::Zeroizing::new(*key.as_bytes()))
    });

fn auth_context_with_key(
    key: &BistreResult<zeroize::Zeroizing<[u8; 32]>>,
    bearer: Option<&str>,
) -> BistreResult<String> {
    let Some(token) = bearer.map(str::trim).filter(|t| !t.is_empty()) else {
        return Ok(String::new());
    };
    let key = key.as_ref().map_err(Clone::clone)?;
    Ok(blake3::keyed_hash(key, token.as_bytes())
        .to_hex()
        .to_string())
}

/// The authorization context of `bearer`: a keyed BLAKE3 MAC of the token using a process-local
/// 256-bit OS CSPRNG key (never the raw token or an unsalted hash), empty for none.
/// Fails closed if the OS CSPRNG was unavailable when initializing the key.
pub(crate) fn auth_context(bearer: Option<&str>) -> BistreResult<String> {
    auth_context_with_key(&AUTH_CONTEXT_KEY, bearer)
}

/// Resolves the effective static bearer token string for auth-context fingerprinting and listen
/// streams.
pub(crate) fn effective_bearer_token(
    _vault: &LocalSecretVault,
    _server_id: &str,
    static_bearer: Option<&str>,
) -> Option<String> {
    static_bearer
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .map(str::to_owned)
}

/// Records that `server_id`'s tool list changed; the next send lists it again.
pub(crate) fn note_list_changed(server_id: &str) {
    let mut changed = lock_or_recover(&CHANGED, "mcp_changed");
    if changed.len() < MAX_CHANGED_SERVERS || changed.contains(server_id) {
        changed.insert(server_id.to_owned());
    } else {
        tracing::warn!(server = %server_id, "too many changed mcp servers; waiting for ttl");
    }
}

/// Whether `server_id` reported a change it was not listed again after.
pub(crate) fn list_changed(server_id: &str) -> bool {
    lock_or_recover(&CHANGED, "mcp_changed").contains(server_id)
}

/// Caches `tools` as `server_id`'s list, listed at `now_ms` with the token whose
/// [`auth_context`] is `auth`; a failed write is logged and the previous list stays.
pub(crate) fn store_tools(
    storage: &StorageHandle,
    server_id: &str,
    tools: &[McpDiscoveredTool],
    now_ms: i64,
    auth: &str,
) {
    let Some(json) = crate::events::ok_or_log(serde_json::to_string(tools), |err| {
        tracing::warn!(%err, "failed to encode mcp tools for the cache");
    }) else {
        return;
    };
    let written = storage
        .set_kv_meta(format!("mcp.tools_cache:{server_id}"), json)
        .and_then(|()| {
            storage.set_kv_meta(
                format!("{FETCHED_KEY_PREFIX}{server_id}"),
                now_ms.to_string(),
            )
        })
        .and_then(|()| {
            storage.set_kv_meta(format!("{AUTH_KEY_PREFIX}{server_id}"), auth.to_owned())
        });
    if crate::events::ok_or_warn(written, "failed to cache mcp tools").is_some() {
        lock_or_recover(&CHANGED, "mcp_changed").remove(server_id);
    }
}

/// Whether a list fetched at `fetched_ms` (unknown for a list cached before times were kept)
/// is past its shortest `ttlMs` at `now_ms`.
fn is_stale(tools: &[McpDiscoveredTool], fetched_ms: Option<i64>, now_ms: i64) -> bool {
    let Some(ttl) = tools.iter().filter_map(|t| t.cache_ttl_ms).min() else {
        return false;
    };
    fetched_ms.is_none_or(|at| now_ms.saturating_sub(at) >= i64::try_from(ttl).unwrap_or(i64::MAX))
}

/// Whether a private list was listed with a token other than the one whose context is `auth`
/// (a list whose token is unknown or unreadable counts as another token).
fn listed_for_another_token(
    storage: &StorageHandle,
    server_id: &str,
    tools: &[McpDiscoveredTool],
    auth: &str,
) -> bool {
    if !tools.iter().any(|t| t.cache_private) {
        return false;
    }
    crate::events::ok_or_warn(
        storage.get_kv_meta(&format!("{AUTH_KEY_PREFIX}{server_id}")),
        "mcp list token unreadable; relisting",
    )
    .is_none_or(|stored| stored.as_deref() != Some(auth))
}

fn fetched_ms(storage: &StorageHandle, server_id: &str) -> Option<i64> {
    let raw = crate::events::ok_or_warn(
        storage.get_kv_meta(&format!("{FETCHED_KEY_PREFIX}{server_id}")),
        "mcp list time unreadable; treated as old",
    )??;
    crate::events::ok_or_log(raw.parse(), |_| {
        tracing::warn!("mcp list time malformed; treated as old");
    })
}

/// Lists `server`'s tools again in the background, resolving vault-sealed stdio env and OAuth
/// 2.1 / Bearer credentials, unless a refresh of `server` is already running.
pub(crate) fn spawn_refresh(
    storage: Arc<StorageHandle>,
    vault: Arc<LocalSecretVault>,
    transport: McpHttpTransport,
    server: McpServerConfig,
    bearer: Option<String>,
) {
    if !lock_or_recover(&REFRESHING, "mcp_refreshing").insert(server.id.clone()) {
        return;
    }
    crate::task_spawn::spawn_erased(async move {
        match crate::mcp::discover_mcp_server_with_vault(&transport, &server, &vault).await {
            Ok(report) => {
                let eff = effective_bearer_token(&vault, &server.id, bearer.as_deref());
                match auth_context(eff.as_deref()) {
                    Ok(auth) => store_tools(
                        &storage,
                        &server.id,
                        &report.tools,
                        crate::engine_runs::utc_now_unix_ms(),
                        &auth,
                    ),
                    Err(err) => crate::events::warn_err(
                        &err,
                        "mcp auth_context key unavailable; refusing to cache refreshed tools",
                    ),
                }
            }
            Err(err) => {
                crate::events::warn_err(
                    &err,
                    "mcp tool list refresh failed; the cached list stays",
                );
            }
        }
        lock_or_recover(&REFRESHING, "mcp_refreshing").remove(&server.id);
    });
}

impl InProcessEngine {
    /// Before a send: drops each private list listed with another token, starts a background
    /// relisting of each enabled server whose list is no longer fresh, and keeps the
    /// `subscriptions/listen` streams of the enabled servers open.
    pub(crate) fn refresh_stale_mcp_tools(&self) {
        let now = crate::engine_runs::utc_now_unix_ms();
        let mut listened = Vec::new();
        for server in crate::agent_tools::load_enabled_mcp_servers(&self.storage) {
            let static_bearer = self.load_mcp_bearer(&server.id);
            let bearer = effective_bearer_token(&self.vault, &server.id, static_bearer.as_deref());
            let cached = crate::agent_tools::load_cached_mcp_tools(&self.storage, &server.id);
            let auth = match auth_context(bearer.as_deref()) {
                Ok(auth) => auth,
                Err(err) => {
                    crate::events::warn_err(
                        &err,
                        "mcp auth_context key unavailable; dropping private cached tools",
                    );
                    if cached.iter().any(|t| t.cache_private) {
                        store_tools(&self.storage, &server.id, &[], now, "");
                        note_list_changed(&server.id);
                    }
                    continue;
                }
            };
            let other_token = listed_for_another_token(&self.storage, &server.id, &cached, &auth);
            if other_token {
                // Fail closed: the run must not see tools listed for another token.
                store_tools(&self.storage, &server.id, &[], now, &auth);
                note_list_changed(&server.id);
            }
            let fresh = !other_token
                && !list_changed(&server.id)
                && !is_stale(&cached, fetched_ms(&self.storage, &server.id), now);
            if !fresh {
                spawn_refresh(
                    Arc::clone(&self.storage),
                    Arc::clone(&self.vault),
                    self.mcp_http().clone(),
                    server.clone(),
                    static_bearer,
                );
            }
            listened.push((server, bearer));
        }
        if listened.is_empty() {
            crate::mcp_listen::stop_all();
        } else {
            crate::mcp_listen::keep_listening(
                &self.storage,
                &self.vault,
                self.mcp_http(),
                listened,
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tool(ttl: Option<u64>, private: bool) -> McpDiscoveredTool {
        McpDiscoveredTool {
            server_id: "s".to_owned(),
            name: "t".to_owned(),
            description: String::new(),
            input_schema: serde_json::json!({ "type": "object" }),
            cache_ttl_ms: ttl,
            cache_private: private,
        }
    }

    #[test]
    fn a_list_expires_at_its_shortest_ttl() {
        let tools = [
            tool(Some(60_000), false),
            tool(Some(5_000), false),
            tool(None, false),
        ];
        assert!(!is_stale(&tools, Some(1_000), 5_999));
        assert!(is_stale(&tools, Some(1_000), 6_000));
        assert!(is_stale(&tools, None, 0));
        assert!(!is_stale(&[tool(None, false)], None, i64::MAX));
    }

    #[test]
    fn a_private_list_holds_only_for_its_token() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("t.sqlite"))?;
        let first = auth_context(Some("token-a"))?;
        assert_ne!(first, auth_context(Some("token-b"))?);
        assert_eq!(auth_context(Some("  "))?, "");
        assert!(!first.contains("token-a"));
        store_tools(&storage, "s", &[tool(None, true)], 1, &first);
        let cached = crate::agent_tools::load_cached_mcp_tools(&storage, "s");
        assert!(!listed_for_another_token(&storage, "s", &cached, &first));
        let second = auth_context(Some("token-b"))?;
        assert!(listed_for_another_token(&storage, "s", &cached, &second));
        assert!(!listed_for_another_token(
            &storage,
            "s",
            &[tool(None, false)],
            &second
        ));
        Ok(())
    }

    #[test]
    fn auth_context_fails_closed_when_csprng_key_unavailable() {
        let failed = Err(bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::InternalError,
            "csprng_failed",
        ));
        let err = auth_context_with_key(&failed, Some("token-a")).err();
        assert_eq!(
            err.as_ref().and_then(|e| e.detail_code.as_deref()),
            Some("csprng_failed")
        );
        assert_eq!(
            auth_context_with_key(&failed, Some("   ")),
            Ok(String::new())
        );

        let src = include_str!("mcp_refresh.rs");
        let prod_end = src.find("#[cfg(test)]").unwrap_or(src.len());
        let prod = src.get(..prod_end).unwrap_or("");
        assert!(!prod.contains("Uuid::now_v7"));
        assert!(!prod.contains("process::id"));
        assert!(!prod.contains("derive_key"));
    }

    #[test]
    fn a_changed_list_stays_changed_until_listed_again() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("t.sqlite"))?;
        note_list_changed("changed-srv");
        assert!(list_changed("changed-srv"));
        store_tools(&storage, "changed-srv", &[], 1, "");
        assert!(!list_changed("changed-srv"));
        Ok(())
    }
}

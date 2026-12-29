//! Per-server HTTP MCP protocol era cache with monotonic generations, init locks, and auth epochs.

use std::collections::{HashMap, HashSet};
use std::hash::BuildHasher;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use bistre_protocol::lock_or_recover;
use tokio::sync::Mutex as AsyncMutex;

use crate::mcp::McpServerConfig;
use crate::mcp::mcp_support::{BoundedLru, keyed_async_lock};
use crate::mcp::mcp_wire::hash_len_prefixed;

/// Most HTTP servers whose era (and legacy session) is remembered at once.
pub(crate) const MAX_HTTP_ERAS: usize = 64;

/// An HTTP server's era, and for a legacy server its open session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HttpEra {
    Modern,
    Legacy {
        session_id: Option<String>,
        protocol_version: String,
    },
}

#[derive(Debug, Clone)]
struct HttpEraEntry {
    server_id: String,
    era: HttpEra,
    generation: u64,
}

/// Result of installing a fresh or renewed HTTP era under `http_init_lock`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InstalledHttpEra {
    pub(crate) generation: u64,
    pub(crate) replaced: Option<HttpEra>,
}

static NEXT_HTTP_ERA_GENERATION: AtomicU64 = AtomicU64::new(1);

fn next_http_era_generation() -> u64 {
    NEXT_HTTP_ERA_GENERATION.fetch_add(1, Ordering::Relaxed)
}

static HTTP_ERAS: LazyLock<Mutex<BoundedLru<HttpEraEntry>>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(MAX_HTTP_ERAS)));

static HTTP_INIT_LOCKS: LazyLock<Mutex<HashMap<String, Arc<AsyncMutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static AUTH_EPOCHS: LazyLock<Mutex<BoundedLru<u64>>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(MAX_HTTP_ERAS)));

/// Current monotonic auth epoch for `server_id` (bumped on token rotation or revocation).
#[must_use]
pub(crate) fn auth_epoch(server_id: &str) -> u64 {
    lock_or_recover(&AUTH_EPOCHS, "mcp_auth_epochs")
        .get(server_id)
        .copied()
        .unwrap_or(0)
}

/// Bumps `server_id`'s auth epoch so cached HTTP eras and listen fingerprints invalidate.
pub(crate) fn bump_auth_epoch(server_id: &str) -> u64 {
    let mut map = lock_or_recover(&AUTH_EPOCHS, "mcp_auth_epochs");
    let next = map.get(server_id).copied().unwrap_or(0).saturating_add(1);
    map.insert(server_id.to_owned(), next);
    next
}

/// Per-key lock serializing concurrent `server/discover` / `initialize` and 404 session renewals.
pub(crate) fn http_init_lock(key: &str) -> Arc<AsyncMutex<()>> {
    keyed_async_lock(&HTTP_INIT_LOCKS, "mcp_http_init_locks", key, MAX_HTTP_ERAS)
}

/// Cache key bound to server id, trimmed URL, and current auth epoch.
#[must_use]
pub(crate) fn http_era_key(server: &McpServerConfig) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"bistre.mcp.http.era.v1\0");
    hash_len_prefixed(&mut hasher, server.id.as_bytes());
    hash_len_prefixed(&mut hasher, server.url.trim().as_bytes());
    hasher.update(&auth_epoch(&server.id).to_le_bytes());
    hasher.finalize().to_hex().to_string()
}

#[must_use]
pub(crate) fn cached_http_era(key: &str) -> Option<HttpEra> {
    cached_http_era_with_generation(key).map(|(era, _)| era)
}

/// Reads the cached HTTP era together with its monotonic generation.
#[must_use]
pub(crate) fn cached_http_era_with_generation(key: &str) -> Option<(HttpEra, u64)> {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .get(key)
        .map(|e| (e.era.clone(), e.generation))
}

/// Installs a freshly opened or renewed `era` for `key` (bound to `server_id`) with a new
/// monotonic generation, returning the new generation and any replaced era for the same key.
pub(crate) fn install_http_era(key: &str, server_id: &str, era: HttpEra) -> InstalledHttpEra {
    let generation = next_http_era_generation();
    let replaced = lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .insert(
            key.to_owned(),
            HttpEraEntry {
                server_id: server_id.to_owned(),
                era,
                generation,
            },
        )
        .map(|prev| prev.era);
    InstalledHttpEra {
        generation,
        replaced,
    }
}

/// Generation-checked update of a cached HTTP era.
///
/// Preserves `expected_generation` when `era` is unchanged, advances the generation when `era`
/// changed (e.g. rotated `Mcp-Session-Id`), and returns `None` if `key` is absent or belongs to
/// a different generation.
#[must_use]
pub(crate) fn update_http_era_if_generation(
    key: &str,
    expected_generation: u64,
    era: HttpEra,
) -> Option<u64> {
    let mut map = lock_or_recover(&HTTP_ERAS, "mcp_http_eras");
    let entry = map.get_mut(key)?;
    if entry.generation != expected_generation {
        return None;
    }
    if entry.era == era {
        return Some(expected_generation);
    }
    let next_generation = next_http_era_generation();
    entry.era = era;
    entry.generation = next_generation;
    Some(next_generation)
}

/// Evicts `key` only when its cached generation matches `expected_generation`.
#[must_use]
pub(crate) fn forget_http_era_if_generation(key: &str, expected_generation: u64) -> bool {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .remove_if(key, |e| e.generation == expected_generation)
        .is_some()
}

fn drain_http_eras(mut pred: impl FnMut(&str, &HttpEraEntry) -> bool) -> Vec<(String, HttpEra)> {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .remove_where(&mut pred)
        .into_iter()
        .map(|(k, e)| (k, e.era))
        .collect()
}

/// Forgets every cached HTTP era belonging to `server_id` (used on token rotation).
pub(crate) fn forget_http_eras_for_server(server_id: &str) -> Vec<(String, HttpEra)> {
    drain_http_eras(|_, e| e.server_id == server_id)
}

/// Forgets the eras of servers whose key is not in `kept` and returns them so legacy sessions close.
pub(crate) fn forget_http_eras_except<S: BuildHasher>(
    kept: Option<&HashSet<String, S>>,
) -> Vec<(String, HttpEra)> {
    drain_http_eras(|k, _| kept.is_none_or(|keep| !keep.contains(k)))
}

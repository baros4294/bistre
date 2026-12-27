//! In-memory and disk-persisted remote file reference cache for provider Files APIs.
//!
//! Async callers use the `*_async` helpers to run filesystem canonicalization, reads, writes,
//! and removals on Tokio's blocking pool via [`crate::off_worker::blocking`]. Sync helpers remain
//! available for already-off-worker cleanup paths and unit tests.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

use bistre_protocol::{ProviderDialect, lock_or_recover};
use serde_json::Value;

const REMOTE_CACHE_VERSION: u32 = 1;
const MAX_REMOTE_CACHE_ENTRIES: usize = 1024;
const MAX_REMOTE_CACHE_DIRS: usize = 16;
const MAX_REMOTE_CACHE_FILE_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone)]
struct CachedRemoteRef {
    reference: String,
    expires_at_ms: u64,
}

#[derive(Debug, Clone)]
struct PersistedRemoteCache {
    version: u32,
    entries: HashMap<String, CachedRemoteRef>,
}

#[derive(Debug, Default)]
struct DirRemoteCache {
    hydrated: bool,
    entries: HashMap<String, CachedRemoteRef>,
}

static REMOTE_FILE_CACHE: LazyLock<Mutex<HashMap<PathBuf, DirRemoteCache>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn cache_dir_key(data_dir: &Path) -> PathBuf {
    std::fs::canonicalize(data_dir).unwrap_or_else(|_| data_dir.to_path_buf())
}

fn cache_file_path(data_dir: &Path) -> PathBuf {
    data_dir.join("remote_files_cache.json")
}

fn read_disk_remote_cache(data_dir: &Path, now: u64) -> HashMap<String, CachedRemoteRef> {
    let raw = match bistre_protocol::read_bounded_to_string(
        &cache_file_path(data_dir),
        MAX_REMOTE_CACHE_FILE_BYTES,
    ) {
        Ok(raw) => raw,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::debug!(error = %err, "remote file cache read failed; rebuilding");
            }
            return HashMap::new();
        }
    };
    let parsed = match serde_json::from_str::<Value>(&raw) {
        Ok(v) => v,
        Err(err) => {
            tracing::debug!(error = %err, "remote file cache parse failed; rebuilding");
            return HashMap::new();
        }
    };
    let Some(obj) = parsed.as_object() else {
        return HashMap::new();
    };
    let ver = obj.get("version").and_then(Value::as_u64);
    if ver != Some(u64::from(REMOTE_CACHE_VERSION)) {
        return HashMap::new();
    }
    let Some(entries) = obj.get("entries").and_then(Value::as_object) else {
        return HashMap::new();
    };
    let mut out = HashMap::new();
    for (k, v) in entries {
        if let Some(m) = v.as_object()
            && let Some(reference) = m.get("reference").and_then(Value::as_str)
            && let Some(expires_at_ms) = m.get("expires_at_ms").and_then(Value::as_u64)
            && expires_at_ms > now
        {
            out.insert(
                k.clone(),
                CachedRemoteRef {
                    reference: reference.to_owned(),
                    expires_at_ms,
                },
            );
        }
    }
    out
}

fn prune_remote_entries(entries: &mut HashMap<String, CachedRemoteRef>, now: u64) {
    entries.retain(|_, v| v.expires_at_ms > now);
    while entries.len() > MAX_REMOTE_CACHE_ENTRIES
        && let Some(k) = entries
            .iter()
            .min_by_key(|(_, v)| v.expires_at_ms)
            .map(|(k, _)| k.clone())
    {
        entries.remove(&k);
    }
}

fn ensure_dir_cache_hydrated(data_dir: &Path, now: u64) -> PathBuf {
    let dir_key = cache_dir_key(data_dir);
    if lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache")
        .get(&dir_key)
        .is_some_and(|b| b.hydrated)
    {
        return dir_key;
    }
    let disk_entries = read_disk_remote_cache(data_dir, now);
    let mut cache = lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache");
    if cache.len() >= MAX_REMOTE_CACHE_DIRS && !cache.contains_key(&dir_key) {
        cache.clear();
    }
    let bucket = cache.entry(dir_key.clone()).or_default();
    if !bucket.hydrated {
        for (k, v) in disk_entries {
            bucket.entries.entry(k).or_insert(v);
        }
        prune_remote_entries(&mut bucket.entries, now);
        bucket.hydrated = true;
    }
    dir_key
}

fn write_disk_remote_cache(data_dir: &Path, snapshot: &PersistedRemoteCache) {
    let path = cache_file_path(data_dir);
    if snapshot.entries.is_empty() {
        crate::forensic_cleanup::remove_file_if_present(&path, "empty_remote_cache");
        return;
    }
    let entries_map: serde_json::Map<String, Value> = snapshot
        .entries
        .iter()
        .map(|(k, v)| {
            (
                k.clone(),
                serde_json::json!({
                    "reference": v.reference,
                    "expires_at_ms": v.expires_at_ms,
                }),
            )
        })
        .collect();
    let doc = serde_json::json!({
        "version": snapshot.version,
        "entries": entries_map,
    });
    match serde_json::to_vec(&doc) {
        Ok(bytes) => {
            if let Err(err) = bistre_protocol::atomic_write_bytes_private(&path, &bytes) {
                tracing::debug!(error = %err, "write remote cache failed");
            }
        }
        Err(err) => tracing::warn!(%err, "remote file cache not encoded; rebuilt from uploads"),
    }
}

fn mutate_dir_remote_cache(
    data_dir: &Path,
    now: u64,
    mutate: impl FnOnce(&mut HashMap<String, CachedRemoteRef>),
) {
    let dir_key = ensure_dir_cache_hydrated(data_dir, now);
    let snapshot = {
        let mut cache = lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache");
        let bucket = cache.entry(dir_key).or_default();
        bucket.hydrated = true;
        mutate(&mut bucket.entries);
        prune_remote_entries(&mut bucket.entries, now);
        PersistedRemoteCache {
            version: REMOTE_CACHE_VERSION,
            entries: bucket.entries.clone(),
        }
    };
    write_disk_remote_cache(data_dir, &snapshot);
}

fn now_epoch_ms() -> u64 {
    u64::try_from(crate::turn_context::utc_now_unix_ms()).unwrap_or(0)
}

fn store_remote_cache_key_prefix(dialect: ProviderDialect, base: &str, api_key: &str) -> String {
    let hash = crate::replay_policy::blake3_short_hash(api_key);
    format!(
        "{}::{}::{hash}::",
        dialect.as_str(),
        base.trim_end_matches('/')
    )
}

/// Computes an API-key-isolated cache key so multi-key failover never leaks Key A's `file_uri`
/// or `file_id` under Key B (eliminating cross-key 403/404 errors).
pub fn remote_file_cache_key(
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
    blake3_hex: &str,
) -> String {
    format!(
        "{}{blake3_hex}",
        store_remote_cache_key_prefix(dialect, base, api_key)
    )
}

pub(crate) fn lookup_remote_cache(data_dir: &Path, key: &str) -> Option<String> {
    let now = now_epoch_ms();
    let dir_key = ensure_dir_cache_hydrated(data_dir, now);
    lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache")
        .get(&dir_key)
        .and_then(|bucket| bucket.entries.get(key))
        .filter(|entry| entry.expires_at_ms > now)
        .map(|entry| entry.reference.clone())
}

pub(crate) async fn lookup_remote_cache_async(data_dir: &Path, key: &str) -> Option<String> {
    let dir = data_dir.to_path_buf();
    let key = key.to_owned();
    match crate::off_worker::blocking(move || Ok(lookup_remote_cache(&dir, &key))).await {
        Ok(found) => found,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "remote cache lookup task failed");
            None
        }
    }
}

pub(crate) fn store_remote_cache(data_dir: &Path, key: String, reference: String, ttl_ms: u64) {
    let now = now_epoch_ms();
    let entry = CachedRemoteRef {
        reference,
        expires_at_ms: now.saturating_add(ttl_ms),
    };
    mutate_dir_remote_cache(data_dir, now, |e| {
        e.insert(key, entry);
    });
}

pub(crate) async fn store_remote_cache_async(
    data_dir: &Path,
    key: String,
    reference: String,
    ttl_ms: u64,
) {
    let dir = data_dir.to_path_buf();
    if let Err(err) = crate::off_worker::blocking(move || {
        store_remote_cache(&dir, key, reference, ttl_ms);
        Ok(())
    })
    .await
    {
        tracing::warn!(key = err.key.as_key(), "remote cache store task failed");
    }
}

/// Evicts cached remote file references for `(dialect, base, api_key)` (e.g. after expired 404).
pub fn evict_remote_file_cache(
    data_dir: Option<&Path>,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
) {
    let now = now_epoch_ms();
    let prefix = store_remote_cache_key_prefix(dialect, base, api_key);
    if let Some(dir) = data_dir {
        mutate_dir_remote_cache(dir, now, |e| e.retain(|k, _| !k.starts_with(&prefix)));
    } else {
        for bucket in lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache").values_mut() {
            bucket.entries.retain(|k, _| !k.starts_with(&prefix));
        }
    }
}

/// Async off-worker variant of [`evict_remote_file_cache`] for Tokio tasks.
pub(crate) async fn evict_remote_file_cache_async(
    data_dir: Option<&Path>,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
) {
    let prefix = store_remote_cache_key_prefix(dialect, base, api_key);
    if let Some(dir) = data_dir {
        let dir = dir.to_path_buf();
        if let Err(err) = crate::off_worker::blocking(move || {
            let now = now_epoch_ms();
            mutate_dir_remote_cache(&dir, now, |e| e.retain(|k, _| !k.starts_with(&prefix)));
            Ok(())
        })
        .await
        {
            tracing::warn!(key = err.key.as_key(), "remote cache evict task failed");
        }
    } else {
        for bucket in lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache").values_mut() {
            bucket.entries.retain(|k, _| !k.starts_with(&prefix));
        }
    }
}

/// Removes all cached remote file references for `data_dir` in memory and on disk.
pub(crate) fn clear_remote_file_cache(data_dir: &Path) {
    lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache").remove(&cache_dir_key(data_dir));
    crate::forensic_cleanup::remove_file_if_present(&cache_file_path(data_dir), "remote_cache");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn oversized_remote_cache_file_fails_closed_empty() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let bloated = vec![b' '; MAX_REMOTE_CACHE_FILE_BYTES + 64];
        bistre_protocol::atomic_write_bytes(&cache_file_path(dir.path()), &bloated)?;
        let entries = read_disk_remote_cache(dir.path(), 0);
        assert!(entries.is_empty());
        Ok(())
    }
}

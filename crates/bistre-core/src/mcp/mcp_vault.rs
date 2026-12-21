//! Secret vault storage for per-server MCP stdio environment variables and OAuth 2.1 tokens
//! (`A-001`): keeps every secret value out of plaintext SQLite `kv_meta`, storing only sorted
//! key names on `McpServerConfig` and hashing resolved env maps with BLAKE3 for session
//! fingerprinting.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::{Deserialize, Serialize};

use crate::mcp::McpServerConfig;
use crate::process_util::is_blocked_overlay_env_key;

/// Maximum environment variable key length accepted for stdio overlays.
const MAX_ENV_KEY_BYTES: usize = 128;
/// Maximum environment variable value length stored per key in the vault (`16 KiB`).
const MAX_ENV_VALUE_BYTES: usize = 16 * 1024;
/// Maximum environment variable keys persisted per MCP server.
const MAX_ENV_KEYS_PER_SERVER: usize = 64;

/// Vault key for one stdio MCP server environment variable (`mcp_env:{server_id}:{key}`).
#[must_use]
pub(crate) fn env_vault_key(server_id: &str, env_key: &str) -> String {
    format!("mcp_env:{server_id}:{env_key}")
}

/// Vault key for one HTTP MCP server's OAuth 2.1 token set (`mcp_oauth:{server_id}`).
#[must_use]
pub(crate) fn oauth_vault_key(server_id: &str) -> String {
    format!("mcp_oauth:{server_id}")
}

/// Vault-persisted OAuth 2.1 token set bound to one MCP server's canonical resource URI.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuthTokenSet {
    pub access_token: String,
    #[serde(default)]
    pub refresh_token: Option<String>,
    #[serde(default = "default_bearer_type")]
    pub token_type: String,
    #[serde(default)]
    pub expires_at_unix_ms: Option<i64>,
    #[serde(default)]
    pub scope: Option<String>,
    pub resource: String,
    pub issuer: String,
    pub token_endpoint: String,
    pub client_id: String,
}

pub(crate) fn default_bearer_type() -> String {
    "Bearer".to_owned()
}

impl fmt::Debug for OAuthTokenSet {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OAuthTokenSet")
            .field("access_token", &"[REDACTED]")
            .field(
                "refresh_token",
                &self.refresh_token.as_ref().map(|_| "[REDACTED]"),
            )
            .field("token_type", &self.token_type)
            .field("expires_at_unix_ms", &self.expires_at_unix_ms)
            .field("scope", &self.scope)
            .field("resource", &self.resource)
            .field("issuer", &self.issuer)
            .field("token_endpoint", &self.token_endpoint)
            .field("client_id", &self.client_id)
            .finish()
    }
}

impl OAuthTokenSet {
    /// Whether this token is expired (or within `skew_ms` of expiring) at `now_unix_ms`.
    #[must_use]
    pub fn is_expired(&self, now_unix_ms: i64, skew_ms: i64) -> bool {
        self.expires_at_unix_ms
            .is_some_and(|exp| now_unix_ms.saturating_add(skew_ms) >= exp)
    }
}

/// Persists `tokens` sealed inside `LocalSecretVault` under `mcp_oauth:{server_id}` (`A-001`),
/// clearing any stale static `mcp_bearer:{server_id}` so OAuth 2.1 tokens take precedence (`R2-E8`).
pub fn save_oauth_tokens(
    vault: &LocalSecretVault,
    server_id: &str,
    tokens: &OAuthTokenSet,
) -> BistreResult<()> {
    let encoded = serde_json::to_vec(tokens).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_oauth_serialize")
    })?;
    vault.put(&oauth_vault_key(server_id), &encoded)?;
    vault.delete(&crate::mcp::bearer_vault_key(server_id))
}

/// Loads `server_id`'s OAuth 2.1 token set from `LocalSecretVault`.
pub fn load_oauth_tokens(
    vault: &LocalSecretVault,
    server_id: &str,
) -> BistreResult<Option<OAuthTokenSet>> {
    let Some(bytes) = vault.get(&oauth_vault_key(server_id))? else {
        return Ok(None);
    };
    let tokens: OAuthTokenSet = serde_json::from_slice(&bytes).map_err(|_| {
        BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "mcp_oauth_vault_corrupt",
        )
    })?;
    Ok(Some(tokens))
}

/// Deletes `server_id`'s OAuth 2.1 token set from `LocalSecretVault`.
pub fn delete_oauth_tokens(vault: &LocalSecretVault, server_id: &str) -> BistreResult<()> {
    vault.delete(&oauth_vault_key(server_id))
}

/// Validates a user-configured stdio env key name (rejects loader/interpreter injection and
/// internal `BISTRE_*` keys via [`is_blocked_overlay_env_key`]).
pub(crate) fn validate_env_key(raw: &str) -> BistreResult<&str> {
    let key = raw.trim();
    if key.is_empty()
        || key.len() > MAX_ENV_KEY_BYTES
        || is_blocked_overlay_env_key(key)
        || key.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "mcp_env_key_invalid",
        ));
    }
    Ok(key)
}

/// Stores or removes one stdio environment variable in `LocalSecretVault`. Returns `true` when
/// stored and `false` when deleted (empty value).
pub(crate) fn set_server_env_secret(
    vault: &LocalSecretVault,
    server_id: &str,
    raw_key: &str,
    value: &str,
) -> BistreResult<bool> {
    let key = validate_env_key(raw_key)?;
    if value.contains('\0') || value.len() > MAX_ENV_VALUE_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "mcp_env_value_invalid",
        ));
    }
    let vkey = env_vault_key(server_id, key);
    if value.is_empty() {
        vault.delete(&vkey)?;
        return Ok(false);
    }
    vault.put(&vkey, value.as_bytes())?;
    Ok(true)
}

/// Resolves the effective Stage-2 stdio environment map for `server` from legacy inline `env`
/// entries overlaid with vault-sealed entries listed in `server.env_secret_keys` (`A-001`).
/// Blocked keys (`LD_*`, `DYLD_*`, `NODE_OPTIONS`, `PYTHONPATH`, `BISTRE_*`, etc.) are always
/// dropped fail-closed.
#[must_use]
pub(crate) fn resolve_stdio_env(
    server: &McpServerConfig,
    vault: Option<&LocalSecretVault>,
) -> BTreeMap<String, String> {
    let mut resolved = BTreeMap::new();
    for (k, v) in &server.env {
        if !is_blocked_overlay_env_key(k) && !v.contains('\0') {
            resolved.insert(k.clone(), v.clone());
        }
    }
    let Some(vault) = vault else {
        return resolved;
    };
    for raw_key in server.env_secret_keys.iter().take(MAX_ENV_KEYS_PER_SERVER) {
        let Ok(key) = validate_env_key(raw_key) else {
            continue;
        };
        let vkey = env_vault_key(&server.id, key);
        match vault.get(&vkey) {
            Ok(Some(bytes)) => match String::from_utf8(bytes.to_vec()) {
                Ok(val) if !val.contains('\0') => {
                    resolved.insert(key.to_owned(), val);
                }
                Ok(_) => {
                    tracing::warn!(server = %server.id, key, "mcp env vault value contains nul");
                }
                Err(err) => {
                    tracing::warn!(%err, server = %server.id, key, "mcp env vault utf8 decode failed");
                }
            },
            Ok(None) => {}
            Err(err) => tracing::warn!(
                key = err.key.as_key(),
                server = %server.id,
                env_key = key,
                "mcp env vault lookup failed"
            ),
        }
    }
    resolved
}

/// Migrates any inline `server.env` entries into `LocalSecretVault`, updates sorted deduped
/// `server.env_secret_keys`, clears plaintext `server.env` before SQLite persistence, and deletes
/// orphaned env keys removed from previously stored servers (`A-001`).
pub(crate) fn seal_mcp_server_envs(
    servers: &mut [McpServerConfig],
    previous: &[McpServerConfig],
    vault: &LocalSecretVault,
) -> BistreResult<()> {
    let mut kept_pairs: BTreeSet<(String, String)> = BTreeSet::new();
    for srv in servers.iter_mut() {
        let mut keys: BTreeSet<String> = srv
            .env_secret_keys
            .iter()
            .filter_map(|k| match validate_env_key(k) {
                Ok(valid) => Some(valid.to_owned()),
                Err(_) => None,
            })
            .take(MAX_ENV_KEYS_PER_SERVER)
            .collect();
        let inline = std::mem::take(&mut srv.env);
        for (raw_k, val) in inline {
            let Ok(k) = validate_env_key(&raw_k) else {
                tracing::warn!(server = %srv.id, key = %raw_k, "dropped blocked mcp env key");
                continue;
            };
            if keys.len() >= MAX_ENV_KEYS_PER_SERVER && !keys.contains(k) {
                tracing::warn!(server = %srv.id, "mcp env key limit reached");
                break;
            }
            if set_server_env_secret(vault, &srv.id, k, &val)? {
                keys.insert(k.to_owned());
            } else {
                keys.remove(k);
            }
        }
        for k in &keys {
            kept_pairs.insert((srv.id.clone(), k.clone()));
        }
        srv.env_secret_keys = keys.into_iter().collect();
    }
    for old in previous {
        for old_key in old.env_secret_keys.iter().chain(old.env.keys()) {
            let Ok(valid) = validate_env_key(old_key) else {
                continue;
            };
            if !kept_pairs.contains(&(old.id.clone(), valid.to_owned()))
                && let Err(err) = vault.delete(&env_vault_key(&old.id, valid))
            {
                tracing::warn!(
                    key = err.key.as_key(),
                    server = %old.id,
                    env_key = valid,
                    "failed to delete removed mcp env secret"
                );
            }
        }
    }
    Ok(())
}

/// Computes a deterministic domain-separated BLAKE3 hex digest of sorted `(key, value)` env
/// entries so `stdio_session_fingerprint` detects secret rotations without storing plaintext
/// secrets in memory (`A-001`).
#[must_use]
pub(crate) fn env_digest_hex(env: &BTreeMap<String, String>) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"bistre.mcp.stdio.env.v1\0");
    for (k, v) in env {
        hasher.update(&u64::try_from(k.len()).unwrap_or(u64::MAX).to_le_bytes());
        hasher.update(k.as_bytes());
        hasher.update(&u64::try_from(v.len()).unwrap_or(u64::MAX).to_le_bytes());
        hasher.update(v.as_bytes());
    }
    hasher.finalize().to_hex().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_crypto::VaultKey;
    use tempfile::tempdir;

    #[test]
    fn seal_moves_stdio_env_into_vault_and_digest_never_exposes_plaintext()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let vault = LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
        let mut servers = vec![McpServerConfig {
            id: "srv-env".to_owned(),
            name: "Env Server".to_owned(),
            transport: "stdio".to_owned(),
            command: "npx".to_owned(),
            args: Vec::new(),
            url: String::new(),
            enabled: true,
            env: BTreeMap::from([
                ("API_SECRET".to_owned(), "super-secret-value-99".to_owned()),
                ("LD_PRELOAD".to_owned(), "/tmp/evil.so".to_owned()),
            ]),
            env_secret_keys: Vec::new(),
            auth_mode: String::new(),
        }];
        seal_mcp_server_envs(&mut servers, &[], &vault)?;
        let srv = servers.first().ok_or("missing server")?;
        assert!(
            srv.env.is_empty(),
            "plaintext env must be cleared before sqlite save"
        );
        assert_eq!(srv.env_secret_keys, vec!["API_SECRET".to_owned()]);
        let resolved = resolve_stdio_env(srv, Some(&vault));
        assert_eq!(
            resolved.get("API_SECRET").map(String::as_str),
            Some("super-secret-value-99")
        );
        assert!(!resolved.contains_key("LD_PRELOAD"));
        let digest = env_digest_hex(&resolved);
        assert!(!digest.contains("super-secret-value-99"));
        assert_eq!(digest.len(), 64);

        // Removing the key deletes its vault entry cleanly.
        let prev = servers.clone();
        if let Some(first) = servers.first_mut() {
            first.env_secret_keys.clear();
        }
        seal_mcp_server_envs(&mut servers, &prev, &vault)?;
        assert!(!vault.contains(&env_vault_key("srv-env", "API_SECRET"))?);
        Ok(())
    }
}

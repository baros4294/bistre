//! Engine-level MCP lifecycle helpers: vault-sealed `agent.mcp_servers` persistence (`A-001`),
//! immediate session/listener revocation on token rotation (`A-134`), stdio env secret updates,
//! and strict credential scrubbing for portable settings exports (`A-001`).

use std::collections::{BTreeSet, HashMap, HashSet};

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_storage::StorageHandle;

use crate::catalog::settings_import_guard::scrub_exported_mcp_server;
use crate::mcp::mcp_vault::{seal_mcp_server_envs, set_server_env_secret, validate_env_key};
use crate::mcp::oauth::delete_oauth_tokens;
use crate::mcp::{MAX_MCP_TOKEN_BYTES, McpHttpTransport, McpServerConfig, bearer_vault_key};
use crate::mcp_era::{
    HttpEra, bump_auth_epoch, forget_http_eras_except, forget_http_eras_for_server, http_era_key,
};
use crate::process_util::is_blocked_overlay_env_key;

/// Long CLI flags (case-insensitive) whose value argument must be redacted on export (`A-001`).
const SECRET_LONG_FLAGS: &[&str] = &[
    "--token",
    "--api-key",
    "--apikey",
    "--password",
    "--passwd",
    "--passphrase",
    "--secret",
    "--client-secret",
    "--access-token",
    "--refresh-token",
    "--auth",
    "--auth-token",
    "--authorization",
    "--bearer",
    "--header",
    "--env",
    "--key",
    "--private-key",
    "--pat",
    "--cookie",
];

/// Short CLI flags (case-sensitive) whose value argument must be redacted on export (`A-001`).
const SECRET_SHORT_FLAGS: &[&str] = &["-k", "-p", "-e", "-H"];

fn is_sensitive_key_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    [
        "key",
        "token",
        "secret",
        "auth",
        "password",
        "passwd",
        "passphrase",
        "cookie",
        "bearer",
        "sig",
        "pat",
        "cred",
    ]
    .iter()
    .any(|tok| lower.contains(tok))
}

fn is_env_assignment_key(lhs: &str) -> bool {
    !lhs.is_empty()
        && lhs.len() <= 128
        && !lhs.starts_with('-')
        && lhs.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
        && (is_sensitive_key_name(lhs)
            || lhs
                .chars()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_'))
}

fn scrub_url_arg(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        return None;
    }
    let Ok(mut parsed) = reqwest::Url::parse(trimmed) else {
        return None;
    };
    let mut changed = false;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        if parsed.set_username("redacted").is_err() || parsed.set_password(None).is_err() {
            return Some("[REDACTED]".to_owned());
        }
        changed = true;
    }
    if parsed.query().is_some() {
        let orig_count = parsed.query_pairs().count();
        let pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .filter(|(k, _)| !is_sensitive_key_name(k))
            .map(|(k, v)| (k.into_owned(), v.into_owned()))
            .collect();
        if pairs.len() != orig_count {
            parsed.query_pairs_mut().clear().extend_pairs(pairs);
            changed = true;
        }
    }
    changed.then(|| parsed.to_string())
}

fn scrub_cli_arg(arg: &str) -> (String, bool) {
    let lower = arg.to_ascii_lowercase();
    if SECRET_SHORT_FLAGS.contains(&arg) || SECRET_LONG_FLAGS.contains(&lower.as_str()) {
        return (arg.to_owned(), true);
    }
    if let Some((flag, _val)) = arg.split_once('=') {
        let flag_lower = flag.to_ascii_lowercase();
        if SECRET_SHORT_FLAGS.contains(&flag)
            || SECRET_LONG_FLAGS.contains(&flag_lower.as_str())
            || is_env_assignment_key(flag)
        {
            return (format!("{flag}=[REDACTED]"), false);
        }
    }
    if lower.contains("bearer ") || lower.contains("basic ") || lower.starts_with("authorization:")
    {
        return ("[REDACTED]".to_owned(), false);
    }
    if let Some(scrubbed) = scrub_url_arg(arg) {
        return (scrubbed, false);
    }
    (arg.to_owned(), false)
}

/// Scrubs ALL stdio `env` values, blocked env keys, URL credentials, and CLI secret flags
/// (`--token`, `--api-key`, `--password`, `KEY=VALUE`, `-H`, etc.) before portable settings
/// export (`A-001`).
#[must_use]
pub(crate) fn scrub_mcp_server_for_export(srv: McpServerConfig) -> McpServerConfig {
    let mut clean = scrub_exported_mcp_server(srv);
    clean.env.clear();
    clean
        .env_secret_keys
        .retain(|k| !is_blocked_overlay_env_key(k));
    let mut redact_next = false;
    for arg in &mut clean.args {
        if redact_next {
            "[REDACTED]".clone_into(arg);
            redact_next = false;
            continue;
        }
        let (next, redact_following) = scrub_cli_arg(arg);
        *arg = next;
        redact_next = redact_following;
    }
    clean
}

fn read_stored_servers(storage: &StorageHandle) -> Vec<McpServerConfig> {
    match storage.get_kv_meta("agent.mcp_servers") {
        Ok(Some(raw)) => match serde_json::from_str::<Vec<McpServerConfig>>(&raw) {
            Ok(servers) => servers,
            Err(err) => {
                tracing::warn!(%err, "stored mcp server list unreadable");
                Vec::new()
            }
        },
        Ok(None) => Vec::new(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "stored mcp server list unreadable");
            Vec::new()
        }
    }
}

fn read_bearer_from_vault(vault: &LocalSecretVault, server_id: &str) -> Option<String> {
    match vault.get(&bearer_vault_key(server_id)) {
        Ok(Some(bytes)) => match String::from_utf8(bytes.to_vec()) {
            Ok(tok) if !tok.trim().is_empty() => Some(tok),
            Ok(_) => None,
            Err(err) => {
                tracing::warn!(%err, server = %server_id, "mcp bearer utf8 decode failed");
                None
            }
        },
        Ok(None) => None,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                server = %server_id,
                "mcp bearer vault read failed"
            );
            None
        }
    }
}

fn spawn_close_legacy_session(
    transport: &McpHttpTransport,
    server: McpServerConfig,
    bearer: Option<String>,
    era: HttpEra,
) {
    if !matches!(
        era,
        HttpEra::Legacy {
            session_id: Some(_),
            ..
        }
    ) {
        return;
    }
    let Ok(runtime) = tokio::runtime::Handle::try_current() else {
        return;
    };
    let transport = transport.clone();
    runtime.spawn(async move {
        crate::mcp::close_http_session(&transport, &server, bearer.as_deref(), era).await;
    });
}

/// Rotates or clears `server_id`'s bearer token in the vault, bumps its auth epoch, stops its
/// listen stream, invalidates cached HTTP eras, and closes active legacy HTTP sessions using the
/// revoked bearer token (`A-134`).
pub(crate) fn rotate_mcp_token(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    transport: &McpHttpTransport,
    server_id: &str,
    token: &str,
) -> BistreResult<()> {
    let old_bearer = crate::mcp_refresh::effective_bearer_token(
        vault,
        server_id,
        read_bearer_from_vault(vault, server_id).as_deref(),
    );
    let key = bearer_vault_key(server_id);
    let clean = crate::credentials::sanitize_secret(token);
    if clean.is_empty() {
        vault.delete(&key)?;
        delete_oauth_tokens(vault, server_id)?;
    } else {
        if clean.len() > MAX_MCP_TOKEN_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "mcp_token_too_long",
            ));
        }
        vault.put(&key, clean.as_bytes())?;
    }
    bump_auth_epoch(server_id);
    crate::mcp_listen::stop_for_server(server_id);
    crate::mcp_refresh::note_list_changed(server_id);
    let dropped = forget_http_eras_for_server(server_id);
    if !dropped.is_empty()
        && let Some(server) = read_stored_servers(storage)
            .into_iter()
            .find(|s| s.id == server_id)
    {
        for (_, era) in dropped {
            spawn_close_legacy_session(transport, server.clone(), old_bearer.clone(), era);
        }
    }
    Ok(())
}

fn url_origin(url: &str) -> Option<(String, String, Option<u16>)> {
    let Ok(parsed) = reqwest::Url::parse(url.trim()) else {
        return None;
    };
    let host = parsed.host_str()?.to_ascii_lowercase();
    Some((
        parsed.scheme().to_ascii_lowercase(),
        host,
        parsed.port_or_known_default(),
    ))
}

fn close_dropped_eras(
    previous: &[McpServerConfig],
    kept: Option<&HashSet<String>>,
    vault: &LocalSecretVault,
    transport: &McpHttpTransport,
) {
    for (era_key, era) in forget_http_eras_except(kept) {
        let Some(server) = previous
            .iter()
            .find(|s| http_era_key(s) == era_key)
            .cloned()
        else {
            continue;
        };
        let bearer = crate::mcp_refresh::effective_bearer_token(
            vault,
            &server.id,
            read_bearer_from_vault(vault, &server.id).as_deref(),
        );
        spawn_close_legacy_session(transport, server, bearer, era);
    }
}

type ServerOrigin = (String, String, Option<u16>);

fn forget_dropped_server_tokens(
    previous: &[McpServerConfig],
    next: &[McpServerConfig],
    vault: &LocalSecretVault,
) {
    let kept_origins: HashMap<&str, Option<ServerOrigin>> = next
        .iter()
        .map(|s| (s.id.as_str(), url_origin(&s.url)))
        .collect();
    for server in previous {
        let keep_token = kept_origins
            .get(server.id.as_str())
            .is_some_and(|next_origin| *next_origin == url_origin(&server.url));
        if keep_token {
            continue;
        }
        if let Err(err) = vault.delete(&bearer_vault_key(&server.id)) {
            tracing::warn!(key = err.key.as_key(), server = %server.id, "mcp token not removed");
        }
        if let Err(err) = delete_oauth_tokens(vault, &server.id) {
            tracing::warn!(key = err.key.as_key(), server = %server.id, "mcp oauth token not removed");
        }
    }
}

/// Prepares an `agent.mcp_servers` write: stops stdio/listen sessions, closes dropped HTTP
/// sessions, deletes bearer & OAuth tokens for removed/re-targeted servers, seals inline stdio
/// `env` secrets into `LocalSecretVault`, and returns the sanitized JSON for SQLite (`A-001`).
pub(crate) fn prepare_mcp_servers_kv_write(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    transport: &McpHttpTransport,
    next_raw: String,
) -> BistreResult<String> {
    crate::mcp_stdio::close_all_stdio_sessions();
    crate::mcp_listen::stop_all();
    let previous = read_stored_servers(storage);
    let mut next_servers = match serde_json::from_str::<Vec<McpServerConfig>>(&next_raw) {
        Ok(servers) => servers,
        Err(err) => {
            tracing::warn!(%err, "new mcp server list unreadable; closing all sessions");
            close_dropped_eras(&previous, None, vault, transport);
            return Ok(next_raw);
        }
    };
    let kept_eras: HashSet<String> = next_servers.iter().map(http_era_key).collect();
    close_dropped_eras(&previous, Some(&kept_eras), vault, transport);
    forget_dropped_server_tokens(&previous, &next_servers, vault);
    seal_mcp_server_envs(&mut next_servers, &previous, vault)?;
    serde_json::to_string(&next_servers).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "serialize_mcp_servers")
    })
}

/// Stores or removes one stdio environment secret in `LocalSecretVault`, updates
/// `env_secret_keys` on `server_id` in `agent.mcp_servers`, and closes any live stdio session
/// for `server_id` (`A-001`).
pub(crate) fn set_mcp_env_var(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    server_id: &str,
    raw_key: &str,
    value: &str,
) -> BistreResult<Vec<String>> {
    let key = validate_env_key(raw_key)?;
    let stored = set_server_env_secret(vault, server_id, key, value)?;
    let mut servers = read_stored_servers(storage);
    let mut updated_keys = Vec::new();
    let mut found = false;
    for srv in &mut servers {
        if srv.id != server_id {
            continue;
        }
        found = true;
        let mut keys: BTreeSet<String> = srv.env_secret_keys.iter().cloned().collect();
        if stored {
            keys.insert(key.to_owned());
        } else {
            keys.remove(key);
        }
        srv.env.clear();
        srv.env_secret_keys = keys.into_iter().collect();
        updated_keys.clone_from(&srv.env_secret_keys);
    }
    if found {
        let encoded = serde_json::to_string(&servers).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "serialize_mcp_servers")
        })?;
        storage.set_kv_meta("agent.mcp_servers".to_owned(), encoded)?;
    }
    crate::mcp_stdio::close_stdio_session(server_id);
    Ok(updated_keys)
}

/// Lists the configured vault-backed stdio env key names (never secret values) for `server_id`.
pub(crate) fn list_mcp_env_keys(storage: &StorageHandle, server_id: &str) -> Vec<String> {
    read_stored_servers(storage)
        .into_iter()
        .find(|s| s.id == server_id)
        .map_or_else(Vec::new, |s| s.env_secret_keys)
}

/// Merges imported MCP servers against currently enabled servers: strips plaintext `env` values
/// and disables any server whose executable config changed (`A-001`).
pub(crate) fn merge_imported_mcp_servers(
    existing: Vec<McpServerConfig>,
    incoming: Vec<McpServerConfig>,
) -> Vec<McpServerConfig> {
    let existing_enabled: HashMap<String, McpServerConfig> = existing
        .into_iter()
        .filter(|s| s.enabled)
        .map(|s| (s.id.clone(), s))
        .collect();
    incoming
        .into_iter()
        .map(|mut srv| {
            srv.env.clear();
            let identical = existing_enabled.get(&srv.id).is_some_and(|cur| {
                cur.transport == srv.transport
                    && cur.command == srv.command
                    && cur.args == srv.args
                    && cur.url == srv.url
                    && cur.env == srv.env
                    && cur.env_secret_keys == srv.env_secret_keys
                    && cur.auth_mode == srv.auth_mode
            });
            if !identical {
                srv.enabled = false;
            }
            srv
        })
        .collect()
}

impl crate::InProcessEngine {
    /// Runs the interactive 2026 MCP OAuth 2.1 authorization flow (RFC 9728 + RFC 8707 +
    /// RFC 9207 `iss` validation + PKCE `S256` + `127.0.0.1:0` loopback callback) and seals
    /// the issued token set inside `LocalSecretVault` (`D2-5`, `A-001`).
    pub async fn authorize_mcp_server<F>(
        &self,
        server: &McpServerConfig,
        pre_registered_client_id: Option<&str>,
        timeout: std::time::Duration,
        on_authorize_url: F,
    ) -> BistreResult<()>
    where
        F: FnOnce(&str) -> BistreResult<()>,
    {
        use crate::mcp::oauth::{
            await_loopback_oauth_callback, bind_loopback_oauth_callback,
            discover_authorization_server, discover_protected_resource,
            exchange_authorization_code, resolve_client_id, save_oauth_tokens,
            start_authorization_flow,
        };
        let allow_loopback = crate::net::is_loopback_url(&server.url);
        let prm = discover_protected_resource(&self.mcp_http, &server.url, None).await?;
        let issuer = prm.authorization_servers.first().ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_oauth_prm_no_as")
        })?;
        let as_meta = discover_authorization_server(&self.mcp_http, issuer, allow_loopback).await?;
        let client_id = resolve_client_id(&as_meta, pre_registered_client_id, None)?;
        let (listener, redirect_uri) = bind_loopback_oauth_callback().await?;
        let scope = (!prm.scopes_supported.is_empty()).then(|| prm.scopes_supported.join(" "));
        let (auth_url, flow) = start_authorization_flow(
            &server.id,
            &server.url,
            &as_meta,
            &client_id,
            &redirect_uri,
            scope.as_deref(),
        )?;
        on_authorize_url(&auth_url)?;
        let code = await_loopback_oauth_callback(listener, &flow, timeout).await?;
        let now_ms = crate::turn_context::utc_now_unix_ms();
        let tokens = exchange_authorization_code(&self.mcp_http, &flow, &code, now_ms).await?;
        save_oauth_tokens(&self.vault, &server.id, &tokens)?;
        bump_auth_epoch(&server.id);
        Ok(())
    }
}

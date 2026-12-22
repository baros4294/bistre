//! Runtime vault unlock, confirmed archive/reset RPCs, and degraded-vault diagnostics.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use base64::Engine as _;
use bistre_crypto::{LocalSecretVault, VaultKey};
use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DiagnosticKey, EngineEvent, VaultState,
};
use tokio::sync::broadcast;
use zeroize::Zeroizing;

use crate::events::emit;
use crate::{BoxFuture, CORE_VERSION, InProcessEngine};

pub(crate) fn emit_degraded_vault_diagnostic(
    vault: &LocalSecretVault,
    events_tx: &broadcast::Sender<EngineEvent>,
) {
    let (vault_state, vault_detail) = vault.state_detail();
    if vault_state != VaultState::Unlocked {
        tracing::warn!(
            ?vault_state,
            detail = vault_detail.as_deref().unwrap_or(""),
            "local secret vault opened in degraded state"
        );
        emit(
            events_tx,
            EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::CryptoVaultUnavailable,
                detail_code: vault_detail,
            },
        );
    }
}

fn decode_vault_key_base64(key_base64: &str) -> BistreResult<VaultKey> {
    let raw = Zeroizing::new(
        base64::engine::general_purpose::STANDARD
            .decode(key_base64.trim())
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "vault_key_base64")
            })?,
    );
    VaultKey::from_slice(&raw)
}

impl InProcessEngine {
    pub fn health(&self) -> BoxFuture<'_, BistreResult<AppHealthSnapshot>> {
        Box::pin(async move {
            let h = self.storage.health()?;
            let (vault_state, vault_detail) = self.vault.state_detail();
            Ok(AppHealthSnapshot {
                core_version: CORE_VERSION.to_owned(),
                schema_version: h.schema_version,
                wal_mode_active: h.wal_mode_active,
                thread_count: h.thread_count,
                node_count: h.node_count,
                active_runs: self.active_runs.load(Ordering::Relaxed),
                status_key: DiagnosticKey::Ok,
                vault_state,
                vault_detail,
            })
        })
    }

    /// Unlocks a running vault at runtime without restarting the engine or daemon.
    /// Android passes the Keystore-unwrapped key via `key_base64`; Linux passes `None` to trigger
    /// interactive Secret Service / passphrase resolution.
    pub fn unlock_vault(
        &self,
        key_base64: Option<String>,
    ) -> BoxFuture<'_, BistreResult<VaultState>> {
        Box::pin(async move {
            let key = match key_base64 {
                Some(b64) => decode_vault_key_base64(&b64)?,
                None => crate::vault_key::resolve_vault_key_interactive(&self.data_dir).await?,
            };
            let vault = Arc::clone(&self.vault);
            let state = crate::off_worker::blocking(move || vault.unlock(key)).await?;
            emit(
                &self.events_tx,
                EngineEvent::ContextStateInvalidated {
                    thread_id: None,
                    domain: "vault".to_owned(),
                },
            );
            Ok(state)
        })
    }

    /// Archives/quarantines a mismatched or corrupt vault file after explicit user confirmation
    /// (`confirm == true`) and initializes a fresh vault.
    pub fn reset_vault(
        &self,
        confirm: bool,
        key_base64: Option<String>,
    ) -> BoxFuture<'_, BistreResult<VaultState>> {
        Box::pin(async move {
            if !confirm {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "vault_reset_unconfirmed",
                ));
            }
            let explicit_key = key_base64
                .as_deref()
                .map(decode_vault_key_base64)
                .transpose()?;
            let vault = Arc::clone(&self.vault);
            let state =
                crate::off_worker::blocking(move || vault.archive_and_reset(explicit_key)).await?;
            let final_state = if state == VaultState::Locked {
                match crate::vault_key::resolve_vault_key_interactive(&self.data_dir).await {
                    Ok(key) => {
                        let vault = Arc::clone(&self.vault);
                        crate::off_worker::blocking(move || vault.unlock(key)).await?
                    }
                    Err(err) => {
                        tracing::warn!(
                            key = err.key.as_key(),
                            detail = err.detail_code.as_deref().unwrap_or(""),
                            "fresh vault key unavailable after reset"
                        );
                        state
                    }
                }
            } else {
                state
            };
            emit(
                &self.events_tx,
                EngineEvent::ContextStateInvalidated {
                    thread_id: None,
                    domain: "vault".to_owned(),
                },
            );
            Ok(final_state)
        })
    }
}

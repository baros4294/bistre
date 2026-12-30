//! Runtime vault unlock, confirmed archive/reset RPCs, and degraded-vault diagnostics.

use std::sync::atomic::Ordering;

use base64::Engine as _;
use bistre_crypto::VaultKey;
use bistre_protocol::{AppHealthSnapshot, BistreResult, DiagnosticKey, EngineEvent, VaultState};
use tokio::sync::broadcast;
use zeroize::Zeroizing;

use crate::engine::engine_impl::async_methods;
use crate::events::emit;
use crate::tool_spill::err_invalid;
use crate::{BoxFuture, CORE_VERSION, InProcessEngine};

pub(crate) fn emit_degraded_vault_state(
    vault_state: VaultState,
    detail_code: Option<String>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
) {
    if vault_state != VaultState::Unlocked {
        tracing::warn!(
            ?vault_state,
            detail = detail_code.as_deref().unwrap_or(""),
            "local secret vault opened in degraded state"
        );
        crate::events::emit_diag(
            events_tx,
            DiagnosticKey::CryptoVaultUnavailable,
            detail_code,
        );
    }
}

fn emit_vault_invalidated(events_tx: &broadcast::Sender<crate::BroadcastEvent>) {
    emit(
        events_tx,
        EngineEvent::ContextStateInvalidated {
            thread_id: None,
            domain: "vault".to_owned(),
        },
    );
}

fn decode_vault_key_base64(key_base64: &str) -> BistreResult<VaultKey> {
    let raw = Zeroizing::new(
        base64::engine::general_purpose::STANDARD
            .decode(key_base64.trim())
            .map_err(|_| err_invalid("vault_key_base64"))?,
    );
    VaultKey::from_slice(&raw)
}

impl InProcessEngine {
    async_methods! {
        self.health() -> AppHealthSnapshot => { let h = crate::off_worker::off_worker(&self.storage, bistre_storage::StorageHandle::health).await?; let (vault_state, vault_detail) = self.vault_state_detail(); Ok(AppHealthSnapshot { core_version: CORE_VERSION.to_owned(), schema_version: h.schema_version, wal_mode_active: h.wal_mode_active, thread_count: h.thread_count, node_count: h.node_count, active_runs: self.active_runs.load(Ordering::Relaxed), status_key: DiagnosticKey::Ok, vault_state, vault_detail }) };
        self.unlock_vault(key_base64: Option<String>) -> VaultState => {
            let _lifecycle_guard = self.vault_lifecycle_lock.lock().await;
            let key = match key_base64 {
                Some(b64) => decode_vault_key_base64(&b64)?,
                None => crate::vault_key::resolve_vault_key_interactive(&self.data_dir).await?,
            };
            let v = self.vault();
            let st = crate::off_worker::blocking(move || v.unlock(key)).await?;
            emit_vault_invalidated(&self.events_tx);
            Ok(st)
        };
        self.reset_vault(confirm: bool, key_base64: Option<String>) -> VaultState => {
            if !confirm {
                return Err(err_invalid("vault_reset_unconfirmed"));
            }
            let _lifecycle_guard = self.vault_lifecycle_lock.lock().await;
            let explicit_key = key_base64.as_deref().map(decode_vault_key_base64).transpose()?;
            let v = self.vault();
            let mut st = crate::off_worker::blocking(move || v.reset_with_archive(explicit_key)).await?;
            if let VaultState::Locked = st {
                if key_base64.is_none()
                    && std::env::var_os(crate::vault_key::VAULT_PASSPHRASE_ENV)
                        .is_none_or(|v| v.is_empty())
                {
                    let dir = self.data_dir.clone();
                    crate::off_worker::blocking(move || {
                        crate::vault_key::delete_vault_key_blocking(&dir);
                        Ok(())
                    })
                    .await?;
                }
                match crate::vault_key::resolve_vault_key_interactive(&self.data_dir).await {
                    Ok(key) => {
                        let v = self.vault();
                        st = crate::off_worker::blocking(move || v.unlock(key)).await?;
                    }
                    Err(err) => crate::events::warn_err(&err, "fresh vault key unavailable after reset"),
                }
            }
            emit_vault_invalidated(&self.events_tx);
            Ok(st)
        };
    }
}

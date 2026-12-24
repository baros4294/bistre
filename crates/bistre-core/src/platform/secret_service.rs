//! Linux Secret Service (`org.freedesktop.secrets`) vault key resolver over `zbus` v5.
//!
//! Opens a `plain` session over the local user session D-Bus, performs collection/item lock
//! checks, interactive unlock prompts, search, create/replace, read, and delete, and closes
//! the session on completion.

#![cfg(target_os = "linux")]

use std::collections::HashMap;
use std::future::poll_fn;
use std::path::Path;
use std::pin::Pin;
use std::time::Duration;

use bistre_crypto::VaultKey;
use bistre_protocol::BistreResult;
use zbus::{
    export::futures_core::Stream,
    zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value},
};

use super::{VAULT_PASSPHRASE_ENV, canonical_vault_dir_key, vault_err};
use crate::events::{debug_err as debug_vault_err, warn_err as warn_vault_err};

pub(super) const SECRET_SERVICE_OP_TIMEOUT: Duration = Duration::from_millis(1_500);
pub(super) const SECRET_SERVICE_TOTAL_TIMEOUT: Duration = Duration::from_secs(3);
const SECRET_SERVICE_INTERACTIVE_OP_TIMEOUT: Duration = Duration::from_secs(60);
const SECRET_SERVICE_INTERACTIVE_TOTAL_TIMEOUT: Duration = Duration::from_secs(90);
pub(super) const SECRET_SERVICE_TIMEOUT_DETAIL: &str = "secret_service_timeout";

const DEST: &str = "org.freedesktop.secrets";
const SERVICE_PATH: &str = "/org/freedesktop/secrets";
const DEFAULT_COLLECTION: &str = "/org/freedesktop/secrets/aliases/default";
const SERVICE_IFACE: &str = "org.freedesktop.Secret.Service";
const COLLECTION_IFACE: &str = "org.freedesktop.Secret.Collection";
const ITEM_IFACE: &str = "org.freedesktop.Secret.Item";
pub(super) const SECRET_CONTENT_TYPE: &str = "application/octet-stream";

pub(super) type SecretPayload = (OwnedObjectPath, Vec<u8>, Vec<u8>, String);

fn ss_err(msg: &str) -> zbus::Error {
    zbus::Error::Failure(msg.to_owned())
}

pub(super) fn is_prompt_path(path: &str) -> bool {
    !path.is_empty() && path != "/"
}

pub(super) fn parse_prompt_completed(dismissed: bool) -> zbus::Result<()> {
    (!dismissed)
        .then_some(())
        .ok_or_else(|| ss_err("prompt dismissed"))
}

pub(super) fn parse_secret_payload(
    secret: SecretPayload,
) -> zbus::Result<zeroize::Zeroizing<Vec<u8>>> {
    let (_session, params, value, _content_type) = secret;
    (params.is_empty() && !value.is_empty())
        .then(|| zeroize::Zeroizing::new(value))
        .ok_or_else(|| ss_err("invalid plain secret payload"))
}

fn vault_attrs(dir: &str) -> HashMap<&'static str, &str> {
    HashMap::from([
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", dir),
    ])
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SecretServiceMode {
    Startup,
    Interactive,
}

impl SecretServiceMode {
    pub(super) const fn op_timeout(self) -> Duration {
        match self {
            Self::Startup => SECRET_SERVICE_OP_TIMEOUT,
            Self::Interactive => SECRET_SERVICE_INTERACTIVE_OP_TIMEOUT,
        }
    }

    pub(super) const fn total_timeout(self) -> Duration {
        match self {
            Self::Startup => SECRET_SERVICE_TOTAL_TIMEOUT,
            Self::Interactive => SECRET_SERVICE_INTERACTIVE_TOTAL_TIMEOUT,
        }
    }
}

pub(super) async fn run_secret_service_op<T, E, Fut>(
    deadline: tokio::time::Instant,
    op_timeout: Duration,
    detail: &'static str,
    fut: Fut,
) -> BistreResult<T>
where
    Fut: Future<Output = Result<T, E>>,
{
    let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
    if remaining.is_zero() {
        return Err(vault_err(SECRET_SERVICE_TIMEOUT_DETAIL));
    }
    match tokio::time::timeout(remaining.min(op_timeout), fut).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(_)) => Err(vault_err(detail)),
        Err(_) => Err(vault_err(SECRET_SERVICE_TIMEOUT_DETAIL)),
    }
}

struct SecretServiceClient {
    conn: zbus::Connection,
    session: OwnedObjectPath,
    mode: SecretServiceMode,
    deadline: tokio::time::Instant,
}

impl SecretServiceClient {
    async fn connect(mode: SecretServiceMode) -> BistreResult<Self> {
        let deadline = tokio::time::Instant::now() + mode.total_timeout();
        let (conn, session) = run_secret_service_op(
            deadline,
            mode.op_timeout(),
            "secret_service_unavailable",
            async {
                let conn = zbus::Connection::session().await?;
                let svc = zbus::Proxy::new(&conn, DEST, SERVICE_PATH, SERVICE_IFACE).await?;
                let (_, session): (OwnedValue, OwnedObjectPath) =
                    svc.call("OpenSession", &("plain", Value::from(""))).await?;
                is_prompt_path(session.as_str())
                    .then_some((conn, session))
                    .ok_or_else(|| ss_err("invalid session path"))
            },
        )
        .await?;
        Ok(Self {
            conn,
            session,
            mode,
            deadline,
        })
    }

    async fn run<T, Fut>(&self, detail: &'static str, fut: Fut) -> BistreResult<T>
    where
        Fut: Future<Output = zbus::Result<T>>,
    {
        run_secret_service_op(self.deadline, self.mode.op_timeout(), detail, fut).await
    }

    async fn proxy<'a>(
        &'a self,
        path: impl TryInto<ObjectPath<'a>, Error: Into<zbus::Error>>,
        iface: &'a str,
    ) -> zbus::Result<zbus::Proxy<'a>> {
        zbus::Proxy::new(&self.conn, DEST, path, iface).await
    }

    async fn close(self) {
        let fut = async {
            let p = self
                .proxy(&self.session, "org.freedesktop.Secret.Session")
                .await?;
            p.call::<_, _, ()>("Close", &()).await
        };
        if !matches!(
            tokio::time::timeout(Duration::from_millis(200), fut).await,
            Ok(Ok(()))
        ) {
            tracing::debug!("closing Secret Service session failed or timed out");
        }
    }

    async fn run_prompt(&self, prompt: &OwnedObjectPath) -> zbus::Result<()> {
        if !is_prompt_path(prompt.as_str()) {
            return Ok(());
        }
        let proxy = self.proxy(prompt, "org.freedesktop.Secret.Prompt").await?;
        let mut completed = proxy.receive_signal("Completed").await?;
        proxy.call::<_, _, ()>("Prompt", &("",)).await?;
        let msg = poll_fn(|cx| Pin::new(&mut completed).poll_next(cx))
            .await
            .ok_or_else(|| ss_err("prompt stream closed"))?;
        let (dismissed, _): (bool, OwnedValue) = msg.body().deserialize()?;
        parse_prompt_completed(dismissed)
    }

    async fn finish_prompt(
        &self,
        prompt: &OwnedObjectPath,
        ok: bool,
        msg: &str,
    ) -> zbus::Result<()> {
        if is_prompt_path(prompt.as_str()) {
            return self.run_prompt(prompt).await;
        }
        ok.then_some(()).ok_or_else(|| ss_err(msg))
    }

    async fn unlock(&self, path: &str) -> BistreResult<()> {
        self.run("secret_service_locked", async {
            let target = ObjectPath::try_from(path)?;
            let svc = self.proxy(SERVICE_PATH, SERVICE_IFACE).await?;
            let (unlocked, prompt): (Vec<OwnedObjectPath>, OwnedObjectPath) =
                svc.call("Unlock", &(&[&target][..],)).await?;
            self.finish_prompt(&prompt, !unlocked.is_empty(), "unlock returned no objects")
                .await
        })
        .await
    }

    async fn ensure_unlocked(&self, path: &str, iface: &str) -> BistreResult<()> {
        if self.mode == SecretServiceMode::Interactive {
            return self.unlock(path).await;
        }
        let locked = self
            .run("secret_service_locked", async {
                self.proxy(path, iface)
                    .await?
                    .get_property::<bool>("Locked")
                    .await
            })
            .await?;
        (!locked)
            .then_some(())
            .ok_or_else(|| vault_err("secret_service_locked"))
    }

    async fn search(
        &self,
        attrs: &HashMap<&'static str, &str>,
    ) -> BistreResult<Vec<OwnedObjectPath>> {
        self.run("secret_service_search", async {
            let col = self.proxy(DEFAULT_COLLECTION, COLLECTION_IFACE).await?;
            col.call("SearchItems", &(attrs,)).await
        })
        .await
    }

    async fn store(&self, attrs: &HashMap<&'static str, &str>, key: &VaultKey) -> BistreResult<()> {
        self.run("secret_service_store", async {
            let col = self.proxy(DEFAULT_COLLECTION, COLLECTION_IFACE).await?;
            let props: HashMap<&str, Value<'_>> = HashMap::from([
                (
                    "org.freedesktop.Secret.Item.Label",
                    Value::from("Bistre secret vault key"),
                ),
                (
                    "org.freedesktop.Secret.Item.Attributes",
                    Value::from(attrs.clone()),
                ),
            ]);
            let empty: &[u8] = &[];
            let payload = (&self.session, empty, key.as_bytes(), SECRET_CONTENT_TYPE);
            let (item, prompt): (OwnedObjectPath, OwnedObjectPath) =
                col.call("CreateItem", &(props, payload, true)).await?;
            self.finish_prompt(&prompt, is_prompt_path(item.as_str()), "CreateItem failed")
                .await
        })
        .await
    }

    async fn read_key(&self, item: &OwnedObjectPath) -> BistreResult<VaultKey> {
        self.ensure_unlocked(item.as_str(), ITEM_IFACE).await?;
        let secret = self
            .run("secret_service_read", async {
                let proxy = self.proxy(item, ITEM_IFACE).await?;
                let secret: SecretPayload = proxy.call("GetSecret", &(&self.session,)).await?;
                parse_secret_payload(secret)
            })
            .await?;
        VaultKey::from_slice(&secret)
    }

    async fn delete(&self, item: &OwnedObjectPath) -> BistreResult<()> {
        self.run("secret_service_delete", async {
            let proxy = self.proxy(item, ITEM_IFACE).await?;
            let prompt: OwnedObjectPath = proxy.call("Delete", &()).await?;
            self.run_prompt(&prompt).await
        })
        .await
    }
}

pub(super) async fn resolve_key_from_passphrase_or_ss<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> BistreResult<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = BistreResult<VaultKey>>,
{
    if let Some(passphrase) = passphrase.filter(|v| !v.is_empty()) {
        let passphrase = zeroize::Zeroizing::new(passphrase.into_encoded_bytes());
        let dir = data_dir.to_path_buf();
        return crate::off_worker::blocking(move || {
            bistre_crypto::sealed::passphrase_vault_key(&dir, &passphrase)
        })
        .await;
    }
    secret_service_lookup().await
}

pub(super) async fn resolve_vault_key_inner<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> Option<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = BistreResult<VaultKey>>,
{
    match resolve_key_from_passphrase_or_ss(data_dir, passphrase, secret_service_lookup).await {
        Ok(key) => Some(key),
        Err(err) => {
            warn_vault_err(
                &err,
                "vault key unavailable; new API keys cannot be stored until one is available",
            );
            None
        }
    }
}

/// Returns the platform vault key for `data_dir` using a fast non-interactive startup check,
/// or `None` when no key source is immediately available.
pub async fn resolve_vault_key(data_dir: &Path) -> Option<VaultKey> {
    resolve_vault_key_inner(data_dir, std::env::var_os(VAULT_PASSPHRASE_ENV), || {
        secret_service_key_with_mode(data_dir, SecretServiceMode::Startup)
    })
    .await
}

/// Resolves the platform vault key interactively at runtime (e.g. via `unlock_vault`), allowing
/// the user to answer a desktop keyring unlock prompt without startup timeouts.
pub async fn resolve_vault_key_interactive(data_dir: &Path) -> BistreResult<VaultKey> {
    resolve_key_from_passphrase_or_ss(data_dir, std::env::var_os(VAULT_PASSPHRASE_ENV), || {
        secret_service_key_with_mode(data_dir, SecretServiceMode::Interactive)
    })
    .await
}

async fn delete_vault_key_for_dir(client: &SecretServiceClient, dir: &str) -> bool {
    let items = match client.search(&vault_attrs(dir)).await {
        Ok(items) => items,
        Err(err) => {
            warn_vault_err(
                &err,
                "failed to search Secret Service vault key during wipe",
            );
            return err.detail_code.as_deref() != Some(SECRET_SERVICE_TIMEOUT_DETAIL);
        }
    };
    for item in items {
        if let Err(err) = client.delete(&item).await {
            warn_vault_err(&err, "failed to delete Secret Service vault key");
            if err.detail_code.as_deref() == Some(SECRET_SERVICE_TIMEOUT_DETAIL) {
                return false;
            }
        }
    }
    true
}

async fn delete_vault_key(data_dir: &Path) {
    let client = match SecretServiceClient::connect(SecretServiceMode::Startup).await {
        Ok(client) => client,
        Err(err) => {
            debug_vault_err(&err, "Secret Service unavailable during wipe");
            return;
        }
    };
    if let Err(err) = client.unlock(DEFAULT_COLLECTION).await {
        debug_vault_err(&err, "Secret Service locked during wipe");
    } else {
        let canonical = canonical_vault_dir_key(data_dir);
        let raw = data_dir.to_string_lossy().into_owned();
        if delete_vault_key_for_dir(&client, &canonical).await && raw != canonical {
            let _completed = delete_vault_key_for_dir(&client, &raw).await;
        }
    }
    client.close().await;
}

pub(super) fn run_blocking_isolated<F, Fut>(f: F)
where
    F: FnOnce() -> Fut + Send + 'static,
    Fut: Future<Output = ()>,
{
    let run = move || match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt.block_on(f()),
        Err(err) => {
            tracing::warn!(error = %err, "failed to build isolated runtime for vault cleanup");
        }
    };
    if tokio::runtime::Handle::try_current().is_ok() {
        if std::thread::spawn(run).join().is_err() {
            tracing::warn!("isolated vault cleanup thread panicked");
        }
    } else {
        run();
    }
}

/// Removes the Linux Secret Service key from synchronous wipe paths.
pub(crate) fn delete_vault_key_blocking(data_dir: &Path) {
    let dir = data_dir.to_path_buf();
    run_blocking_isolated(move || async move { delete_vault_key(&dir).await });
}

pub(super) fn allow_secret_service_key_creation(data_dir: &Path) -> BistreResult<()> {
    (!bistre_crypto::local_vault_exists(data_dir))
        .then_some(())
        .ok_or_else(|| vault_err("secret_service_key_missing"))
}

async fn secret_service_key_with_client(
    client: &SecretServiceClient,
    data_dir: &Path,
) -> BistreResult<VaultKey> {
    let canonical_dir = canonical_vault_dir_key(data_dir);
    let raw_dir = data_dir.to_string_lossy().into_owned();
    let attributes = vault_attrs(&canonical_dir);
    client
        .ensure_unlocked(DEFAULT_COLLECTION, COLLECTION_IFACE)
        .await?;
    let mut items = client.search(&attributes).await?;
    if items.is_empty() && raw_dir != canonical_dir {
        let legacy = client.search(&vault_attrs(&raw_dir)).await?;
        if let Some(old_item) = legacy.first() {
            let key = client.read_key(old_item).await?;
            client.store(&attributes, &key).await?;
            return Ok(key);
        }
    }
    if items.is_empty() {
        allow_secret_service_key_creation(data_dir)?;
        let key = VaultKey::generate()?;
        client.store(&attributes, &key).await?;
        items = client.search(&attributes).await?;
    }
    let item = items
        .first()
        .ok_or_else(|| vault_err("secret_service_store"))?;
    client.read_key(item).await
}

async fn secret_service_key_with_mode(
    data_dir: &Path,
    mode: SecretServiceMode,
) -> BistreResult<VaultKey> {
    let client = SecretServiceClient::connect(mode).await?;
    let result = secret_service_key_with_client(&client, data_dir).await;
    client.close().await;
    result
}

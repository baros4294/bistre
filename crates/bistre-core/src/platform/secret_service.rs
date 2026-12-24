//! Linux Secret Service (`org.freedesktop.secrets`) vault key resolver over `zbus` v5.
//!
//! Opens a `plain` session over the local user session D-Bus, performs collection/item lock
//! checks, interactive unlock prompts, search, create/replace, read, and delete, and closes
//! the session on completion.

#![cfg(target_os = "linux")]

use std::{collections::HashMap, future::poll_fn, path::Path, pin::Pin, time::Duration};

use bistre_crypto::VaultKey;
use bistre_protocol::BistreResult;
use zbus::{
    export::futures_core::Stream,
    zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value},
};

use super::{
    VAULT_PASSPHRASE_ENV, allow_secret_service_key_creation, canonical_vault_dir_key,
    resolve_key_from_passphrase_or_ss, resolve_vault_key_inner, run_blocking_isolated, vault_err,
};
use crate::events::{debug_err as debug_vault_err, warn_err as warn_vault_err};

pub(super) const SECRET_SERVICE_OP_TIMEOUT: Duration = Duration::from_millis(1_500);
pub(super) const SECRET_SERVICE_TOTAL_TIMEOUT: Duration = Duration::from_secs(3);
const SECRET_SERVICE_INTERACTIVE_OP_TIMEOUT: Duration = Duration::from_secs(60);
const SECRET_SERVICE_INTERACTIVE_TOTAL_TIMEOUT: Duration = Duration::from_secs(90);
pub(super) const SECRET_SERVICE_TIMEOUT_DETAIL: &str = "secret_service_timeout";

const DEST: &str = "org.freedesktop.secrets";
const SERVICE_PATH: &str = "/org/freedesktop/secrets";
const DEFAULT_ALIAS: &str = "default";
const DEFAULT_COLLECTION_LABEL: &str = "Default keyring";
const SERVICE_IFACE: &str = "org.freedesktop.Secret.Service";
const COLLECTION_IFACE: &str = "org.freedesktop.Secret.Collection";
const ITEM_IFACE: &str = "org.freedesktop.Secret.Item";
pub(super) const SECRET_CONTENT_TYPE: &str = "application/octet-stream";

pub(super) type SecretPayload = (OwnedObjectPath, Vec<u8>, Vec<u8>, String);
pub(super) type OutgoingSecret<'a> = (&'a OwnedObjectPath, &'a [u8], &'a [u8], &'a str);
pub(super) type CreateItemRequest<'a> = (HashMap<&'a str, Value<'a>>, OutgoingSecret<'a>, bool);

fn ss_err(msg: &str) -> zbus::Error {
    zbus::Error::Failure(msg.to_owned())
}

pub(super) fn is_prompt_path(path: &str) -> bool {
    !path.is_empty() && path != "/"
}

pub(super) fn parse_alias_collection(path: OwnedObjectPath) -> Option<OwnedObjectPath> {
    is_prompt_path(path.as_str()).then_some(path)
}

pub(super) fn parse_prompt_object_path(value: OwnedValue) -> zbus::Result<OwnedObjectPath> {
    let path = OwnedObjectPath::try_from(value)
        .map_err(|_| ss_err("prompt completed without collection path"))?;
    parse_alias_collection(path).ok_or_else(|| ss_err("prompt completed with root collection path"))
}

pub(super) fn create_item_request<'a>(
    session: &'a OwnedObjectPath,
    attrs: &HashMap<&'static str, &'a str>,
    key: &'a VaultKey,
) -> CreateItemRequest<'a> {
    let props = HashMap::from([
        (
            "org.freedesktop.Secret.Item.Label",
            Value::from("Bistre secret vault key"),
        ),
        (
            "org.freedesktop.Secret.Item.Attributes",
            Value::from(attrs.clone()),
        ),
    ]);
    let payload: OutgoingSecret<'a> =
        (session, &[], key.as_bytes().as_slice(), SECRET_CONTENT_TYPE);
    (props, payload, true)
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

    async fn service(&self) -> zbus::Result<zbus::Proxy<'_>> {
        self.proxy(SERVICE_PATH, SERVICE_IFACE).await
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

    async fn run_prompt(&self, prompt: &OwnedObjectPath) -> zbus::Result<OwnedValue> {
        if !is_prompt_path(prompt.as_str()) {
            return Err(ss_err("invalid prompt path"));
        }
        let proxy = self.proxy(prompt, "org.freedesktop.Secret.Prompt").await?;
        let mut completed = proxy.receive_signal("Completed").await?;
        proxy.call::<_, _, ()>("Prompt", &("",)).await?;
        let msg = poll_fn(|cx| Pin::new(&mut completed).poll_next(cx))
            .await
            .ok_or_else(|| ss_err("prompt stream closed"))?;
        let (dismissed, result): (bool, OwnedValue) = msg.body().deserialize()?;
        parse_prompt_completed(dismissed)?;
        Ok(result)
    }

    async fn finish_prompt(
        &self,
        prompt: &OwnedObjectPath,
        ok: bool,
        msg: &str,
    ) -> zbus::Result<()> {
        if is_prompt_path(prompt.as_str()) {
            self.run_prompt(prompt).await?;
            return Ok(());
        }
        ok.then_some(()).ok_or_else(|| ss_err(msg))
    }

    async fn read_default_collection(&self) -> BistreResult<Option<OwnedObjectPath>> {
        self.run("secret_service_unavailable", async {
            let svc = self.service().await?;
            let path: OwnedObjectPath = svc.call("ReadAlias", &(DEFAULT_ALIAS,)).await?;
            Ok(parse_alias_collection(path))
        })
        .await
    }

    async fn default_collection(&self) -> BistreResult<OwnedObjectPath> {
        if let Some(collection) = self.read_default_collection().await? {
            return Ok(collection);
        }
        let (collection, prompt): (OwnedObjectPath, OwnedObjectPath) = self
            .run("secret_service_unavailable", async {
                let svc = self.service().await?;
                let props = HashMap::from([(
                    "org.freedesktop.Secret.Collection.Label",
                    Value::from(DEFAULT_COLLECTION_LABEL),
                )]);
                svc.call("CreateCollection", &(props, DEFAULT_ALIAS)).await
            })
            .await?;
        if is_prompt_path(prompt.as_str()) {
            if self.mode == SecretServiceMode::Startup {
                return Err(vault_err("secret_service_locked"));
            }
            let result = self
                .run("secret_service_locked", self.run_prompt(&prompt))
                .await?;
            return parse_prompt_object_path(result)
                .map_err(|_| vault_err("secret_service_locked"));
        }
        parse_alias_collection(collection).ok_or_else(|| vault_err("secret_service_unavailable"))
    }

    async fn unlock(&self, path: &str) -> BistreResult<()> {
        self.run("secret_service_locked", async {
            let target = ObjectPath::try_from(path)?;
            let svc = self.service().await?;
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
        collection: &OwnedObjectPath,
        attrs: &HashMap<&'static str, &str>,
    ) -> BistreResult<Vec<OwnedObjectPath>> {
        self.run("secret_service_search", async {
            let col = self.proxy(collection, COLLECTION_IFACE).await?;
            col.call("SearchItems", &(attrs,)).await
        })
        .await
    }

    async fn store(
        &self,
        collection: &OwnedObjectPath,
        attrs: &HashMap<&'static str, &str>,
        key: &VaultKey,
    ) -> BistreResult<()> {
        self.run("secret_service_store", async {
            let col = self.proxy(collection, COLLECTION_IFACE).await?;
            let request = create_item_request(&self.session, attrs, key);
            let (item, prompt): (OwnedObjectPath, OwnedObjectPath) =
                col.call("CreateItem", &request).await?;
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
            if is_prompt_path(prompt.as_str()) {
                self.run_prompt(&prompt).await?;
            }
            Ok(())
        })
        .await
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

async fn delete_vault_key_for_dir(
    client: &SecretServiceClient,
    collection: &OwnedObjectPath,
    dir: &str,
) -> bool {
    let items = match client.search(collection, &vault_attrs(dir)).await {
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
    match client.read_default_collection().await {
        Ok(Some(collection)) => {
            if let Err(err) = client.unlock(collection.as_str()).await {
                debug_vault_err(&err, "Secret Service locked during wipe");
            } else {
                let canonical = canonical_vault_dir_key(data_dir);
                let raw = data_dir.to_string_lossy().into_owned();
                if delete_vault_key_for_dir(&client, &collection, &canonical).await
                    && raw != canonical
                {
                    let _completed = delete_vault_key_for_dir(&client, &collection, &raw).await;
                }
            }
        }
        Ok(None) => {}
        Err(err) => debug_vault_err(&err, "Secret Service default collection lookup failed"),
    }
    client.close().await;
}

/// Removes the Linux Secret Service key from synchronous wipe paths.
pub(crate) fn delete_vault_key_blocking(data_dir: &Path) {
    let dir = data_dir.to_path_buf();
    run_blocking_isolated(move || async move { delete_vault_key(&dir).await });
}

async fn secret_service_key_with_client(
    client: &SecretServiceClient,
    data_dir: &Path,
) -> BistreResult<VaultKey> {
    let canonical_dir = canonical_vault_dir_key(data_dir);
    let raw_dir = data_dir.to_string_lossy().into_owned();
    let attributes = vault_attrs(&canonical_dir);
    let collection = client.default_collection().await?;
    client
        .ensure_unlocked(collection.as_str(), COLLECTION_IFACE)
        .await?;
    let mut items = client.search(&collection, &attributes).await?;
    if items.is_empty() && raw_dir != canonical_dir {
        let legacy = client.search(&collection, &vault_attrs(&raw_dir)).await?;
        if let Some(old_item) = legacy.first() {
            let key = client.read_key(old_item).await?;
            client.store(&collection, &attributes, &key).await?;
            return Ok(key);
        }
    }
    if items.is_empty() {
        allow_secret_service_key_creation(data_dir)?;
        let key = VaultKey::generate()?;
        client.store(&collection, &attributes, &key).await?;
        items = client.search(&collection, &attributes).await?;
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

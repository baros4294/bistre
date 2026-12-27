//! Minimal pure-wire `org.kde.StatusNotifierItem` and `com.canonical.dbusmenu` service over
//! [`DbusConn`], replacing `ksni` / `zbus` / `zvariant` in `bistre-daemon`.

#![cfg(target_os = "linux")]

mod menu;
mod sni;

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};

use bistre_protocol::lock_or_recover;
use tokio::sync::mpsc;

use crate::dbus_conn::DbusConn;
use crate::dbus_wire::{
    DbusMsg, FLAG_NO_REPLY_EXPECTED, HeaderSpec, MSG_ERROR, MSG_METHOD_CALL, MSG_METHOD_RETURN,
    MSG_SIGNAL, MsgWriter, encode_message,
};
use crate::tray_config::{TrayLabels, fallback_argb32_icon_24};

pub(super) const SNI_PATH: &str = "/StatusNotifierItem";
pub(super) const MENU_PATH: &str = "/MenuBar";
pub(super) const MENU_IFACE: &str = "com.canonical.dbusmenu";
pub(super) const PROPS_IFACE: &str = "org.freedesktop.DBus.Properties";
pub(super) const INTROSPECT_IFACE: &str = "org.freedesktop.DBus.Introspectable";
pub(super) const PEER_IFACE: &str = "org.freedesktop.DBus.Peer";
const WATCHER_DEST: &str = "org.kde.StatusNotifierWatcher";
const WATCHER_PATH: &str = "/StatusNotifierWatcher";
const WATCHER_IFACE: &str = "org.kde.StatusNotifierWatcher";

pub(super) const MENU_ID_ROOT: i32 = 0;

static SNI_NAME_COUNTER: AtomicU32 = AtomicU32::new(1);

enum TrayCommand {
    UpdateLabels(TrayLabels),
    Shutdown,
}

/// Callbacks bridging D-Bus tray events into `tray_linux.rs`.
pub(crate) trait TrayHandler: Send + Sync + 'static {
    fn id(&self) -> String;
    fn on_open(&self);
    fn on_quit(&self);
    fn on_watcher_online(&self);
    fn on_watcher_offline(&self);
    fn store_activation_token(&self, token: String);
}

/// Running handle for a pure-wire `StatusNotifierItem` session bus task.
pub(crate) struct SniTrayHandle {
    cmd_tx: mpsc::Sender<TrayCommand>,
    closed: Arc<AtomicBool>,
    task: tokio::task::JoinHandle<()>,
}

impl SniTrayHandle {
    pub(crate) fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    pub(crate) async fn update_labels(&self, labels: TrayLabels) {
        if self
            .cmd_tx
            .send(TrayCommand::UpdateLabels(labels))
            .await
            .is_err()
        {
            tracing::debug!("SNI tray loop already closed during label update");
        }
    }

    pub(crate) async fn shutdown(self) {
        if self.cmd_tx.send(TrayCommand::Shutdown).await.is_err() {
            tracing::debug!("SNI tray loop already closed before shutdown");
        }
        if let Err(err) = self.task.await {
            tracing::debug!(error = %err, "SNI tray task join failed");
        }
    }
}

/// Connects to the session D-Bus and spawns the `StatusNotifierItem` + `dbusmenu` loop.
pub(crate) async fn spawn_sni_tray<H: TrayHandler>(
    handler: Arc<H>,
    labels: TrayLabels,
    disable_dbus_name: bool,
) -> Result<SniTrayHandle, String> {
    let conn = DbusConn::connect_session().await?;
    spawn_sni_tray_on_conn(conn, handler, labels, disable_dbus_name).await
}

/// Spawns the `StatusNotifierItem` + `dbusmenu` loop over an established [`DbusConn`].
pub(crate) async fn spawn_sni_tray_on_conn<H: TrayHandler>(
    mut conn: DbusConn,
    handler: Arc<H>,
    labels: TrayLabels,
    disable_dbus_name: bool,
) -> Result<SniTrayHandle, String> {
    conn.add_match(
        "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'",
    )
    .await?;

    let register_arg = if disable_dbus_name {
        SNI_PATH.to_owned()
    } else {
        let name = format!(
            "org.kde.StatusNotifierItem-{}-{}",
            std::process::id(),
            SNI_NAME_COUNTER.fetch_add(1, Ordering::Relaxed)
        );
        let mut w = MsgWriter::new();
        w.write_str(&name);
        w.write_u32(0);
        let _reply = conn
            .call_method(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "RequestName",
                "su",
                &w.into_bytes(),
            )
            .await?;
        name
    };

    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let closed = Arc::new(AtomicBool::new(false));
    let closed_task = Arc::clone(&closed);
    let task = bistre_core::task_spawn::spawn_erased(async move {
        let mut svc = SniService {
            conn,
            handler,
            labels,
            menu_revision: 1,
            icon: fallback_argb32_icon_24(),
            register_arg,
            pending_register_serial: None,
        };
        svc.run(cmd_rx).await;
        closed_task.store(true, Ordering::Release);
    });
    Ok(SniTrayHandle {
        cmd_tx,
        closed,
        task,
    })
}

pub(super) type DispatchResult = Result<(&'static str, Vec<u8>), (&'static str, String)>;

pub(super) struct SniService<H: TrayHandler> {
    conn: DbusConn,
    pub(super) handler: Arc<H>,
    pub(super) labels: TrayLabels,
    pub(super) menu_revision: u32,
    pub(super) icon: (i32, i32, Vec<u8>),
    register_arg: String,
    pending_register_serial: Option<u32>,
}

impl<H: TrayHandler> SniService<H> {
    async fn run(&mut self, mut cmd_rx: mpsc::Receiver<TrayCommand>) {
        if let Err(err) = self.send_register().await {
            tracing::debug!(error = %err, "initial RegisterStatusNotifierItem send failed");
            self.handler.on_watcher_offline();
            return;
        }
        loop {
            tokio::select! {
                cmd = cmd_rx.recv() => match cmd {
                    Some(TrayCommand::UpdateLabels(new_labels)) => {
                        self.labels = new_labels;
                        self.menu_revision = self.menu_revision.wrapping_add(1).max(1);
                        if let Err(err) = self.emit_layout_updated().await {
                            tracing::debug!(error = %err, "LayoutUpdated emit failed");
                            break;
                        }
                    }
                    Some(TrayCommand::Shutdown) | None => break,
                },
                res = self.conn.recv_msg() => match res {
                    Ok(msg) => {
                        if let Err(err) = self.handle_msg(&msg).await {
                            tracing::debug!(error = %err, "SNI D-Bus dispatch failed");
                            break;
                        }
                    }
                    Err(err) => {
                        tracing::debug!(error = %err, "SNI D-Bus session closed");
                        self.handler.on_watcher_offline();
                        break;
                    }
                }
            }
        }
    }

    async fn send_register(&mut self) -> Result<(), String> {
        let mut w = MsgWriter::new();
        w.write_str(&self.register_arg);
        let serial = self
            .conn
            .send_method_call(
                WATCHER_DEST,
                WATCHER_PATH,
                WATCHER_IFACE,
                "RegisterStatusNotifierItem",
                "s",
                &w.into_bytes(),
            )
            .await?;
        self.pending_register_serial = Some(serial);
        Ok(())
    }

    async fn emit_layout_updated(&mut self) -> Result<(), String> {
        let mut w = MsgWriter::new();
        w.write_u32(self.menu_revision);
        w.write_i32(MENU_ID_ROOT);
        let serial = self.conn.next_serial();
        let frame = encode_message(
            &HeaderSpec {
                msg_type: MSG_SIGNAL,
                flags: 0,
                serial,
                destination: None,
                path: Some(MENU_PATH),
                interface: Some(MENU_IFACE),
                member: Some("LayoutUpdated"),
                error_name: None,
                reply_serial: None,
                signature: Some("ui"),
            },
            &w.into_bytes(),
        );
        self.conn.send_raw_msg(&frame).await
    }

    async fn handle_msg(&mut self, msg: &DbusMsg) -> Result<(), String> {
        match msg.msg_type {
            MSG_METHOD_RETURN if self.pending_register_serial == Some(msg.reply_serial) => {
                self.pending_register_serial = None;
                self.handler.on_watcher_online();
            }
            MSG_ERROR if self.pending_register_serial == Some(msg.reply_serial) => {
                self.pending_register_serial = None;
                self.handler.on_watcher_offline();
            }
            MSG_SIGNAL
                if msg.interface == "org.freedesktop.DBus" && msg.member == "NameOwnerChanged" =>
            {
                let mut r = msg.reader();
                if let (Ok(name), Ok(_old), Ok(new_owner)) =
                    (r.read_str(), r.read_str(), r.read_str())
                    && name == WATCHER_DEST
                {
                    if new_owner.is_empty() {
                        self.handler.on_watcher_offline();
                    } else {
                        self.send_register().await?;
                    }
                }
            }
            MSG_METHOD_CALL => self.handle_method_call(msg).await?,
            _ => {}
        }
        Ok(())
    }

    async fn handle_method_call(&mut self, msg: &DbusMsg) -> Result<(), String> {
        let reply: DispatchResult = match msg.path.as_str() {
            SNI_PATH => self.dispatch_sni(msg),
            MENU_PATH => self.dispatch_menu(msg),
            _ => Err((
                "org.freedesktop.DBus.Error.UnknownObject",
                format!("unknown object {}", msg.path),
            )),
        };
        if (msg.flags & FLAG_NO_REPLY_EXPECTED) != 0 {
            return Ok(());
        }
        let serial = self.conn.next_serial();
        let frame = match reply {
            Ok((sig, body)) => encode_message(
                &HeaderSpec {
                    msg_type: MSG_METHOD_RETURN,
                    flags: 0,
                    serial,
                    destination: (!msg.sender.is_empty()).then_some(msg.sender.as_str()),
                    path: None,
                    interface: None,
                    member: None,
                    error_name: None,
                    reply_serial: Some(msg.serial),
                    signature: (!sig.is_empty()).then_some(sig),
                },
                &body,
            ),
            Err((err_name, detail)) => {
                let mut w = MsgWriter::new();
                w.write_str(&detail);
                encode_message(
                    &HeaderSpec {
                        msg_type: MSG_ERROR,
                        flags: 0,
                        serial,
                        destination: (!msg.sender.is_empty()).then_some(msg.sender.as_str()),
                        path: None,
                        interface: None,
                        member: None,
                        error_name: Some(err_name),
                        reply_serial: Some(msg.serial),
                        signature: Some("s"),
                    },
                    &w.into_bytes(),
                )
            }
        };
        self.conn.send_raw_msg(&frame).await
    }
}

/// Thread-safe slot holding the most recent Wayland XDG activation token delivered by the host.
#[derive(Default)]
pub(crate) struct ActivationTokenSlot {
    token: Mutex<Option<String>>,
}

impl std::fmt::Debug for ActivationTokenSlot {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ActivationTokenSlot")
            .field("token", &"[REDACTED]")
            .finish()
    }
}

impl ActivationTokenSlot {
    pub(crate) fn store(&self, token: String) {
        *lock_or_recover(&self.token, "xdg_activation_token") = Some(token);
    }

    pub(crate) fn take(&self) -> Option<String> {
        lock_or_recover(&self.token, "xdg_activation_token").take()
    }
}

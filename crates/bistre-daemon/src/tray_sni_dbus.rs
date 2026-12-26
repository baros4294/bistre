//! Minimal pure-wire `org.kde.StatusNotifierItem` and `com.canonical.dbusmenu` service over
//! [`DbusConn`], replacing `ksni` / `zbus` / `zvariant` in `bistre-daemon`.

#![cfg(target_os = "linux")]

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};

use bistre_protocol::lock_or_recover;
use tokio::sync::mpsc;

use crate::dbus_conn::DbusConn;
use crate::dbus_wire::{
    DbusMsg, FLAG_NO_REPLY_EXPECTED, HeaderSpec, MSG_ERROR, MSG_METHOD_CALL, MSG_METHOD_RETURN,
    MSG_SIGNAL, MsgWriter, encode_message,
};
use crate::tray_config::{TrayLabels, escape_dbusmenu_label, fallback_argb32_icon_24};

const SNI_PATH: &str = "/StatusNotifierItem";
const MENU_PATH: &str = "/MenuBar";
const SNI_IFACE: &str = "org.kde.StatusNotifierItem";
const MENU_IFACE: &str = "com.canonical.dbusmenu";
const PROPS_IFACE: &str = "org.freedesktop.DBus.Properties";
const INTROSPECT_IFACE: &str = "org.freedesktop.DBus.Introspectable";
const PEER_IFACE: &str = "org.freedesktop.DBus.Peer";
const WATCHER_DEST: &str = "org.kde.StatusNotifierWatcher";
const WATCHER_PATH: &str = "/StatusNotifierWatcher";
const WATCHER_IFACE: &str = "org.kde.StatusNotifierWatcher";

const MENU_ID_ROOT: i32 = 0;
const MENU_ID_OPEN: i32 = 1;
const MENU_ID_QUIT: i32 = 2;

static SNI_NAME_COUNTER: AtomicU32 = AtomicU32::new(1);

const SNI_INTROSPECT_XML: &str = concat!(
    "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" ",
    "\"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\"><node>",
    "<interface name=\"org.kde.StatusNotifierItem\">",
    "<method name=\"Activate\"><arg name=\"x\" type=\"i\" direction=\"in\"/><arg name=\"y\" type=\"i\" direction=\"in\"/></method>",
    "<method name=\"SecondaryActivate\"><arg name=\"x\" type=\"i\" direction=\"in\"/><arg name=\"y\" type=\"i\" direction=\"in\"/></method>",
    "<method name=\"ContextMenu\"><arg name=\"x\" type=\"i\" direction=\"in\"/><arg name=\"y\" type=\"i\" direction=\"in\"/></method>",
    "<method name=\"Scroll\"><arg name=\"delta\" type=\"i\" direction=\"in\"/><arg name=\"orientation\" type=\"s\" direction=\"in\"/></method>",
    "<method name=\"ProvideXdgActivationToken\"><arg name=\"token\" type=\"s\" direction=\"in\"/></method>",
    "<property name=\"Category\" type=\"s\" access=\"read\"/>",
    "<property name=\"Id\" type=\"s\" access=\"read\"/>",
    "<property name=\"Title\" type=\"s\" access=\"read\"/>",
    "<property name=\"Status\" type=\"s\" access=\"read\"/>",
    "<property name=\"WindowId\" type=\"i\" access=\"read\"/>",
    "<property name=\"IconName\" type=\"s\" access=\"read\"/>",
    "<property name=\"IconPixmap\" type=\"a(iiay)\" access=\"read\"/>",
    "<property name=\"ItemIsMenu\" type=\"b\" access=\"read\"/>",
    "<property name=\"Menu\" type=\"o\" access=\"read\"/>",
    "</interface></node>"
);

const MENU_INTROSPECT_XML: &str = concat!(
    "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" ",
    "\"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\"><node>",
    "<interface name=\"com.canonical.dbusmenu\">",
    "<method name=\"GetLayout\"><arg name=\"parentId\" type=\"i\" direction=\"in\"/><arg name=\"recursionDepth\" type=\"i\" direction=\"in\"/><arg name=\"propertyNames\" type=\"as\" direction=\"in\"/><arg name=\"revision\" type=\"u\" direction=\"out\"/><arg name=\"layout\" type=\"(ia{sv}av)\" direction=\"out\"/></method>",
    "<method name=\"GetGroupProperties\"><arg name=\"ids\" type=\"ai\" direction=\"in\"/><arg name=\"propertyNames\" type=\"as\" direction=\"in\"/><arg name=\"properties\" type=\"a(ia{sv})\" direction=\"out\"/></method>",
    "<method name=\"GetProperty\"><arg name=\"id\" type=\"i\" direction=\"in\"/><arg name=\"name\" type=\"s\" direction=\"in\"/><arg name=\"value\" type=\"v\" direction=\"out\"/></method>",
    "<method name=\"Event\"><arg name=\"id\" type=\"i\" direction=\"in\"/><arg name=\"eventId\" type=\"s\" direction=\"in\"/><arg name=\"data\" type=\"v\" direction=\"in\"/><arg name=\"timestamp\" type=\"u\" direction=\"in\"/></method>",
    "<method name=\"EventGroup\"><arg name=\"events\" type=\"a(isvu)\" direction=\"in\"/><arg name=\"idErrors\" type=\"ai\" direction=\"out\"/></method>",
    "<method name=\"AboutToShow\"><arg name=\"id\" type=\"i\" direction=\"in\"/><arg name=\"needUpdate\" type=\"b\" direction=\"out\"/></method>",
    "<method name=\"AboutToShowGroup\"><arg name=\"ids\" type=\"ai\" direction=\"in\"/><arg name=\"updatesNeeded\" type=\"ai\" direction=\"out\"/><arg name=\"idErrors\" type=\"ai\" direction=\"out\"/></method>",
    "<signal name=\"LayoutUpdated\"><arg name=\"revision\" type=\"u\"/><arg name=\"parent\" type=\"i\"/></signal>",
    "<property name=\"Version\" type=\"u\" access=\"read\"/>",
    "<property name=\"TextDirection\" type=\"s\" access=\"read\"/>",
    "<property name=\"Status\" type=\"s\" access=\"read\"/>",
    "<property name=\"IconThemePath\" type=\"as\" access=\"read\"/>",
    "</interface></node>"
);

pub(crate) enum TrayCommand {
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
    let task = tokio::spawn(async move {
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

struct SniService<H: TrayHandler> {
    conn: DbusConn,
    handler: Arc<H>,
    labels: TrayLabels,
    menu_revision: u32,
    icon: (i32, i32, Vec<u8>),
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
        let reply: Result<(&'static str, Vec<u8>), (&'static str, String)> = match msg.path.as_str()
        {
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

    fn dispatch_sni(
        &self,
        msg: &DbusMsg,
    ) -> Result<(&'static str, Vec<u8>), (&'static str, String)> {
        match (msg.interface.as_str(), msg.member.as_str()) {
            (PEER_IFACE, "Ping") => Ok(("", Vec::new())),
            (INTROSPECT_IFACE, "Introspect") => {
                let mut w = MsgWriter::new();
                w.write_str(SNI_INTROSPECT_XML);
                Ok(("s", w.into_bytes()))
            }
            (PROPS_IFACE, "Get") => {
                let mut r = msg.reader();
                let iface = r
                    .read_str()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let prop = r
                    .read_str()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                if iface != SNI_IFACE && !iface.is_empty() {
                    return Err(("org.freedesktop.DBus.Error.UnknownInterface", iface));
                }
                let mut w = MsgWriter::new();
                if !self.write_sni_property(&mut w, &prop) {
                    return Err(("org.freedesktop.DBus.Error.UnknownProperty", prop));
                }
                Ok(("v", w.into_bytes()))
            }
            (PROPS_IFACE, "GetAll") => {
                let mut w = MsgWriter::new();
                self.write_all_sni_properties(&mut w);
                Ok(("a{sv}", w.into_bytes()))
            }
            (SNI_IFACE | "", "Activate") => {
                self.handler.on_open();
                Ok(("", Vec::new()))
            }
            (SNI_IFACE | "", "ProvideXdgActivationToken") => {
                let mut r = msg.reader();
                if let Ok(tok) = r.read_str()
                    && !tok.trim().is_empty()
                {
                    self.handler.store_activation_token(tok);
                }
                Ok(("", Vec::new()))
            }
            (SNI_IFACE | "", "SecondaryActivate" | "ContextMenu" | "Scroll") => {
                Ok(("", Vec::new()))
            }
            _ => Err((
                "org.freedesktop.DBus.Error.UnknownMethod",
                msg.member.clone(),
            )),
        }
    }

    fn write_sni_property(&self, w: &mut MsgWriter, name: &str) -> bool {
        match name {
            "Category" => w.write_variant_str("ApplicationStatus"),
            "Id" => w.write_variant_str(&self.handler.id()),
            "Title" => w.write_variant_str("Bistre"),
            "Status" => w.write_variant_str("Active"),
            "WindowId" => w.write_variant_i32(0),
            "IconName" => w.write_variant_str("bistre"),
            "IconPixmap" => {
                w.write_signature("a(iiay)");
                w.write_array(8, |w| {
                    w.write_struct(|w| {
                        w.write_i32(self.icon.0);
                        w.write_i32(self.icon.1);
                        w.write_byte_array(&self.icon.2);
                    });
                });
            }
            "OverlayIconName" | "AttentionIconName" | "AttentionMovieName" => {
                w.write_variant_str("");
            }
            "OverlayIconPixmap" | "AttentionIconPixmap" => {
                w.write_signature("a(iiay)");
                w.write_array(8, |_| {});
            }
            "ToolTip" => {
                w.write_signature("(sa(iiay)ss)");
                w.write_struct(|w| {
                    w.write_str("");
                    w.write_array(8, |_| {});
                    w.write_str("");
                    w.write_str("");
                });
            }
            "ItemIsMenu" => w.write_variant_bool(false),
            "Menu" => w.write_variant_object_path(MENU_PATH),
            _ => return false,
        }
        true
    }

    fn write_all_sni_properties(&self, w: &mut MsgWriter) {
        const KEYS: &[&str] = &[
            "Category",
            "Id",
            "Title",
            "Status",
            "WindowId",
            "IconName",
            "IconPixmap",
            "OverlayIconName",
            "OverlayIconPixmap",
            "AttentionIconName",
            "AttentionIconPixmap",
            "AttentionMovieName",
            "ToolTip",
            "ItemIsMenu",
            "Menu",
        ];
        w.write_array(8, |w| {
            for &key in KEYS {
                w.write_dict_entry(key, |w| {
                    self.write_sni_property(w, key);
                });
            }
        });
    }

    fn dispatch_menu(
        &self,
        msg: &DbusMsg,
    ) -> Result<(&'static str, Vec<u8>), (&'static str, String)> {
        match (msg.interface.as_str(), msg.member.as_str()) {
            (PEER_IFACE, "Ping") => Ok(("", Vec::new())),
            (INTROSPECT_IFACE, "Introspect") => {
                let mut w = MsgWriter::new();
                w.write_str(MENU_INTROSPECT_XML);
                Ok(("s", w.into_bytes()))
            }
            (PROPS_IFACE, "Get") => {
                let mut r = msg.reader();
                let _iface = r
                    .read_str()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let prop = r
                    .read_str()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let mut w = MsgWriter::new();
                if !write_menu_property(&mut w, &prop) {
                    return Err(("org.freedesktop.DBus.Error.UnknownProperty", prop));
                }
                Ok(("v", w.into_bytes()))
            }
            (PROPS_IFACE, "GetAll") => {
                let mut w = MsgWriter::new();
                w.write_array(8, |w| {
                    for key in ["Version", "TextDirection", "Status", "IconThemePath"] {
                        w.write_dict_entry(key, |w| {
                            write_menu_property(w, key);
                        });
                    }
                });
                Ok(("a{sv}", w.into_bytes()))
            }
            (MENU_IFACE | "", "GetLayout") => {
                let mut r = msg.reader();
                let parent_id = r
                    .read_i32()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let depth = r
                    .read_i32()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let mut w = MsgWriter::new();
                w.write_u32(self.menu_revision);
                self.write_menu_layout(&mut w, parent_id, depth != 0);
                Ok(("u(ia{sv}av)", w.into_bytes()))
            }
            (MENU_IFACE | "", "GetGroupProperties") => {
                let mut r = msg.reader();
                let ids = r
                    .read_i32_array()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let mut w = MsgWriter::new();
                w.write_array(8, |w| {
                    for id in ids {
                        if matches!(id, MENU_ID_ROOT | MENU_ID_OPEN | MENU_ID_QUIT) {
                            w.write_struct(|w| {
                                w.write_i32(id);
                                self.write_item_props(w, id);
                            });
                        }
                    }
                });
                Ok(("a(ia{sv})", w.into_bytes()))
            }
            (MENU_IFACE | "", "GetProperty") => {
                let mut r = msg.reader();
                let id = r
                    .read_i32()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let prop = r
                    .read_str()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let mut w = MsgWriter::new();
                if !self.write_single_item_prop(&mut w, id, &prop) {
                    return Err(("org.freedesktop.DBus.Error.UnknownProperty", prop));
                }
                Ok(("v", w.into_bytes()))
            }
            (MENU_IFACE | "", "Event") => {
                let mut r = msg.reader();
                let id = r
                    .read_i32()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let event_id = r
                    .read_str()
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                if event_id == "clicked" {
                    self.dispatch_menu_click(id);
                }
                Ok(("", Vec::new()))
            }
            (MENU_IFACE | "", "EventGroup") => {
                let mut r = msg.reader();
                let byte_len = usize::try_from(
                    r.read_u32()
                        .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?,
                )
                .unwrap_or(0);
                r.align(8)
                    .map_err(|e| ("org.freedesktop.DBus.Error.InvalidArgs", e))?;
                let mut remaining = byte_len;
                while remaining > 0 {
                    let Ok(id) = r.read_i32() else { break };
                    let Ok(event_id) = r.read_str() else { break };
                    if r.skip_variant().is_err() || r.read_u32().is_err() {
                        break;
                    }
                    if event_id == "clicked" {
                        self.dispatch_menu_click(id);
                    }
                    remaining = remaining.saturating_sub(16);
                    if r.align(8).is_err() {
                        break;
                    }
                }
                let mut w = MsgWriter::new();
                w.write_array(4, |_| {});
                Ok(("ai", w.into_bytes()))
            }
            (MENU_IFACE | "", "AboutToShow") => {
                let mut w = MsgWriter::new();
                w.write_bool(false);
                Ok(("b", w.into_bytes()))
            }
            (MENU_IFACE | "", "AboutToShowGroup") => {
                let mut w = MsgWriter::new();
                w.write_array(4, |_| {});
                w.write_array(4, |_| {});
                Ok(("aiai", w.into_bytes()))
            }
            _ => Err((
                "org.freedesktop.DBus.Error.UnknownMethod",
                msg.member.clone(),
            )),
        }
    }

    fn dispatch_menu_click(&self, id: i32) {
        match id {
            MENU_ID_OPEN => self.handler.on_open(),
            MENU_ID_QUIT => self.handler.on_quit(),
            _ => {}
        }
    }

    fn write_menu_layout(&self, w: &mut MsgWriter, id: i32, include_children: bool) {
        w.write_struct(|w| {
            w.write_i32(id);
            self.write_item_props(w, id);
            w.write_array(1, |w| {
                if id == MENU_ID_ROOT && include_children {
                    for child in [MENU_ID_OPEN, MENU_ID_QUIT] {
                        w.write_signature("(ia{sv}av)");
                        self.write_menu_layout(w, child, false);
                    }
                }
            });
        });
    }

    fn write_item_props(&self, w: &mut MsgWriter, id: i32) {
        w.write_array(8, |w| match id {
            MENU_ID_ROOT => {
                w.write_dict_entry("children-display", |w| w.write_variant_str("submenu"));
            }
            MENU_ID_OPEN => {
                write_standard_item_entries(w, &escape_dbusmenu_label(&self.labels.open));
            }
            MENU_ID_QUIT => {
                write_standard_item_entries(w, &escape_dbusmenu_label(&self.labels.quit));
            }
            _ => {}
        });
    }

    fn write_single_item_prop(&self, w: &mut MsgWriter, id: i32, prop: &str) -> bool {
        match (id, prop) {
            (MENU_ID_ROOT, "children-display") => w.write_variant_str("submenu"),
            (MENU_ID_OPEN, "label") => {
                w.write_variant_str(&escape_dbusmenu_label(&self.labels.open));
            }
            (MENU_ID_QUIT, "label") => {
                w.write_variant_str(&escape_dbusmenu_label(&self.labels.quit));
            }
            (MENU_ID_OPEN | MENU_ID_QUIT, "type") => w.write_variant_str("standard"),
            (MENU_ID_OPEN | MENU_ID_QUIT, "enabled" | "visible") => w.write_variant_bool(true),
            _ => return false,
        }
        true
    }
}

fn write_standard_item_entries(w: &mut MsgWriter, escaped_label: &str) {
    w.write_dict_entry("type", |w| w.write_variant_str("standard"));
    w.write_dict_entry("label", |w| w.write_variant_str(escaped_label));
    w.write_dict_entry("enabled", |w| w.write_variant_bool(true));
    w.write_dict_entry("visible", |w| w.write_variant_bool(true));
}

fn write_menu_property(w: &mut MsgWriter, name: &str) -> bool {
    match name {
        "Version" => w.write_variant_u32(3),
        "TextDirection" => w.write_variant_str("ltr"),
        "Status" => w.write_variant_str("normal"),
        "IconThemePath" => {
            w.write_signature("as");
            w.write_array(4, |_| {});
        }
        _ => return false,
    }
    true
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

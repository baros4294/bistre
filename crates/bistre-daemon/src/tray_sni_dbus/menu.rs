//! `com.canonical.dbusmenu` layout, property, and event dispatch for [`SniService`].

use crate::dbus_wire::{DbusMsg, MsgWriter};
use crate::tray_config::escape_dbusmenu_label;

use super::{
    DispatchResult, INTROSPECT_IFACE, MENU_ID_ROOT, MENU_IFACE, PEER_IFACE, PROPS_IFACE,
    SniService, TrayHandler,
};

const MENU_ID_OPEN: i32 = 1;
const MENU_ID_QUIT: i32 = 2;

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

impl<H: TrayHandler> SniService<H> {
    pub(super) fn dispatch_menu(&self, msg: &DbusMsg) -> DispatchResult {
        match (msg.interface.as_str(), msg.member.as_str()) {
            (PEER_IFACE, "Ping") => Ok(("", Vec::new())),
            (INTROSPECT_IFACE, "Introspect") => {
                let mut w = MsgWriter::new();
                w.write_str(MENU_INTROSPECT_XML);
                Ok(("s", w.into_bytes()))
            }
            (PROPS_IFACE, "Get") => handle_menu_props_get(msg),
            (PROPS_IFACE, "GetAll") => Ok(("a{sv}", encode_all_menu_properties())),
            (MENU_IFACE | "", "GetLayout") => self.handle_menu_get_layout(msg),
            (MENU_IFACE | "", "GetGroupProperties") => self.handle_menu_group_props(msg),
            (MENU_IFACE | "", "GetProperty") => self.handle_menu_get_property(msg),
            (MENU_IFACE | "", "Event") => self.handle_menu_event(msg),
            (MENU_IFACE | "", "EventGroup") => self.handle_menu_event_group(msg),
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

    fn handle_menu_get_layout(&self, msg: &DbusMsg) -> DispatchResult {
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

    fn handle_menu_group_props(&self, msg: &DbusMsg) -> DispatchResult {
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

    fn handle_menu_get_property(&self, msg: &DbusMsg) -> DispatchResult {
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

    fn handle_menu_event(&self, msg: &DbusMsg) -> DispatchResult {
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

    fn handle_menu_event_group(&self, msg: &DbusMsg) -> DispatchResult {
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

fn handle_menu_props_get(msg: &DbusMsg) -> DispatchResult {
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

fn encode_all_menu_properties() -> Vec<u8> {
    let mut w = MsgWriter::new();
    w.write_array(8, |w| {
        for key in ["Version", "TextDirection", "Status", "IconThemePath"] {
            w.write_dict_entry(key, |w| {
                write_menu_property(w, key);
            });
        }
    });
    w.into_bytes()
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

//! `org.kde.StatusNotifierItem` method and property dispatch for [`SniService`].

use crate::dbus_wire::{DbusMsg, MsgWriter};
use crate::tray_config::fallback_argb32_icon_24;

use super::{
    DispatchResult, INTROSPECT_IFACE, MENU_PATH, PEER_IFACE, PROPS_IFACE, SniService, TrayHandler,
};

const SNI_IFACE: &str = "org.kde.StatusNotifierItem";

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

impl<H: TrayHandler> SniService<H> {
    pub(super) fn dispatch_sni(&self, msg: &DbusMsg) -> DispatchResult {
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
                let (w_px, h_px, pixels) = fallback_argb32_icon_24();
                w.write_signature("a(iiay)");
                w.write_array(8, |w| {
                    w.write_struct(|w| {
                        w.write_i32(w_px);
                        w.write_i32(h_px);
                        w.write_byte_array(&pixels);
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
}

#include "desktop_host_window.h"

#include "desktop_host_raii.h"

namespace bistre_linux {

namespace {

constexpr gint64 kMinWindowWidth = 420;
constexpr gint64 kMinWindowHeight = 480;
constexpr gint64 kMaxWindowDimension = 16384;

gboolean is_wayland_window(GtkWindow* window) {
  if (window == nullptr) return FALSE;
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  if (display == nullptr) return FALSE;
  const gchar* type_name = G_OBJECT_TYPE_NAME(display);
  return type_name != nullptr && g_strstr_len(type_name, -1, "Wayland") != nullptr;
}

FlMethodResponse* build_window_bounds_response(GtkWindow* window) {
  gint w = 1280;
  gint h = 720;
  gtk_window_get_size(window, &w, &h);
  g_autoptr(FlValue) map = fl_value_new_map();
  // Wayland top-level windows cannot query global coordinates (`gtk_window_get_position`
  // always reports `(0, 0)`); omit `x`/`y` so bogus `(0, 0)` bounds are never persisted.
  if (!is_wayland_window(window)) {
    gint x = 0;
    gint y = 0;
    gtk_window_get_position(window, &x, &y);
    fl_value_set_string_take(map, "x", fl_value_new_int(x));
    fl_value_set_string_take(map, "y", fl_value_new_int(y));
  }
  fl_value_set_string_take(map, "width", fl_value_new_int(w));
  fl_value_set_string_take(map, "height", fl_value_new_int(h));
  fl_value_set_string_take(map, "maximized",
                           fl_value_new_bool(gtk_window_is_maximized(window)));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
}

FlMethodResponse* apply_window_bounds(GtkWindow* window, FlValue* args) {
  FlValue* wv = fl_value_lookup_string(args, "width");
  FlValue* hv = fl_value_lookup_string(args, "height");
  FlValue* mv = fl_value_lookup_string(args, "maximized");
  if (wv != nullptr && hv != nullptr &&
      fl_value_get_type(wv) == FL_VALUE_TYPE_INT &&
      fl_value_get_type(hv) == FL_VALUE_TYPE_INT) {
    const gint64 w = fl_value_get_int(wv);
    const gint64 h = fl_value_get_int(hv);
    if (w >= kMinWindowWidth && w <= kMaxWindowDimension &&
        h >= kMinWindowHeight && h <= kMaxWindowDimension) {
      gtk_window_resize(window, static_cast<gint>(w), static_cast<gint>(h));
    }
  }
  if (mv != nullptr && fl_value_get_type(mv) == FL_VALUE_TYPE_BOOL) {
    if (fl_value_get_bool(mv)) {
      gtk_window_maximize(window);
    } else {
      gtk_window_unmaximize(window);
    }
  }
  return make_bool_success(TRUE);
}

FlMethodResponse* handle_set_window_theme(FlValue* args) {
  FlValue* dark_val = fl_value_lookup_string(args, "isDark");
  if (dark_val == nullptr || fl_value_get_type(dark_val) != FL_VALUE_TYPE_BOOL) {
    return make_host_error("linux_invalid_args", "setWindowTheme requires boolean isDark");
  }
  GtkSettings* settings = gtk_settings_get_default();
  if (settings == nullptr) {
    return make_host_error("linux_gtk_settings_unavailable",
                           "Default GtkSettings instance is unavailable");
  }
  g_object_set(settings, "gtk-application-prefer-dark-theme",
               fl_value_get_bool(dark_val), nullptr);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

}  // namespace

FlMethodResponse* desktop_host_handle_window_method(GtkWindow* window,
                                                    const gchar* method,
                                                    FlValue* args,
                                                    gboolean has_map) {
  if (window == nullptr || method == nullptr) {
    return nullptr;
  }
  if (g_strcmp0(method, "presentWindow") == 0) {
    if (has_map) {
      const gchar* token = lookup_optional_string(args, "activationToken");
      if (token != nullptr && *token != '\0') {
        gtk_window_set_startup_id(window, token);
      }
    }
    gtk_window_present(window);
    return make_bool_success(TRUE);
  }
  if (g_strcmp0(method, "quitWindow") == 0) {
    gtk_window_close(window);
    return make_bool_success(TRUE);
  }
  if (has_map && g_strcmp0(method, "setWindowTitle") == 0) {
    const gchar* title = lookup_optional_string(args, "title");
    if (title == nullptr || *title == '\0') {
      return make_host_error("linux_invalid_args", "setWindowTitle requires non-empty title");
    }
    gtk_window_set_title(window, title);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  }
  if (has_map && g_strcmp0(method, "setWindowTheme") == 0) {
    return handle_set_window_theme(args);
  }
  if (g_strcmp0(method, "isWindowFocused") == 0) {
    return make_bool_success(gtk_window_is_active(window));
  }
  if (has_map && g_strcmp0(method, "setWindowUrgent") == 0) {
    FlValue* urgent_val = fl_value_lookup_string(args, "urgent");
    if (urgent_val == nullptr || fl_value_get_type(urgent_val) != FL_VALUE_TYPE_BOOL) {
      return make_host_error("linux_invalid_args", "setWindowUrgent requires boolean urgent");
    }
    const gboolean urgent = fl_value_get_bool(urgent_val);
    gtk_window_set_urgency_hint(window, urgent && !gtk_window_is_active(window));
    return make_bool_success(TRUE);
  }
  if (g_strcmp0(method, "getWindowBounds") == 0) {
    return build_window_bounds_response(window);
  }
  if (has_map && g_strcmp0(method, "setWindowBounds") == 0) {
    return apply_window_bounds(window, args);
  }
  return nullptr;
}

}  // namespace bistre_linux

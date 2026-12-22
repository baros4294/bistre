#include "quick_ask_window.h"

#include <gio/gio.h>
#include <glib/gstdio.h>
#include <unistd.h>

#include <algorithm>
#include <cstdint>
#include <cstring>

#include "flutter/generated_plugin_registrant.h"

struct QuickAskScreenshotState {
  gint ref_count = 1;
  QuickAskLinuxWindow* qa = nullptr;
  FlMethodCall* call = nullptr;
  GDBusConnection* bus = nullptr;
  GCancellable* cancellable = nullptr;
  guint signal_sub_id = 0;
  guint delay_source_id = 0;
  gboolean was_visible = FALSE;
  gboolean finished = FALSE;
};

namespace {

constexpr gint kQuickAskMinWidth = 360;
constexpr gint kQuickAskMinHeight = 320;
constexpr gint kQuickAskDefaultWidth = 460;
constexpr gint kQuickAskDefaultHeight = 540;
constexpr guint kQuickAskMaxDroppedFiles = 16;
constexpr gint kQuickAskMaxFilterPatterns = 16;
constexpr gsize kQuickAskMaxScreenshotBytes = 32 * 1024 * 1024;
constexpr guint kQuickAskScreenshotHideDelayMs = 120;

const gchar* qa_string_arg(FlValue* args, const gchar* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : "";
}

gboolean qa_is_wayland(GtkWindow* window) {
  if (window == nullptr) return FALSE;
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  if (display == nullptr) return FALSE;
  const gchar* type_name = G_OBJECT_TYPE_NAME(display);
  return type_name != nullptr && g_strstr_len(type_name, -1, "Wayland") != nullptr;
}

gchar** build_quick_ask_args(char** base_args) {
  GPtrArray* arr = g_ptr_array_new();
  gboolean has_flag = FALSE;
  if (base_args != nullptr) {
    for (char** p = base_args; *p != nullptr; ++p) {
      if (g_strcmp0(*p, "--quick-ask") == 0) has_flag = TRUE;
      g_ptr_array_add(arr, g_strdup(*p));
    }
  }
  if (!has_flag) {
    g_ptr_array_add(arr, g_strdup("--quick-ask"));
  }
  g_ptr_array_add(arr, nullptr);
  return reinterpret_cast<gchar**>(g_ptr_array_free(arr, FALSE));
}

void qa_apply_x11_clamped_position(GtkWindow* window, gint x, gint y, gint w, gint h) {
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  if (display != nullptr) {
    GdkMonitor* mon = gdk_display_get_monitor_at_point(display, x + w / 2, y + h / 2);
    if (mon == nullptr) {
      mon = gdk_display_get_primary_monitor(display);
    }
    if (mon != nullptr) {
      GdkRectangle work{};
      gdk_monitor_get_workarea(mon, &work);
      if (work.width > 0 && work.height > 0) {
        if (w > work.width) w = work.width;
        if (h > work.height) h = work.height;
        if (x < work.x) x = work.x;
        if (y < work.y) y = work.y;
        if (x + w > work.x + work.width) x = work.x + work.width - w;
        if (y + h > work.y + work.height) y = work.y + work.height - h;
      }
    }
  }
  gtk_window_resize(window, w, h);
  gtk_window_move(window, x, y);
}

void qa_file_dialog_response_cb(GtkNativeDialog* dialog, gint response_id,
                                gpointer user_data) {
  auto* qa = static_cast<QuickAskLinuxWindow*>(user_data);
  if (qa == nullptr || qa->active_dialog != dialog) {
    return;
  }
  FlMethodCall* call = qa->active_dialog_call;
  qa->active_dialog_call = nullptr;
  qa->active_dialog = nullptr;
  if (!qa->shutting_down && qa->window != nullptr) {
    gtk_window_present(qa->window);
  }
  if (qa->suppress_auto_hide_depth > 0) {
    qa->suppress_auto_hide_depth--;
  }
  if (call != nullptr) {
    g_autoptr(FlValue) chosen = nullptr;
    if (response_id == GTK_RESPONSE_ACCEPT) {
      g_autofree gchar* path =
          gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
      if (path != nullptr) chosen = fl_value_new_string(path);
    }
    if (chosen == nullptr) {
      chosen = fl_value_new_null();
    }
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(chosen));
    g_autoptr(GError) error = nullptr;
    if (!fl_method_call_respond(call, response, &error)) {
      g_warning("bistre/desktop_host quick-ask dialog reply failed: %s",
                error != nullptr ? error->message : "unknown");
    }
    g_object_unref(call);
  }
  gtk_native_dialog_destroy(dialog);
  g_object_unref(dialog);
}

void qa_start_pick_file(QuickAskLinuxWindow* qa, FlMethodCall* call, FlValue* args) {
  if (qa->active_dialog != nullptr) {
    g_autoptr(FlValue) none = fl_value_new_null();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    fl_method_call_respond(call, response, nullptr);
    return;
  }
  GtkFileChooserNative* chooser = gtk_file_chooser_native_new(
      qa_string_arg(args, "title"), qa->window, GTK_FILE_CHOOSER_ACTION_OPEN,
      nullptr, nullptr);
  gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(chooser), TRUE);
  GtkFileChooser* files = GTK_FILE_CHOOSER(chooser);
  g_auto(GStrv) patterns =
      g_strsplit(qa_string_arg(args, "filterSpec"), ";", kQuickAskMaxFilterPatterns);
  GtkFileFilter* filter = gtk_file_filter_new();
  gtk_file_filter_set_name(filter, qa_string_arg(args, "filterLabel"));
  guint added = 0;
  for (gchar** pattern = patterns; *pattern != nullptr; ++pattern) {
    if (**pattern != '\0' && g_strcmp0(*pattern, "*.*") != 0) {
      gtk_file_filter_add_pattern(filter, *pattern);
      ++added;
    }
  }
  if (added > 0) {
    gtk_file_chooser_add_filter(files, filter);
  } else {
    g_object_ref_sink(filter);
    g_object_unref(filter);
  }
  qa->suppress_auto_hide_depth++;
  qa->active_dialog = GTK_NATIVE_DIALOG(chooser);
  qa->active_dialog_call = FL_METHOD_CALL(g_object_ref(call));
  g_signal_connect(chooser, "response", G_CALLBACK(qa_file_dialog_response_cb), qa);
  gtk_native_dialog_show(qa->active_dialog);
}

gchar* qa_read_bounded_file(const gchar* path, gsize* out_len) {
  *out_len = 0;
  if (path == nullptr || *path == '\0') return nullptr;
  GStatBuf st{};
  if (g_stat(path, &st) != 0 || st.st_size <= 0 ||
      static_cast<uint64_t>(st.st_size) > kQuickAskMaxScreenshotBytes) {
    return nullptr;
  }
  gchar* contents = nullptr;
  gsize len = 0;
  if (!g_file_get_contents(path, &contents, &len, nullptr) ||
      len == 0 || len > kQuickAskMaxScreenshotBytes) {
    g_free(contents);
    return nullptr;
  }
  *out_len = len;
  return contents;
}

gchar* qa_capture_screenshot_cli_fallback(gboolean is_wayland, gsize* out_len) {
  *out_len = 0;
  g_autofree gchar* tool = is_wayland ? g_find_program_in_path("grim") : nullptr;
  if (tool == nullptr) tool = g_find_program_in_path("scrot");
  if (tool == nullptr) tool = g_find_program_in_path("grim");
  if (tool == nullptr) return nullptr;

  g_autofree gchar* tmp_path = nullptr;
  const gint fd = g_file_open_tmp("bistre_qa_shot_XXXXXX.png", &tmp_path, nullptr);
  if (fd < 0 || tmp_path == nullptr) {
    if (fd >= 0) close(fd);
    return nullptr;
  }
  close(fd);

  gchar* argv[] = {tool, tmp_path, nullptr};
  gint wait_status = 0;
  gchar* bytes = nullptr;
  if (g_spawn_sync(nullptr, argv, nullptr, G_SPAWN_DEFAULT, nullptr, nullptr,
                   nullptr, nullptr, &wait_status, nullptr) &&
      wait_status == 0) {
    bytes = qa_read_bounded_file(tmp_path, out_len);
  }
  g_unlink(tmp_path);
  return bytes;
}

QuickAskScreenshotState* qa_screenshot_ref(QuickAskScreenshotState* st) {
  if (st != nullptr) st->ref_count++;
  return st;
}

void qa_screenshot_unref(QuickAskScreenshotState* st) {
  if (st == nullptr) return;
  if (--st->ref_count <= 0) {
    g_clear_object(&st->cancellable);
    g_clear_object(&st->bus);
    if (st->call != nullptr) {
      g_object_unref(st->call);
      st->call = nullptr;
    }
    delete st;
  }
}

void qa_finish_screenshot(QuickAskScreenshotState* st, gchar* bytes, gsize len) {
  if (st == nullptr || st->finished) {
    g_free(bytes);
    return;
  }
  st->finished = TRUE;
  if (st->cancellable != nullptr) {
    g_cancellable_cancel(st->cancellable);
  }
  if (st->delay_source_id != 0) {
    g_source_remove(st->delay_source_id);
    st->delay_source_id = 0;
  }
  if (st->bus != nullptr && st->signal_sub_id != 0) {
    g_dbus_connection_signal_unsubscribe(st->bus, st->signal_sub_id);
    st->signal_sub_id = 0;
  }
  if (st->qa != nullptr) {
    if (st->qa->active_screenshot == st) {
      st->qa->active_screenshot = nullptr;
    }
    if (st->was_visible && !st->qa->shutting_down) {
      quick_ask_linux_show(st->qa, nullptr);
    }
    if (st->qa->suppress_auto_hide_depth > 0) {
      st->qa->suppress_auto_hide_depth--;
    }
  }
  if (st->call != nullptr) {
    g_autoptr(FlValue) val =
        (bytes != nullptr && len > 0)
            ? fl_value_new_uint8_list(reinterpret_cast<const uint8_t*>(bytes), len)
            : fl_value_new_null();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    fl_method_call_respond(st->call, response, nullptr);
    g_object_unref(st->call);
    st->call = nullptr;
  }
  g_free(bytes);
  qa_screenshot_unref(st);
}

void qa_portal_screenshot_response_cb(GDBusConnection* connection,
                                      const gchar* sender_name,
                                      const gchar* object_path,
                                      const gchar* interface_name,
                                      const gchar* signal_name,
                                      GVariant* parameters,
                                      gpointer user_data) {
  (void)connection;
  (void)sender_name;
  (void)object_path;
  (void)interface_name;
  (void)signal_name;
  auto* st = static_cast<QuickAskScreenshotState*>(user_data);
  if (st == nullptr || st->finished) return;
  guint32 code = 1;
  g_autoptr(GVariant) results = nullptr;
  if (parameters != nullptr && g_variant_is_of_type(parameters, G_VARIANT_TYPE("(ua{sv})"))) {
    g_variant_get(parameters, "(u@a{sv})", &code, &results);
  }
  if (code != 0 || results == nullptr) {
    qa_finish_screenshot(st, nullptr, 0);
    return;
  }
  const gchar* uri = nullptr;
  if (!g_variant_lookup(results, "uri", "&s", &uri) || uri == nullptr) {
    qa_finish_screenshot(st, nullptr, 0);
    return;
  }
  g_autofree gchar* path = g_filename_from_uri(uri, nullptr, nullptr);
  gsize len = 0;
  gchar* bytes = qa_read_bounded_file(path, &len);
  qa_finish_screenshot(st, bytes, len);
}

void qa_portal_screenshot_call_cb(GObject* source, GAsyncResult* res, gpointer user_data) {
  auto* st = static_cast<QuickAskScreenshotState*>(user_data);
  if (st == nullptr) return;
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply =
      g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), res, &error);
  if (!st->finished && (reply == nullptr || error != nullptr)) {
    const gboolean is_wayland =
        st->qa != nullptr && qa_is_wayland(st->qa->window);
    gsize len = 0;
    gchar* bytes = qa_capture_screenshot_cli_fallback(is_wayland, &len);
    qa_finish_screenshot(st, bytes, len);
  }
  qa_screenshot_unref(st);
}

gboolean qa_screenshot_after_hide_cb(gpointer user_data) {
  auto* st = static_cast<QuickAskScreenshotState*>(user_data);
  if (st == nullptr || st->finished) return G_SOURCE_REMOVE;
  st->delay_source_id = 0;
  const gboolean is_wayland =
      st->qa != nullptr && qa_is_wayland(st->qa->window);

  g_autoptr(GError) bus_err = nullptr;
  st->bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &bus_err);
  const gchar* unique =
      st->bus != nullptr ? g_dbus_connection_get_unique_name(st->bus) : nullptr;
  if (st->bus == nullptr || unique == nullptr || *unique == '\0') {
    gsize len = 0;
    gchar* bytes = qa_capture_screenshot_cli_fallback(is_wayland, &len);
    qa_finish_screenshot(st, bytes, len);
    return G_SOURCE_REMOVE;
  }

  g_autofree gchar* sender_clean = g_strdup(*unique == ':' ? unique + 1 : unique);
  for (gchar* p = sender_clean; *p != '\0'; ++p) {
    if (*p == '.') *p = '_';
  }
  g_autofree gchar* token = g_strdup_printf("bistre_qa_%u", g_random_int());
  g_autofree gchar* req_path = g_strdup_printf(
      "/org/freedesktop/portal/desktop/request/%s/%s", sender_clean, token);
  st->signal_sub_id = g_dbus_connection_signal_subscribe(
      st->bus, "org.freedesktop.portal.Desktop", "org.freedesktop.portal.Request",
      "Response", req_path, nullptr, G_DBUS_SIGNAL_FLAGS_NO_MATCH_RULE,
      qa_portal_screenshot_response_cb, st, nullptr);

  GVariantBuilder opts;
  g_variant_builder_init(&opts, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&opts, "{sv}", "handle_token", g_variant_new_string(token));
  g_variant_builder_add(&opts, "{sv}", "interactive", g_variant_new_boolean(FALSE));
  g_dbus_connection_call(
      st->bus, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
      "org.freedesktop.portal.Screenshot", "Screenshot",
      g_variant_new("(sa{sv})", "", &opts), G_VARIANT_TYPE("(o)"),
      G_DBUS_CALL_FLAGS_NONE, 10000, st->cancellable,
      qa_portal_screenshot_call_cb, qa_screenshot_ref(st));
  return G_SOURCE_REMOVE;
}

void qa_start_screenshot(QuickAskLinuxWindow* qa, FlMethodCall* call) {
  if (qa->active_screenshot != nullptr) {
    g_autoptr(FlValue) none = fl_value_new_null();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    fl_method_call_respond(call, response, nullptr);
    return;
  }
  auto* st = new QuickAskScreenshotState();
  st->qa = qa;
  st->call = FL_METHOD_CALL(g_object_ref(call));
  st->cancellable = g_cancellable_new();
  st->was_visible = gtk_widget_get_visible(GTK_WIDGET(qa->window));
  qa->suppress_auto_hide_depth++;
  qa->active_screenshot = st;
  if (st->was_visible) {
    gtk_widget_hide(GTK_WIDGET(qa->window));
  }
  st->delay_source_id =
      g_timeout_add(kQuickAskScreenshotHideDelayMs, qa_screenshot_after_hide_cb, st);
}

void qa_drag_data_received_cb(GtkWidget* widget, GdkDragContext* context, gint x,
                              gint y, GtkSelectionData* data, guint info, guint time,
                              gpointer user_data) {
  (void)widget;
  (void)x;
  (void)y;
  (void)info;
  auto* qa = static_cast<QuickAskLinuxWindow*>(user_data);
  FlMethodChannel* channel = qa != nullptr ? qa->channel : nullptr;
  g_auto(GStrv) uris = gtk_selection_data_get_uris(data);
  g_autoptr(FlValue) paths = fl_value_new_list();
  guint count = 0;
  for (gchar** uri = uris;
       uri != nullptr && *uri != nullptr && count < kQuickAskMaxDroppedFiles; ++uri) {
    g_autofree gchar* path = g_filename_from_uri(*uri, nullptr, nullptr);
    if (path != nullptr && g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
      fl_value_append_take(paths, fl_value_new_string(path));
      ++count;
    }
  }
  if (count > 0 && channel != nullptr) {
    fl_method_channel_invoke_method(channel, "onFilesDropped", paths, nullptr, nullptr,
                                    nullptr);
  }
  gtk_drag_finish(context, count > 0 && channel != nullptr, FALSE, time);
}

void qa_method_cb(FlMethodChannel* channel, FlMethodCall* call, gpointer user_data) {
  (void)channel;
  auto* qa = static_cast<QuickAskLinuxWindow*>(user_data);
  if (qa == nullptr || qa->window == nullptr) {
    g_autoptr(FlMethodResponse) resp =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(call, resp, nullptr);
    return;
  }
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  const gboolean has_map = args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP;
  if (has_map && g_strcmp0(method, "pickLocalFile") == 0) {
    qa_start_pick_file(qa, call, args);
    return;
  }
  if (g_strcmp0(method, "captureQuickAskScreenshot") == 0) {
    qa_start_screenshot(qa, call);
    return;
  }
  g_autoptr(FlMethodResponse) response = nullptr;

  if (g_strcmp0(method, "hideQuickAskWindow") == 0) {
    quick_ask_linux_hide(qa);
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else if (has_map && g_strcmp0(method, "setQuickAskPinned") == 0) {
    FlValue* pv = fl_value_lookup_string(args, "pinned");
    if (pv != nullptr && fl_value_get_type(pv) == FL_VALUE_TYPE_BOOL) {
      qa->pinned = fl_value_get_bool(pv);
    }
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else if (g_strcmp0(method, "openInMainWindow") == 0) {
    const gchar* thread_id = has_map ? qa_string_arg(args, "threadId") : "";
    quick_ask_linux_hide(qa);
    if (qa->on_open_in_main != nullptr) {
      qa->on_open_in_main(thread_id, qa->user_data);
    }
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else if (has_map && g_strcmp0(method, "setWindowTitle") == 0) {
    const gchar* title = qa_string_arg(args, "title");
    if (title != nullptr && *title != '\0') {
      gtk_window_set_title(qa->window, title);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (has_map && g_strcmp0(method, "setWindowTheme") == 0) {
    FlValue* dark_val = fl_value_lookup_string(args, "isDark");
    if (dark_val != nullptr && fl_value_get_type(dark_val) == FL_VALUE_TYPE_BOOL) {
      GtkSettings* settings = gtk_settings_get_default();
      if (settings != nullptr) {
        g_object_set(settings, "gtk-application-prefer-dark-theme",
                     fl_value_get_bool(dark_val), nullptr);
      }
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "getQuickAskBounds") == 0) {
    gint w = kQuickAskDefaultWidth;
    gint h = kQuickAskDefaultHeight;
    gtk_window_get_size(qa->window, &w, &h);
    g_autoptr(FlValue) map = fl_value_new_map();
    // Respect Wayland coordinate limits: omit x/y on Wayland so (0, 0) is never saved.
    if (!qa_is_wayland(qa->window)) {
      gint x = 0, y = 0;
      gtk_window_get_position(qa->window, &x, &y);
      fl_value_set_string_take(map, "x", fl_value_new_int(x));
      fl_value_set_string_take(map, "y", fl_value_new_int(y));
    }
    fl_value_set_string_take(map, "width", fl_value_new_int(w));
    fl_value_set_string_take(map, "height", fl_value_new_int(h));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(map));
  } else if (has_map && g_strcmp0(method, "setQuickAskBounds") == 0) {
    FlValue* wv = fl_value_lookup_string(args, "width");
    FlValue* hv = fl_value_lookup_string(args, "height");
    gint w = (wv != nullptr && fl_value_get_type(wv) == FL_VALUE_TYPE_INT)
                 ? static_cast<gint>(fl_value_get_int(wv))
                 : kQuickAskDefaultWidth;
    gint h = (hv != nullptr && fl_value_get_type(hv) == FL_VALUE_TYPE_INT)
                 ? static_cast<gint>(fl_value_get_int(hv))
                 : kQuickAskDefaultHeight;
    w = std::max(w, kQuickAskMinWidth);
    h = std::max(h, kQuickAskMinHeight);
    FlValue* xv = fl_value_lookup_string(args, "x");
    FlValue* yv = fl_value_lookup_string(args, "y");
    if (!qa_is_wayland(qa->window) && xv != nullptr && yv != nullptr &&
        fl_value_get_type(xv) == FL_VALUE_TYPE_INT &&
        fl_value_get_type(yv) == FL_VALUE_TYPE_INT) {
      qa_apply_x11_clamped_position(
          qa->window, static_cast<gint>(fl_value_get_int(xv)),
          static_cast<gint>(fl_value_get_int(yv)), w, h);
    } else {
      gtk_window_resize(qa->window, w, h);
    }
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    g_warning("bistre/desktop_host quick-ask reply failed: %s",
              error != nullptr ? error->message : "unknown");
  }
}

gboolean qa_delete_event_cb(GtkWidget* widget, GdkEvent* event, gpointer user_data) {
  (void)event;
  auto* qa = static_cast<QuickAskLinuxWindow*>(user_data);
  if (qa != nullptr && !qa->shutting_down) {
    gtk_widget_hide(widget);
    return TRUE;
  }
  return FALSE;
}

void qa_active_changed_cb(GObject* obj, GParamSpec* pspec, gpointer user_data) {
  (void)pspec;
  auto* qa = static_cast<QuickAskLinuxWindow*>(user_data);
  if (qa == nullptr || qa->shutting_down || qa->pinned ||
      qa->suppress_auto_hide_depth > 0) {
    return;
  }
  GtkWindow* win = GTK_WINDOW(obj);
  if (gtk_widget_get_visible(GTK_WIDGET(win)) && !gtk_window_is_active(win)) {
    gtk_widget_hide(GTK_WIDGET(win));
  }
}

gboolean qa_configure_event_cb(GtkWidget* widget, GdkEventConfigure* event,
                               gpointer user_data) {
  auto* qa = static_cast<QuickAskLinuxWindow*>(user_data);
  if (qa == nullptr || qa->channel == nullptr || !gtk_widget_get_visible(widget)) {
    return FALSE;
  }
  if (event->width < kQuickAskMinWidth || event->height < kQuickAskMinHeight) {
    return FALSE;
  }
  g_autoptr(FlValue) map = fl_value_new_map();
  if (!qa_is_wayland(GTK_WINDOW(widget))) {
    fl_value_set_string_take(map, "x", fl_value_new_int(event->x));
    fl_value_set_string_take(map, "y", fl_value_new_int(event->y));
  }
  fl_value_set_string_take(map, "width", fl_value_new_int(event->width));
  fl_value_set_string_take(map, "height", fl_value_new_int(event->height));
  fl_method_channel_invoke_method(qa->channel, "onQuickAskBoundsChanged", map,
                                  nullptr, nullptr, nullptr);
  return FALSE;
}

void qa_first_frame_cb(QuickAskLinuxWindow* qa, FlView* view) {
  (void)view;
  if (qa == nullptr || qa->shutting_down) return;
  qa->first_frame_ready = TRUE;
  if (qa->pending_show) {
    qa->pending_show = FALSE;
    g_autofree gchar* token = qa->pending_activation_token;
    qa->pending_activation_token = nullptr;
    quick_ask_linux_show(qa, token);
  }
}

}  // namespace

QuickAskLinuxWindow* quick_ask_linux_create(GtkApplication* app,
                                            char** base_dart_args,
                                            QuickAskOpenInMainCb on_open_in_main,
                                            gpointer user_data) {
  auto* qa = new QuickAskLinuxWindow();
  qa->on_open_in_main = on_open_in_main;
  qa->user_data = user_data;

  GtkWindow* window = GTK_WINDOW(gtk_application_window_new(app));
  qa->window = window;
  gtk_window_set_title(window, "Quick Ask - Bistre");
  gtk_window_set_default_size(window, kQuickAskDefaultWidth, kQuickAskDefaultHeight);
  gtk_window_set_keep_above(window, TRUE);
  gtk_window_set_skip_taskbar_hint(window, TRUE);
  gtk_window_set_type_hint(window, GDK_WINDOW_TYPE_HINT_UTILITY);

  GdkGeometry min_hints{};
  min_hints.min_width = kQuickAskMinWidth;
  min_hints.min_height = kQuickAskMinHeight;
  gtk_window_set_geometry_hints(window, nullptr, &min_hints, GDK_HINT_MIN_SIZE);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  g_auto(GStrv) qa_args = build_quick_ask_args(base_dart_args);
  fl_dart_project_set_dart_entrypoint_arguments(project, qa_args);
  const gchar* impeller = g_getenv("BISTRE_IMPELLER");
  const gboolean impeller_off =
      impeller != nullptr && (g_strcmp0(impeller, "off") == 0 ||
                              g_strcmp0(impeller, "false") == 0 ||
                              g_strcmp0(impeller, "0") == 0);
  fl_dart_project_set_enable_impeller(project, !impeller_off);

  FlView* view = fl_view_new(project);
  qa->view = view;
  GdkRGBA bg{};
  gboolean prefer_dark = FALSE;
  GtkSettings* gtk_settings = gtk_settings_get_default();
  if (gtk_settings != nullptr) {
    g_object_get(gtk_settings, "gtk-application-prefer-dark-theme", &prefer_dark, nullptr);
  }
  gdk_rgba_parse(&bg, prefer_dark ? "#19120D" : "#F6EFE2");
  fl_view_set_background_color(view, &bg);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(qa_first_frame_cb), qa);
  gtk_widget_realize(GTK_WIDGET(view));
  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  qa->channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "bistre/desktop_host", FL_METHOD_CODEC(codec));
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, nullptr, 0, GDK_ACTION_COPY);
  gtk_drag_dest_add_uri_targets(GTK_WIDGET(view));
  g_signal_connect(view, "drag-data-received", G_CALLBACK(qa_drag_data_received_cb), qa);
  fl_method_channel_set_method_call_handler(qa->channel, qa_method_cb, qa, nullptr);

  g_signal_connect(window, "delete-event", G_CALLBACK(qa_delete_event_cb), qa);
  g_signal_connect(window, "notify::is-active", G_CALLBACK(qa_active_changed_cb), qa);
  g_signal_connect(window, "configure-event", G_CALLBACK(qa_configure_event_cb), qa);
  return qa;
}

void quick_ask_linux_show(QuickAskLinuxWindow* qa, const gchar* activation_token) {
  if (qa == nullptr || qa->window == nullptr || qa->shutting_down) return;
  if (!qa->first_frame_ready) {
    qa->pending_show = TRUE;
    g_clear_pointer(&qa->pending_activation_token, g_free);
    if (activation_token != nullptr && *activation_token != '\0') {
      qa->pending_activation_token = g_strdup(activation_token);
    }
    return;
  }
  if (activation_token != nullptr && *activation_token != '\0') {
    gtk_window_set_startup_id(qa->window, activation_token);
  }
  gtk_window_set_keep_above(qa->window, TRUE);
  gtk_widget_show(GTK_WIDGET(qa->window));
  gtk_window_present(qa->window);
  if (qa->view != nullptr) {
    gtk_widget_grab_focus(GTK_WIDGET(qa->view));
  }
  if (qa->channel != nullptr) {
    fl_method_channel_invoke_method(qa->channel, "onQuickAskShown", nullptr,
                                    nullptr, nullptr, nullptr);
  }
}

void quick_ask_linux_hide(QuickAskLinuxWindow* qa) {
  if (qa == nullptr || qa->window == nullptr) return;
  qa->pending_show = FALSE;
  gtk_widget_hide(GTK_WIDGET(qa->window));
}

void quick_ask_linux_destroy(QuickAskLinuxWindow* qa) {
  if (qa == nullptr) return;
  qa->shutting_down = TRUE;
  if (qa->active_screenshot != nullptr) {
    QuickAskScreenshotState* st = qa->active_screenshot;
    qa->active_screenshot = nullptr;
    st->qa = nullptr;
    qa_finish_screenshot(st, nullptr, 0);
  }
  if (qa->active_dialog != nullptr) {
    GtkNativeDialog* dialog = qa->active_dialog;
    qa->active_dialog = nullptr;
    gtk_native_dialog_destroy(dialog);
    g_object_unref(dialog);
  }
  if (qa->active_dialog_call != nullptr) {
    FlMethodCall* call = qa->active_dialog_call;
    qa->active_dialog_call = nullptr;
    g_autoptr(FlValue) none = fl_value_new_null();
    g_autoptr(FlMethodResponse) resp =
        FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    fl_method_call_respond(call, resp, nullptr);
    g_object_unref(call);
  }
  g_clear_pointer(&qa->pending_activation_token, g_free);
  if (qa->channel != nullptr) {
    fl_method_channel_set_method_call_handler(qa->channel, nullptr, nullptr, nullptr);
    g_clear_object(&qa->channel);
  }
  if (qa->window != nullptr) {
    GtkWindow* win = qa->window;
    qa->window = nullptr;
    gtk_widget_destroy(GTK_WIDGET(win));
  }
  delete qa;
}

#include "quick_ask_window.h"

#include <algorithm>
#include <cstring>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr gint kQuickAskMinWidth = 360;
constexpr gint kQuickAskMinHeight = 320;
constexpr gint kQuickAskDefaultWidth = 460;
constexpr gint kQuickAskDefaultHeight = 540;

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
  if (qa == nullptr || qa->shutting_down || qa->pinned) return;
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

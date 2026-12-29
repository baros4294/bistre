#include "desktop_host_channel.h"

#include <cstdint>
#include <limits>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#include "host_media.h"
#include "host_mic.h"

struct PendingHandoff {
  gchar* id;
  gchar* kind;
  gchar* thread_id;
};

struct DesktopHostChannel {
  GtkWindow* window = nullptr;
  GWeakRef view_ref{};
  gulong drag_handler_id = 0;
  FlMethodChannel* channel = nullptr;
  GtkNativeDialog* active_dialog = nullptr;
  FlMethodCall* active_dialog_call = nullptr;
  guint trim_idle_id = 0;
  FlMethodCall* trim_call = nullptr;
  GQueue* pending_handoffs = nullptr;
};

namespace {

// Most files one drop sends, as on Windows.
constexpr guint kMaxDroppedFiles = 16;

// Most `;`-joined patterns one dialog filter takes.
constexpr gint kMaxFilterPatterns = 16;

// Most pixels and largest side of a copied picture (Dart scales larger ones down first).
constexpr uint64_t kMaxCopiedDimension = 16384;
constexpr uint64_t kMaxCopiedPixels = 4096ULL * 4096ULL;

void pending_handoff_free(gpointer data) {
  auto* item = static_cast<PendingHandoff*>(data);
  if (item == nullptr) return;
  g_free(item->id);
  g_free(item->kind);
  g_free(item->thread_id);
  g_free(item);
}

void clear_pending_handoffs(DesktopHostChannel* host) {
  if (host == nullptr || host->pending_handoffs == nullptr) return;
  g_queue_free_full(host->pending_handoffs, pending_handoff_free);
  host->pending_handoffs = nullptr;
}

void respond_checked(FlMethodCall* call, FlMethodResponse* response, const char* context) {
  if (call == nullptr || response == nullptr) return;
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    g_warning("bistre/desktop_host %s reply failed: %s",
              context,
              error != nullptr ? error->message : "unknown");
  }
}

const gchar* string_arg(FlValue* args, const gchar* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : "";
}

gboolean is_wayland_window(GtkWindow* window) {
  if (window == nullptr) return FALSE;
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  if (display == nullptr) return FALSE;
  const gchar* type_name = G_OBJECT_TYPE_NAME(display);
  return type_name != nullptr && g_strstr_len(type_name, -1, "Wayland") != nullptr;
}

void file_dialog_response_cb(GtkNativeDialog* dialog, gint response_id, gpointer user_data) {
  auto* host = static_cast<DesktopHostChannel*>(user_data);
  if (host == nullptr || host->active_dialog != dialog) {
    return;
  }
  FlMethodCall* call = host->active_dialog_call;
  host->active_dialog_call = nullptr;
  host->active_dialog = nullptr;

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
    respond_checked(call, response, "dialog");
    g_object_unref(call);
  }
  gtk_native_dialog_destroy(dialog);
  g_object_unref(dialog);
}

// Parent-attached async native dialog (XDG Desktop Portal where available) to open/save one
// file or pick a folder without blocking the GTK main loop.
void start_choose_file(DesktopHostChannel* host, GtkWindow* window, FlMethodCall* call,
                       FlValue* args, GtkFileChooserAction action) {
  if (host->active_dialog != nullptr) {
    g_autoptr(FlValue) none = fl_value_new_null();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    respond_checked(call, response, "dialog busy");
    return;
  }
  GtkFileChooserNative* chooser =
      gtk_file_chooser_native_new(string_arg(args, "title"), window, action, nullptr, nullptr);
  gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(chooser), TRUE);
  GtkFileChooser* files = GTK_FILE_CHOOSER(chooser);
  if (action == GTK_FILE_CHOOSER_ACTION_SAVE) {
    gtk_file_chooser_set_do_overwrite_confirmation(files, TRUE);
    gtk_file_chooser_set_current_name(files, string_arg(args, "defaultName"));
  }
  if (action != GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER) {
    g_auto(GStrv) patterns = g_strsplit(string_arg(args, "filterSpec"), ";", kMaxFilterPatterns);
    GtkFileFilter* filter = gtk_file_filter_new();
    gtk_file_filter_set_name(filter, string_arg(args, "filterLabel"));
    guint added = 0;
    for (gchar** pattern = patterns; *pattern != nullptr; ++pattern) {
      if (**pattern != '\0' && g_strcmp0(*pattern, "*.*") != 0) {
        gtk_file_filter_add_pattern(filter, *pattern);
        ++added;
      }
    }
    // The chooser takes the floating filter; with no pattern every file shows.
    if (added > 0) {
      gtk_file_chooser_add_filter(files, filter);
    } else {
      g_object_ref_sink(filter);
      g_object_unref(filter);
    }
  }
  host->active_dialog = GTK_NATIVE_DIALOG(chooser);
  host->active_dialog_call = FL_METHOD_CALL(g_object_ref(call));
  g_signal_connect(chooser, "response", G_CALLBACK(file_dialog_response_cb), host);
  gtk_native_dialog_show(host->active_dialog);
}

// Straight RGBA pixels (`rgba`, `width`, `height`) onto the clipboard as a picture.
gboolean copy_picture(FlValue* args) {
  FlValue* rgba = fl_value_lookup_string(args, "rgba");
  FlValue* width = fl_value_lookup_string(args, "width");
  FlValue* height = fl_value_lookup_string(args, "height");
  if (rgba == nullptr || width == nullptr || height == nullptr ||
      fl_value_get_type(rgba) != FL_VALUE_TYPE_UINT8_LIST ||
      fl_value_get_type(width) != FL_VALUE_TYPE_INT ||
      fl_value_get_type(height) != FL_VALUE_TYPE_INT) {
    g_warning("bistre/desktop_host copyPicture rejected invalid argument types");
    return FALSE;
  }
  const gint64 w_signed = fl_value_get_int(width);
  const gint64 h_signed = fl_value_get_int(height);
  if (w_signed <= 0 || h_signed <= 0) {
    return FALSE;
  }
  const uint64_t w = static_cast<uint64_t>(w_signed);
  const uint64_t h = static_cast<uint64_t>(h_signed);
  if (w > kMaxCopiedDimension || h > kMaxCopiedDimension ||
      h > kMaxCopiedPixels / w) {
    g_warning("bistre/desktop_host copyPicture rejected oversized image");
    return FALSE;
  }
  const uint64_t rowstride = w * 4ULL;
  if (rowstride > static_cast<uint64_t>(std::numeric_limits<int>::max()) ||
      rowstride > std::numeric_limits<size_t>::max() / h) {
    return FALSE;
  }
  const uint64_t expected_bytes = rowstride * h;
  if (fl_value_get_length(rgba) != static_cast<size_t>(expected_bytes)) {
    g_warning("bistre/desktop_host copyPicture buffer length mismatch");
    return FALSE;
  }
  g_autoptr(GBytes) bytes = g_bytes_new(fl_value_get_uint8_list(rgba), fl_value_get_length(rgba));
  g_autoptr(GdkPixbuf) pixbuf = gdk_pixbuf_new_from_bytes(
      bytes, GDK_COLORSPACE_RGB, TRUE, 8, static_cast<int>(w), static_cast<int>(h),
      static_cast<int>(rowstride));
  if (pixbuf == nullptr) {
    g_warning("bistre/desktop_host copyPicture failed to allocate GdkPixbuf");
    return FALSE;
  }
  GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  if (clipboard == nullptr) {
    g_warning("bistre/desktop_host copyPicture could not acquire GTK clipboard");
    return FALSE;
  }
  gtk_clipboard_set_image(clipboard, pixbuf);
  gtk_clipboard_set_can_store(clipboard, nullptr, 0);
  // Persist copied image across exit on X11/XWayland; native Wayland exit persistence depends
  // on compositor ext-data-control support.
  gtk_clipboard_store(clipboard);
  return TRUE;
}

// Runs after queued GTK/engine platform work drains so freed pages return to Linux.
gboolean complete_trim_host_memory_cb(gpointer user_data) {
  auto* host = static_cast<DesktopHostChannel*>(user_data);
  if (host == nullptr) return G_SOURCE_REMOVE;
  host->trim_idle_id = 0;
  FlMethodCall* call = host->trim_call;
  host->trim_call = nullptr;
#ifdef __GLIBC__
  malloc_trim(0);
#endif
  if (call != nullptr) {
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
    respond_checked(call, response, "trim");
    g_object_unref(call);
  }
  return G_SOURCE_REMOVE;
}

FlMethodResponse* build_window_bounds_response(GtkWindow* window) {
  gint w = 1280, h = 720;
  gtk_window_get_size(window, &w, &h);
  g_autoptr(FlValue) map = fl_value_new_map();
  // Wayland top-level windows cannot query global coordinates (`gtk_window_get_position`
  // always reports `(0, 0)`); omit `x`/`y` so bogus `(0, 0)` bounds are never persisted.
  if (!is_wayland_window(window)) {
    gint x = 0, y = 0;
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
    const gint w = static_cast<gint>(fl_value_get_int(wv));
    const gint h = static_cast<gint>(fl_value_get_int(hv));
    if (w >= 420 && h >= 480) {
      gtk_window_resize(window, w, h);
    }
  }
  if (mv != nullptr && fl_value_get_type(mv) == FL_VALUE_TYPE_BOOL) {
    if (fl_value_get_bool(mv)) {
      gtk_window_maximize(window);
    } else {
      gtk_window_unmaximize(window);
    }
  }
  g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
}

FlMethodResponse* consume_pending_handoffs(DesktopHostChannel* host) {
  g_autoptr(FlValue) list = fl_value_new_list();
  if (host->pending_handoffs != nullptr) {
    while (!g_queue_is_empty(host->pending_handoffs)) {
      auto* item = static_cast<PendingHandoff*>(g_queue_pop_head(host->pending_handoffs));
      if (item == nullptr) continue;
      g_autoptr(FlValue) payload = fl_value_new_map();
      fl_value_set_string_take(
          payload, "threadId",
          fl_value_new_string(item->thread_id != nullptr ? item->thread_id : ""));
      g_autoptr(FlValue) entry = fl_value_new_map();
      fl_value_set_string_take(entry, "id", fl_value_new_string(item->id));
      fl_value_set_string_take(entry, "kind", fl_value_new_string(item->kind));
      fl_value_set_string_take(entry, "payload", fl_value_ref(payload));
      fl_value_append_take(list, fl_value_ref(entry));
      pending_handoff_free(item);
    }
  }
  return FL_METHOD_RESPONSE(fl_method_success_response_new(list));
}

FlMethodResponse* handle_sync_host_method(DesktopHostChannel* host, GtkWindow* window,
                                          const gchar* method, FlValue* args, gboolean has_map) {
  if (has_map && g_strcmp0(method, "playMediaFile") == 0) {
    g_autoptr(FlValue) started = fl_value_new_bool(host_media_play(string_arg(args, "path")));
    return FL_METHOD_RESPONSE(fl_method_success_response_new(started));
  }
  if (g_strcmp0(method, "stopAudioPlayback") == 0) {
    host_media_stop();
    g_autoptr(FlValue) stopped = fl_value_new_bool(TRUE);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(stopped));
  }
  if (g_strcmp0(method, "startMicCapture") == 0) {
    const gchar* err_code = nullptr;
    g_autofree gchar* err_detail = nullptr;
    if (host_mic_start(&err_code, &err_detail)) {
      g_autoptr(FlValue) started = fl_value_new_bool(TRUE);
      return FL_METHOD_RESPONSE(fl_method_success_response_new(started));
    }
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        err_code != nullptr ? err_code : "linux_mic_failed",
        err_detail != nullptr ? err_detail : "Microphone capture failed to start",
        nullptr));
  }
  if (g_strcmp0(method, "stopMicCapture") == 0) {
    host_mic_stop();
    g_autoptr(FlValue) stopped = fl_value_new_bool(TRUE);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(stopped));
  }
  if (has_map && g_strcmp0(method, "copyPicture") == 0) {
    g_autoptr(FlValue) copied = fl_value_new_bool(copy_picture(args));
    return FL_METHOD_RESPONSE(fl_method_success_response_new(copied));
  }
  if (g_strcmp0(method, "presentWindow") == 0) {
    if (has_map) {
      const gchar* token = string_arg(args, "activationToken");
      if (token != nullptr && *token != '\0') {
        gtk_window_set_startup_id(window, token);
      }
    }
    gtk_window_present(window);
    g_autoptr(FlValue) shown = fl_value_new_bool(TRUE);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(shown));
  }
  if (g_strcmp0(method, "quitWindow") == 0) {
    gtk_window_close(window);
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  }
  if (has_map && g_strcmp0(method, "setWindowTitle") == 0) {
    const gchar* title = string_arg(args, "title");
    if (title != nullptr && *title != '\0') {
      gtk_window_set_title(window, title);
    }
    return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  }
  if (has_map && g_strcmp0(method, "setWindowTheme") == 0) {
    FlValue* dark_val = fl_value_lookup_string(args, "isDark");
    if (dark_val != nullptr && fl_value_get_type(dark_val) == FL_VALUE_TYPE_BOOL) {
      GtkSettings* settings = gtk_settings_get_default();
      if (settings != nullptr) {
        g_object_set(settings, "gtk-application-prefer-dark-theme",
                     fl_value_get_bool(dark_val), nullptr);
      }
    }
    return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  }
  if (g_strcmp0(method, "isWindowFocused") == 0) {
    g_autoptr(FlValue) active = fl_value_new_bool(gtk_window_is_active(window));
    return FL_METHOD_RESPONSE(fl_method_success_response_new(active));
  }
  if (has_map && g_strcmp0(method, "setWindowUrgent") == 0) {
    FlValue* urgent_val = fl_value_lookup_string(args, "urgent");
    const gboolean urgent = urgent_val != nullptr &&
                            fl_value_get_type(urgent_val) == FL_VALUE_TYPE_BOOL &&
                            fl_value_get_bool(urgent_val);
    gtk_window_set_urgency_hint(window, urgent && !gtk_window_is_active(window));
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  }
  if (g_strcmp0(method, "getWindowBounds") == 0) {
    return build_window_bounds_response(window);
  }
  if (has_map && g_strcmp0(method, "setWindowBounds") == 0) {
    return apply_window_bounds(window, args);
  }
  if (g_strcmp0(method, "consumePendingHandoffs") == 0) {
    return consume_pending_handoffs(host);
  }
  return FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
}

void host_method_cb(FlMethodChannel* channel, FlMethodCall* call, gpointer user_data) {
  (void)channel;
  auto* host = static_cast<DesktopHostChannel*>(user_data);
  GtkWindow* window = host != nullptr ? host->window : nullptr;
  if (window == nullptr) {
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    respond_checked(call, response, "teardown");
    return;
  }
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  const gboolean has_map = args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP;
  if (has_map && g_strcmp0(method, "saveLocalFile") == 0) {
    start_choose_file(host, window, call, args, GTK_FILE_CHOOSER_ACTION_SAVE);
    return;
  }
  if (has_map && g_strcmp0(method, "pickLocalFile") == 0) {
    start_choose_file(host, window, call, args, GTK_FILE_CHOOSER_ACTION_OPEN);
    return;
  }
  if (has_map && g_strcmp0(method, "pickLocalFolder") == 0) {
    start_choose_file(host, window, call, args, GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER);
    return;
  }
  if (g_strcmp0(method, "trimHostMemory") == 0) {
    if (host->trim_idle_id != 0) {
      g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
      g_autoptr(FlMethodResponse) response =
          FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
      respond_checked(call, response, "trim coalesced");
      return;
    }
    host->trim_call = FL_METHOD_CALL(g_object_ref(call));
    host->trim_idle_id = g_idle_add_full(G_PRIORITY_LOW, complete_trim_host_memory_cb,
                                         host, nullptr);
    return;
  }
  g_autoptr(FlMethodResponse) response =
      handle_sync_host_method(host, window, method, args, has_map);
  respond_checked(call, response, "method");
}

// Files dragged onto the window: their local paths go to Dart as `onFilesDropped`; URIs that
// are not local regular files are skipped.
void drag_data_received_cb(GtkWidget* widget, GdkDragContext* context, gint x,
                           gint y, GtkSelectionData* data, guint info, guint time,
                           gpointer user_data) {
  (void)widget;
  (void)x;
  (void)y;
  (void)info;
  auto* host = static_cast<DesktopHostChannel*>(user_data);
  FlMethodChannel* channel = host != nullptr ? host->channel : nullptr;
  g_auto(GStrv) uris = gtk_selection_data_get_uris(data);
  g_autoptr(FlValue) paths = fl_value_new_list();
  guint count = 0;
  for (gchar** uri = uris; uri != nullptr && *uri != nullptr && count < kMaxDroppedFiles;
       ++uri) {
    g_autoptr(GError) uri_error = nullptr;
    g_autofree gchar* path = g_filename_from_uri(*uri, nullptr, &uri_error);
    if (path == nullptr) {
      g_debug("bistre/desktop_host skipped non-file dropped URI: %s",
              uri_error != nullptr ? uri_error->message : "unknown");
      continue;
    }
    if (g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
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

// A file that started but cannot be decoded: the app opens it in its default app.
void media_failed_cb(gpointer user_data) {
  if (user_data == nullptr) return;
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data), "onMediaPlaybackFailed",
                                  nullptr, nullptr, nullptr, nullptr);
}

// 16 kHz mono 16-bit signed LE PCM chunk from Linux mic capture, encoded as Base64.
void mic_chunk_cb(const gchar* base64, gpointer user_data) {
  if (base64 == nullptr || *base64 == '\0' || user_data == nullptr) return;
  g_autoptr(FlValue) arg = fl_value_new_string(base64);
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data), "onMicPcmChunk",
                                  arg, nullptr, nullptr, nullptr);
}

}  // namespace

DesktopHostChannel* desktop_host_channel_attach(GtkWindow* window,
                                                FlView* view,
                                                FlEngine* engine) {
  auto* host = new DesktopHostChannel();
  host->window = window;
  g_weak_ref_init(&host->view_ref, view);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  host->channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(engine), "bistre/desktop_host",
      FL_METHOD_CODEC(codec));
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, nullptr, 0, GDK_ACTION_COPY);
  gtk_drag_dest_add_uri_targets(GTK_WIDGET(view));
  host->drag_handler_id =
      g_signal_connect(view, "drag-data-received", G_CALLBACK(drag_data_received_cb), host);
  fl_method_channel_set_method_call_handler(host->channel, host_method_cb, host, nullptr);
  host_media_init(media_failed_cb, host->channel);
  host_mic_set_callback(mic_chunk_cb, host->channel);
  return host;
}

void desktop_host_channel_destroy(DesktopHostChannel* host) {
  if (host == nullptr) return;
  host->window = nullptr;

  if (host->trim_idle_id != 0) {
    g_source_remove(host->trim_idle_id);
    host->trim_idle_id = 0;
  }
  if (host->trim_call != nullptr) {
    g_autoptr(FlValue) cancelled = fl_value_new_bool(FALSE);
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(cancelled));
    respond_checked(host->trim_call, response, "trim teardown");
    g_clear_object(&host->trim_call);
  }
  if (host->active_dialog != nullptr) {
    g_signal_handlers_disconnect_by_data(host->active_dialog, host);
    gtk_native_dialog_hide(host->active_dialog);
    gtk_native_dialog_destroy(host->active_dialog);
    g_clear_object(&host->active_dialog);
  }
  if (host->active_dialog_call != nullptr) {
    g_autoptr(FlValue) none = fl_value_new_null();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    respond_checked(host->active_dialog_call, response, "dialog teardown");
    g_clear_object(&host->active_dialog_call);
  }

  gpointer view_obj = g_weak_ref_get(&host->view_ref);
  if (view_obj != nullptr) {
    if (host->drag_handler_id != 0 &&
        g_signal_handler_is_connected(view_obj, host->drag_handler_id)) {
      g_signal_handler_disconnect(view_obj, host->drag_handler_id);
    }
    g_object_unref(view_obj);
  }
  host->drag_handler_id = 0;
  g_weak_ref_clear(&host->view_ref);

  host_mic_stop();
  host_mic_set_callback(nullptr, nullptr);
  host_media_stop();
  host_media_init(nullptr, nullptr);

  if (host->channel != nullptr) {
    fl_method_channel_set_method_call_handler(host->channel, nullptr, nullptr, nullptr);
    g_clear_object(&host->channel);
  }
  clear_pending_handoffs(host);
  delete host;
}

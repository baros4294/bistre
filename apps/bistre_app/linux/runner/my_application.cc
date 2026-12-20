#include "my_application.h"

#include <cstdint>
#include <limits>

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"
#include "host_media.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  // `bistre/desktop_host`: the runner tells Dart about dropped files on it and answers its
  // file dialogs and picture copies.
  FlMethodChannel* host_channel;
};

// Most files one drop sends, as on Windows.
constexpr guint kMaxDroppedFiles = 16;

// Most `;`-joined patterns one dialog filter takes.
constexpr gint kMaxFilterPatterns = 16;

// Most pixels and largest side of a copied picture (Dart scales larger ones down first).
constexpr uint64_t kMaxCopiedDimension = 16384;
constexpr uint64_t kMaxCopiedPixels = 4096ULL * 4096ULL;

static const gchar* string_arg(FlValue* args, const gchar* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : "";
}

// A modal GTK file dialog (the desktop portal's where one runs) to open or save one file:
// the chosen path, or null when cancelled. `filterSpec` has the Windows form, `*.zip;*.json`.
static FlValue* choose_file(GtkWindow* window, FlValue* args, GtkFileChooserAction action) {
  GtkFileChooserNative* chooser =
      gtk_file_chooser_native_new(string_arg(args, "title"), window, action, nullptr, nullptr);
  GtkFileChooser* files = GTK_FILE_CHOOSER(chooser);
  if (action == GTK_FILE_CHOOSER_ACTION_SAVE) {
    gtk_file_chooser_set_do_overwrite_confirmation(files, TRUE);
    gtk_file_chooser_set_current_name(files, string_arg(args, "defaultName"));
  }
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
  FlValue* chosen = nullptr;
  if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(chooser)) == GTK_RESPONSE_ACCEPT) {
    g_autofree gchar* path = gtk_file_chooser_get_filename(files);
    if (path != nullptr) chosen = fl_value_new_string(path);
  }
  g_object_unref(chooser);
  return chosen != nullptr ? chosen : fl_value_new_null();
}

// Straight RGBA pixels (`rgba`, `width`, `height`) onto the clipboard as a picture.
static gboolean copy_picture(FlValue* args) {
  FlValue* rgba = fl_value_lookup_string(args, "rgba");
  FlValue* width = fl_value_lookup_string(args, "width");
  FlValue* height = fl_value_lookup_string(args, "height");
  if (rgba == nullptr || width == nullptr || height == nullptr ||
      fl_value_get_type(rgba) != FL_VALUE_TYPE_UINT8_LIST ||
      fl_value_get_type(width) != FL_VALUE_TYPE_INT ||
      fl_value_get_type(height) != FL_VALUE_TYPE_INT) {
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
    return FALSE;
  }
  const uint64_t rowstride = w * 4ULL;
  if (rowstride > static_cast<uint64_t>(std::numeric_limits<int>::max()) ||
      rowstride > std::numeric_limits<size_t>::max() / h) {
    return FALSE;
  }
  const uint64_t expected_bytes = rowstride * h;
  if (fl_value_get_length(rgba) != static_cast<size_t>(expected_bytes)) {
    return FALSE;
  }
  g_autoptr(GBytes) bytes = g_bytes_new(fl_value_get_uint8_list(rgba), fl_value_get_length(rgba));
  g_autoptr(GdkPixbuf) pixbuf = gdk_pixbuf_new_from_bytes(
      bytes, GDK_COLORSPACE_RGB, TRUE, 8, static_cast<int>(w), static_cast<int>(h),
      static_cast<int>(rowstride));
  if (pixbuf == nullptr) {
    return FALSE;
  }
  gtk_clipboard_set_image(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), pixbuf);
  return TRUE;
}

// Calls from Dart on `bistre/desktop_host`; `user_data` is the app window.
static void host_method_cb(FlMethodChannel* channel, FlMethodCall* call, gpointer user_data) {
  GtkWindow* window = GTK_WINDOW(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  const gboolean has_map = args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP;
  g_autoptr(FlMethodResponse) response = nullptr;
  if (has_map && g_strcmp0(method, "saveLocalFile") == 0) {
    g_autoptr(FlValue) chosen = choose_file(window, args, GTK_FILE_CHOOSER_ACTION_SAVE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(chosen));
  } else if (has_map && g_strcmp0(method, "pickLocalFile") == 0) {
    g_autoptr(FlValue) chosen = choose_file(window, args, GTK_FILE_CHOOSER_ACTION_OPEN);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(chosen));
  } else if (has_map && g_strcmp0(method, "playMediaFile") == 0) {
    g_autoptr(FlValue) started = fl_value_new_bool(host_media_play(string_arg(args, "path")));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(started));
  } else if (g_strcmp0(method, "stopAudioPlayback") == 0) {
    host_media_stop();
    g_autoptr(FlValue) stopped = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(stopped));
  } else if (g_strcmp0(method, "startMicCapture") == 0) {
    g_autoptr(FlValue) started = fl_value_new_bool(host_mic_start());
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(started));
  } else if (g_strcmp0(method, "stopMicCapture") == 0) {
    host_mic_stop();
    g_autoptr(FlValue) stopped = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(stopped));
  } else if (has_map && g_strcmp0(method, "copyPicture") == 0) {
    g_autoptr(FlValue) copied = fl_value_new_bool(copy_picture(args));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(copied));
  } else if (g_strcmp0(method, "presentWindow") == 0) {
    if (has_map) {
      const gchar* token = string_arg(args, "activationToken");
      if (token != nullptr && *token != '\0') {
        gtk_window_set_startup_id(window, token);
      }
    }
    gtk_window_present(window);
    g_autoptr(FlValue) shown = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(shown));
  } else if (g_strcmp0(method, "quitWindow") == 0) {
    GApplication* app = g_application_get_default();
    if (app != nullptr) {
      g_application_quit(app);
    } else {
      gtk_widget_destroy(GTK_WIDGET(window));
    }
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else if (has_map && g_strcmp0(method, "setWindowTitle") == 0) {
    const gchar* title = string_arg(args, "title");
    if (title != nullptr && *title != '\0') {
      gtk_window_set_title(window, title);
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
  } else if (g_strcmp0(method, "isWindowFocused") == 0) {
    g_autoptr(FlValue) active = fl_value_new_bool(gtk_window_is_active(window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(active));
  } else if (g_strcmp0(method, "getWindowBounds") == 0) {
    gint x = 0, y = 0, w = 1280, h = 720;
    gtk_window_get_position(window, &x, &y);
    gtk_window_get_size(window, &w, &h);
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "x", fl_value_new_int(x));
    fl_value_set_string_take(map, "y", fl_value_new_int(y));
    fl_value_set_string_take(map, "width", fl_value_new_int(w));
    fl_value_set_string_take(map, "height", fl_value_new_int(h));
    fl_value_set_string_take(map, "maximized",
                             fl_value_new_bool(gtk_window_is_maximized(window)));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(map));
  } else if (has_map && g_strcmp0(method, "setWindowBounds") == 0) {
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
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    g_warning("bistre/desktop_host reply failed: %s", error->message);
  }
}

// Files dragged onto the window: their local paths go to Dart as `onFilesDropped`; URIs that
// are not local regular files are skipped.
static void drag_data_received_cb(GtkWidget* widget, GdkDragContext* context, gint x,
                                  gint y, GtkSelectionData* data, guint info, guint time,
                                  gpointer user_data) {
  FlMethodChannel* channel = FL_METHOD_CHANNEL(user_data);
  g_auto(GStrv) uris = gtk_selection_data_get_uris(data);
  g_autoptr(FlValue) paths = fl_value_new_list();
  guint count = 0;
  for (gchar** uri = uris; uri != nullptr && *uri != nullptr && count < kMaxDroppedFiles;
       ++uri) {
    g_autofree gchar* path = g_filename_from_uri(*uri, nullptr, nullptr);
    if (path != nullptr && g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
      fl_value_append_take(paths, fl_value_new_string(path));
      ++count;
    }
  }
  if (count > 0) {
    fl_method_channel_invoke_method(channel, "onFilesDropped", paths, nullptr, nullptr,
                                    nullptr);
  }
  gtk_drag_finish(context, count > 0, FALSE, time);
}

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// A file that started but cannot be decoded: the app opens it in its default app.
static void media_failed_cb(gpointer user_data) {
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data), "onMediaPlaybackFailed",
                                  nullptr, nullptr, nullptr, nullptr);
}

// 16 kHz mono 16-bit signed LE PCM chunk from Linux mic capture, encoded as Base64.
static void mic_chunk_cb(const gchar* base64, gpointer user_data) {
  if (base64 == nullptr || *base64 == '\0' || user_data == nullptr) return;
  g_autoptr(FlValue) arg = fl_value_new_string(base64);
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data), "onMicPcmChunk",
                                  arg, nullptr, nullptr, nullptr);
}

// Stop active capture and playback cleanly when the top-level window is destroyed.
static void window_destroy_cb(GtkWidget* widget, gpointer user_data) {
  (void)widget;
  (void)user_data;
  host_mic_stop();
  host_media_stop();
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // Single-instance D-Bus activation: restore and focus the existing primary window.
  GList* existing_windows =
      gtk_application_get_windows(GTK_APPLICATION(application));
  if (existing_windows != nullptr && existing_windows->data != nullptr) {
    GtkWindow* existing = GTK_WINDOW(existing_windows->data);
    gtk_widget_show(GTK_WIDGET(existing));
    gtk_window_deiconify(existing);
    gtk_window_present(existing);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 1280, 720);

  // The product name, not the binary's.
  gtk_window_set_title(window, "Bistre");
  GdkGeometry min_hints{};
  min_hints.min_width = 420;
  min_hints.min_height = 480;
  gtk_window_set_geometry_hints(window, nullptr, &min_hints, GDK_HINT_MIN_SIZE);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);
  // Impeller by default, as on Windows; BISTRE_IMPELLER=off falls back to Skia on a GPU
  // or driver where Impeller misbehaves (for example some virtual machines).
  const gchar* impeller = g_getenv("BISTRE_IMPELLER");
  const gboolean impeller_off =
      impeller != nullptr && (g_strcmp0(impeller, "off") == 0 ||
                              g_strcmp0(impeller, "false") == 0 ||
                              g_strcmp0(impeller, "0") == 0);
  fl_dart_project_set_enable_impeller(project, !impeller_off);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // The window opens on the app's paper colour (day theme `bgCanvas`, as the Windows
  // frame does), never a black flash before the first frame; night when GTK prefers dark.
  gboolean prefer_dark = FALSE;
  GtkSettings* gtk_settings = gtk_settings_get_default();
  if (gtk_settings != nullptr) {
    g_object_get(gtk_settings, "gtk-application-prefer-dark-theme", &prefer_dark, nullptr);
  }
  gdk_rgba_parse(&background_color, prefer_dark ? "#19120D" : "#F6EFE2");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->host_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "bistre/desktop_host",
      FL_METHOD_CODEC(codec));
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, nullptr, 0, GDK_ACTION_COPY);
  gtk_drag_dest_add_uri_targets(GTK_WIDGET(view));
  g_signal_connect(view, "drag-data-received", G_CALLBACK(drag_data_received_cb),
                   self->host_channel);
  fl_method_channel_set_method_call_handler(self->host_channel, host_method_cb, window,
                                            nullptr);
  host_media_init(media_failed_cb, self->host_channel);
  host_mic_set_callback(mic_chunk_cb, self->host_channel);
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroy_cb), nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  host_mic_stop();
  host_mic_set_callback(nullptr, nullptr);
  host_media_stop();
  host_media_init(nullptr, nullptr);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->host_channel);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

#if GLIB_CHECK_VERSION(2, 74, 0)
  const GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
#else
  const GApplicationFlags flags = G_APPLICATION_FLAGS_NONE;
#endif
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     flags, nullptr));
}

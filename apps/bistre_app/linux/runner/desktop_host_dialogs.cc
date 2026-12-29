#include "desktop_host_dialogs.h"

#include <cstdint>
#include <limits>
#include <utility>

#include "desktop_host_channel.h"

namespace bistre_linux {

namespace {

// Most files one drop sends, matching Windows.
constexpr guint kMaxDroppedFiles = 16;

// Most `;`-joined patterns one dialog filter takes.
constexpr gint kMaxFilterPatterns = 16;

// Most pixels and largest side of a copied picture (Dart scales larger ones down first).
constexpr uint64_t kMaxCopiedDimension = 16384;
constexpr uint64_t kMaxCopiedPixels = 4096ULL * 4096ULL;

void disconnect_dialog_signal(DesktopHostDialogState* state) {
  if (state == nullptr || !state->active_dialog || state->response_handler_id == 0) {
    return;
  }
  if (g_signal_handler_is_connected(state->active_dialog.get(), state->response_handler_id)) {
    g_signal_handler_disconnect(state->active_dialog.get(), state->response_handler_id);
  }
  state->response_handler_id = 0;
}

void attach_file_filter(GtkFileChooser* files, FlValue* args) {
  ScopedGStrv patterns(g_strsplit(lookup_string_or_empty(args, "filterSpec"), ";", kMaxFilterPatterns));
  if (!patterns) {
    return;
  }
  GtkFileFilter* filter = gtk_file_filter_new();
  if (filter == nullptr) {
    g_warning("bistre/desktop_host failed to allocate GtkFileFilter");
    return;
  }
  gtk_file_filter_set_name(filter, lookup_string_or_empty(args, "filterLabel"));
  guint added = 0;
  for (gchar** pattern = patterns.get(); *pattern != nullptr; ++pattern) {
    if (**pattern != '\0' && g_strcmp0(*pattern, "*.*") != 0) {
      gtk_file_filter_add_pattern(filter, *pattern);
      ++added;
    }
  }
  // The chooser takes ownership of the floating filter when at least one pattern is added.
  if (added > 0) {
    gtk_file_chooser_add_filter(files, filter);
  } else {
    g_object_ref_sink(filter);
    g_object_unref(filter);
  }
}

void file_dialog_response_cb(GtkNativeDialog* dialog, gint response_id, gpointer user_data) {
  auto* state = static_cast<DesktopHostDialogState*>(user_data);
  if (state == nullptr || state->active_dialog.get() != dialog) {
    return;
  }
  disconnect_dialog_signal(state);
  ScopedGObject<GtkNativeDialog> owned_dialog(state->active_dialog.release());
  ScopedGObject<FlMethodCall> owned_call(state->active_call.release());

  if (owned_call) {
    g_autoptr(FlMethodResponse) response = nullptr;
    if (response_id == GTK_RESPONSE_ACCEPT) {
      ScopedGFree<gchar> path(
          gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(owned_dialog.get())));
      if (path && *path.get() != '\0') {
        g_autoptr(FlValue) chosen = fl_value_new_string(path.get());
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(chosen));
      } else {
        g_warning("bistre/desktop_host portal dialog accepted without a local filesystem path");
        response = make_host_error(
            "linux_dialog_no_local_path",
            "Selected item is not backed by a local filesystem path");
      }
    } else {
      g_autoptr(FlValue) none = fl_value_new_null();
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    }
    desktop_host_channel_respond(owned_call.get(), response, "dialog");
  }
  gtk_native_dialog_destroy(owned_dialog.get());
}

}  // namespace

void desktop_host_dialog_start(DesktopHostDialogState* state,
                               GtkWindow* window,
                               FlMethodCall* call,
                               FlValue* args,
                               GtkFileChooserAction action) {
  if (state == nullptr || window == nullptr || call == nullptr) {
    g_autoptr(FlMethodResponse) err = make_host_error(
        "linux_dialog_unavailable",
        "Native file dialog cannot open without an active window");
    desktop_host_channel_respond(call, err, "dialog invalid state");
    return;
  }
  if (state->active_dialog) {
    g_autoptr(FlMethodResponse) busy = make_host_error(
        "linux_dialog_busy",
        "Another native file dialog is already open");
    desktop_host_channel_respond(call, busy, "dialog busy");
    return;
  }
  GtkFileChooserNative* chooser = gtk_file_chooser_native_new(
      lookup_string_or_empty(args, "title"), window, action, nullptr, nullptr);
  if (chooser == nullptr) {
    g_warning("bistre/desktop_host gtk_file_chooser_native_new returned null");
    g_autoptr(FlMethodResponse) err = make_host_error(
        "linux_dialog_unavailable",
        "Failed to initialize GTK native file chooser");
    desktop_host_channel_respond(call, err, "dialog init failed");
    return;
  }

  ScopedGObject<GtkNativeDialog> dialog(GTK_NATIVE_DIALOG(chooser));
  gtk_native_dialog_set_modal(dialog.get(), TRUE);
  GtkFileChooser* files = GTK_FILE_CHOOSER(chooser);
  if (action == GTK_FILE_CHOOSER_ACTION_SAVE) {
    gtk_file_chooser_set_do_overwrite_confirmation(files, TRUE);
    gtk_file_chooser_set_current_name(files, lookup_string_or_empty(args, "defaultName"));
  }
  if (action != GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER) {
    attach_file_filter(files, args);
  }

  state->active_dialog = std::move(dialog);
  state->active_call.reset(FL_METHOD_CALL(g_object_ref(call)));
  state->response_handler_id = g_signal_connect(
      state->active_dialog.get(), "response", G_CALLBACK(file_dialog_response_cb), state);
  gtk_native_dialog_show(state->active_dialog.get());
}

void desktop_host_dialog_cancel(DesktopHostDialogState* state) {
  if (state == nullptr) {
    return;
  }
  disconnect_dialog_signal(state);
  if (state->active_dialog) {
    gtk_native_dialog_hide(state->active_dialog.get());
    gtk_native_dialog_destroy(state->active_dialog.get());
    state->active_dialog.reset();
  }
  if (state->active_call) {
    g_autoptr(FlValue) none = fl_value_new_null();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(none));
    desktop_host_channel_respond(state->active_call.get(), response, "dialog teardown");
    state->active_call.reset();
  }
}

FlMethodResponse* desktop_host_copy_picture(FlValue* args) {
  FlValue* rgba = fl_value_lookup_string(args, "rgba");
  FlValue* width = fl_value_lookup_string(args, "width");
  FlValue* height = fl_value_lookup_string(args, "height");
  if (rgba == nullptr || width == nullptr || height == nullptr ||
      fl_value_get_type(rgba) != FL_VALUE_TYPE_UINT8_LIST ||
      fl_value_get_type(width) != FL_VALUE_TYPE_INT ||
      fl_value_get_type(height) != FL_VALUE_TYPE_INT) {
    g_warning("bistre/desktop_host copyPicture rejected invalid argument types");
    return make_host_error("linux_clipboard_invalid_args",
                           "copyPicture requires uint8 rgba buffer and integer dimensions");
  }
  const gint64 w_signed = fl_value_get_int(width);
  const gint64 h_signed = fl_value_get_int(height);
  if (w_signed <= 0 || h_signed <= 0) {
    return make_host_error("linux_clipboard_invalid_args",
                           "copyPicture dimensions must be positive");
  }
  const uint64_t w = static_cast<uint64_t>(w_signed);
  const uint64_t h = static_cast<uint64_t>(h_signed);
  if (w > kMaxCopiedDimension || h > kMaxCopiedDimension || h > kMaxCopiedPixels / w) {
    g_warning("bistre/desktop_host copyPicture rejected oversized image");
    return make_host_error("linux_clipboard_image_too_large",
                           "copyPicture image exceeds maximum pixel budget");
  }
  const uint64_t rowstride = w * 4ULL;
  if (rowstride > static_cast<uint64_t>(std::numeric_limits<int>::max()) ||
      rowstride > std::numeric_limits<size_t>::max() / h) {
    return make_host_error("linux_clipboard_image_too_large",
                           "copyPicture rowstride overflow");
  }
  const uint64_t expected_bytes = rowstride * h;
  if (fl_value_get_length(rgba) != static_cast<size_t>(expected_bytes)) {
    g_warning("bistre/desktop_host copyPicture buffer length mismatch");
    return make_host_error("linux_clipboard_buffer_mismatch",
                           "copyPicture rgba byte count does not match width * height * 4");
  }
  g_autoptr(GBytes) bytes =
      g_bytes_new(fl_value_get_uint8_list(rgba), fl_value_get_length(rgba));
  if (bytes == nullptr) {
    return make_host_error("linux_clipboard_pixbuf_failed",
                           "copyPicture failed to allocate GBytes");
  }
  g_autoptr(GdkPixbuf) pixbuf = gdk_pixbuf_new_from_bytes(
      bytes, GDK_COLORSPACE_RGB, TRUE, 8, static_cast<int>(w), static_cast<int>(h),
      static_cast<int>(rowstride));
  if (pixbuf == nullptr) {
    g_warning("bistre/desktop_host copyPicture failed to allocate GdkPixbuf");
    return make_host_error("linux_clipboard_pixbuf_failed",
                           "copyPicture failed to allocate GdkPixbuf");
  }
  GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  if (clipboard == nullptr) {
    g_warning("bistre/desktop_host copyPicture could not acquire GTK clipboard");
    return make_host_error("linux_clipboard_unavailable",
                           "Could not acquire GTK clipboard");
  }
  gtk_clipboard_set_image(clipboard, pixbuf);
  gtk_clipboard_set_can_store(clipboard, nullptr, 0);
  // Persist copied image across exit on X11/XWayland; native Wayland exit persistence depends
  // on compositor ext-data-control support.
  gtk_clipboard_store(clipboard);
  return make_bool_success(TRUE);
}

FlValue* desktop_host_extract_dropped_files(GtkSelectionData* data, guint* out_count) {
  FlValue* paths = fl_value_new_list();
  guint count = 0;
  ScopedGStrv uris(data != nullptr ? gtk_selection_data_get_uris(data) : nullptr);
  for (gchar** uri = uris.get(); uri != nullptr && *uri != nullptr && count < kMaxDroppedFiles;
       ++uri) {
    ScopedGError uri_error;
    ScopedGFree<gchar> path(g_filename_from_uri(*uri, nullptr, uri_error.out()));
    if (!path) {
      g_debug("bistre/desktop_host skipped non-file dropped URI: %s",
              uri_error.message_or("unknown"));
      continue;
    }
    if (!g_file_test(path.get(), G_FILE_TEST_IS_SYMLINK) &&
        g_file_test(path.get(), G_FILE_TEST_IS_REGULAR)) {
      fl_value_append_take(paths, fl_value_new_string(path.get()));
      ++count;
    }
  }
  if (out_count != nullptr) {
    *out_count = count;
  }
  return paths;
}

}  // namespace bistre_linux

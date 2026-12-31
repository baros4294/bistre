#include "desktop_host_channel.h"

#include <atomic>
#include <memory>

#include "desktop_host_dialogs.h"
#include "desktop_host_raii.h"
#include "desktop_host_window.h"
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
  bistre_linux::ScopedGObject<FlMethodChannel> channel;
  bistre_linux::DesktopHostDialogState dialog_state;
  DesktopHostMethodHandler app_handler = nullptr;
  gpointer app_user_data = nullptr;
  GQueue* pending_handoffs = nullptr;
  std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);
};

namespace {

using bistre_linux::ScopedGError;
using bistre_linux::ScopedGFree;
using bistre_linux::lookup_optional_string;
using bistre_linux::make_bool_success;
using bistre_linux::make_host_error;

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
      fl_value_set_string_take(entry, "id",
                               fl_value_new_string(item->id != nullptr ? item->id : ""));
      fl_value_set_string_take(entry, "kind",
                               fl_value_new_string(item->kind != nullptr ? item->kind : ""));
      fl_value_set_string_take(entry, "payload", fl_value_ref(payload));
      fl_value_append_take(list, fl_value_ref(entry));
      pending_handoff_free(item);
    }
  }
  return FL_METHOD_RESPONSE(fl_method_success_response_new(list));
}

gint64 lookup_int_arg(FlValue* args, const gchar* key, gint64 fallback) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return fallback;
  FlValue* val = fl_value_lookup_string(args, key);
  if (val == nullptr) return fallback;
  if (fl_value_get_type(val) == FL_VALUE_TYPE_INT) return fl_value_get_int(val);
  if (fl_value_get_type(val) == FL_VALUE_TYPE_FLOAT) {
    return static_cast<gint64>(fl_value_get_float(val));
  }
  return fallback;
}

gdouble lookup_double_arg(FlValue* args, const gchar* key, gdouble fallback) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return fallback;
  FlValue* val = fl_value_lookup_string(args, key);
  if (val == nullptr) return fallback;
  if (fl_value_get_type(val) == FL_VALUE_TYPE_FLOAT) return fl_value_get_float(val);
  if (fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
    return static_cast<gdouble>(fl_value_get_int(val));
  }
  return fallback;
}

struct AsyncProbeContext {
  std::shared_ptr<std::atomic<bool>> alive;
  FlMethodCall* call;
};

void probe_audio_done_cb(gboolean ok,
                         gint64 duration_ms,
                         const gdouble* peaks,
                         gsize peak_count,
                         const gchar* error_message,
                         gpointer user_data) {
  auto* ctx = static_cast<AsyncProbeContext*>(user_data);
  if (ctx == nullptr) return;
  if (ctx->alive && ctx->alive->load(std::memory_order_acquire) && ctx->call != nullptr) {
    if (ok && duration_ms > 0 && peaks != nullptr && peak_count > 0) {
      g_autoptr(FlValue) peak_list = fl_value_new_list();
      for (gsize i = 0; i < peak_count; ++i) {
        fl_value_append_take(peak_list, fl_value_new_float(peaks[i]));
      }
      g_autoptr(FlValue) result = fl_value_new_map();
      fl_value_set_string_take(result, "durationMs", fl_value_new_int(duration_ms));
      fl_value_set_string_take(result, "peaks", fl_value_ref(peak_list));
      g_autoptr(FlMethodResponse) response =
          FL_METHOD_RESPONSE(fl_method_success_response_new(result));
      desktop_host_channel_respond(ctx->call, response, "probeAudioFile");
    } else {
      g_autoptr(FlMethodResponse) response = make_host_error(
          "linux_media_probe_failed",
          error_message != nullptr ? error_message : "Failed to probe audio file");
      desktop_host_channel_respond(ctx->call, response, "probeAudioFile");
    }
  }
  if (ctx->call != nullptr) g_object_unref(ctx->call);
  delete ctx;
}

FlMethodResponse* handle_sync_host_method(DesktopHostChannel* host, GtkWindow* window,
                                          const gchar* method, FlValue* args, gboolean has_map) {
  if (has_map && g_strcmp0(method, "playMediaFile") == 0) {
    const gchar* path = lookup_optional_string(args, "path");
    if (path == nullptr || *path == '\0') {
      return make_host_error("linux_media_invalid_path",
                             "playMediaFile requires a non-empty local path");
    }
    const gint64 start_ms = lookup_int_arg(args, "startPositionMs", 0);
    const gdouble rate = lookup_double_arg(args, "playbackRate", 1.0);
    if (host_media_play(path, start_ms, rate)) {
      return make_bool_success(TRUE);
    }
    return make_host_error("linux_media_play_failed",
                           "Failed to start media playback for requested file");
  }
  if (g_strcmp0(method, "pauseAudioPlayback") == 0) {
    return make_bool_success(host_media_pause());
  }
  if (g_strcmp0(method, "resumeAudioPlayback") == 0) {
    return make_bool_success(host_media_resume());
  }
  if (has_map && g_strcmp0(method, "seekAudioPlayback") == 0) {
    const gint64 pos_ms = lookup_int_arg(args, "positionMs", 0);
    return make_bool_success(host_media_seek(pos_ms));
  }
  if (has_map && g_strcmp0(method, "setAudioPlaybackRate") == 0) {
    const gdouble rate = lookup_double_arg(args, "rate", 1.0);
    return make_bool_success(host_media_set_rate(rate));
  }
  if (g_strcmp0(method, "stopAudioPlayback") == 0) {
    host_media_stop();
    return make_bool_success(TRUE);
  }
  if (g_strcmp0(method, "startMicCapture") == 0) {
    const gchar* err_code = nullptr;
    ScopedGFree<gchar> err_detail;
    gchar* raw_detail = nullptr;
    if (host_mic_start(&err_code, &raw_detail)) {
      err_detail.reset(raw_detail);
      return make_bool_success(TRUE);
    }
    err_detail.reset(raw_detail);
    return make_host_error(
        err_code != nullptr ? err_code : "linux_mic_failed",
        err_detail ? err_detail.get() : "Microphone capture failed to start");
  }
  if (g_strcmp0(method, "stopMicCapture") == 0) {
    host_mic_stop();
    return make_bool_success(TRUE);
  }
  if (has_map && g_strcmp0(method, "copyPicture") == 0) {
    return bistre_linux::desktop_host_copy_picture(args);
  }
  if (FlMethodResponse* window_response =
          bistre_linux::desktop_host_handle_window_method(window, method, args, has_map)) {
    return window_response;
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
        make_host_error("linux_host_teardown", "Desktop host channel is shutting down");
    desktop_host_channel_respond(call, response, "teardown");
    return;
  }
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  const gboolean has_map = args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP;
  if (has_map && g_strcmp0(method, "saveLocalFile") == 0) {
    bistre_linux::desktop_host_dialog_start(
        &host->dialog_state, window, call, args, GTK_FILE_CHOOSER_ACTION_SAVE);
    return;
  }
  if (has_map && g_strcmp0(method, "pickLocalFile") == 0) {
    bistre_linux::desktop_host_dialog_start(
        &host->dialog_state, window, call, args, GTK_FILE_CHOOSER_ACTION_OPEN);
    return;
  }
  if (has_map && g_strcmp0(method, "pickLocalFolder") == 0) {
    bistre_linux::desktop_host_dialog_start(
        &host->dialog_state, window, call, args, GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER);
    return;
  }
  if (has_map && g_strcmp0(method, "probeAudioFile") == 0) {
    const gchar* path = lookup_optional_string(args, "path");
    if (path == nullptr || *path == '\0') {
      g_autoptr(FlMethodResponse) response = make_host_error(
          "linux_media_invalid_path", "probeAudioFile requires a non-empty local path");
      desktop_host_channel_respond(call, response, "probeAudioFile");
      return;
    }
    const gint bar_count = static_cast<gint>(lookup_int_arg(args, "barCount", 44));
    g_object_ref(call);
    auto* ctx = new AsyncProbeContext{host->alive, call};
    host_media_probe_async(path, bar_count, probe_audio_done_cb, ctx);
    return;
  }
  if (host->app_handler != nullptr &&
      host->app_handler(method, call, host->app_user_data)) {
    return;
  }
  g_autoptr(FlMethodResponse) response =
      handle_sync_host_method(host, window, method, args, has_map);
  desktop_host_channel_respond(call, response, "method");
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
  FlMethodChannel* channel = host != nullptr ? host->channel.get() : nullptr;
  guint count = 0;
  g_autoptr(FlValue) paths = bistre_linux::desktop_host_extract_dropped_files(data, &count);
  if (count > 0 && channel != nullptr) {
    fl_method_channel_invoke_method(channel, "onFilesDropped", paths, nullptr, nullptr, nullptr);
  }
  gtk_drag_finish(context, count > 0 && channel != nullptr, FALSE, time);
}

void media_progress_cb(gint64 position_ms,
                       gint64 duration_ms,
                       gboolean is_playing,
                       gpointer user_data) {
  if (user_data == nullptr) return;
  g_autoptr(FlValue) payload = fl_value_new_map();
  fl_value_set_string_take(payload, "positionMs", fl_value_new_int(position_ms));
  fl_value_set_string_take(payload, "durationMs", fl_value_new_int(duration_ms));
  fl_value_set_string_take(payload, "isPlaying", fl_value_new_bool(is_playing));
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data),
                                  "onMediaPlaybackProgress", payload, nullptr,
                                  nullptr, nullptr);
}

void media_completed_cb(gint64 duration_ms, gpointer user_data) {
  if (user_data == nullptr) return;
  g_autoptr(FlValue) payload = fl_value_new_map();
  fl_value_set_string_take(payload, "durationMs", fl_value_new_int(duration_ms));
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data),
                                  "onMediaPlaybackCompleted", payload, nullptr,
                                  nullptr, nullptr);
}

void media_failed_cb(const gchar* message, gpointer user_data) {
  if (user_data == nullptr) return;
  g_autoptr(FlValue) payload =
      message != nullptr ? fl_value_new_string(message) : nullptr;
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data),
                                  "onMediaPlaybackFailed", payload, nullptr,
                                  nullptr, nullptr);
}

// 16 kHz mono 16-bit signed LE PCM chunk from Linux mic capture, encoded as Base64.
void mic_chunk_cb(const gchar* base64, gpointer user_data) {
  if (base64 == nullptr || *base64 == '\0' || user_data == nullptr) return;
  g_autoptr(FlValue) arg = fl_value_new_string(base64);
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data), "onMicPcmChunk",
                                  arg, nullptr, nullptr, nullptr);
}

}  // namespace

void desktop_host_channel_respond(FlMethodCall* call,
                                  FlMethodResponse* response,
                                  const char* context) {
  if (call == nullptr || response == nullptr) return;
  ScopedGError error;
  if (!fl_method_call_respond(call, response, error.out())) {
    g_warning("bistre/desktop_host %s reply failed: %s",
              context != nullptr ? context : "unknown",
              error.message_or("unknown"));
  }
}

DesktopHostChannel* desktop_host_channel_attach(GtkWindow* window,
                                                FlView* view,
                                                FlEngine* engine,
                                                DesktopHostMethodHandler app_handler,
                                                gpointer app_user_data) {
  if (window == nullptr || view == nullptr || engine == nullptr) {
    g_warning("bistre/desktop_host cannot attach without window, view, and engine");
    return nullptr;
  }
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  if (messenger == nullptr) {
    g_warning("bistre/desktop_host engine binary messenger is unavailable");
    return nullptr;
  }
  auto* host = new DesktopHostChannel();
  host->window = window;
  host->app_handler = app_handler;
  host->app_user_data = app_user_data;
  g_weak_ref_init(&host->view_ref, view);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  host->channel.reset(
      fl_method_channel_new(messenger, "bistre/desktop_host", FL_METHOD_CODEC(codec)));
  if (!host->channel) {
    g_warning("bistre/desktop_host failed to create FlMethodChannel");
    g_weak_ref_clear(&host->view_ref);
    delete host;
    return nullptr;
  }
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, nullptr, 0, GDK_ACTION_COPY);
  gtk_drag_dest_add_uri_targets(GTK_WIDGET(view));
  host->drag_handler_id =
      g_signal_connect(view, "drag-data-received", G_CALLBACK(drag_data_received_cb), host);
  fl_method_channel_set_method_call_handler(host->channel.get(), host_method_cb, host, nullptr);
  const HostMediaCallbacks media_cbs{
      media_progress_cb,
      media_completed_cb,
      media_failed_cb,
      host->channel.get(),
  };
  host_media_init(&media_cbs);
  host_mic_set_callback(mic_chunk_cb, host->channel.get());
  return host;
}

void desktop_host_channel_destroy(DesktopHostChannel* host) {
  if (host == nullptr) return;
  if (host->alive) host->alive->store(false, std::memory_order_release);
  host->window = nullptr;
  host->app_handler = nullptr;
  host->app_user_data = nullptr;

  bistre_linux::desktop_host_dialog_cancel(&host->dialog_state);

  bistre_linux::ScopedGObject<GObject> view_obj(
      G_OBJECT(g_weak_ref_get(&host->view_ref)));
  if (view_obj) {
    if (host->drag_handler_id != 0 &&
        g_signal_handler_is_connected(view_obj.get(), host->drag_handler_id)) {
      g_signal_handler_disconnect(view_obj.get(), host->drag_handler_id);
    }
  }
  host->drag_handler_id = 0;
  g_weak_ref_clear(&host->view_ref);

  host_mic_stop();
  host_mic_set_callback(nullptr, nullptr);
  host_media_stop();
  host_media_init(nullptr);

  if (host->channel) {
    fl_method_channel_set_method_call_handler(host->channel.get(), nullptr, nullptr, nullptr);
    host->channel.reset();
  }
  clear_pending_handoffs(host);
  delete host;
}

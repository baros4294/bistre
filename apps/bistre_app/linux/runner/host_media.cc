#include "host_media.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <dlfcn.h>
#include <glib-object.h>
#include <string>
#include <vector>

namespace {

// GStreamer 1.x ABI-stable enum constants.
constexpr int kGstStateNull = 1;
constexpr int kGstStatePaused = 3;
constexpr int kGstStatePlaying = 4;
constexpr int kGstStateChangeFailure = 0;

constexpr int kGstFormatTime = 3;
constexpr int kGstSeekFlagFlush = 1 << 0;
constexpr int kGstSeekFlagAccurate = 1 << 1;
constexpr int kGstSeekTypeNone = 0;
constexpr int kGstSeekTypeSet = 1;
constexpr guint64 kGstClockTimeNone = static_cast<guint64>(-1);
constexpr gint64 kGstMsecond = 1000000LL;
constexpr guint64 kGstSecond = 1000000000ULL;
constexpr int kGstMessageEos = 1 << 0;
constexpr int kGstMessageError = 1 << 1;

constexpr guint kProgressPollMs = 60;
constexpr gint kMinBarCount = 8;
constexpr gint kMaxBarCount = 128;
constexpr size_t kMaxEnvelopeFrames = 16384;

// GStreamer 1.x symbols loaded once from `libgstreamer-1.0.so.0`.
struct Gst {
  gboolean (*init_check)(int*, char***, GError**);
  gpointer (*element_factory_make)(const gchar*, const gchar*);
  int (*element_set_state)(gpointer, int);
  gpointer (*element_get_bus)(gpointer);
  void (*bus_add_signal_watch)(gpointer);
  void (*bus_remove_signal_watch)(gpointer);
  gpointer (*bus_timed_pop_filtered)(gpointer, guint64, int);
  gchar* (*filename_to_uri)(const gchar*, GError**);
  void (*object_unref)(gpointer);
  void (*mini_object_unref)(gpointer);
  gboolean (*element_query_position)(gpointer, int, gint64*);
  gboolean (*element_query_duration)(gpointer, int, gint64*);
  gboolean (*element_seek)(gpointer, gdouble, int, int, int, gint64, int, gint64);
  void (*message_parse_error)(gpointer, GError**, gchar**);
  gpointer (*parse_launch)(const gchar*, GError**);
  gpointer (*bin_get_by_name)(gpointer, const gchar*);
  gsize (*buffer_get_size)(gpointer);
  gsize (*buffer_extract)(gpointer, gsize, gpointer, gsize);
};

struct Player {
  Gst gst{};
  void* lib_handle = nullptr;
  gboolean loaded = FALSE;
  gboolean load_tried = FALSE;
  gpointer playbin = nullptr;
  gpointer bus = nullptr;
  guint pending_idle_id = 0;
  guint progress_timer_id = 0;
  gboolean started = FALSE;
  gboolean is_playing = FALSE;
  gboolean initial_seek_applied = FALSE;
  gint64 pending_start_ms = 0;
  gdouble playback_rate = 1.0;
  gint64 last_duration_ms = 0;
  guint generation = 0;
  HostMediaCallbacks callbacks{};
};

Player player;

template <typename T>
gboolean lookup(void* lib, const char* name, T* out) {
  *out = reinterpret_cast<T>(dlsym(lib, name));
  if (*out == nullptr) {
    g_warning("GStreamer missing required symbol: %s", name);
    return FALSE;
  }
  return TRUE;
}

void cancel_pending_idle() {
  if (player.pending_idle_id != 0) {
    g_source_remove(player.pending_idle_id);
    player.pending_idle_id = 0;
  }
}

void stop_progress_timer() {
  if (player.progress_timer_id != 0) {
    g_source_remove(player.progress_timer_id);
    player.progress_timer_id = 0;
  }
}

gboolean load_gstreamer() {
  if (player.load_tried) return player.loaded;
  player.load_tried = TRUE;
  void* lib = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
  if (lib == nullptr) {
    const char* err = dlerror();
    g_message("GStreamer not found (%s)", err != nullptr ? err : "unknown");
    return FALSE;
  }
  Gst& g = player.gst;
  if (!lookup(lib, "gst_init_check", &g.init_check) ||
      !lookup(lib, "gst_element_factory_make", &g.element_factory_make) ||
      !lookup(lib, "gst_element_set_state", &g.element_set_state) ||
      !lookup(lib, "gst_element_get_bus", &g.element_get_bus) ||
      !lookup(lib, "gst_bus_add_signal_watch", &g.bus_add_signal_watch) ||
      !lookup(lib, "gst_bus_remove_signal_watch", &g.bus_remove_signal_watch) ||
      !lookup(lib, "gst_bus_timed_pop_filtered", &g.bus_timed_pop_filtered) ||
      !lookup(lib, "gst_filename_to_uri", &g.filename_to_uri) ||
      !lookup(lib, "gst_object_unref", &g.object_unref) ||
      !lookup(lib, "gst_mini_object_unref", &g.mini_object_unref) ||
      !lookup(lib, "gst_element_query_position", &g.element_query_position) ||
      !lookup(lib, "gst_element_query_duration", &g.element_query_duration) ||
      !lookup(lib, "gst_element_seek", &g.element_seek) ||
      !lookup(lib, "gst_message_parse_error", &g.message_parse_error) ||
      !lookup(lib, "gst_parse_launch", &g.parse_launch) ||
      !lookup(lib, "gst_bin_get_by_name", &g.bin_get_by_name) ||
      !lookup(lib, "gst_buffer_get_size", &g.buffer_get_size) ||
      !lookup(lib, "gst_buffer_extract", &g.buffer_extract)) {
    dlclose(lib);
    return FALSE;
  }
  g_autoptr(GError) error = nullptr;
  if (!g.init_check(nullptr, nullptr, &error)) {
    g_warning("GStreamer did not start: %s",
              error != nullptr ? error->message : "unknown");
    dlclose(lib);
    return FALSE;
  }
  player.lib_handle = lib;
  player.loaded = TRUE;
  return TRUE;
}

gdouble clamp_rate(gdouble rate) {
  if (!std::isfinite(rate) || rate < 0.25) return 0.25;
  if (rate > 4.0) return 4.0;
  return rate;
}

gboolean query_times_ms(gint64* out_pos_ms, gint64* out_dur_ms) {
  if (!player.loaded || player.playbin == nullptr) return FALSE;
  const Gst& g = player.gst;
  gint64 pos_ns = 0;
  gint64 dur_ns = 0;
  const gboolean has_pos = g.element_query_position(player.playbin, kGstFormatTime, &pos_ns);
  const gboolean has_dur = g.element_query_duration(player.playbin, kGstFormatTime, &dur_ns);
  if (has_dur && dur_ns > 0) {
    player.last_duration_ms = dur_ns / kGstMsecond;
  }
  if (out_pos_ms != nullptr) {
    *out_pos_ms = has_pos && pos_ns > 0 ? pos_ns / kGstMsecond : 0;
  }
  if (out_dur_ms != nullptr) {
    *out_dur_ms = player.last_duration_ms;
  }
  return has_pos || has_dur;
}

void emit_progress(gboolean is_playing) {
  if (player.callbacks.on_progress == nullptr) return;
  gint64 pos_ms = 0;
  gint64 dur_ms = 0;
  query_times_ms(&pos_ms, &dur_ms);
  player.callbacks.on_progress(pos_ms, dur_ms, is_playing, player.callbacks.user_data);
}

gboolean progress_tick_cb(gpointer) {
  if (player.playbin == nullptr || !player.is_playing) {
    player.progress_timer_id = 0;
    return G_SOURCE_REMOVE;
  }
  emit_progress(TRUE);
  return G_SOURCE_CONTINUE;
}

void start_progress_timer() {
  if (player.progress_timer_id == 0) {
    player.progress_timer_id = g_timeout_add(kProgressPollMs, progress_tick_cb, nullptr);
  }
}

gboolean apply_playback_seek_rate(gint64 position_ms, gdouble rate) {
  if (!player.loaded || player.playbin == nullptr) return FALSE;
  const gint64 clamped_ms = position_ms < 0 ? 0 : position_ms;
  const gdouble safe_rate = clamp_rate(rate);
  return player.gst.element_seek(
      player.playbin, safe_rate, kGstFormatTime,
      kGstSeekFlagFlush | kGstSeekFlagAccurate,
      kGstSeekTypeSet, clamped_ms * kGstMsecond,
      kGstSeekTypeNone, static_cast<gint64>(kGstClockTimeNone));
}

struct BusIdlePayload {
  guint generation;
  std::string message;
};

gboolean complete_later(gpointer data) {
  auto* payload = static_cast<BusIdlePayload*>(data);
  player.pending_idle_id = 0;
  const guint gen = payload->generation;
  delete payload;
  if (gen != player.generation) return G_SOURCE_REMOVE;
  const gint64 dur_ms = player.last_duration_ms;
  host_media_stop();
  if (player.callbacks.on_completed != nullptr) {
    player.callbacks.on_completed(dur_ms, player.callbacks.user_data);
  }
  return G_SOURCE_REMOVE;
}

gboolean fail_later(gpointer data) {
  auto* payload = static_cast<BusIdlePayload*>(data);
  player.pending_idle_id = 0;
  const guint gen = payload->generation;
  std::string message = std::move(payload->message);
  delete payload;
  if (gen != player.generation) return G_SOURCE_REMOVE;
  host_media_stop();
  if (player.callbacks.on_failed != nullptr) {
    player.callbacks.on_failed(message.empty() ? nullptr : message.c_str(),
                               player.callbacks.user_data);
  }
  return G_SOURCE_REMOVE;
}

void schedule_bus_action(GSourceFunc func, std::string message = {}) {
  cancel_pending_idle();
  auto* payload = new BusIdlePayload{player.generation, std::move(message)};
  player.pending_idle_id = g_idle_add(func, payload);
}

void on_stream_start(gpointer, gpointer, gpointer) {
  player.started = TRUE;
  emit_progress(player.is_playing);
}

void on_async_done(gpointer, gpointer, gpointer) {
  if (!player.initial_seek_applied &&
      (player.pending_start_ms > 0 || std::abs(player.playback_rate - 1.0) > 0.001)) {
    player.initial_seek_applied = TRUE;
    apply_playback_seek_rate(player.pending_start_ms, player.playback_rate);
  }
  emit_progress(player.is_playing);
}

void on_eos(gpointer, gpointer, gpointer) {
  schedule_bus_action(complete_later);
}

void on_error(gpointer, gpointer message, gpointer) {
  std::string detail;
  if (player.loaded && message != nullptr) {
    GError* err = nullptr;
    gchar* debug_info = nullptr;
    player.gst.message_parse_error(message, &err, &debug_info);
    if (err != nullptr && err->message != nullptr) {
      detail = err->message;
    }
    if (err != nullptr) g_error_free(err);
    g_free(debug_info);
  }
  schedule_bus_action(fail_later, std::move(detail));
}

// --- Off-UI-thread audio duration & amplitude peak probe ---

struct ProbeAccumulator {
  const Gst* gst = nullptr;
  std::vector<double> chunks;
  std::vector<int16_t> scratch;
  int64_t total_samples = 0;
};

void on_probe_handoff(gpointer, gpointer buffer, gpointer, gpointer user_data) {
  auto* acc = static_cast<ProbeAccumulator*>(user_data);
  if (acc == nullptr || acc->gst == nullptr || buffer == nullptr) return;
  const gsize byte_size = acc->gst->buffer_get_size(buffer);
  const gsize sample_count = byte_size / sizeof(int16_t);
  if (sample_count == 0) return;
  acc->scratch.resize(sample_count);
  const gsize copied =
      acc->gst->buffer_extract(buffer, 0, acc->scratch.data(), sample_count * sizeof(int16_t));
  const gsize actual_samples = copied / sizeof(int16_t);
  if (actual_samples == 0) return;
  acc->total_samples += static_cast<int64_t>(actual_samples);

  // Split large buffers into ~256-sample sub-windows (~32 ms at 8 kHz) for fine envelope detail.
  constexpr gsize kWindow = 256;
  for (gsize offset = 0; offset < actual_samples; offset += kWindow) {
    const gsize end = std::min(actual_samples, offset + kWindow);
    double sum_sq = 0.0;
    for (gsize i = offset; i < end; ++i) {
      const double norm = static_cast<double>(acc->scratch[i]) / 32768.0;
      sum_sq += norm * norm;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(end - offset));
    if (acc->chunks.size() < kMaxEnvelopeFrames) {
      acc->chunks.push_back(rms);
    } else {
      // Fold pairs when clip exceeds kMaxEnvelopeFrames to keep memory bounded.
      for (size_t i = 0; i + 1 < acc->chunks.size(); i += 2) {
        acc->chunks[i / 2] = std::max(acc->chunks[i], acc->chunks[i + 1]);
      }
      acc->chunks.resize(acc->chunks.size() / 2);
      acc->chunks.push_back(rms);
    }
  }
}

std::vector<double> normalize_waveform_buckets(const std::vector<double>& chunks, int bar_count) {
  std::vector<double> peaks(static_cast<size_t>(bar_count), 0.16);
  if (chunks.empty()) return peaks;
  double max_val = 0.0;
  for (int b = 0; b < bar_count; ++b) {
    const size_t start = (static_cast<size_t>(b) * chunks.size()) / static_cast<size_t>(bar_count);
    const size_t end = std::max(
        start + 1,
        (static_cast<size_t>(b + 1) * chunks.size()) / static_cast<size_t>(bar_count));
    double bucket_peak = 0.0;
    for (size_t i = start; i < end && i < chunks.size(); ++i) {
      bucket_peak = std::max(bucket_peak, chunks[i]);
    }
    peaks[static_cast<size_t>(b)] = bucket_peak;
    max_val = std::max(max_val, bucket_peak);
  }
  if (max_val <= 1e-6) {
    std::fill(peaks.begin(), peaks.end(), 0.18);
    return peaks;
  }
  for (double& p : peaks) {
    const double scaled = std::pow(p / max_val, 0.72);
    p = std::max(0.16, std::min(1.0, 0.16 + 0.84 * scaled));
  }
  return peaks;
}

struct ProbeJob {
  std::string path;
  int bar_count;
  HostMediaProbeCallback callback;
  gpointer user_data;
  gboolean ok = FALSE;
  gint64 duration_ms = 0;
  std::vector<double> peaks;
  std::string error_message;
};

gboolean deliver_probe_result_idle(gpointer data) {
  auto* job = static_cast<ProbeJob*>(data);
  if (job->callback != nullptr) {
    job->callback(
        job->ok,
        job->duration_ms,
        job->peaks.empty() ? nullptr : job->peaks.data(),
        job->peaks.size(),
        job->error_message.empty() ? nullptr : job->error_message.c_str(),
        job->user_data);
  }
  delete job;
  return G_SOURCE_REMOVE;
}

gpointer probe_thread_main(gpointer data) {
  auto* job = static_cast<ProbeJob*>(data);
  const Gst& g = player.gst;
  g_autoptr(GError) uri_err = nullptr;
  g_autofree gchar* uri = g.filename_to_uri(job->path.c_str(), &uri_err);
  if (uri == nullptr) {
    job->error_message = uri_err != nullptr ? uri_err->message : "Invalid audio file path";
    g_idle_add(deliver_probe_result_idle, job);
    return nullptr;
  }

  g_autoptr(GError) pipe_err = nullptr;
  gpointer pipeline = g.parse_launch(
      "uridecodebin name=src ! audioconvert ! audioresample ! "
      "audio/x-raw,format=S16LE,channels=1,rate=8000 ! "
      "fakesink name=sink signal-handoffs=true sync=false",
      &pipe_err);
  if (pipeline == nullptr) {
    job->error_message = pipe_err != nullptr ? pipe_err->message : "GStreamer decode pipeline failed";
    g_idle_add(deliver_probe_result_idle, job);
    return nullptr;
  }

  gpointer src = g.bin_get_by_name(pipeline, "src");
  gpointer sink = g.bin_get_by_name(pipeline, "sink");
  if (src == nullptr || sink == nullptr) {
    if (src != nullptr) g.object_unref(src);
    if (sink != nullptr) g.object_unref(sink);
    g.element_set_state(pipeline, kGstStateNull);
    g.object_unref(pipeline);
    job->error_message = "GStreamer probe elements missing";
    g_idle_add(deliver_probe_result_idle, job);
    return nullptr;
  }

  g_object_set(src, "uri", uri, nullptr);
  ProbeAccumulator acc{&g, {}, {}, 0};
  const gulong handoff_id =
      g_signal_connect(sink, "handoff", G_CALLBACK(on_probe_handoff), &acc);

  gpointer bus = g.element_get_bus(pipeline);
  if (g.element_set_state(pipeline, kGstStatePlaying) != kGstStateChangeFailure && bus != nullptr) {
    gpointer msg =
        g.bus_timed_pop_filtered(bus, 15 * kGstSecond, kGstMessageEos | kGstMessageError);
    if (msg != nullptr) {
      GError* err = nullptr;
      gchar* debug_info = nullptr;
      g.message_parse_error(msg, &err, &debug_info);
      if (err != nullptr) {
        job->error_message = err->message != nullptr ? err->message : "Audio decode failed";
        g_error_free(err);
      } else {
        gint64 dur_ns = 0;
        if (g.element_query_duration(pipeline, kGstFormatTime, &dur_ns) && dur_ns > 0) {
          job->duration_ms = dur_ns / kGstMsecond;
        } else if (acc.total_samples > 0) {
          job->duration_ms = (acc.total_samples * 1000LL) / 8000LL;
        }
        if (job->duration_ms > 0) {
          job->peaks = normalize_waveform_buckets(acc.chunks, job->bar_count);
          job->ok = TRUE;
        } else {
          job->error_message = "Audio stream contained no decodable duration";
        }
      }
      g_free(debug_info);
      g.mini_object_unref(msg);
    } else {
      job->error_message = "Audio decode timed out";
    }
  } else {
    job->error_message = "Failed to start GStreamer probe pipeline";
  }

  g_signal_handler_disconnect(sink, handoff_id);
  if (bus != nullptr) g.object_unref(bus);
  g.object_unref(src);
  g.object_unref(sink);
  g.element_set_state(pipeline, kGstStateNull);
  g.object_unref(pipeline);

  g_idle_add(deliver_probe_result_idle, job);
  return nullptr;
}

}  // namespace

void host_media_init(const HostMediaCallbacks* callbacks) {
  if (callbacks != nullptr) {
    player.callbacks = *callbacks;
  } else {
    player.callbacks = HostMediaCallbacks{};
  }
}

gboolean host_media_play(const gchar* path,
                         gint64 start_position_ms,
                         gdouble playback_rate) {
  host_media_stop();
  ++player.generation;
  if (path == nullptr || *path == '\0' || !load_gstreamer()) return FALSE;
  const Gst& g = player.gst;
  g_autoptr(GError) error = nullptr;
  g_autofree gchar* uri = g.filename_to_uri(path, &error);
  if (uri == nullptr) {
    g_warning("GStreamer filename_to_uri failed: %s",
              error != nullptr ? error->message : "unknown");
    return FALSE;
  }
  player.playbin = g.element_factory_make("playbin", nullptr);
  if (player.playbin == nullptr) {
    g_warning("GStreamer has no playbin (gst-plugins-base)");
    return FALSE;
  }
  player.pending_start_ms = start_position_ms > 0 ? start_position_ms : 0;
  player.playback_rate = clamp_rate(playback_rate);
  player.initial_seek_applied = FALSE;
  player.last_duration_ms = 0;

  g_object_set(player.playbin, "uri", uri, nullptr);
  player.bus = g.element_get_bus(player.playbin);
  if (player.bus != nullptr) {
    g.bus_add_signal_watch(player.bus);
    g_signal_connect(player.bus, "message::stream-start", G_CALLBACK(on_stream_start), nullptr);
    g_signal_connect(player.bus, "message::async-done", G_CALLBACK(on_async_done), nullptr);
    g_signal_connect(player.bus, "message::eos", G_CALLBACK(on_eos), nullptr);
    g_signal_connect(player.bus, "message::error", G_CALLBACK(on_error), nullptr);
  }
  if (g.element_set_state(player.playbin, kGstStatePlaying) == kGstStateChangeFailure) {
    g_warning("GStreamer playbin failed to enter PLAYING state");
    host_media_stop();
    return FALSE;
  }
  player.is_playing = TRUE;
  start_progress_timer();
  return TRUE;
}

gboolean host_media_pause() {
  if (!player.loaded || player.playbin == nullptr) return FALSE;
  if (player.gst.element_set_state(player.playbin, kGstStatePaused) == kGstStateChangeFailure) {
    return FALSE;
  }
  player.is_playing = FALSE;
  stop_progress_timer();
  emit_progress(FALSE);
  return TRUE;
}

gboolean host_media_resume() {
  if (!player.loaded || player.playbin == nullptr) return FALSE;
  if (player.gst.element_set_state(player.playbin, kGstStatePlaying) == kGstStateChangeFailure) {
    return FALSE;
  }
  player.is_playing = TRUE;
  start_progress_timer();
  emit_progress(TRUE);
  return TRUE;
}

gboolean host_media_seek(gint64 position_ms) {
  if (!player.loaded || player.playbin == nullptr) return FALSE;
  player.pending_start_ms = position_ms > 0 ? position_ms : 0;
  player.initial_seek_applied = TRUE;
  if (!apply_playback_seek_rate(player.pending_start_ms, player.playback_rate)) {
    return FALSE;
  }
  emit_progress(player.is_playing);
  return TRUE;
}

gboolean host_media_set_rate(gdouble rate) {
  player.playback_rate = clamp_rate(rate);
  if (!player.loaded || player.playbin == nullptr) return TRUE;
  gint64 pos_ms = 0;
  query_times_ms(&pos_ms, nullptr);
  if (!apply_playback_seek_rate(pos_ms, player.playback_rate)) {
    return FALSE;
  }
  emit_progress(player.is_playing);
  return TRUE;
}

void host_media_stop() {
  ++player.generation;
  cancel_pending_idle();
  stop_progress_timer();
  if (!player.loaded) return;
  const Gst& g = player.gst;
  if (player.bus != nullptr) {
    g_signal_handlers_disconnect_by_func(player.bus, reinterpret_cast<gpointer>(on_stream_start),
                                         nullptr);
    g_signal_handlers_disconnect_by_func(player.bus, reinterpret_cast<gpointer>(on_async_done),
                                         nullptr);
    g_signal_handlers_disconnect_by_func(player.bus, reinterpret_cast<gpointer>(on_eos), nullptr);
    g_signal_handlers_disconnect_by_func(player.bus, reinterpret_cast<gpointer>(on_error),
                                         nullptr);
    g.bus_remove_signal_watch(player.bus);
    g.object_unref(player.bus);
    player.bus = nullptr;
  }
  if (player.playbin != nullptr) {
    g.element_set_state(player.playbin, kGstStateNull);
    g.object_unref(player.playbin);
    player.playbin = nullptr;
  }
  player.started = FALSE;
  player.is_playing = FALSE;
  player.initial_seek_applied = FALSE;
  player.pending_start_ms = 0;
  player.last_duration_ms = 0;
}

void host_media_probe_async(const gchar* path,
                            gint bar_count,
                            HostMediaProbeCallback callback,
                            gpointer user_data) {
  if (callback == nullptr) return;
  if (path == nullptr || *path == '\0' || !load_gstreamer()) {
    callback(FALSE, 0, nullptr, 0, "GStreamer unavailable for audio probe", user_data);
    return;
  }
  auto* job = new ProbeJob();
  job->path = path;
  job->bar_count = std::max(kMinBarCount, std::min(kMaxBarCount, bar_count));
  job->callback = callback;
  job->user_data = user_data;
  GThread* thread = g_thread_new("bistre-audio-probe", probe_thread_main, job);
  if (thread != nullptr) {
    g_thread_unref(thread);
  } else {
    job->error_message = "Failed to spawn audio probe worker";
    g_idle_add(deliver_probe_result_idle, job);
  }
}

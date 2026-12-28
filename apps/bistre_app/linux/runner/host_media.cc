#include "host_media.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <glib-object.h>
#include <poll.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace {

// GStreamer's own values (`GstState`, `GstStateChangeReturn`), stable across 1.x.
constexpr int kGstStateNull = 1;
constexpr int kGstStatePlaying = 4;
constexpr int kGstStateChangeFailure = 0;

// 100 ms @ 16 kHz, 16-bit mono signed LE PCM (matches the Windows runner chunk size).
constexpr size_t kMicChunkBytes = 3200;
constexpr int kMicPollIntervalMs = 50;
constexpr int kMaxPendingMicChunks = 16;

// The GStreamer 1.x calls Bistre makes, looked up once from `libgstreamer-1.0.so.0`.
struct Gst {
  gboolean (*init_check)(int*, char***, GError**);
  gpointer (*element_factory_make)(const gchar*, const gchar*);
  int (*element_set_state)(gpointer, int);
  gpointer (*element_get_bus)(gpointer);
  void (*bus_add_signal_watch)(gpointer);
  void (*bus_remove_signal_watch)(gpointer);
  gchar* (*filename_to_uri)(const gchar*, GError**);
  void (*object_unref)(gpointer);
};

struct Player {
  Gst gst{};
  gboolean loaded = FALSE;
  gboolean load_tried = FALSE;
  gpointer playbin = nullptr;
  gpointer bus = nullptr;
  // Set once the stream starts: an error after that (a closed video window) ends playback
  // without sending the file to another app.
  gboolean started = FALSE;
  // Counts plays, so an end queued for an earlier file never stops a later one.
  guint generation = 0;
  void (*on_failed)(gpointer) = nullptr;
  gpointer user_data = nullptr;
};

struct MicCapture {
  GThread* thread = nullptr;
  GPid child_pid = 0;
  gint stdout_fd = -1;
  std::atomic<bool> stop_requested{false};
  std::atomic<int> pending_chunks{0};
  guint generation = 0;
  void (*on_chunk)(const gchar*, gpointer) = nullptr;
  gpointer user_data = nullptr;
};

struct MicReaderArgs {
  gint fd;
  guint generation;
};

struct MicChunkDispatch {
  guint generation;
  gchar* base64;
};

Player player;
MicCapture mic;

template <typename T>
gboolean lookup(void* lib, const char* name, T* out) {
  *out = reinterpret_cast<T>(dlsym(lib, name));
  return *out != nullptr;
}

gboolean load_gstreamer() {
  if (player.load_tried) return player.loaded;
  player.load_tried = TRUE;
  void* lib = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
  if (lib == nullptr) {
    g_message("GStreamer not found; media opens in its default app");
    return FALSE;
  }
  Gst& g = player.gst;
  if (!lookup(lib, "gst_init_check", &g.init_check) ||
      !lookup(lib, "gst_element_factory_make", &g.element_factory_make) ||
      !lookup(lib, "gst_element_set_state", &g.element_set_state) ||
      !lookup(lib, "gst_element_get_bus", &g.element_get_bus) ||
      !lookup(lib, "gst_bus_add_signal_watch", &g.bus_add_signal_watch) ||
      !lookup(lib, "gst_bus_remove_signal_watch", &g.bus_remove_signal_watch) ||
      !lookup(lib, "gst_filename_to_uri", &g.filename_to_uri) ||
      !lookup(lib, "gst_object_unref", &g.object_unref)) {
    g_warning("GStreamer is missing a call Bistre needs");
    return FALSE;
  }
  g_autoptr(GError) error = nullptr;
  if (!g.init_check(nullptr, nullptr, &error)) {
    g_warning("GStreamer did not start: %s", error != nullptr ? error->message : "");
    return FALSE;
  }
  player.loaded = TRUE;
  return TRUE;
}

gboolean stop_later(gpointer generation) {
  if (GPOINTER_TO_UINT(generation) == player.generation) host_media_stop();
  return G_SOURCE_REMOVE;
}

gboolean fail_later(gpointer generation) {
  if (GPOINTER_TO_UINT(generation) != player.generation) return G_SOURCE_REMOVE;
  host_media_stop();
  if (player.on_failed != nullptr) player.on_failed(player.user_data);
  return G_SOURCE_REMOVE;
}

void on_stream_start(gpointer, gpointer, gpointer) { player.started = TRUE; }

// Bus signals run inside the bus's emission; playback ends from an idle callback after it.
void on_eos(gpointer, gpointer, gpointer) {
  g_idle_add(stop_later, GUINT_TO_POINTER(player.generation));
}

void on_error(gpointer, gpointer, gpointer) {
  g_idle_add(player.started ? stop_later : fail_later, GUINT_TO_POINTER(player.generation));
}

void free_mic_dispatch(gpointer data) {
  auto* item = static_cast<MicChunkDispatch*>(data);
  if (item != nullptr) {
    g_free(item->base64);
    delete item;
  }
}

gboolean deliver_mic_chunk_idle(gpointer data) {
  auto* item = static_cast<MicChunkDispatch*>(data);
  mic.pending_chunks.fetch_sub(1, std::memory_order_relaxed);
  if (item != nullptr && item->generation == mic.generation &&
      mic.on_chunk != nullptr &&
      !mic.stop_requested.load(std::memory_order_acquire)) {
    mic.on_chunk(item->base64, mic.user_data);
  }
  return G_SOURCE_REMOVE;
}

void enqueue_mic_chunk(const uint8_t* data, size_t len, guint generation) {
  if (data == nullptr || len == 0) return;
  if (mic.pending_chunks.load(std::memory_order_relaxed) >= kMaxPendingMicChunks) {
    return;
  }
  gchar* b64 = g_base64_encode(reinterpret_cast<const guchar*>(data),
                               static_cast<gsize>(len));
  if (b64 == nullptr) return;
  auto* item = new MicChunkDispatch{generation, b64};
  mic.pending_chunks.fetch_add(1, std::memory_order_relaxed);
  g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, deliver_mic_chunk_idle, item,
                  free_mic_dispatch);
}

gpointer mic_reader_thread(gpointer data) {
  auto* args = static_cast<MicReaderArgs*>(data);
  const gint fd = args->fd;
  const guint generation = args->generation;
  delete args;

  std::vector<uint8_t> buf(kMicChunkBytes);
  size_t filled = 0;

  while (!mic.stop_requested.load(std::memory_order_acquire)) {
    struct pollfd pfd{};
    pfd.fd = fd;
    pfd.events = POLLIN;
    const int ready = poll(&pfd, 1, kMicPollIntervalMs);
    if (ready < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (ready == 0) {
      continue;
    }
    if ((pfd.revents & (POLLIN | POLLHUP)) != 0) {
      const ssize_t n = read(fd, buf.data() + filled, kMicChunkBytes - filled);
      if (n > 0) {
        filled += static_cast<size_t>(n);
        if (filled >= kMicChunkBytes) {
          enqueue_mic_chunk(buf.data(), filled, generation);
          filled = 0;
        }
      } else if (n == 0) {
        break;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        break;
      }
    }
    if ((pfd.revents & (POLLERR | POLLNVAL)) != 0) {
      break;
    }
  }

  if (!mic.stop_requested.load(std::memory_order_acquire) && filled >= 2) {
    const size_t aligned = filled & ~static_cast<size_t>(1);
    enqueue_mic_chunk(buf.data(), aligned, generation);
  }
  return nullptr;
}

bool build_mic_argv(std::vector<std::string>* out_args) {
  if (out_args == nullptr) return false;
  out_args->clear();

  const gchar* runtime_dir = g_get_user_runtime_dir();
  bool has_pipewire_socket = false;
  if (runtime_dir != nullptr && *runtime_dir != '\0') {
    g_autofree gchar* pw_sock = g_build_filename(runtime_dir, "pipewire-0", nullptr);
    has_pipewire_socket =
        pw_sock != nullptr && g_file_test(pw_sock, G_FILE_TEST_EXISTS);
  }

  g_autofree gchar* pw_bin = g_find_program_in_path("pw-record");
  g_autofree gchar* pa_bin = g_find_program_in_path("parec");
  g_autofree gchar* alsa_bin = g_find_program_in_path("arecord");

  if (has_pipewire_socket && pw_bin != nullptr) {
    *out_args = {pw_bin, "--raw", "--rate", "16000", "--channels", "1",
                 "--format", "s16", "-"};
    return true;
  }
  if (pa_bin != nullptr) {
    *out_args = {pa_bin, "--raw", "--format=s16le", "--rate=16000",
                 "--channels=1"};
    return true;
  }
  if (pw_bin != nullptr) {
    *out_args = {pw_bin, "--raw", "--rate", "16000", "--channels", "1",
                 "--format", "s16", "-"};
    return true;
  }
  if (alsa_bin != nullptr) {
    *out_args = {alsa_bin, "-q", "-t", "raw", "-f", "S16_LE", "-r", "16000",
                 "-c", "1", "-"};
    return true;
  }
  return false;
}

void terminate_and_reap_child(GPid pid) {
  if (pid <= 0) return;
  const pid_t target = static_cast<pid_t>(pid);
  (void)kill(target, SIGTERM);
  int status = 0;
  bool reaped = false;
  for (int i = 0; i < 20; ++i) {
    const pid_t w = waitpid(target, &status, WNOHANG);
    if (w == target || (w < 0 && errno == ECHILD)) {
      reaped = true;
      break;
    }
    g_usleep(10000);
  }
  if (!reaped) {
    (void)kill(target, SIGKILL);
    while (waitpid(target, &status, 0) < 0 && errno == EINTR) {
    }
  }
  g_spawn_close_pid(pid);
}

}  // namespace

void host_media_init(void (*on_failed)(gpointer), gpointer user_data) {
  player.on_failed = on_failed;
  player.user_data = user_data;
}

gboolean host_media_play(const gchar* path) {
  host_media_stop();
  ++player.generation;
  if (path == nullptr || *path == '\0' || !load_gstreamer()) return FALSE;
  const Gst& g = player.gst;
  g_autoptr(GError) error = nullptr;
  g_autofree gchar* uri = g.filename_to_uri(path, &error);
  if (uri == nullptr) return FALSE;
  player.playbin = g.element_factory_make("playbin", nullptr);
  if (player.playbin == nullptr) {
    g_warning("GStreamer has no playbin (gst-plugins-base)");
    return FALSE;
  }
  g_object_set(player.playbin, "uri", uri, nullptr);
  player.bus = g.element_get_bus(player.playbin);
  if (player.bus != nullptr) {
    g.bus_add_signal_watch(player.bus);
    g_signal_connect(player.bus, "message::stream-start", G_CALLBACK(on_stream_start), nullptr);
    g_signal_connect(player.bus, "message::eos", G_CALLBACK(on_eos), nullptr);
    g_signal_connect(player.bus, "message::error", G_CALLBACK(on_error), nullptr);
  }
  if (g.element_set_state(player.playbin, kGstStatePlaying) == kGstStateChangeFailure) {
    host_media_stop();
    return FALSE;
  }
  return TRUE;
}

void host_media_stop() {
  ++player.generation;
  if (!player.loaded) return;
  const Gst& g = player.gst;
  if (player.bus != nullptr) {
    g_signal_handlers_disconnect_by_func(player.bus, reinterpret_cast<gpointer>(on_stream_start),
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
}

void host_mic_set_callback(void (*on_chunk)(const gchar* base64, gpointer user_data),
                           gpointer user_data) {
  mic.on_chunk = on_chunk;
  mic.user_data = user_data;
}

gboolean host_mic_start(const gchar** error_code_out, gchar** error_detail_out) {
  if (error_code_out != nullptr) *error_code_out = nullptr;
  if (error_detail_out != nullptr) *error_detail_out = nullptr;
  host_mic_stop();
  ++mic.generation;

  std::vector<std::string> args;
  if (!build_mic_argv(&args)) {
    g_message("No Linux microphone capture utility (pw-record, parec, arecord) found");
    if (error_code_out != nullptr) *error_code_out = "linux_mic_no_utility";
    if (error_detail_out != nullptr) {
      *error_detail_out = g_strdup(
          "No Linux microphone capture utility (pw-record, parec, arecord) found on PATH");
    }
    return FALSE;
  }
  std::vector<gchar*> argv;
  argv.reserve(args.size() + 1);
  for (std::string& arg : args) {
    argv.push_back(&arg[0]);
  }
  argv.push_back(nullptr);

  GPid pid = 0;
  gint stdout_fd = -1;
  g_autoptr(GError) spawn_error = nullptr;
  const GSpawnFlags flags = static_cast<GSpawnFlags>(
      G_SPAWN_DO_NOT_REAP_CHILD | G_SPAWN_STDERR_TO_DEV_NULL);
  if (!g_spawn_async_with_pipes(nullptr, argv.data(), nullptr, flags, nullptr,
                                nullptr, &pid, nullptr, &stdout_fd, nullptr,
                                &spawn_error)) {
    const gchar* msg = spawn_error != nullptr ? spawn_error->message : "unknown";
    g_warning("Linux mic capture spawn failed: %s", msg);
    if (error_code_out != nullptr) *error_code_out = "linux_mic_spawn_failed";
    if (error_detail_out != nullptr) {
      *error_detail_out = g_strdup_printf("Failed to start %s: %s", args[0].c_str(), msg);
    }
    return FALSE;
  }

  const int fl = fcntl(stdout_fd, F_GETFL, 0);
  if (fl >= 0) {
    (void)fcntl(stdout_fd, F_SETFL, fl | O_NONBLOCK);
  }
  const int fd_flags = fcntl(stdout_fd, F_GETFD, 0);
  if (fd_flags >= 0) {
    (void)fcntl(stdout_fd, F_SETFD, fd_flags | FD_CLOEXEC);
  }

  mic.child_pid = pid;
  mic.stdout_fd = stdout_fd;
  mic.stop_requested.store(false, std::memory_order_release);

  auto* reader_args = new MicReaderArgs{stdout_fd, mic.generation};
  g_autoptr(GError) thread_error = nullptr;
  mic.thread =
      g_thread_try_new("bistre-mic", mic_reader_thread, reader_args, &thread_error);
  if (mic.thread == nullptr) {
    delete reader_args;
    const gchar* msg = thread_error != nullptr ? thread_error->message : "unknown";
    g_warning("Linux mic reader thread start failed: %s", msg);
    if (error_code_out != nullptr) *error_code_out = "linux_mic_thread_failed";
    if (error_detail_out != nullptr) {
      *error_detail_out = g_strdup_printf("Failed to start mic reader thread: %s", msg);
    }
    host_mic_stop();
    return FALSE;
  }
  return TRUE;
}

void host_mic_stop() {
  ++mic.generation;
  mic.stop_requested.store(true, std::memory_order_release);

  // Terminate the child first so any pending poll/read observes POLLHUP/EOF promptly.
  if (mic.child_pid > 0) {
    (void)kill(static_cast<pid_t>(mic.child_pid), SIGTERM);
  }
  if (mic.thread != nullptr) {
    g_thread_join(mic.thread);
    mic.thread = nullptr;
  }
  if (mic.stdout_fd >= 0) {
    close(mic.stdout_fd);
    mic.stdout_fd = -1;
  }
  if (mic.child_pid > 0) {
    const GPid pid = mic.child_pid;
    mic.child_pid = 0;
    terminate_and_reap_child(pid);
  }
}

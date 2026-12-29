#include "host_mic.h"

#include <errno.h>
#include <fcntl.h>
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

// 100 ms @ 16 kHz, 16-bit mono signed LE PCM (matches the Windows runner chunk size).
constexpr size_t kMicChunkBytes = 3200;
constexpr int kMicPollIntervalMs = 50;
constexpr int kMaxPendingMicChunks = 16;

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

MicCapture mic;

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
    g_debug("Linux mic capture dropped PCM chunk under main-loop backpressure");
    return;
  }
  gchar* b64 = g_base64_encode(reinterpret_cast<const guchar*>(data),
                               static_cast<gsize>(len));
  if (b64 == nullptr) {
    g_warning("Linux mic capture failed to base64-encode %zu bytes", len);
    return;
  }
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
      g_warning("Linux mic capture poll failed: %s", g_strerror(errno));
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
        g_warning("Linux mic capture read failed: %s", g_strerror(errno));
        break;
      }
    }
    if ((pfd.revents & (POLLERR | POLLNVAL)) != 0) {
      g_warning("Linux mic capture pipe closed with revents=0x%x",
                static_cast<unsigned int>(pfd.revents));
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

void signal_child_checked(pid_t target, int sig, const char* sig_name) {
  if (kill(target, sig) < 0 && errno != ESRCH) {
    g_warning("Linux mic capture failed to send %s to pid %ld: %s",
              sig_name, static_cast<long>(target), g_strerror(errno));
  }
}

void terminate_and_reap_child(GPid pid) {
  if (pid <= 0) return;
  const pid_t target = static_cast<pid_t>(pid);
  signal_child_checked(target, SIGTERM, "SIGTERM");
  int status = 0;
  bool reaped = false;
  for (int i = 0; i < 20; ++i) {
    const pid_t w = waitpid(target, &status, WNOHANG);
    if (w == target || (w < 0 && errno == ECHILD)) {
      reaped = true;
      break;
    }
    if (w < 0 && errno != EINTR) {
      g_warning("Linux mic capture waitpid failed: %s", g_strerror(errno));
      break;
    }
    g_usleep(10000);
  }
  if (!reaped) {
    signal_child_checked(target, SIGKILL, "SIGKILL");
    while (waitpid(target, &status, 0) < 0) {
      if (errno == EINTR) continue;
      if (errno != ECHILD) {
        g_warning("Linux mic capture final waitpid failed: %s", g_strerror(errno));
      }
      break;
    }
  }
  g_spawn_close_pid(pid);
}

void configure_pipe_fd(gint fd) {
  const int fl = fcntl(fd, F_GETFL, 0);
  if (fl < 0) {
    g_warning("Linux mic capture F_GETFL failed: %s", g_strerror(errno));
  } else if (fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) {
    g_warning("Linux mic capture F_SETFL(O_NONBLOCK) failed: %s", g_strerror(errno));
  }
  const int fd_flags = fcntl(fd, F_GETFD, 0);
  if (fd_flags < 0) {
    g_warning("Linux mic capture F_GETFD failed: %s", g_strerror(errno));
  } else if (fcntl(fd, F_SETFD, fd_flags | FD_CLOEXEC) < 0) {
    g_warning("Linux mic capture F_SETFD(FD_CLOEXEC) failed: %s", g_strerror(errno));
  }
}

}  // namespace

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

  configure_pipe_fd(stdout_fd);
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
    signal_child_checked(static_cast<pid_t>(mic.child_pid), SIGTERM, "SIGTERM");
  }
  if (mic.thread != nullptr) {
    g_thread_join(mic.thread);
    mic.thread = nullptr;
  }
  if (mic.stdout_fd >= 0) {
    if (close(mic.stdout_fd) < 0 && errno != EINTR) {
      g_warning("Linux mic capture close(stdout_fd) failed: %s", g_strerror(errno));
    }
    mic.stdout_fd = -1;
  }
  if (mic.child_pid > 0) {
    const GPid pid = mic.child_pid;
    mic.child_pid = 0;
    terminate_and_reap_child(pid);
  }
}

#include "my_application.h"

#include <climits>
#include <cstdint>
#include <cstring>
#include <dlfcn.h>
#include <memory>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#include <flutter_linux/flutter_linux.h>

#include "desktop_host_channel.h"
#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  // Non-owning pointer to the view's Flutter engine; cleared on window destroy/dispose.
  FlEngine* engine;
  DesktopHostChannel* host_channel;
  guint trim_idle_id;
  FlMethodCall* trim_call;
  gboolean self_test_mode;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static gboolean is_env_truthy(const gchar* value) {
  return value != nullptr && (g_strcmp0(value, "1") == 0 ||
                              g_ascii_strcasecmp(value, "true") == 0 ||
                              g_ascii_strcasecmp(value, "on") == 0 ||
                              g_ascii_strcasecmp(value, "yes") == 0);
}

static gboolean is_env_falsy(const gchar* value) {
  return value != nullptr && (g_strcmp0(value, "0") == 0 ||
                              g_ascii_strcasecmp(value, "false") == 0 ||
                              g_ascii_strcasecmp(value, "off") == 0 ||
                              g_ascii_strcasecmp(value, "no") == 0);
}

// Returns TRUE when an accessible Linux hardware GPU render node (`/dev/dri/renderD*`)
// is present. Cached after the first probe so startup scans `/dev/dri` once.
static gboolean has_hardware_drm_render_node() {
  static gboolean probed = FALSE;
  static gboolean cached = FALSE;
  if (probed) return cached;
  probed = TRUE;
  GDir* dir = g_dir_open("/dev/dri", 0, nullptr);
  if (dir == nullptr) return FALSE;
  gboolean found = FALSE;
  while (const gchar* entry = g_dir_read_name(dir)) {
    if (g_str_has_prefix(entry, "renderD")) {
      g_autofree gchar* node_path = g_build_filename("/dev/dri", entry, nullptr);
      if (node_path != nullptr && access(node_path, R_OK | W_OK) == 0) {
        found = TRUE;
        break;
      }
    }
  }
  g_dir_close(dir);
  cached = found;
  return cached;
}

// Returns TRUE when running without a hardware GPU render node (headless Xvfb, VMs,
// or LIBGL_ALWAYS_SOFTWARE=1) or when FLUTTER_LINUX_RENDERER=software is requested,
// unless BISTRE_IMPELLER=on or a non-software FLUTTER_LINUX_RENDERER is explicitly set.
static gboolean should_use_software_renderer() {
  if (is_env_truthy(g_getenv("BISTRE_IMPELLER"))) {
    return FALSE;
  }
  const gchar* renderer = g_getenv("FLUTTER_LINUX_RENDERER");
  if (renderer != nullptr && *renderer != '\0') {
    return g_ascii_strcasecmp(renderer, "software") == 0;
  }
  if (is_env_truthy(g_getenv("LIBGL_ALWAYS_SOFTWARE"))) {
    return TRUE;
  }
  return !has_hardware_drm_render_node();
}

static void* stub_egl_get_platform_display(uint32_t platform,
                                           void* native_display,
                                           const int32_t* attrib_list) {
  (void)platform;
  (void)native_display;
  (void)attrib_list;
  return nullptr;
}

static uint32_t stub_egl_initialize(void* dpy, int32_t* major, int32_t* minor) {
  (void)dpy;
  (void)major;
  (void)minor;
  return 0;
}

// Even when FLUTTER_LINUX_RENDERER=software is set, Flutter's Linux embedder still
// probes EGL via libepoxy before selecting FlCompositorSoftware, which causes glvnd
// to dlopen libEGL_mesa -> libgallium -> libLLVM (~30+ MiB RSS) and discard it.
// Redirecting libepoxy's writable EGL entry-point pointers avoids loading Mesa/LLVM
// while leaving hardware-GPU sessions completely untouched.
static void disable_epoxy_egl_probe() {
  using GetPlatformDisplayFn = void* (*)(uint32_t, void*, const int32_t*);
  using EglInitializeFn = uint32_t (*)(void*, int32_t*, int32_t*);
  auto* get_display_slot = reinterpret_cast<GetPlatformDisplayFn*>(
      dlsym(RTLD_DEFAULT, "epoxy_eglGetPlatformDisplayEXT"));
  if (get_display_slot != nullptr) {
    *get_display_slot = stub_egl_get_platform_display;
  } else {
    g_debug("epoxy_eglGetPlatformDisplayEXT symbol not present; skipping EGL probe stub");
  }
  auto* init_slot = reinterpret_cast<EglInitializeFn*>(
      dlsym(RTLD_DEFAULT, "epoxy_eglInitialize"));
  if (init_slot != nullptr) {
    *init_slot = stub_egl_initialize;
  } else {
    g_debug("epoxy_eglInitialize symbol not present; skipping EGL init stub");
  }
}

// Impeller by default on hardware GPUs; falls back to Skia on software-GL hosts
// (headless Xvfb, VMs, or LIBGL_ALWAYS_SOFTWARE=1) where Impeller OpenGLESSDF
// compiles its shader bank via Mesa llvmpipe LLVM JIT and inflates idle RSS.
// Explicit `BISTRE_IMPELLER=on|off` always overrides auto-detection.
static gboolean should_enable_impeller() {
  const gchar* impeller = g_getenv("BISTRE_IMPELLER");
  if (is_env_falsy(impeller)) {
    return FALSE;
  }
  if (is_env_truthy(impeller)) {
    return TRUE;
  }
  const gchar* renderer = g_getenv("FLUTTER_LINUX_RENDERER");
  if (renderer != nullptr && g_ascii_strcasecmp(renderer, "software") == 0) {
    return FALSE;
  }
  if (is_env_truthy(g_getenv("LIBGL_ALWAYS_SOFTWARE"))) {
    return FALSE;
  }
  return has_hardware_drm_render_node();
}

// Runs after queued GTK/engine platform work drains so freed pages return to Linux.
static gboolean complete_trim_host_memory_cb(gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self == nullptr) return G_SOURCE_REMOVE;
  self->trim_idle_id = 0;
  FlMethodCall* call = self->trim_call;
  self->trim_call = nullptr;
#ifdef __GLIBC__
  malloc_trim(0);
#endif
  if (call != nullptr) {
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
    desktop_host_channel_respond(call, response, "trim");
    g_object_unref(call);
  }
  return G_SOURCE_REMOVE;
}

static gboolean handle_app_host_method(const gchar* method,
                                       FlMethodCall* call,
                                       gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self != nullptr && g_strcmp0(method, "trimHostMemory") == 0) {
    if (self->trim_idle_id != 0) {
      g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
      g_autoptr(FlMethodResponse) response =
          FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
      desktop_host_channel_respond(call, response, "trim coalesced");
      return TRUE;
    }
    self->trim_call = FL_METHOD_CALL(g_object_ref(call));
    self->trim_idle_id = g_idle_add_full(
        G_PRIORITY_LOW, complete_trim_host_memory_cb, self, nullptr);
    if (self->trim_idle_id == 0) {
      complete_trim_host_memory_cb(self);
    }
    return TRUE;
  }
  return FALSE;
}

static void teardown_host_channel(MyApplication* self) {
  if (self == nullptr) return;
  if (self->trim_idle_id != 0) {
    g_source_remove(self->trim_idle_id);
    self->trim_idle_id = 0;
  }
  if (self->trim_call != nullptr) {
    g_autoptr(FlValue) cancelled = fl_value_new_bool(FALSE);
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(cancelled));
    desktop_host_channel_respond(self->trim_call, response, "trim teardown");
    g_clear_object(&self->trim_call);
  }
  if (self->host_channel != nullptr) {
    DesktopHostChannel* channel = self->host_channel;
    self->host_channel = nullptr;
    desktop_host_channel_destroy(channel);
  }
}

// Stop active capture and playback and detach host callbacks when the window is destroyed.
static void window_destroy_cb(GtkWidget* widget, gpointer user_data) {
  (void)widget;
  MyApplication* self = MY_APPLICATION(user_data);
  if (self != nullptr) {
    self->window = nullptr;
    self->engine = nullptr;
    teardown_host_channel(self);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  if (self != nullptr && self->self_test_mode) {
    return;
  }
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

void configure_app_renderer() {
  if (!should_use_software_renderer()) {
    return;
  }
  g_setenv("FLUTTER_LINUX_RENDERER", "software", FALSE);
  g_setenv("GDK_GL", "disable", FALSE);
  disable_epoxy_egl_probe();
}

static std::string trim_ascii(const char* raw) {
  if (raw == nullptr) return std::string();
  const char* start = raw;
  while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n') {
    ++start;
  }
  const char* end = start + std::strlen(start);
  while (end > start &&
         (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r' ||
          end[-1] == '\n')) {
    --end;
  }
  return std::string(start, static_cast<size_t>(end - start));
}

#ifndef NDEBUG
static bool file_exists_at(const std::string& path) {
  struct stat st {};
  return ::stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}
#endif

static std::string resolve_exe_dir() {
  char buf[PATH_MAX];
  const ssize_t len = ::readlink("/proc/self/exe", buf, sizeof(buf) - 1);
  if (len <= 0) return std::string();
  buf[len] = '\0';
  std::string path(buf, static_cast<size_t>(len));
  const size_t slash = path.find_last_of('/');
  return slash == std::string::npos ? std::string() : path.substr(0, slash);
}

#ifndef NDEBUG
static std::string find_repo_root(std::string dir) {
  for (int depth = 0; depth < 12 && !dir.empty(); ++depth) {
    if (file_exists_at(dir + "/AGENTS.md") &&
        file_exists_at(dir + "/Cargo.toml")) {
      return dir;
    }
    const size_t slash = dir.find_last_of('/');
    if (slash == std::string::npos || slash == 0) break;
    dir.resize(slash);
  }
  return std::string();
}
#endif

// Mirrors Dart `resolveBistreDataDir` (`bistre_app_bootstrap.dart`) so native
// prewarm targets the exact same data directory and daemon socket.
static std::string resolve_bistre_data_dir_native() {
  const std::string env_override = trim_ascii(g_getenv("BISTRE_DATA_DIR"));
  if (!env_override.empty()) {
    return env_override;
  }
#ifndef NDEBUG
  char cwd_buf[PATH_MAX];
  if (::getcwd(cwd_buf, sizeof(cwd_buf)) != nullptr) {
    const std::string from_cwd = find_repo_root(cwd_buf);
    if (!from_cwd.empty()) return from_cwd + "/.bistre-dev";
  }
  const std::string exe_dir = resolve_exe_dir();
  if (!exe_dir.empty()) {
    const std::string from_exe = find_repo_root(exe_dir);
    if (!from_exe.empty()) return from_exe + "/.bistre-dev";
  }
#endif
  const std::string xdg = trim_ascii(g_getenv("XDG_DATA_HOME"));
  const std::string home = trim_ascii(g_getenv("HOME"));
  std::string base;
  if (!xdg.empty()) {
    base = xdg;
  } else if (!home.empty()) {
    base = home + "/.local/share";
  } else {
    base = "/tmp";
  }
#ifndef NDEBUG
  return base + "/bistre-dev";
#else
  return base + "/bistre";
#endif
}

static gpointer prewarm_ffi_thread(gpointer user_data) {
  std::unique_ptr<std::string> data_dir(static_cast<std::string*>(user_data));
  if (!data_dir || data_dir->empty()) return nullptr;

  constexpr size_t kDefaultBootNodeWindowLimit = 24;
  void* handle = nullptr;
  const std::string env_lib = trim_ascii(g_getenv("BISTRE_FFI_LIB"));
  if (!env_lib.empty()) {
    handle = dlopen(env_lib.c_str(), RTLD_NOW | RTLD_LOCAL);
  }
  if (handle == nullptr) {
    const std::string exe_dir = resolve_exe_dir();
    if (!exe_dir.empty()) {
      const std::string lib_dir_candidate = exe_dir + "/lib/libbistre_ffi.so";
      handle = dlopen(lib_dir_candidate.c_str(), RTLD_NOW | RTLD_LOCAL);
      if (handle == nullptr) {
        const std::string exe_dir_candidate = exe_dir + "/libbistre_ffi.so";
        handle = dlopen(exe_dir_candidate.c_str(), RTLD_NOW | RTLD_LOCAL);
      }
    }
  }
  if (handle == nullptr) {
    return nullptr;
  }

  using PrewarmFn = int32_t (*)(const uint8_t*, size_t, size_t);
  auto* prewarm =
      reinterpret_cast<PrewarmFn>(dlsym(handle, "bistre_prewarm_boot_snapshot"));
  if (prewarm != nullptr) {
    prewarm(reinterpret_cast<const uint8_t*>(data_dir->data()),
            data_dir->size(), kDefaultBootNodeWindowLimit);
  }
  // Keep `handle` loaded so Dart `DynamicLibrary.open` hits the mapped object.
  return nullptr;
}

static void start_native_ffi_prewarm() {
  std::string data_dir = resolve_bistre_data_dir_native();
  if (data_dir.empty()) return;
  auto* owned = new std::string(std::move(data_dir));
  GThread* thread = g_thread_new("bistre-prewarm", prewarm_ffi_thread, owned);
  if (thread != nullptr) {
    g_thread_unref(thread);
  } else {
    delete owned;
  }
}

static void create_main_window(MyApplication* self) {
  if (self != nullptr && !self->self_test_mode) {
    start_native_ffi_prewarm();
  }
  GtkApplication* application = GTK_APPLICATION(self);
  GtkWindow* window = GTK_WINDOW(gtk_application_window_new(application));
  gtk_window_set_default_icon_name("bistre");
  self->window = window;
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
  fl_dart_project_set_enable_impeller(project, should_enable_impeller());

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
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb), self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  teardown_host_channel(self);
  self->engine = fl_view_get_engine(view);
  self->host_channel = desktop_host_channel_attach(
      window, view, self->engine, handle_app_host_method, self);
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroy_cb), self);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // Single-instance D-Bus activation: restore and focus the existing primary window.
  if (self->window != nullptr) {
    gtk_widget_show(GTK_WIDGET(self->window));
    gtk_window_deiconify(self->window);
    gtk_window_present(self->window);
    return;
  }

  create_main_window(self);
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_cmdline(GApplication* application,
                                             gchar*** arguments,
                                             int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error != nullptr ? error->message : "unknown");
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
  MyApplication* self = MY_APPLICATION(application);
  teardown_host_channel(self);
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  self->window = nullptr;
  self->engine = nullptr;
  teardown_host_channel(self);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_cmdline;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  (void)self;
}

static gchar* build_scoped_app_id() {
  const gchar* data_dir = g_getenv("BISTRE_DATA_DIR");
  if (data_dir == nullptr) return nullptr;
  while (*data_dir == ' ' || *data_dir == '\t') ++data_dir;
  gsize len = std::strlen(data_dir);
  while (len > 0 && (data_dir[len - 1] == ' ' || data_dir[len - 1] == '\t')) {
    --len;
  }
  while (len > 1 && data_dir[len - 1] == '/') --len;
  if (len == 0) return nullptr;
  uint64_t hash = 14695981039346656037ULL;
  for (gsize i = 0; i < len; ++i) {
    hash ^= static_cast<unsigned char>(data_dir[i]);
    hash *= 1099511628211ULL;
  }
  return g_strdup_printf("%s.d%016" G_GINT64_MODIFIER "x",
                         APPLICATION_ID,
                         static_cast<guint64>(hash));
}

MyApplication* my_application_new(gboolean headless_self_test) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file.
  g_set_prgname(APPLICATION_ID);

  const gboolean self_test_mode =
      headless_self_test || is_env_truthy(g_getenv("BISTRE_SELF_TEST"));

#if GLIB_CHECK_VERSION(2, 74, 0)
  GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
#else
  GApplicationFlags flags = G_APPLICATION_FLAGS_NONE;
#endif
  if (self_test_mode) {
    flags = static_cast<GApplicationFlags>(flags | G_APPLICATION_NON_UNIQUE);
  }
  // Scope single-instance D-Bus ID per BISTRE_DATA_DIR when overridden.
  g_autofree gchar* scoped_app_id = build_scoped_app_id();
  const gchar* app_id = scoped_app_id != nullptr ? scoped_app_id : APPLICATION_ID;
  MyApplication* app = MY_APPLICATION(g_object_new(
      my_application_get_type(), "application-id", app_id, "flags", flags,
      nullptr));
  app->self_test_mode = self_test_mode;
  return app;
}

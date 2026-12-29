#include "linux_renderer.h"

#include <cstdint>
#include <dlfcn.h>

namespace {

gboolean is_env_falsy(const gchar* value) {
  return value != nullptr && (g_strcmp0(value, "0") == 0 ||
                              g_ascii_strcasecmp(value, "false") == 0 ||
                              g_ascii_strcasecmp(value, "off") == 0 ||
                              g_ascii_strcasecmp(value, "no") == 0);
}

// Returns TRUE when a Linux hardware GPU render node (`/dev/dri/renderD*`) is present.
gboolean has_hardware_drm_render_node() {
  g_autoptr(GError) error = nullptr;
  GDir* dir = g_dir_open("/dev/dri", 0, &error);
  if (dir == nullptr) {
    if (error != nullptr &&
        !g_error_matches(error, G_FILE_ERROR, G_FILE_ERROR_NOENT)) {
      g_debug("Could not inspect /dev/dri for DRM render nodes: %s", error->message);
    }
    return FALSE;
  }
  gboolean found = FALSE;
  while (const gchar* entry = g_dir_read_name(dir)) {
    if (g_str_has_prefix(entry, "renderD")) {
      found = TRUE;
      break;
    }
  }
  g_dir_close(dir);
  return found;
}

// Returns TRUE when running without a hardware GPU render node (headless Xvfb, VMs,
// or LIBGL_ALWAYS_SOFTWARE=1) or when FLUTTER_LINUX_RENDERER=software is requested,
// unless BISTRE_IMPELLER=on or a non-software FLUTTER_LINUX_RENDERER is explicitly set.
gboolean should_use_software_renderer() {
  if (linux_renderer_is_env_truthy(g_getenv("BISTRE_IMPELLER"))) {
    return FALSE;
  }
  const gchar* renderer = g_getenv("FLUTTER_LINUX_RENDERER");
  if (renderer != nullptr && *renderer != '\0') {
    return g_ascii_strcasecmp(renderer, "software") == 0;
  }
  if (linux_renderer_is_env_truthy(g_getenv("LIBGL_ALWAYS_SOFTWARE"))) {
    return TRUE;
  }
  return !has_hardware_drm_render_node();
}

void* stub_egl_get_platform_display(uint32_t platform,
                                    void* native_display,
                                    const int32_t* attrib_list) {
  (void)platform;
  (void)native_display;
  (void)attrib_list;
  return nullptr;
}

uint32_t stub_egl_initialize(void* dpy, int32_t* major, int32_t* minor) {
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
void disable_epoxy_egl_probe() {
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

}  // namespace

gboolean linux_renderer_is_env_truthy(const gchar* value) {
  return value != nullptr && (g_strcmp0(value, "1") == 0 ||
                              g_ascii_strcasecmp(value, "true") == 0 ||
                              g_ascii_strcasecmp(value, "on") == 0 ||
                              g_ascii_strcasecmp(value, "yes") == 0);
}

void linux_renderer_configure() {
  if (!should_use_software_renderer()) {
    return;
  }
  g_setenv("FLUTTER_LINUX_RENDERER", "software", FALSE);
  g_setenv("GDK_GL", "disable", FALSE);
  disable_epoxy_egl_probe();
}

// Impeller by default on hardware GPUs; falls back to Skia on software-GL hosts
// (headless Xvfb, VMs, or LIBGL_ALWAYS_SOFTWARE=1) where Impeller OpenGLESSDF
// compiles its shader bank via Mesa llvmpipe LLVM JIT and inflates idle RSS.
// Explicit `BISTRE_IMPELLER=on|off` always overrides auto-detection.
gboolean linux_renderer_should_enable_impeller() {
  const gchar* impeller = g_getenv("BISTRE_IMPELLER");
  if (is_env_falsy(impeller)) {
    return FALSE;
  }
  if (linux_renderer_is_env_truthy(impeller)) {
    return TRUE;
  }
  const gchar* renderer = g_getenv("FLUTTER_LINUX_RENDERER");
  if (renderer != nullptr && g_ascii_strcasecmp(renderer, "software") == 0) {
    return FALSE;
  }
  if (linux_renderer_is_env_truthy(g_getenv("LIBGL_ALWAYS_SOFTWARE"))) {
    return FALSE;
  }
  return has_hardware_drm_render_node();
}

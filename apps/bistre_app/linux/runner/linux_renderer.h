#ifndef RUNNER_LINUX_RENDERER_H_
#define RUNNER_LINUX_RENDERER_H_

#include <glib.h>

// Parses common truthy environment variable values ("1", "true", "on", "yes").
gboolean linux_renderer_is_env_truthy(const gchar* value);

// Configures Flutter/GTK rendering before GTK initializes. On Linux hosts
// without a hardware DRM render node (`/dev/dri/renderD*`), switches to
// Flutter's Skia software compositor and skips unused Mesa/LLVM EGL probing.
void linux_renderer_configure();

// Returns TRUE when Impeller should be enabled for the current Linux host.
gboolean linux_renderer_should_enable_impeller();

#endif  // RUNNER_LINUX_RENDERER_H_

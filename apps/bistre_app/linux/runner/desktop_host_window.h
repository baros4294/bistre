#ifndef RUNNER_DESKTOP_HOST_WINDOW_H_
#define RUNNER_DESKTOP_HOST_WINDOW_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

namespace bistre_linux {

// Handles window-scoped synchronous host channel methods (`presentWindow`, `quitWindow`,
// `setWindowTitle`, `setWindowTheme`, `isWindowFocused`, `setWindowUrgent`,
// `getWindowBounds`, `setWindowBounds`). Returns nullptr when `method` is not a window method.
FlMethodResponse* desktop_host_handle_window_method(GtkWindow* window,
                                                    const gchar* method,
                                                    FlValue* args,
                                                    gboolean has_map);

}  // namespace bistre_linux

#endif  // RUNNER_DESKTOP_HOST_WINDOW_H_

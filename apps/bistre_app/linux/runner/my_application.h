#ifndef FLUTTER_MY_APPLICATION_H_
#define FLUTTER_MY_APPLICATION_H_

#include <gtk/gtk.h>

G_DECLARE_FINAL_TYPE(MyApplication,
                     my_application,
                     MY,
                     APPLICATION,
                     GtkApplication)

/**
 * my_application_configure_renderer:
 *
 * Configures Flutter/GTK rendering before GTK initializes. On Linux hosts
 * without a hardware DRM render node (`/dev/dri/renderD*`), switches to
 * Flutter's Skia software compositor and skips unused Mesa/LLVM EGL probing.
 */
void my_application_configure_renderer();

/**
 * my_application_new:
 *
 * Creates a new Flutter-based application.
 *
 * Returns: a new #MyApplication.
 */
MyApplication* my_application_new(gboolean headless_self_test);

#endif  // FLUTTER_MY_APPLICATION_H_

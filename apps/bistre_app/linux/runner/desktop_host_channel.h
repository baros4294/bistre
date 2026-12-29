#ifndef RUNNER_DESKTOP_HOST_CHANNEL_H_
#define RUNNER_DESKTOP_HOST_CHANNEL_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

struct DesktopHostChannel;

// Optional hook invoked for application-owned host methods (such as `trimHostMemory`).
// Returns TRUE when the hook handled or accepted the call asynchronously.
using DesktopHostMethodHandler = gboolean (*)(const gchar* method,
                                              FlMethodCall* call,
                                              gpointer user_data);

// Sends a method response and logs a warning if replying fails.
void desktop_host_channel_respond(FlMethodCall* call,
                                  FlMethodResponse* response,
                                  const char* context);

// Creates and binds the `bistre/desktop_host` method channel, drag-and-drop
// target, file/portal dialog state, clipboard picture copy, and media/mic hooks.
DesktopHostChannel* desktop_host_channel_attach(GtkWindow* window,
                                                FlView* view,
                                                FlEngine* engine,
                                                DesktopHostMethodHandler app_handler,
                                                gpointer app_user_data);

// Detaches all native callbacks, dismisses any open native portal dialog with a
// clean reply, stops media/mic capture, and frees the channel state. Safe to
// call multiple times or with nullptr.
void desktop_host_channel_destroy(DesktopHostChannel* channel);

#endif  // RUNNER_DESKTOP_HOST_CHANNEL_H_
